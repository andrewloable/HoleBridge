// The TV side of the handoff (docs/architecture.md#adding-a-host-to-a-tv-handoff, docs/decisions.md D36):
// the TV shows a code, a phone sends it a host over the LAN, and the TV adds the host and connects it.
import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../app_controller.dart';
import '../engine/engine_client.dart';
import '../engine/ipc_codec.dart';
import '../store/host_store.dart';
import 'error_view.dart';

/// Builds the QR code of [link], the handoff link of handoff.code (spec/ipc.md). The app passes the
/// qr_flutter view; tests pass a fake, as AddHostScreen does for the camera (ScannerBuilder). The
/// screen never shows the link as text.
typedef HandoffQrBuilder = Widget Function(BuildContext context, String link);

/// Add from phone on a TV. It sends handoff.listen when it opens and handoff.cancel when it is left.
///
/// When handoff.code arrives it shows the link as a QR code (through [qrBuilder]), the text "Scan with
/// the HoleBridge app on your phone" and a 5-minute countdown. The countdown reads "5:00" when the code
/// arrives and ticks down by a periodic Timer, so widget tests can advance it with pump.
///
/// When handoff.received arrives it saves the host with HostStore.addHost under the name the box
/// carries, or reuses the stored host with the same key as AddHostScreen does, connects it through
/// [controller], and opens the screen [hostScreenBuilder] builds for it. HB-HANDOFF-EXPIRED shows the
/// error with a Try again button, which listens again. A handoff.listen reply with ok false shows its
/// error code, with the same Try again button, and no code is drawn.
///
/// [client] carries the handoff requests and events. [controller] connects the host received.
class HandoffTvScreen extends StatefulWidget {
  const HandoffTvScreen({
    super.key,
    required this.client,
    required this.controller,
    required this.store,
    required this.hostScreenBuilder,
    required this.qrBuilder,
  });

  final EngineClient client;
  final AppController controller;
  final HostStore store;
  final Widget Function(BuildContext context, String hostId) hostScreenBuilder;
  final HandoffQrBuilder qrBuilder;

  @override
  State<HandoffTvScreen> createState() => _HandoffTvScreenState();
}

/// A handoff code lives 5 minutes (docs/architecture.md#adding-a-host-to-a-tv-handoff).
const _codeLifeSeconds = 5 * 60;

const _expiredCode = 'HB-HANDOFF-EXPIRED';
const _scanText = 'Scan with the HoleBridge app on your phone';
const _engineNotice = 'The app engine did not answer. Try again.';

/// The engine failures a handoff request can raise: the engine is not running (StateError), it did not
/// answer in time (TimeoutException), or it sent a frame that does not decode (IpcDesync). The screen
/// shows them as a notice. Any other error is a bug and goes on up.
bool _isEngineFailure(Object error) =>
    error is StateError || error is TimeoutException || error is IpcDesync;

/// [name] when no stored host has it, else the first of "name 2", "name 3", ... that none has, as
/// AddHostScreen names a typed host "Host 2" when "Host" is taken. The engine refuses a second connect
/// under a name it has connected already (spec/ipc.md, connect).
String _unusedName(List<Host> hosts, String name) {
  final taken = {for (final host in hosts) host.name};
  var unused = name;
  for (var n = 2; taken.contains(unused); n++) {
    unused = '$name $n';
  }
  return unused;
}

class _HandoffTvScreenState extends State<HandoffTvScreen> {
  /// The engine's events. They are listened to in initState, before handoff.listen is sent: the engine
  /// sends handoff.code while it handles the request, and an event with no listener is dropped.
  late final StreamSubscription<IpcEvent> _events;

  /// The countdown of the code on screen, or null when none runs.
  Timer? _ticker;

  /// The link of the code on screen, drawn as a QR code, or null when no code is on screen. It is never
  /// shown as text, printed or put in an error.
  String? _link;

  /// The HB- code of the error on screen, or null. Every error on this screen has a Try again button.
  String? _errorCode;

  /// A plain notice on screen in place of the code, or null.
  String? _notice;

  /// The seconds left of the code on screen.
  int _secondsLeft = 0;

  /// Set once handoff.received is handled, so a second one is ignored.
  bool _receiving = false;

  @override
  void initState() {
    super.initState();
    _events = widget.client.events.listen(_onEvent);
    unawaited(_listen());
  }

  /// Sends handoff.listen and shows an engine failure or a refused listen. A code that arrives first is
  /// shown by _onEvent, so the reply only matters when it is not ok.
  Future<void> _listen() async {
    final IpcReply reply;
    try {
      reply = await widget.client.request(const HandoffListenRequest());
    } catch (error) {
      if (!_isEngineFailure(error)) rethrow;
      _showNotice(_engineNotice);
      return;
    }
    if (!reply.ok) _showError(reply.code);
  }

