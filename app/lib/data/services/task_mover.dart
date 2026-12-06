import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Sends the app's task to the background the way Home does, without
/// finishing the activity. Back at the root would finish it, which ends the
/// engine and every connection the "Watching" notice stands for.
abstract interface class TaskMover {
  /// False when the platform could not (or does not) move the task.
  Future<bool> moveToBack();
}

class PlatformTaskMover implements TaskMover {
  const PlatformTaskMover();

  static const channelName = 'dev.senzu.term/task';

  static const _channel = MethodChannel(channelName);

  @override
  Future<bool> moveToBack() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return false;
    try {
      return await _channel.invokeMethod<bool>('moveTaskToBack') ?? false;
    } on Object {
      return false;
    }
  }

  /// Clears any stale IME requested-visibility / viewport inset on Android
  /// when the app resumes with the keyboard already closed.
  static Future<void> syncImeInsets() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>('syncImeInsets');
    } on Object {
      // Ignore in tests or platforms where the channel is unregistered.
    }
  }

  /// Toggles Android's `FLAG_KEEP_SCREEN_ON` on the main window (never uses a
  /// CPU WakeLock or battery-optimization exemption).
  static Future<void> setKeepScreenAwake(bool enabled) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>('setKeepScreenAwake', {'enabled': enabled});
    } on Object {
      // Ignore in tests or platforms where the channel is unregistered.
    }
  }
}
