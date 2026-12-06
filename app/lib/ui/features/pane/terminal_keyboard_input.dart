import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:senzu_term/ui/core/kit.dart' show Haptics;

import 'key_modifiers.dart';

/// Captures soft-keyboard (IME) and hardware-keyboard input directly for the
/// terminal pane when [active] is true, sending raw text via [onText] and
/// control/navigation keys via [onKeys].
///
/// Android soft keyboards ignore Backspace when the IME buffer is empty, so a
/// single space sentinel is held in the input connection and restored whenever
/// the buffer is cleared, a newline is entered, or a modifier chord is sent.
class TerminalKeyboardInput extends StatefulWidget {
  const TerminalKeyboardInput({
    super.key,
    required this.active,
    required this.enabled,
    required this.modifiers,
    required this.onText,
    required this.onKeys,
    required this.onActiveChanged,
    this.onPaste,
    required this.child,
  });

  final bool active;
  final bool enabled;
  final StickyModifiers modifiers;
  final Future<void> Function(String text) onText;
  final Future<void> Function(List<String> keys) onKeys;
  final ValueChanged<bool> onActiveChanged;
  final Future<void> Function(String text)? onPaste;
  final Widget child;

  @override
  State<TerminalKeyboardInput> createState() => _TerminalKeyboardInputState();
}

