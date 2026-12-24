import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_pear_bare/flutter_pear_bare.dart' show WorkletCrash;

import '../engine/engine_host.dart';

/// The app's engine on iOS (docs/architecture.md, VPN mode): its own one, or while VPN mode is on, the one in the packet
/// tunnel extension. Only one of the two runs hosts at a time, and the rest of the app does not see which.
///
/// The frames to and from the extension's engine are the same as for the app's own (spec/ipc.md). They travel in the
/// messages that ios/PacketTunnel/EngineLink.swift describes, through "message" on the "holebridge/vpn" channel.
class TunnelEngineHost extends EngineHost {
  TunnelEngineHost(this._own, this._channel);

  final EngineHost _own;
  final MethodChannel _channel;

  /// Whether [start] takes the extension's engine. VpnController sets it, then has the engine restarted. A [start] that
  /// finds no tunnel sets it back and starts the app's own engine.
  bool inTunnel = false;

  _Line? _line;

  @override
  Stream<Uint8List> get frames => _line?.frames.stream ?? _own.frames;

  @override
  Stream<WorkletCrash> get crashes => _line?.crashes.stream ?? _own.crashes;

  @override
  Future<void> start() async {
    if (_line != null) return;
    if (inTunnel) {
      try {
        _line = await _Line.attach(_channel);
        return;
      } on Exception {
        inTunnel = false;
      }
    }
    await _own.start();
  }

  @override
  Future<void> stop() async {
    final line = _line;
    if (line == null) return _own.stop();
    _line = null;
    await line.close();
  }

  @override
  void send(Uint8List frame) => _line == null ? _own.send(frame) : _line!.send(frame);

  /// The extension's engine goes on while the app is in the background: that is what VPN mode is for.
  @override
  Future<void> suspend() async => _line == null ? await _own.suspend() : null;

  /// iOS may have dropped the reply the app waited for, so the app asks again.
  @override
  Future<void> resume() async => _line == null ? await _own.resume() : _line!.ask();
}

/// The line to the extension's engine, from one attach to the next.
class _Line {
  _Line._(this._channel, this._token);

  final MethodChannel _channel;

  /// The 4 bytes the extension gave for this line.
  final Uint8List _token;

  final frames = StreamController<Uint8List>.broadcast();
  final crashes = StreamController<WorkletCrash>.broadcast();

  /// The number of the last batch of frames that arrived.
  Uint8List _last = Uint8List(4);

  /// The poll that is open. The reply of any other is ignored.
  int _poll = 0;
  Timer? _again;

  static Future<_Line> attach(MethodChannel channel) async {
    final token = await channel
        .invokeMethod<Uint8List>('message', Uint8List.fromList([1]))
        .timeout(const Duration(seconds: 10));
    if (token?.length != 4) throw PlatformException(code: 'tunnel', message: 'the tunnel gave no token');
    return _Line._(channel, token!)..ask();
  }

  void send(Uint8List frame) => unawaited(
    _message(2, frame).then((reply) {
      if (reply == null) _lost();
    }),
  );

  /// Asks for the engine's next frames. The extension answers within 10 s, with or without frames.
  void ask() {
    if (crashes.isClosed) return;
    _again?.cancel();
    _again = Timer(const Duration(seconds: 30), ask);
    unawaited(_take(++_poll));
  }

  Future<void> _take(int poll) async {
    final reply = await _message(3, _last);
    if (poll != _poll || crashes.isClosed) return;
    if (reply == null) return _lost();
    final data = ByteData.sublistView(reply);
    _last = reply.sublist(1, 5);
    for (var at = 5; at < reply.length;) {
      final end = at + 4 + data.getUint32(at);
      frames.add(reply.sublist(at + 4, end));
      at = end;
    }
    ask();
  }

  /// The extension ended, or it has forgotten this app. That counts as a crash of the engine, so the controller starts it
  /// again, which attaches anew.
  void _lost() {
    if (!crashes.isClosed) crashes.add((reason: 'the line to the tunnel is lost', detail: null));
  }

  /// Sends one message, and returns its reply, or null when the line is lost.
  Future<Uint8List?> _message(int kind, Uint8List body) async {
    final message = BytesBuilder(copy: false)
      ..addByte(kind)
      ..add(_token)
      ..add(body);
    try {
      final reply = await _channel.invokeMethod<Uint8List>('message', message.takeBytes());
      if (reply != null && reply.isNotEmpty && reply[0] == 1) return reply;
    } on PlatformException {
      // The same as a refusal.
    }
    return null;
  }

  Future<void> close() async {
    _again?.cancel();
    await Future.wait([frames.close(), crashes.close()]);
  }
}
