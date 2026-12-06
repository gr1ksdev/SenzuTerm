import 'dart:async';

import 'package:flutter/widgets.dart';

import 'package:senzu_term/ui/core/kit.dart' show Dwell;

import '../../../data/models/herdr_models.dart';
import '../../../data/repositories/machine_connection.dart';
import '../../../data/repositories/pane_tails.dart';
import '../../../data/repositories/terminal_prompt.dart';
import '../../../data/services/herdr_api.dart' show ReadSource;
import '../../../data/services/local_runtime_service.dart';
import '../../../data/words/error_words.dart';
import '../../../data/services/herdr_transport.dart';
import '../../render/terminal/terminal_view.dart' show TerminalTop;
import 'scrollback_history.dart';

/// The most rows herdr serves in one read (it clamps `lines` to this). A read
/// this deep is ~250 KB and runs on herdr's main loop, so it is only made
/// while the user is reading back, and not at the tail's pace.
const _serverRows = 1000;

/// Reads `lines` rows of a pane from the given herdr source.
typedef PaneReader = Future<PaneRead> Function(ReadSource source, int lines);

/// Live tail of one pane plus the ability to type into it.
///
/// Reads are driven by herdr's `pane.updated` events, throttled (busy agents
/// emit continuously, so a debounce would never fire), with a slow poll as a
/// backstop for lost events. Nothing runs while the app is not resumed.
///
/// The tail is [paneTailRows] rows. When the user scrolls near the top of what is
/// loaded and herdr has more, reads go [_serverRows] deep until they have
/// been back at the newest row for [deepRevertDelay]; while deep, reads are at
/// most one per [deepReadInterval]. Rows that scroll off the top of the window
/// are kept (see [ScrollbackHistory]), so the user can scroll back further
/// than herdr serves, for as long as the screen is open.
///
/// The screen opens on [saved], when the phone has something of the pane in
/// memory (its last tail, else the board card's rows): that is [isSaved] and
/// the view says so (`stale · 12s`) until the first read lands and replaces
/// it. Rows of a saved tail go through [ScrollbackHistory] like any other
/// read, so a first read that finds the same rows moves nothing; a card's
/// rows (the agent's own input box taken off) are not rows of the pane's
/// window, so they are shown alone and dropped when the read lands.
///
/// In [wrap] mode the pane is read as `recent_unwrapped` (herdr joins the rows
/// the terminal soft-wrapped, leaving one logical line per line, for the view
/// to re-flow to the screen); otherwise as `recent`, the terminal's own rows.
class PaneViewModel extends ChangeNotifier with WidgetsBindingObserver {
  PaneViewModel({
    required Stream<String> activity,
    required this.paneId,
    required this._read,
    required this._sendLine,
    required this._sendPrompt,
    required this._sendKeys,
    Future<void> Function(String text)? sendText,
    this.minReadInterval = Dwell.paneRead,
    this.deepReadInterval = Dwell.paneDeepRead,
    this.deepRevertDelay = Dwell.paneDeepRevert,
    this.fallbackInterval = Dwell.paneFallback,
    this._wrap = false,
    this.clock = DateTime.now,
    this.machineName,
    this._notRunning,
    PaneTail? saved,
    Future<void> Function(int cols, int rows)? onResize,
    Future<void> Function(int col, int row, int deltaLines)? onMouseWheel,
  }) : _sendText = sendText,
       _onResize = onResize,
       _onMouseWheel = onMouseWheel {
    if (saved != null) {
      _saved = true;
      _lastRead = saved.at;
      if (saved.preview) {
        _cardRows = saved.text;
      } else {
        _history.update(saved.text, truncated: saved.truncated);
      }
    }
    WidgetsBinding.instance.addObserver(this);
    // The fallback poll covers a failed activity stream.
    _activity = activity.listen(_onActivity, onError: (Object _) {});
    _schedule();
  }

