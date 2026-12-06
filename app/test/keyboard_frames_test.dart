import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:senzu_term/ui/support/keyboard_frames.dart';

void main() {
  testWidgets('a frame is asked for at every vsync while the keyboard moves, and none once it is still', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const KeyboardFrames(child: SizedBox()));
    expect(tester.binding.hasScheduledFrame, isFalse, reason: 'nothing moves');

    // The platform's update lands after the vsync it was meant for: the frame
    // it asks for would come one vsync late, so one must already be armed.
    tester.view.viewInsets = const FakeViewPadding(bottom: 120);
    await tester.pump();
    expect(tester.binding.hasScheduledFrame, isTrue);

    for (final inset in [300.0, 520.0, 640.0]) {
      tester.view.viewInsets = FakeViewPadding(bottom: inset);
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.binding.hasScheduledFrame, isTrue, reason: 'still moving at $inset');
    }

    // The keyboard has stopped: it stays armed for a few frames, then lets go.
    await tester.pump(const Duration(milliseconds: 16));
    expect(tester.binding.hasScheduledFrame, isTrue, reason: 'not mid-animation');
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.binding.hasScheduledFrame, isFalse, reason: 'no looping animation');
  });

  testWidgets('a change that is not the keyboard does not start frames', (tester) async {
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const KeyboardFrames(child: SizedBox()));

    tester.view.padding = const FakeViewPadding(top: 80);
    await tester.pump();

    expect(tester.binding.hasScheduledFrame, isFalse);
  });

  testWidgets('unfocuses text input and hides IME across pause and stale-inset resume', (tester) async {
    addTearDown(tester.view.reset);
    final methods = <String>[];
    final taskMethods = <String>[];
    const taskChannel = MethodChannel('dev.senzu.term/task');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.textInput, (call) async {
      methods.add(call.method);
      return null;
    });
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(taskChannel, (call) async {
      taskMethods.add(call.method);
      return null;
    });
    addTearDown(() {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.textInput, null);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(taskChannel, null);
    });

    final focus = FocusNode();
    addTearDown(focus.dispose);

    await tester.pumpWidget(
      KeyboardFrames(
        child: MaterialApp(
          home: Scaffold(body: TextField(focusNode: focus)),
        ),
      ),
    );
    await tester.tap(find.byType(TextField));
    await tester.pump();
    expect(focus.hasFocus, isTrue);

    methods.clear();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(focus.hasFocus, isFalse);
    expect(methods, contains('TextInput.hide'));

    // Simulate OS resuming with a stale non-zero keyboard inset.
    methods.clear();
    taskMethods.clear();
    tester.view.viewInsets = const FakeViewPadding(bottom: 600);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(methods, contains('TextInput.hide'));
    expect(taskMethods, contains('syncImeInsets'));
  });
}
