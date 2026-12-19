import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/engine/engine_host.dart';
import 'package:holebridge/src/engine/ipc_codec.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  test('the engine bundle loads and runs', () async {
    final host = EngineHost();
    await host.start();
    final exits = <String>[];
    final sub = host.crashes.listen((crash) => exits.add(crash.reason));

    await host.suspend();
    await host.resume();
    // A bundle that fails to load exits almost at once, within this window.
    await Future<void>.delayed(const Duration(seconds: 2));

    expect(exits, isEmpty, reason: 'the engine exited after starting: $exits');

    await host.stop();
    await sub.cancel();
  });

  test('a request sent to the engine gets its reply', () async {
    final host = EngineHost();
    await host.start();

    // No host is connected, so the engine answers status with HB-USAGE (spec/ipc.md, Requests).
    final reply = host.frames.first.timeout(const Duration(seconds: 10));
    host.send(encode(const StatusRequest(id: 1, host: 'x')));
    expect(
      decode(await reply),
      isA<IpcReply>()
          .having((r) => r.id, 'id', 1)
          .having((r) => r.ok, 'ok', false)
          .having((r) => r.code, 'code', 'HB-USAGE'),
    );

    await host.stop();
  });
}