  /// The pane [paneId] of [machine]. This is the one place the pane screen
  /// reaches the machine's API: the widget tree only sees the view model.
  /// With [tails] the reads are remembered and join one a press started, and
  /// the screen opens on what the phone last had of the pane.
  factory PaneViewModel.forMachine(
    MachineConnection machine,
    String paneId, {
    required bool wrap,
    PaneTails? tails,
    LocalRuntimeService? localRuntime,
  }) {
    final isLocal = machine.profile.isLocal;
    // Only the screen's first read may take the press's read that just landed.
    var first = true;
    Future<PaneRead> read(ReadSource source, int lines) {
      final joinLanded = first;
      first = false;
      return tails == null
          ? machine.api.readPane(paneId, source: source, lines: lines, ansi: true)
          : tails.read(machine, paneId, source, lines, first: joinLanded);
    }

    return PaneViewModel(
      activity: machine.paneActivity,
      paneId: paneId,
      read: read,
      sendLine: (text) => machine.api.sendLine(paneId, text),
      sendPrompt: (p) => sendTerminalPrompt(machine.api, paneId, p),
      sendKeys: (keys) => machine.api.sendKeys(paneId, keys),
      sendText: (text) => machine.api.sendText(paneId, text),
      // design-lint: allow(raw-duration) in-process local PTY read throttle
      minReadInterval: isLocal ? const Duration(milliseconds: 50) : Dwell.paneRead,
      // design-lint: allow(raw-duration) in-process local PTY safety poll
      fallbackInterval: isLocal ? const Duration(seconds: 2) : Dwell.paneFallback,
      wrap: wrap,
      clock: tails?.clock ?? DateTime.now,
      machineName: machine.profile.label,
      notRunning: () => machine.paneById(paneId)?.restoreError != null,
      // A pane herdr could not bring back has nothing to show.
      saved: machine.paneById(paneId)?.restoreError != null
          ? null
          : tails?.seed(machine.profile.id, paneId, wrap: wrap),
      onResize: isLocal && localRuntime != null ? (cols, rows) => localRuntime.resizePane(paneId, cols, rows) : null,
      onMouseWheel: isLocal && localRuntime != null
          ? (col, row, deltaLines) => localRuntime.sendMouseWheel(paneId, col: col, row: row, deltaLines: deltaLines)
          : null,
    );
  }

  final String paneId;

  /// The machine's name, for a failure that says it could not be reached.
  final String? machineName;
  final PaneReader _read;
  final Future<void> Function(String text) _sendLine;
  final Future<void> Function(TerminalPrompt prompt) _sendPrompt;
  final Future<void> Function(List<String> keys) _sendKeys;
  final Future<void> Function(String text)? _sendText;

  /// The pane is listed but herdr could not bring it back after a restart: a
  /// read would only answer `pane_not_found`, so none is made. When herdr
  /// restarts it, its activity schedules a read again.
  final bool Function()? _notRunning;
  final Future<void> Function(int cols, int rows)? _onResize;
  final Future<void> Function(int col, int row, int deltaLines)? _onMouseWheel;

  /// The time of day, for [lastRead]; a test passes its own.
  final DateTime Function() clock;

  /// Minimum time between the starts of two reads of the tail.
  final Duration minReadInterval;

  /// Minimum time between the starts of two deep reads.
  final Duration deepReadInterval;

  /// How long the user stays at the newest row before reads are shallow again.
  final Duration deepRevertDelay;

  /// Longest time without a read while the pane is on screen.
  final Duration fallbackInterval;

  late final StreamSubscription<String> _activity;
  Timer? _cooldown;
  bool _cooldownDeep = false;
  Timer? _revert;
  Timer? _fallback;
  Timer? _resizeTimer;
  int _lastCols = 0;
  int _lastRows = 0;
  bool _inFlight = false;

  /// Activity (or a send) arrived while a read was running or cooling down;
  /// one trailing read will pick it up.
  bool _pending = false;
  bool _active = true;

  bool _fatal = false;
  bool _disposed = false;
  bool _wrap;

  /// Reads go [_serverRows] deep.
  bool _deep = false;

  /// The history belongs to the source it was read from; the next read of
  /// another one starts it afresh.
  bool _resetHistory = false;
  int? _lastClearSeq;
  final _history = ScrollbackHistory();
  bool _alternateScreen = false;
  bool _mouseTracking = false;
  bool _mouseSgr = false;
  bool _cursorKeysAppMode = false;
  bool _bracketedPaste = false;
  String _altScreenText = '';

  String? _error;
  bool _stale = false;
  DateTime? _lastRead;
  bool _streaming = false;

  /// What is shown came from memory ([PaneTail]) and no read has landed yet.
  bool _saved = false;

  /// The board card's rows, shown alone while [_saved] (see the class doc).
  String? _cardRows;

  /// A send failed and its error is the one on screen. A read that succeeds
  /// does not wipe it (the next poll would hide a message that never went
  /// out); a send that succeeds, or [clearSendError], does.
  bool _sendFailed = false;
  bool _sending = false;

  /// The live window: what the last read returned, as raw text. The rows above
  /// it are [history]. Before the first read: what was saved ([isSaved]).
  String get text => _alternateScreen ? _altScreenText : (_cardRows ?? _history.window);

