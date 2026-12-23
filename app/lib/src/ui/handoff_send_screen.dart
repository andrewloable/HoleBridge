// The phone side of the handoff (docs/architecture.md#adding-a-host-to-a-tv-handoff, docs/decisions.md D36):
// the phone scans or opens the TV's handoff link, the user picks one of the hosts the phone holds, and the
// phone sends that host to the TV over the LAN.
import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../engine/engine_client.dart';
import '../engine/ipc_codec.dart';
import '../store/host_store.dart';
import 'error_view.dart';

/// Sends one of this phone's hosts to a TV. It is opened by scanning or opening the TV's handoff link (/h), and
/// it lists the hosts the phone holds with HostStore.hosts.
///
/// Picking a host opens a confirmation: an AlertDialog titled "Send `host` to this TV?" with the buttons Cancel
/// and Send. Nothing is sent until Send is pressed. Send sends handoff.send (spec/ipc.md) with [link], the host's
/// name, its 9-symbol key and its application key, all from the host picked and no other.
///
/// The result: a success reply (ok true) shows "The TV added the host.". A refused reply (HB-HANDOFF-REFUSED)
/// shows "The TV refused it" and its catalog entry. HB-HANDOFF-UNREACHABLE shows its catalog entry, whose fix
/// says to use the same network and not a guest network. An engine failure (a StateError, TimeoutException or
/// IpcDesync from the client) is caught and shown as a notice; the hosts stay listed, so the screen is usable.
/// With no stored host the screen says "This phone needs a host first. Add one, then send it to the TV." and
/// offers no list and no Send.
///
/// The screen never shows [link], a key or an application key as text, and no log line carries them. [link]
/// carries the one-time secret, so it is a secret as the keys are.
///
/// [client] carries handoff.send. It is the same EngineClient the TV side (HandoffTvScreen) uses, so both
/// screens speak the same requests.
class HandoffSendScreen extends StatefulWidget {
  const HandoffSendScreen({
    super.key,
    required this.link,
    required this.client,
    required this.store,
  });

  /// The TV's handoff link as it was scanned or opened: `https://HOST/h#1.PUBLIC_KEY.SECRET.PORT.ADDRESSES`.
  /// It is sent as given (handoff.send, link).
  final String link;

  /// Carries handoff.send.
  final EngineClient client;

  /// The hosts this phone holds, and their application keys.
  final HostStore store;

  @override
  State<HandoffSendScreen> createState() => _HandoffSendScreenState();
}

const _successText = 'The TV added the host.';
const _refusedText = 'The TV refused it';
const _noHostText = 'This phone needs a host first. Add one, then send it to the TV.';
const _engineNotice = 'The app engine did not answer. Try again.';
const _notSentNotice = 'The host was not sent. Try again.';

/// The result of a send: a sentence, a catalog code for ErrorView, or both. Null where nothing is shown. A null
/// [reply] means the engine did not answer (see _request). A reply with no code and ok false shows the not-sent
/// notice, since there is no catalog entry to show.
({String? message, String? code}) _resultOf(IpcReply? reply) {
  if (reply == null) return (message: _engineNotice, code: null);
  if (reply.ok) return (message: _successText, code: null);
  return switch (reply.code) {
    'HB-HANDOFF-REFUSED' => (message: _refusedText, code: reply.code),
    '' => (message: _notSentNotice, code: null),
    final code => (message: null, code: code),
  };
}

class _HandoffSendScreenState extends State<HandoffSendScreen> {
  /// The hosts the phone holds, or null until the store has been read.
  List<Host>? _hosts;

  /// True while a send runs. The hosts cannot be picked meanwhile.
  bool _busy = false;

  /// What the last send showed: a sentence, and a catalog code for ErrorView. Both are null before a send.
  String? _message;
  String? _errorCode;

  @override
  void initState() {
    super.initState();
    unawaited(_loadHosts());
  }

  Future<void> _loadHosts() async {
    final hosts = await widget.store.hosts();
    if (mounted) setState(() => _hosts = hosts);
  }

  /// Asks for confirmation. Nothing is sent unless Send is pressed; Cancel and a tap outside the dialog send
  /// nothing. The dialog is closed by the pop that answers it, before the send starts.
  Future<void> _pick(Host host) async {
    final send = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Send ${host.name} to this TV?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Send'),
          ),
        ],
      ),
    );
    if (send == true && mounted) await _send(host);
  }

  Future<void> _send(Host host) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
      _errorCode = null;
    });
    try {
      final result = _resultOf(await _request(host));
      if (mounted) {
        setState(() {
          _message = result.message;
          _errorCode = result.code;
        });
      }
    } finally {
      // A bug in the request goes on up, and the list is usable again all the same.
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Sends handoff.send for [host], with the link as given. Returns the engine's reply, or null when the engine
  /// did not answer: it is not running, did not answer in time, or sent a frame that does not decode. Any other
  /// error is a bug and goes on up.
  Future<IpcReply?> _request(Host host) async {
    final appKeys = await widget.store.appKeys();
    try {
      return await widget.client.request(
        HandoffSendRequest(
          link: widget.link,
          name: host.name,
          key: host.key,
          appKey: appKeys[host.appKeyIndex],
        ),
      );
    } on StateError {
      return null;
    } on TimeoutException {
      return null;
    } on IpcDesync {
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final hosts = _hosts;
    final message = _message;
    final errorCode = _errorCode;
    return Scaffold(
      appBar: AppBar(title: const Text('Send a host to a TV')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (hosts == null)
            const LinearProgressIndicator()
          else if (hosts.isEmpty)
            const Text(_noHostText)
          else ...[
            const Text('Pick the host to send to this TV.'),
            const SizedBox(height: 8),
            for (final host in hosts)
              ListTile(title: Text(host.name), onTap: _busy ? null : () => unawaited(_pick(host))),
          ],
          if (_busy)
            const Padding(padding: EdgeInsets.only(top: 12), child: LinearProgressIndicator()),
          if (message != null)
            Padding(padding: const EdgeInsets.only(top: 16), child: Text(message)),
          if (errorCode != null)
            Padding(padding: const EdgeInsets.only(top: 16), child: ErrorView(errorCode, '')),
        ],
      ),
    );
  }
}
