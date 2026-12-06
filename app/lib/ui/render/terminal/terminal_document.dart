import 'dart:math' as math;

import 'ansi.dart';
import 'cell_width.dart';
import 'line_wrap.dart';
import 'rows_snapshot.dart';
import 'table_lines.dart';
import 'terminal_links.dart';

/// Lines compared to work out how far a sliding window has moved.
const _anchorLines = 5;

/// A link as it sits on one terminal row: [start] and [end] are cells of the
/// row, not of the logical line the [link] was found in.
final class RowLink {
  const RowLink(this.link, this.start, this.end);

  final TerminalLink link;
  final int start;
  final int end;
}

/// One source line of a [TerminalDocument], parsed. Everything derived from it
/// (wrapped rows, links) is computed on first use and kept, so a line that
/// survives an update costs nothing again.
final class DocLine {
  DocLine._(this.src, this.start, AnsiLine parsed)
    : runs = parsed.runs,
      columns = parsed.columns,
      hasText = parsed.hasText,
      end = parsed.end;

  /// The raw text, escape sequences included.
  final String src;

  /// The style the line began in.
  final AnsiState start;
  final List<AnsiRun> runs;

  /// Cells the line occupies.
  final int columns;
  final bool hasText;

  /// The style the next line begins in.
  final AnsiState end;

  late List<List<AnsiRun>> _fits = [runs];

  /// Links in the line's visible text, in cells of the whole line.
  late final List<TerminalLink> links = _findLinks();

  /// Cross-row stitched links when a URL wraps across consecutive [DocLine]s.
  List<TerminalLink>? _stitchedLinks;

  int _wrapColumns = 0;
  List<List<AnsiRun>> _wrapped = const [];

  /// The line's visible text.
  late final String plain = () {
    final text = StringBuffer();
    for (final run in runs) {
      text.write(run.text);
    }
    return text.toString();
  }();

  /// A row of a table or a box: laid out for a fixed width, so it is never
  /// re-flowed (see [isTableRow]).
  late final bool tabular = isTableRow(plain);

  List<TerminalLink> _findLinks() => detectLinks(plain);

  /// How many rows the line takes at [columns] (0: not wrapping), without
  /// cutting it: a line of one-cell characters is cut every [columns] cells,
  /// which is arithmetic. Only a line with wide or zero-width characters has to
  /// be wrapped to know. So laying out thousands of lines at a new width costs
  /// no allocation, and the rows are cut when one is first built.
  int rowCount(int columns) {
    if (columns <= 0 || this.columns <= columns || tabular) return 1;
    if (_oneCellChars) return (this.columns + columns - 1) ~/ columns;
    return rows(columns).length;
  }

  late final bool _oneCellChars = () {
    for (final run in runs) {
      for (final rune in run.text.runes) {
        if (rune >= 0x300 && cellWidth(rune) != 1) return false;
      }
    }
    return true;
  }();

  /// The rows of this line at [columns] (0: not wrapping): the very same lists
  /// every time, so work cached per row survives. A line that fits is one row
  /// that is [runs] itself.
  List<List<AnsiRun>> rows(int columns) {
    if (columns <= 0 || this.columns <= columns || tabular) return _fits;
    if (_wrapColumns != columns) {
      _wrapped = wrapLine(runs, columns);
      _wrapColumns = columns;
    }
    return _wrapped;
  }

  /// Links on row [part] of the line wrapped to [columns], in cells of that
  /// row.
  List<RowLink> linksOnRow(int part, int columns) {
    final all = _stitchedLinks ?? links;
    if (all.isEmpty) return const [];
    final rows = this.rows(columns);
    var from = 0;
    for (var i = 0; i < part; i++) {
      from += _width(rows[i]);
    }
    final to = from + _width(rows[part]);
    return [
      for (final link in all)
        if (link.start < to && link.end > from)
          RowLink(link, math.max(link.start, from) - from, math.min(link.end, to) - from),
    ];
  }

  /// Replaces [_stitchedLinks] and rotates row list identity when changed so
  /// [TerminalLineCache] rebuilds only the affected rows.
  void _setStitchedLinks(List<TerminalLink>? next) {
    if (_linksEqual(_stitchedLinks, next)) return;
    _stitchedLinks = next;
    _fits = [List<AnsiRun>.of(runs, growable: false)];
    _wrapColumns = 0;
    _wrapped = const [];
  }