  /// Rows that scrolled off the top of [text], oldest first. The same list
  /// while nothing changed.
  List<String> get history => _alternateScreen ? const [] : _history.rows;

  /// What the view says above the first row.
  TerminalTop get top {
    if (_alternateScreen) return TerminalTop.none;
    if (_history.dropped > 0) return TerminalTop.localLimit;
    if (!_history.truncated) return TerminalTop.none;
    return _loadable ? TerminalTop.loading : TerminalTop.serverLimit;
  }

  /// Whether the running program switched to the alternate screen buffer.
  bool get alternateScreen => _alternateScreen;

  /// Whether the running program requested xterm mouse tracking.
  bool get mouseTracking => _mouseTracking;

  /// Whether mouse tracking uses SGR coordinates (`DECSET 1006`).
  bool get mouseSgr => _mouseSgr;

  /// Whether application cursor keys (`DECCKM`) are enabled.
  bool get cursorKeysAppMode => _cursorKeysAppMode;

  /// Whether bracketed paste mode (`DECSET 2004`) is enabled.
  bool get bracketedPaste => _bracketedPaste;

  /// Whether vertical drags should scroll inside the active TUI instead of
  /// scrolling the outer terminal scrollback buffer.
  bool get tuiScroll => _alternateScreen || _mouseTracking;

  /// herdr has older rows that a deeper read would add.
  bool get _loadable => _history.truncated && _history.contiguousRows < _serverRows;

  String? get error => _error;
  bool get sending => _sending;

  /// The last read failed, so [text] may be out of date.
  bool get isStale => _stale;

  /// [text] is a copy from memory, painted on the first frame, and no read of
  /// this open has landed yet: not live, and the view says so until one does.
  bool get isSaved => _saved;

  /// When a read last succeeded (by [clock]), or the saved copy was read; null
  /// when there is neither. It does not notify: the view reads it when
  /// [isStale] or [isSaved] flips, which does.
  DateTime? get lastRead => _lastRead;

  /// The last successful read brought new output, so the pane is moving; false
  /// once a read finds it unchanged (a quiet pane is read every
  /// [fallbackInterval]).
  bool get streaming => _streaming;

  /// Reads now (still throttled), and retries after a fatal failure.
  void refresh() {
    _fatal = false;
    _schedule();
  }

  /// Where the user is in the loaded rows, as the view reports it. Near the
  /// top, with older rows to fetch, starts deep reads at once; at the newest
  /// row for [deepRevertDelay] ends them.
  ///
  /// Does not notify: the view reports while it lays out.
  void viewChanged({required bool nearTop, required bool following}) {
    if (nearTop && _loadable && !_deep) {
      _deep = true;
      // A deep read is not due at the tail's pace, but this one is wanted now.
      if (!_cooldownDeep) {
        _cooldown?.cancel();
        _cooldown = null;
      }
      _schedule();
    }
    if (_deep && following && !nearTop) {
      _revert ??= Timer(deepRevertDelay, () {
        _revert = null;
        _deep = false;
      });
    } else {
      _revert?.cancel();
      _revert = null;
    }
  }

  /// Whether the pane is read unwrapped, for the view to wrap to the screen.
  bool get wrap => _wrap;

  /// Switches between the terminal's own rows and unwrapped lines, and reads
  /// from the new source right away (not after the throttle interval).
  void setWrap(bool value) {
    if (value == _wrap) return;
    _wrap = value;
    _resetHistory = true;
    _cooldown?.cancel();
    _cooldown = null;
    _fatal = false;
    if (_inFlight) {
      _pending = true;
    } else {
      _schedule();
    }
    notifyListeners();
  }

  /// Updates the underlying PTY size (e.g. local Debian PRoot session) when
  /// the terminal viewport dimensions change.
  void setViewportSize(int cols, int rows) {
    if (_disposed || _onResize == null || cols <= 0 || rows <= 0) return;
    if (cols == _lastCols && rows == _lastRows) return;
    _lastCols = cols;
    _lastRows = rows;
    _resizeTimer?.cancel();
    // design-lint: allow(raw-duration) debounce 250-350ms Android IME animation so SIGWINCH fires once
    _resizeTimer = Timer(const Duration(milliseconds: 220), () {
      _resizeTimer = null;
      if (_disposed) return;
      final targetCols = _lastCols;
      final targetRows = _lastRows;
      unawaited(
        _onResize(targetCols, targetRows).then((_) => refresh(), onError: (Object _) {}),
      );
    });
  }

  void _onActivity(String id) {
    if (id == paneId) _schedule();
  }

