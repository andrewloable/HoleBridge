// Strong keys of 18 symbols (docs/designs/strong-keys.md). key.json covers normalizeKey for both lengths, and
// links.json the link.
import 'package:flutter_test/flutter_test.dart';
import 'package:holebridge/src/keys/normalize.dart';
import 'package:holebridge/src/ui/key_entry_field.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('formatKey writes six groups', () {
    expect(formatKey('7KQM4X9TR2WD8HPA3F'), '7KQ-M4X-9TR-2WD-8HP-A3F');
  });

  testWidgets('key entry accepts 18 symbols in six groups, drops the rest, and wraps on a phone', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    String? typed;
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: Center(child: KeyEntryField(onChanged: (text) => typed = text)))),
    );
    final oneLine = tester.getSize(find.byType(KeyEntryField)).height;

    await tester.enterText(find.byType(TextField), '7kqm4x9tr\n2wd8hpa3f7');
    await tester.pump();

    expect(typed, '7KQ-M4X-9TR-2WD-8HP-A3F');
    expect(tester.getSize(find.byType(KeyEntryField)).height, greaterThan(oneLine));
  });
}