  /// Try again: clears the error or notice, and listens again.
  void _tryAgain() {
    setState(() {
      _errorCode = null;
      _notice = null;
    });
    unawaited(_listen());
  }

  void _onEvent(IpcEvent event) {
    switch (event) {
      case HandoffCodeEvent(:final link):
        _showCode(link);
      case HandoffReceivedEvent():
        unawaited(_receive(event));
      case ErrorEvent(:final code) when code == _expiredCode:
        _showError(code);
      default:
        // Any other event, an error of another host included, leaves the code on screen.
        break;
    }
  }

  /// Shows [link] as a QR code and starts its countdown at 5:00. A later code starts its own 5 minutes.
  void _showCode(String link) {
    if (!mounted || _receiving) return;
    setState(() {
      _link = link;
      _errorCode = null;
      _notice = null;
      _secondsLeft = _codeLifeSeconds;
    });
    _startTicker();
  }

  void _startTicker() {
    _stopTicker();
    _ticker = Timer.periodic(const Duration(seconds: 1), _tick);
  }

  void _tick(Timer timer) {
    if (!mounted) {
      _stopTicker();
      return;
    }
    setState(() {
      _secondsLeft--;
    });
    if (_secondsLeft <= 0) _stopTicker();
  }

  void _stopTicker() {
    _ticker?.cancel();
    _ticker = null;
  }

  void _showError(String code) {
    _stopTicker();
    if (!mounted) return;
    setState(() {
      _link = null;
      _errorCode = code;
      _notice = null;
    });
  }

  void _showNotice(String text) {
    _stopTicker();
    if (!mounted) return;
    setState(() {
      _link = null;
      _errorCode = null;
      _notice = text;
    });
  }

  /// Saves or finds the host the phone sent, connects it, and opens its host screen in place of this one,
  /// so Back from the host screen does not land on a code that is used. Leaving this screen while it
  /// runs does not stop it: the TV has accepted the host already.
  Future<void> _receive(HandoffReceivedEvent event) async {
    if (_receiving) return;
    _receiving = true;
    _stopTicker();
    if (mounted) {
      setState(() {
        _link = null;
      });
    }
    final hostId = await _hostIdFor(event);
    try {
      await widget.controller.connect(hostId);
    } catch (error) {
      if (!_isEngineFailure(error)) rethrow;
      // The host screen shows the host's own state, so the failure is not shown here.
    }
    if (!mounted) return;
    unawaited(
      Navigator.of(context).pushReplacement<void, void>(
        MaterialPageRoute<void>(
          builder: (routeContext) => widget.hostScreenBuilder(routeContext, hostId),
        ),
      ),
    );
  }

  /// The id of the stored host with the key of [event], which is reused as AddHostScreen reuses a host
  /// whose key is saved. Otherwise the host is saved under the name it carries, or a free "name 2".
  Future<String> _hostIdFor(HandoffReceivedEvent event) async {
    final hosts = await widget.store.hosts();
    for (final host in hosts) {
      if (host.key == event.key) return host.id;
    }
    final added = await widget.store.addHost(
      name: _unusedName(hosts, event.name),
      key: event.key,
      appKey: event.appKey,
    );
    return added.id;
  }

  @override
  void dispose() {
    _stopTicker();
    unawaited(_events.cancel());
    unawaited(_cancel(widget.client));
    super.dispose();
  }

  /// Sends handoff.cancel without waiting for it, as the screen is gone. A failure of the engine is not
  /// reported: the listener closes by itself after 5 minutes, or with the engine.
  Future<void> _cancel(EngineClient client) async {
    try {
      await client.request(const HandoffCancelRequest());
    } catch (error) {
      if (!_isEngineFailure(error)) rethrow;
    }
  }

  /// The seconds left as m:ss.
  String get _countdown {
    final minutes = _secondsLeft ~/ 60;
    final seconds = (_secondsLeft % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  Widget _body(BuildContext context) {
    final errorCode = _errorCode;
    if (errorCode != null) return _failed(ErrorView(errorCode, ''));
    final notice = _notice;
    if (notice != null) return _failed(Text(notice));
    final link = _link;
    if (link == null) return const Center(child: CircularProgressIndicator());
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          widget.qrBuilder(context, link),
          const SizedBox(height: 16),
          const Text(_scanText),
          Text(_countdown),
        ],
      ),
    );
  }

  /// An error or a notice, with Try again below it. Try again listens again.
  Widget _failed(Widget message) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Expanded(child: message),
      const SizedBox(height: 16),
      FilledButton(autofocus: true, onPressed: _tryAgain, child: const Text('Try again')),
    ],
  );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Add from phone')),
      body: Padding(padding: const EdgeInsets.all(16), child: _body(context)),
    );
  }
}