  void _schedule() {
    if (_disposed || !_active || _fatal || (_notRunning?.call() ?? false)) return;
    if (_inFlight || _cooldown != null) {
      _pending = true;
      return;
    }
    unawaited(_run());
  }

  Future<void> _run() async {
    _inFlight = true;
    _pending = false;
    _fallback?.cancel();
    _fallback = null;
    final deep = _deep;
    _cooldownDeep = deep;
    _cooldown = Timer(deep ? deepReadInterval : minReadInterval, _cooledDown);
    final wrap = _wrap;
    try {
      final read = await _read(
        wrap ? ReadSource.recentUnwrapped : ReadSource.recent,
        deep ? _serverRows : paneTailRows,
      );
      // The mode changed while reading: this is the other source's text, and
      // setWrap already queued a read of the right one.
      if (wrap == _wrap) _apply(read: read, error: null, stale: false);
    } on HerdrApiException catch (e) {
      if (wrap == _wrap) _apply(error: describeError(e, machine: machineName), stale: true);
    } on HerdrTransportException catch (e) {
      if (wrap == _wrap) {
        _fatal = e.fatal;
        _apply(error: describeError(e, machine: machineName), stale: true);
      }
    } finally {
      _inFlight = false;
      if (!_disposed && _active && !_fatal) {
        _fallback = Timer(fallbackInterval, _schedule);
        if (_pending && _cooldown == null) unawaited(_run());
      }
    }
  }

  void _cooledDown() {
    _cooldown = null;
    if (_pending && !_inFlight) _schedule();
  }

  /// Keeps the previous text when a read fails. Listeners are only told when
  /// something they can see changed.
  void _apply({PaneRead? read, required String? error, required bool stale}) {
    if (_disposed) return;
    if (error != null) _sendFailed = false;
    final shown = _sendFailed && error == null ? _error : error;
    var changed = shown != _error || stale != _stale;
    var moved = false;
    if (read != null) {
      final prevAlt = _alternateScreen;
      final prevMouse = _mouseTracking;
      _alternateScreen = read.alternateScreen;
      _mouseTracking = read.mouseTracking;
      _mouseSgr = read.mouseSgr;
      _cursorKeysAppMode = read.cursorKeysAppMode;
      _bracketedPaste = read.bracketedPaste;
      if (prevAlt != _alternateScreen || prevMouse != _mouseTracking) {
        changed = true;
      }

      final cleared = read.clearSeq != null && _lastClearSeq != null && read.clearSeq != _lastClearSeq;
      if (read.clearSeq != null) _lastClearSeq = read.clearSeq;
      if (_resetHistory || cleared) {
        _history.clear();
        _resetHistory = false;
      }
      // The first read of this open replaces what was painted from memory.
      if (_saved) {
        _saved = false;
        _cardRows = null;
        changed = true;
      }
      if (_alternateScreen) {
        moved = read.text != _altScreenText;
        _altScreenText = read.text;
        if (moved) changed = true;
      } else {
        final before = _history.revision;
        _history.update(read.text, truncated: read.truncated);
        moved = _history.revision != before || prevAlt;
        if (moved) changed = true;
        _altScreenText = '';
      }
      _lastRead = clock();
    }
    // Only a read that succeeded can say the output is quiet.
    if (read != null && moved != _streaming) {
      _streaming = moved;
      changed = true;
    }
    _error = shown;
    _stale = stale;
    if (changed) notifyListeners();
  }

  /// Types [text] and presses enter.
  Future<bool> sendLine(String text) => _send(() => _sendLine(text));

  /// Types a message with pictures: their paths pasted, then the line and
  /// enter ([sendTerminalPrompt]). A failure may leave a picture in the
  /// agent's input, and says so.
  Future<bool> sendPrompt(TerminalPrompt p) =>
      _send(() => _sendPrompt(p), failure: p.pastes.isEmpty ? null : terminalPromptFailure);

  final _pendingText = StringBuffer();
  Completer<bool>? _pendingTextCompleter;
  bool _textDispatchScheduled = false;

  /// Sends raw typed [text] directly to the pane without appending enter.
  /// Rapid sequential writes that arrive while a previous write is in flight
  /// are batched into a single write while preserving order with [sendKeys].
  Future<bool> sendText(String text) {
    final fn = _sendText;
    if (fn == null || text.isEmpty) return Future.value(true);
    _pendingText.write(text);
    final completer = _pendingTextCompleter ??= Completer<bool>();
    if (!_textDispatchScheduled) {
      _textDispatchScheduled = true;
      final run = _keysTail.then((_) {
        _textDispatchScheduled = false;
        final batch = _pendingText.toString();
        _pendingText.clear();
        final c = _pendingTextCompleter;
        _pendingTextCompleter = null;
        if (batch.isEmpty) {
          c?.complete(true);
          return true;
        }
        return _send(() => fn(batch), track: false).then(
          (ok) {
            c?.complete(ok);
            return ok;
          },
          onError: (Object e, StackTrace st) {
            c?.completeError(e, st);
            throw e;
          },
        );
      });
      _keysTail = run.then((_) {}, onError: (_) {});
    }
    return completer.future;
  }

