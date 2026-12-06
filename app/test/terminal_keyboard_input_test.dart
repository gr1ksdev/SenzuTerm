import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:senzu_term/ui/features/pane/key_modifiers.dart';
import 'package:senzu_term/ui/features/pane/terminal_keyboard_input.dart';

void main() {
  testWidgets('streams typed text, backspace across sentinel, newlines and armed chords', (tester) async {
    final texts = <String>[];
    final keys = <String>[];
    final mods = StickyModifiers();
    var active = true;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => TerminalKeyboardInput(
              active: active,
              enabled: true,
              modifiers: mods,
              onText: (t) async {
                texts.add(t);
              },
              onKeys: (k) async {
                keys.add(k.join('+'));
              },
              onActiveChanged: (next) => setState(() => active = next),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(tester.testTextInput.isVisible, isTrue);

    // Incremental typing keeps fast IME updates without fighting composing text.
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: ' ls', selection: TextSelection.collapsed(offset: 3)),
    );
    expect(texts, ['ls']);

    // Backspacing once deletes 's', twice deletes 'l', three times deletes the sentinel and restores it.
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: ' l', selection: TextSelection.collapsed(offset: 2)),
    );
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: ' ', selection: TextSelection.collapsed(offset: 1)),
    );
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: '', selection: TextSelection.collapsed(offset: 0)),
    );
    expect(keys, ['backspace', 'backspace', 'backspace']);
    expect(tester.testTextInput.editingState?['text'], ' ');

    // Armed sticky Ctrl converts the next typed character into a chord.
    mods.toggleCtrl();
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: ' c', selection: TextSelection.collapsed(offset: 2)),
    );
    expect(keys.last, 'ctrl+c');
    expect(mods.armed, isFalse);
    expect(tester.testTextInput.editingState?['text'], ' ');

    // Inline newline splits text and enter.
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: ' pwd\n', selection: TextSelection.collapsed(offset: 5)),
    );
    expect(texts.last, 'pwd');
    expect(keys.last, 'enter');

    // Action newline also sends enter.
    await tester.testTextInput.receiveAction(TextInputAction.newline);
    expect(keys.last, 'enter');
  });

  testWidgets('handles hardware arrow, tab and ctrl keys', (tester) async {
    final texts = <String>[];
    final keys = <String>[];
    final mods = StickyModifiers();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalKeyboardInput(
            active: true,
            enabled: true,
            modifiers: mods,
            onText: (t) async => texts.add(t),
            onKeys: (k) async => keys.add(k.join('+')),
            onActiveChanged: (_) {},
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
    await tester.pump();

    await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyD);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyD);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);

    expect(keys, ['up', 'tab', 'ctrl+d']);
    expect(texts, isEmpty);
  });

  testWidgets('routes multi-line IME paste to onPaste and deactivates cleanly on lifecycle pause/resume', (
    tester,
  ) async {
    final texts = <String>[];
    final pasted = <String>[];
    var active = true;
    final platformCalls = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.textInput, (call) async {
      platformCalls.add(call.method);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.textInput, null));

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => TerminalKeyboardInput(
              active: active,
              enabled: true,
              modifiers: StickyModifiers(),
              onText: (t) async => texts.add(t),
              onKeys: (_) async {},
              onPaste: (t) async => pasted.add(t),
              onActiveChanged: (next) => setState(() => active = next),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    // Multi-line clipboard paste routed through IME triggers onPaste instead of splitting into lines + enter.
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: ' line1\r\nline2', selection: TextSelection.collapsed(offset: 13)),
    );
    expect(pasted, ['line1\r\nline2']);
    expect(texts, isEmpty);

    // Moving to Recents (paused) closes active IME connection and flips active=false.
    platformCalls.clear();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(active, isFalse);
    expect(platformCalls, contains('TextInput.hide'));

    // Resuming with stale IME viewInsets hides any lingering keyboard.
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(tester.view.reset);
    platformCalls.clear();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(platformCalls, contains('TextInput.hide'));
  });
}