  static bool _linksEqual(List<TerminalLink>? a, List<TerminalLink>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

int _width(List<AnsiRun> row) {
  var width = 0;
  for (final run in row) {
    width += columnsOf(run.text);
  }
  return width;
}

/// How the top of a [TerminalDocument] moved in one update: lines that left
/// it, and lines inserted above the previous first line.
typedef DocShift = ({int dropped, int prepended});

/// Pane output as parsed lines, kept between updates.
///
/// The text is [update]d every few milliseconds and only its tail normally
/// changes, so an update is proportional to what changed: lines whose source
/// text and starting style are unchanged keep their [DocLine] (and with it
/// their wrapped rows, links and anything callers cache per line by identity).
/// Scrollback that has scrolled out of the live window is handed over as
/// [update]'s `history` and is never parsed twice.
///
/// Line `i` has the id `base + i`. An id follows its line: lines dropped off
/// the top advance [base], lines inserted above it move [base] down, so a
/// list keyed by id keeps the row (and the paragraph laid out in it) while its
/// index moves.
final class TerminalDocument {
  // Mutated in place by [update]: a pane that has been open for a while holds
  // thousands of lines, and a fresh list per read (plus a copy of the source)
  // was most of what an update cost at that depth.
  final _lines = <DocLine>[];
  var _columns = 0;
  // Computed on first use after an update: only wrapping reads it, and
  // working it out asks every line whether it is a table row.
  var _tableColumns = 0;
  var _tableColumnsStale = false;
  var _base = 0;

  // What the last update saw of the history, to skip the rows that cannot have
  // changed: when the history is a [RowsSnapshot] of the same list as before
  // and at least as long, its first [_historyLength] rows are the ones already
  // parsed (a snapshot's list is only appended to), so only the rows after
  // them and the window need looking at. With thousands of rows of history
  // that is the difference between touching every line on every read and
  // touching a screenful.
  Object? _historyList;
  var _historyLength = 0;
  // The widest of the lines made from the history.
  var _historyColumns = 0;
  var _stitchWrappedLinks = false;

  static const _minWrapRowColumns = 28;

  List<DocLine> get lines => _lines;

  /// Width of the widest line in cells.
  int get columns => _columns;

  /// Width of the widest table or box row in cells: what wrapping leaves whole.
  int get tableColumns {
    if (_tableColumnsStale) {
      var widest = 0;
      for (final line in _lines) {
        if (line.columns > widest && line.tabular) widest = line.columns;
      }
      _tableColumns = widest;
      _tableColumnsStale = false;
    }
    return _tableColumns;
  }

  /// Id of the first line.
  int get base => _base;

  /// Replaces the content with the rows of [history] (oldest first, never
  /// changed by the caller) followed by the lines of [text], the live window.
  ///
  /// Style carries from line to line within the history and within the window,
  /// but not from the history into the window: the window is read on its own
  /// and starts in the default style, so a colour left open by the last
  /// scrolled-off row must not bleed into it.
  ///
  /// Returns how many lines left the top and how many were inserted above the
  /// previous first line; neither when the content shares no line with the
  /// previous one (then no id survives).
  /// When [fixedScreen] is true (alternate screen / full-screen TUI), row
  /// indices are anchored at 0 whenever both old and new content are non-empty,
  /// so an animated header or scrolled inner panel never invalidates unchanged
  /// rows' ids across the whole viewport.
  ///
  /// When [stitchWrappedLinks] is true, URLs split across consecutive rows
  /// (either at column 0 or inside an indented TUI margin) are stitched back
  /// together so tapping any wrapped row opens the complete address.
  DocShift update(
    List<String> history,
    String text, {
    bool fixedScreen = false,
    bool stitchWrappedLinks = false,
  }) {
    final window = _split(text);
    // The text after the last line feed is a line only if it shows something.
    final unterminated = window.isNotEmpty && !text.endsWith('\n');
    final windowStart = history.length;
    final total = windowStart + window.length;
    String at(int i) => i < windowStart ? history[i] : window[i - windowStart];

    final oldLength = _lines.length;
    final list = history is RowsSnapshot ? history.backing : null;
    final known =
        list != null &&
            identical(list, _historyList) &&
            windowStart >= _historyLength &&
            // Enough lines for _shiftOf to anchor on, so that it would answer 0.
            _historyLength >= _anchorLines &&
            _lines.length >= _historyLength
        ? _historyLength
        : 0;
    final int? shift;
    if (known > 0) {
      shift = 0;
    } else if (fixedScreen && oldLength > 0 && total > 0) {
      shift = 0;
    } else {
      shift = _shiftOf(_lines, at, total);
    }
    final offset = shift ?? 0;

    // Line a of the old content is candidate [a - offset] for the new line
    // of the same index once the list is moved by [offset]: rows that left
    // the top are cut off, rows inserted above are made room for (placeholders
    // that are always replaced).
    final lines = _lines;
    var inserted = 0;
    if (offset > 0) {
      lines.removeRange(0, offset);
    } else if (offset < 0 && lines.isNotEmpty) {
      inserted = -offset;
      lines.insertAll(0, List<DocLine>.filled(inserted, lines.first));
    }

    var state = known > 0 ? _lines[known - 1].end : AnsiState.initial;
    var end = total;
    for (var i = known; i < total; i++) {
      final raw = at(i);
      final start = (i == 0 || i == windowStart) ? AnsiState.initial : state;
      final candidate = i >= inserted && i < lines.length ? lines[i] : null;
      DocLine line;
      if (candidate != null &&
          (identical(candidate.src, raw) || candidate.src == raw) &&
          (identical(candidate.start, start) || candidate.start == start)) {
        line = candidate;
      } else {
        line = DocLine._(raw, start, parseAnsiLine(raw, start));
        if (i < lines.length) {
          lines[i] = line;
        } else {
          lines.add(line);
        }
      }
      state = line.end;
      if (unterminated && i == total - 1 && !line.hasText) {
        end = i;
        break;
      }
    }
    if (lines.length > end) lines.removeRange(end, lines.length);

    final historyEnd = math.min(windowStart, lines.length);
    var historyColumns = known > 0 ? _historyColumns : 0;
    for (var i = known; i < historyEnd; i++) {
      if (lines[i].columns > historyColumns) historyColumns = lines[i].columns;
    }
    var columns = historyColumns;
    for (var i = historyEnd; i < lines.length; i++) {
      if (lines[i].columns > columns) columns = lines[i].columns;
    }

    final stitchChanged = _stitchWrappedLinks != stitchWrappedLinks;
    _stitchWrappedLinks = stitchWrappedLinks;
    var scanStart = stitchChanged || known == 0 ? 0 : math.max(0, known - 1);
    while (scanStart > 0 && lines[scanStart - 1]._stitchedLinks != null) {
      scanStart--;
    }
    if (stitchWrappedLinks) {
      _stitchLines(lines, scanStart);
    } else {
      for (var i = scanStart; i < lines.length; i++) {
        lines[i]._setStitchedLinks(null);
      }
    }

    _historyList = list;
    _historyLength = windowStart;
    _historyColumns = historyColumns;
    _columns = columns;
    _tableColumnsStale = true;
    if (shift == null) {
      _base += oldLength;
      return (dropped: 0, prepended: 0);
    }
    _base += shift;
    return (dropped: math.max(shift, 0), prepended: math.max(-shift, 0));
  }

  /// Updates cross-row URL stitching without re-parsing lines (e.g. when wrap
  /// mode toggles on static content).
  void restitch({required bool stitchWrappedLinks}) {
    if (_stitchWrappedLinks == stitchWrappedLinks) return;
    _stitchWrappedLinks = stitchWrappedLinks;
    if (stitchWrappedLinks) {
      _stitchLines(_lines, 0);
    } else {
      for (final line in _lines) {
        line._setStitchedLinks(null);
      }
    }
  }

  static void _stitchLines(List<DocLine> lines, int start) {
    var r = start;
    while (r < lines.length) {
      final first = lines[r];
      if (first.tabular ||
          first.columns < _minWrapRowColumns ||
          first.src.endsWith('\r') ||
          !first.plain.contains('://')) {
        first._setStitchedLinks(null);
        r++;
        continue;
      }
      final firstLinks = first.links;
      if (firstLinks.isEmpty || firstLinks.last.kind != TerminalLinkKind.url) {
        first._setStitchedLinks(null);
        r++;
        continue;
      }
      final startLink = firstLinks.last;
      final firstIndent = _leadingSpaces(first.plain);
      final urlUnitStart = unitAtCellColumn(first.plain, startLink.start);
      final rightTrim = _trailingMarginUnits(first, firstIndent);
      final firstEffectiveLen = first.plain.length - rightTrim;
      final firstEffectiveCols = first.columns - rightTrim;
      final firstHasPlainTrailing =
          (rightTrim > 0 || first.src.endsWith(' ')) && (first.runs.isEmpty || first.runs.last.bg == null);
      if (_hasUrlTerminator(first.plain, urlUnitStart, firstEffectiveLen)) {
        first._setStitchedLinks(null);
        r++;
        continue;
      }

      final buf = StringBuffer(first.plain.substring(urlUnitStart, firstEffectiveLen));
      var lastRow = r;
      var totalUnits = buf.length;
      var prevPlain = first.plain.substring(0, firstEffectiveLen);
      for (var nextIdx = r + 1; nextIdx < lines.length && totalUnits < maxUrlUnits; nextIdx++) {
        final nextLine = lines[nextIdx];
        final nextPlain = nextLine.plain;
        if (nextLine.tabular || nextPlain.isEmpty) break;
        final nextIndent = _leadingSpaces(nextPlain);
        if (nextIndent >= nextPlain.length) break;
        final indentMatches =
            nextIndent == firstIndent || (nextIndent == startLink.start && firstIndent < startLink.start);
        if (!indentMatches) break;
        if (isUrlTerminatorCodeUnit(nextPlain.codeUnitAt(nextIndent))) break;
        if (_startsWithHttpScheme(nextPlain, nextIndent) && !_endsWithContinuationDelimiter(prevPlain)) break;

        final nextRightTrim = _trailingMarginUnits(nextLine, nextIndent);
        final nextEffectiveEnd = nextPlain.length - nextRightTrim;
        final hasTerminator = _hasUrlTerminator(nextPlain, nextIndent, nextEffectiveEnd);
        final nextSegment = nextPlain.substring(nextIndent, nextEffectiveEnd);
        final nextEffectiveCols = nextLine.columns - nextRightTrim;
        final isFullRow =
            nextEffectiveCols >= firstEffectiveCols - 2 ||
            (nextEffectiveCols >= _minWrapRowColumns && _endsWithContinuationDelimiter(nextSegment));
        if (lastRow == r &&
            firstHasPlainTrailing &&
            !isFullRow &&
            !_endsWithContinuationDelimiter(prevPlain) &&
            !_nextStartsWithDelimiter(lines, nextIdx, firstIndent, startLink.start)) {
          break;
        }
        if (nextIndent > 0 &&
            !isFullRow &&
            lastRow == r &&
            hasTerminator &&
            !_endsWithContinuationDelimiter(prevPlain)) {
          break;
        }

        buf.write(nextSegment);
        totalUnits += nextSegment.length;
        lastRow = nextIdx;
        if (nextLine.src.endsWith('\r') || hasTerminator) break;
        if (!isFullRow && !_nextStartsWithDelimiter(lines, nextIdx + 1, firstIndent, startLink.start)) break;
        prevPlain = nextSegment;
      }

      if (lastRow == r) {
        first._setStitchedLinks(null);
        r++;
        continue;
      }

      final stitched = detectLinks(buf.toString());
      final fullLink = stitched.isNotEmpty && stitched.first.kind == TerminalLinkKind.url ? stitched.first : null;
      final colsOnFirst = first.columns - rightTrim - startLink.start;
      if (fullLink == null || fullLink.end <= colsOnFirst) {
        first._setStitchedLinks(null);
        r++;
        continue;
      }

      final firstStitched = <TerminalLink>[
        ...firstLinks.take(firstLinks.length - 1),
        TerminalLink(
          kind: TerminalLinkKind.url,
          text: fullLink.text,
          target: fullLink.target,
          start: startLink.start,
          end: math.min(first.columns - rightTrim, startLink.start + fullLink.end),
        ),
      ];
      first._setStitchedLinks(firstStitched);

      var remaining = fullLink.end - colsOnFirst;
      var appliedUntil = r;
      for (var k = r + 1; k <= lastRow; k++) {
        final rowLine = lines[k];
        if (remaining <= 0) break;
        final rowIndent = _leadingSpaces(rowLine.plain);
        final rowCols = rowLine.columns;
        final rowRightTrim = _trailingMarginUnits(rowLine, rowIndent);
        final usableEndCol = math.max(rowIndent, rowCols - rowRightTrim);
        final spanEnd = math.min(usableEndCol, rowIndent + remaining);
        if (spanEnd <= rowIndent) break;
        final stitchedOnRow = TerminalLink(
          kind: TerminalLinkKind.url,
          text: fullLink.text,
          target: fullLink.target,
          start: rowIndent,
          end: spanEnd,
        );
        if (spanEnd < rowCols) {
          final tailLinks = [
            for (final l in rowLine.links)
              if (l.start >= spanEnd) l,
          ];
          rowLine._setStitchedLinks([stitchedOnRow, ...tailLinks]);
        } else {
          rowLine._setStitchedLinks([stitchedOnRow]);
        }
        remaining -= usableEndCol - rowIndent;
        appliedUntil = k;
      }
      r = appliedUntil + 1;
    }
  }

  static bool _nextStartsWithDelimiter(List<DocLine> lines, int index, int firstIndent, int linkStartCol) {
    if (index >= lines.length) return false;
    final line = lines[index];
    final s = line.plain;
    if (line.tabular || s.isEmpty) return false;
    final indent = _leadingSpaces(s);
    if (indent + 1 >= s.length) return false;
    final indentMatches = indent == firstIndent || (indent == linkStartCol && firstIndent < linkStartCol);
    if (!indentMatches) return false;
    final c = s.codeUnitAt(indent);
    if (c != 0x26 && c != 0x3f && c != 0x3d && c != 0x25) return false;
    return !isUrlTerminatorCodeUnit(s.codeUnitAt(indent + 1));
  }

  static int _leadingSpaces(String s) {
    var i = 0;
    while (i < s.length && s.codeUnitAt(i) == 0x20) {
      i++;
    }
    return i;
  }

  static int _trailingMarginUnits(DocLine line, int indent) {
    if (line.runs.isEmpty) return 0;
    final s = line.plain;
    var spaces = 0;
    var i = s.length - 1;
    while (i >= 0 && s.codeUnitAt(i) == 0x20) {
      spaces++;
      i--;
    }
    if (spaces == 0) return 0;
    if (line.runs.last.bg != null) {
      return indent > 0 ? math.min(spaces, indent) : 0;
    }
    if (indent > 0 && spaces <= math.max(indent, 4) && line.columns - spaces >= _minWrapRowColumns) {
      return spaces;
    }
    return 0;
  }

  static bool _hasUrlTerminator(String s, int fromUnit, [int? toUnit]) {
    final end = toUnit ?? s.length;
    for (var i = fromUnit; i < end; i++) {
      if (isUrlTerminatorCodeUnit(s.codeUnitAt(i))) return true;
    }
    return false;
  }

  static bool _startsWithHttpScheme(String s, [int from = 0]) {
    if (s.length - from < 7) return false;
    final c0 = s.codeUnitAt(from) | 0x20;
    final c1 = s.codeUnitAt(from + 1) | 0x20;
    final c2 = s.codeUnitAt(from + 2) | 0x20;
    final c3 = s.codeUnitAt(from + 3) | 0x20;
    if (c0 != 0x68 || c1 != 0x74 || c2 != 0x74 || c3 != 0x70) return false;
    var p = from + 4;
    if (s.codeUnitAt(p) | 0x20 == 0x73) p++;
    return p + 3 <= s.length &&
        s.codeUnitAt(p) == 0x3a &&
        s.codeUnitAt(p + 1) == 0x2f &&
        s.codeUnitAt(p + 2) == 0x2f;
  }

  static bool _endsWithContinuationDelimiter(String s) {
    if (s.isEmpty) return false;
    switch (s.codeUnitAt(s.length - 1)) {
      case 0x3d:
      case 0x26:
      case 0x3f:
      case 0x2f:
      case 0x25:
      case 0x3a:
      case 0x40:
      case 0x2c:
      case 0x2b:
      case 0x2d:
      case 0x5f:
      case 0x23:
        return true;
    }
    return false;
  }

  /// Where the start of the new content (lines `at(0)` … `at(total - 1)`) sits
  /// in [old]: how many lines left the top (a positive number), or minus how
  /// many were inserted above (negative). Null when the first lines of one do
  /// not appear in the other.
  static int? _shiftOf(List<DocLine> old, String Function(int) at, int total) {
    if (old.isEmpty || total == 0) return null;
    final m = math.min(_anchorLines, math.min(old.length, total));
    for (var k = 0; k + m <= old.length; k++) {
      var j = 0;
      while (j < m && old[k + j].src == at(j)) {
        j++;
      }
      if (j == m) return k;
    }
    for (var p = 1; p + m <= total; p++) {
      var j = 0;
      while (j < m && at(p + j) == old[j].src) {
        j++;
      }
      if (j == m) return -p;
    }
    return null;
  }

  /// The lines of [text]; a line feed at the end does not start another.
  static List<String> _split(String text) {
    if (text.isEmpty) return const [];
    final lines = text.split('\n');
    if (lines.last.isEmpty) lines.removeLast();
    return lines;
  }
}