  /// Pastes clipboard [text] into the terminal, sanitizing embedded bracketed
  /// paste markers and wrapping in DECSET 2004 sequences when active.
  Future<bool> pasteText(String text) {
    if (text.isEmpty) return Future.value(true);
    final sanitized = text.replaceAll('\x1b[200~', '').replaceAll('\x1b[201~', '');
    if (sanitized.isEmpty) return Future.value(true);
    final normalized = sanitized.replaceAll('\r\n', '\r').replaceAll('\n', '\r');
    final payload = _bracketedPaste ? '\x1b[200~$normalized\x1b[201~' : normalized;
    if (_sendText != null) {
      return sendText(payload);
    }
    return _send(() => _sendLine(normalized), track: false);
  }

  /// Sends herdr key-combo strings (`esc`, `ctrl+c`, `up` …).
  ///
  /// Keys are not a "send": they never mark the model as [sending], so a
  /// tapped hotkey does not disable the key row and the composer while it is
  /// in flight. Calls keep their order, one answer at a time.
  Future<bool> sendKeys(List<String> keys) {
    final run = _keysTail.then((_) => _send(() => _sendKeys(keys), track: false));
    _keysTail = run.then((_) {}, onError: (_) {});
    return run;
  }

  /// Forwards vertical scroll steps to a running TUI (mouse wheel events when
  /// mouse reporting is enabled, or arrow keys in alternate-screen mode).
  /// [deltaLines] < 0 scrolls up (earlier text); [deltaLines] > 0 scrolls down.
  Future<bool> scrollTui(int col, int row, int deltaLines) {
    if (_disposed || deltaLines == 0 || !tuiScroll) return Future.value(true);
    final wheel = _onMouseWheel;
    if (wheel != null) {
      final run = _keysTail.then((_) => _send(() => wheel(col, row, deltaLines), track: false));
      _keysTail = run.then((_) {}, onError: (_) {});
      return run;
    }
    final count = deltaLines.abs().clamp(1, 20);
    final up = deltaLines < 0;
    if (_mouseTracking && _sendText != null) {
      final button = up ? 64 : 65;
      final c = col < 1 ? 1 : col;
      final r = row < 1 ? 1 : row;
      String single;
      if (_mouseSgr) {
        single = '\x1b[<$button;$c;${r}M';
      } else if (c <= 223 && r <= 223) {
        single = String.fromCharCodes([27, 91, 77, 32 + button, 32 + c, 32 + r]);
      } else {
        return Future.value(true);
      }
      return sendText(single * count);
    }
    final key = up ? 'up' : 'down';
    return sendKeys([for (var i = 0; i < count; i++) key]);
  }

  /// Drops the error of a failed send (Retry on the banner).
  void clearSendError() {
    if (!_sendFailed) return;
    _sendFailed = false;
    _error = null;
    notifyListeners();
  }

  Future<void> _keysTail = Future.value();

  Future<bool> _send(Future<void> Function() action, {bool track = true, String? failure}) async {
    if (track) {
      _sending = true;
      notifyListeners();
    }
    var failed = false;
    try {
      await action();
      if (_sendFailed) {
        _sendFailed = false;
        _error = null;
        if (!_disposed) notifyListeners();
      }
      refresh();
      return true;
    } on HerdrApiException catch (e) {
      _error = failure ?? describeError(e, machine: machineName);
      _sendFailed = true;
      failed = true;
      return false;
    } on HerdrTransportException catch (e) {
      _error = failure ?? describeError(e, machine: machineName);
      _sendFailed = true;
      failed = true;
      return false;
    } finally {
      if (track) _sending = false;
      if ((track || failed) && !_disposed) notifyListeners();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final active = state == AppLifecycleState.resumed;
    if (active == _active) return;
    _active = active;
    if (active) {
      refresh();
    } else {
      _cooldown?.cancel();
      _cooldown = null;
      _fallback?.cancel();
      _fallback = null;
      _pending = false;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_activity.cancel());
    _cooldown?.cancel();
    _revert?.cancel();
    _fallback?.cancel();
    _resizeTimer?.cancel();
    super.dispose();
  }
}