class _TerminalKeyboardInputState extends State<TerminalKeyboardInput>
    with WidgetsBindingObserver, TextInputClient {
  static const _sentinelText = ' ';
  static const _sentinelValue = TextEditingValue(
    text: _sentinelText,
    selection: TextSelection.collapsed(offset: 1),
  );

  static const _inputConfig = TextInputConfiguration(
    inputType: TextInputType.multiline,
    inputAction: TextInputAction.newline,
    autocorrect: false,
    enableSuggestions: false,
    enableDeltaModel: false,
    textCapitalization: TextCapitalization.none,
  );

  final _focus = FocusNode(debugLabel: 'terminal-direct-input');
  TextInputConnection? _connection;
  TextEditingValue _editingValue = _sentinelValue;
  var _wasFocused = false;
  var _sawKeyboardInsets = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _focus.addListener(_onFocusChanged);
    if (widget.active && widget.enabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.active && widget.enabled) _openConnection();
      });
    }
  }

  @override
  void didUpdateWidget(TerminalKeyboardInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && widget.enabled) {
      if (!oldWidget.active || !oldWidget.enabled) {
        _openConnection();
      }
    } else if (oldWidget.active || (_connection?.attached ?? false)) {
      final disabledWhileActive = widget.active && !widget.enabled;
      _closeConnection(notify: disabledWhileActive, unfocus: _focus.hasFocus);
    }
  }

  @override
  void dispose() {
    _closeConnection(notify: false, unfocus: false);
    _focus.removeListener(_onFocusChanged);
    _focus.dispose();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _openConnection() {
    if (!mounted || !widget.enabled) return;
    if (!_focus.hasFocus) {
      _focus.requestFocus();
    }
    if (_connection == null || !_connection!.attached) {
      _editingValue = _sentinelValue;
      _connection = TextInput.attach(this, _inputConfig);
      _connection!.setEditingState(_editingValue);
    }
    _connection!.show();
  }

  void _closeConnection({required bool notify, required bool unfocus}) {
    _sawKeyboardInsets = false;
    final conn = _connection;
    _connection = null;
    if (conn != null && conn.attached) {
      conn.close();
    }
    if (unfocus && _focus.hasFocus) {
      _focus.unfocus();
    }
    if (notify && widget.active && mounted) {
      widget.onActiveChanged(false);
    }
  }

  void _onFocusChanged() {
    final hasFocus = _focus.hasFocus;
    if (_wasFocused && !hasFocus) {
      _closeConnection(notify: widget.active, unfocus: false);
    }
    _wasFocused = hasFocus;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    switch (state) {
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        if (widget.active || (_connection?.attached ?? false) || _focus.hasFocus) {
          _closeConnection(notify: widget.active, unfocus: true);
          unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
        }
      case AppLifecycleState.resumed:
        if (widget.active && (_connection == null || !_connection!.attached)) {
          _closeConnection(notify: true, unfocus: true);
          unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
        } else if (!widget.active) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || widget.active || _focus.hasFocus) return;
            final bottom = View.maybeOf(context)?.viewInsets.bottom ?? 0.0;
            if (bottom > 0) {
              unawaited(SystemChannels.textInput.invokeMethod<void>('TextInput.hide'));
            }
          });
        }
      case AppLifecycleState.inactive:
      case AppLifecycleState.detached:
        break;
    }
  }

  @override
  void didChangeMetrics() {
    if (!mounted || !widget.active || _connection == null || !_connection!.attached) return;
    final bottom = View.maybeOf(context)?.viewInsets.bottom ?? 0.0;
    if (bottom > 0) {
      _sawKeyboardInsets = true;
    } else if (_sawKeyboardInsets && bottom == 0) {
      _closeConnection(notify: true, unfocus: true);
    }
  }

  void _resetToSentinel() {
    _editingValue = _sentinelValue;
    final conn = _connection;
    if (conn != null && conn.attached) {
      conn.setEditingState(_sentinelValue);
    }
  }

  static bool _isLeadSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;
  static bool _isTrailSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;

  // TextInputClient

  @override
  TextEditingValue? get currentTextEditingValue => _editingValue;

  @override
  AutofillScope? get currentAutofillScope => null;

  @override
  void updateEditingValue(TextEditingValue value) {
    if (!widget.active || !widget.enabled) return;
    final oldText = _editingValue.text;
    final newText = value.text;
    if (oldText == newText) {
      _editingValue = value;
      return;
    }

    var prefix = 0;
    final minLen = math.min(oldText.length, newText.length);
    while (prefix < minLen && oldText.codeUnitAt(prefix) == newText.codeUnitAt(prefix)) {
      prefix++;
    }
    if (prefix > 0 && _isLeadSurrogate(oldText.codeUnitAt(prefix - 1))) {
      prefix--;
    }

    var oldEnd = oldText.length;
    var newEnd = newText.length;
    while (oldEnd > prefix &&
        newEnd > prefix &&
        oldText.codeUnitAt(oldEnd - 1) == newText.codeUnitAt(newEnd - 1)) {
      oldEnd--;
      newEnd--;
    }
    if (oldEnd < oldText.length && _isTrailSurrogate(oldText.codeUnitAt(oldEnd))) {
      oldEnd++;
      newEnd++;
    }

    final deleted = oldText.substring(prefix, oldEnd);
    final inserted = newText.substring(prefix, newEnd);

    final deleteCount = deleted.runes.length;
    for (var i = 0; i < deleteCount; i++) {
      unawaited(widget.onKeys(widget.modifiers.apply(const ['backspace'])));
    }

    if (inserted.isNotEmpty) {
      if (widget.modifiers.armed && inserted.runes.length == 1 && inserted != '\n') {
        final combo = widget.modifiers.chord(StickyModifiers.keyName(inserted));
        if (combo != null) {
          Haptics.tick();
          unawaited(widget.onKeys([combo]));
          _resetToSentinel();
          return;
        }
      }

      if (inserted.contains('\n') || inserted.contains('\r')) {
        final onPaste = widget.onPaste;
        final isMultiLineOrCr =
            inserted.contains('\r') || (inserted.indexOf('\n') >= 0 && inserted.indexOf('\n') < inserted.length - 1);
        if (onPaste != null && isMultiLineOrCr) {
          unawaited(onPaste(inserted));
          _resetToSentinel();
          return;
        }
        final normalized = inserted.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
        final parts = normalized.split('\n');
        for (var i = 0; i < parts.length; i++) {
          if (parts[i].isNotEmpty) {
            unawaited(widget.onText(parts[i]));
          }
          if (i < parts.length - 1) {
            unawaited(widget.onKeys(widget.modifiers.apply(const ['enter'])));
          }
        }
        _resetToSentinel();
        return;
      }

      unawaited(widget.onText(inserted));
    }

    if (newText.isEmpty || (newText.length > 64 && !value.composing.isValid)) {
      _resetToSentinel();
    } else {
      _editingValue = value;
    }
  }

  @override
  void performAction(TextInputAction action) {
    if (!widget.active || !widget.enabled) return;
    unawaited(widget.onKeys(widget.modifiers.apply(const ['enter'])));
    _resetToSentinel();
  }

  @override
  void connectionClosed() {
    _connection = null;
    _sawKeyboardInsets = false;
    if (widget.active && mounted) {
      widget.onActiveChanged(false);
    }
    if (_focus.hasFocus) {
      _focus.unfocus();
    }
  }

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}

  @override
  void insertTextPlaceholder(Size size) {}

  @override
  void removeTextPlaceholder() {}

  @override
  void showToolbar() {}

  @override
  void didChangeInputControl(TextInputControl? oldControl, TextInputControl? newControl) {}

  @override
  void insertContent(KeyboardInsertedContent content) {}

  @override
  void performSelector(String selectorName) {}

  // Hardware key events

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (!widget.active || !widget.enabled) return KeyEventResult.ignored;
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;

    final key = event.logicalKey;
    if (_isModifierKey(key)) return KeyEventResult.ignored;

    final kb = HardwareKeyboard.instance;
    final ctrl = kb.isControlPressed || widget.modifiers.ctrl;
    final alt = kb.isAltPressed || widget.modifiers.alt;
    final shift = kb.isShiftPressed;

    final named = _namedKey(key, shift: shift, hasCtrlOrAlt: ctrl || alt);
    if (named != null) {
      if ((ctrl || alt) && named != 'shift+tab') {
        widget.modifiers.clear();
        unawaited(widget.onKeys(['${ctrl ? 'ctrl+' : ''}${alt ? 'alt+' : ''}$named']));
      } else {
        unawaited(widget.onKeys(widget.modifiers.apply([named])));
      }
      return KeyEventResult.handled;
    }

    if (ctrl || alt) {
      final base = _printableBase(event);
      if (base != null) {
        final combo = '${ctrl ? 'ctrl+' : ''}${alt ? 'alt+' : ''}${StickyModifiers.keyName(base)}';
        widget.modifiers.clear();
        unawaited(widget.onKeys([combo]));
        return KeyEventResult.handled;
      }
    }

    return KeyEventResult.ignored;
  }

  static bool _isModifierKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.controlLeft ||
      key == LogicalKeyboardKey.controlRight ||
      key == LogicalKeyboardKey.altLeft ||
      key == LogicalKeyboardKey.altRight ||
      key == LogicalKeyboardKey.shiftLeft ||
      key == LogicalKeyboardKey.shiftRight ||
      key == LogicalKeyboardKey.metaLeft ||
      key == LogicalKeyboardKey.metaRight;

  static String? _namedKey(LogicalKeyboardKey key, {required bool shift, required bool hasCtrlOrAlt}) {
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) return 'enter';
    if (key == LogicalKeyboardKey.backspace) return 'backspace';
    if (key == LogicalKeyboardKey.delete) return 'delete';
    if (key == LogicalKeyboardKey.insert) return 'insert';
    if (key == LogicalKeyboardKey.escape) return 'esc';
    if (key == LogicalKeyboardKey.tab) return (shift && !hasCtrlOrAlt) ? 'shift+tab' : 'tab';
    if (key == LogicalKeyboardKey.arrowUp) return 'up';
    if (key == LogicalKeyboardKey.arrowDown) return 'down';
    if (key == LogicalKeyboardKey.arrowLeft) return 'left';
    if (key == LogicalKeyboardKey.arrowRight) return 'right';
    if (key == LogicalKeyboardKey.home) return 'home';
    if (key == LogicalKeyboardKey.end) return 'end';
    if (key == LogicalKeyboardKey.pageUp) return 'pageup';
    if (key == LogicalKeyboardKey.pageDown) return 'pagedown';
    if (key == LogicalKeyboardKey.f1) return 'f1';
    if (key == LogicalKeyboardKey.f2) return 'f2';
    if (key == LogicalKeyboardKey.f3) return 'f3';
    if (key == LogicalKeyboardKey.f4) return 'f4';
    if (key == LogicalKeyboardKey.f5) return 'f5';
    if (key == LogicalKeyboardKey.f6) return 'f6';
    if (key == LogicalKeyboardKey.f7) return 'f7';
    if (key == LogicalKeyboardKey.f8) return 'f8';
    if (key == LogicalKeyboardKey.f9) return 'f9';
    if (key == LogicalKeyboardKey.f10) return 'f10';
    if (key == LogicalKeyboardKey.f11) return 'f11';
    if (key == LogicalKeyboardKey.f12) return 'f12';
    return null;
  }

  static String? _printableBase(KeyEvent event) {
    final label = event.logicalKey.keyLabel;
    if (label.length == 1) return label.toLowerCase();
    final char = event.character;
    if (char != null && char.length == 1 && char.codeUnitAt(0) >= 0x20) {
      return char;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: _focus,
    onKeyEvent: _onKeyEvent,
    child: widget.child,
  );
}
