package jackpal.androidterm.emulatorview;

/**
 * Serializes the active {@link TerminalEmulator} and {@link TranscriptScreen}
 * buffer into Herdr-compatible SGR ANSI text without needing an Android UI View.
 */
public final class VirtualTerminalSnapshotter {
    private VirtualTerminalSnapshotter() {}

    public static TerminalSnapshot capture(
            TerminalEmulator emulator,
            String title,
            int maxLines,
            boolean includeScrollback,
            boolean unwrapLines,
            boolean ansi,
            boolean includeCursor) {
        if (emulator == null) {
            return new TerminalSnapshot("", false, 80, 24, 0, 0, false, false, false,
                    title == null ? "" : title);
        }
        TranscriptScreen screen = emulator.getScreen();
        if (screen == null) {
            return new TerminalSnapshot("", false, emulator.getColumns(), emulator.getRows(),
                    emulator.getCursorCol(), emulator.getCursorRow(), emulator.getShowCursor(),
                    emulator.isAlternateScreen(), emulator.isCursorKeysApplicationMode(),
                    title == null ? "" : title,
                    emulator.getClearCounter(),
                    emulator.getMouseTrackingMode(),
                    emulator.isMouseSgrMode(),
                    emulator.isBracketedPasteMode());
        }

        int columns = Math.max(1, emulator.getColumns());
        int rows = Math.max(1, emulator.getRows());
        int cursorCol = Math.max(0, Math.min(columns - 1, emulator.getCursorCol()));
        int cursorRow = Math.max(0, Math.min(rows - 1, emulator.getCursorRow()));
        boolean cursorVisible = emulator.getShowCursor();
        boolean alternateScreen = emulator.isAlternateScreen();
        boolean appCursorKeys = emulator.isCursorKeysApplicationMode();
        int mouseTrackingMode = emulator.getMouseTrackingMode();
        boolean mouseSgr = emulator.isMouseSgrMode();
        boolean bracketedPaste = emulator.isBracketedPasteMode();

        int activeScrollback = alternateScreen ? 0 : Math.max(0, screen.getActiveTranscriptRows());
        int defaultStyle = screen.getDefaultStyle();

        int clearSeq = emulator.getClearCounter();
        boolean preserveBlankScreen = !alternateScreen
                && activeScrollback > 0
                && emulator.shouldPreserveBlankScreen();

        int maxRow;
        if (alternateScreen || preserveBlankScreen) {
            maxRow = rows - 1;
        } else {
            int minRequiredRow = cursorVisible ? cursorRow : 0;
            int lastContentRow = minRequiredRow;
            for (int r = rows - 1; r > minRequiredRow; r--) {
                if (hasVisibleContent(screen, r, columns, defaultStyle)) {
                    lastContentRow = r;
                    break;
                }
            }
            maxRow = lastContentRow;
        }

        int clampedMaxLines = maxLines <= 0 ? 300 : maxLines;
        int minRow;
        boolean truncated;
        if (alternateScreen || !includeScrollback) {
            minRow = 0;
            truncated = activeScrollback > 0;
        } else {
            int earliestWanted = maxRow - clampedMaxLines + 1;
            minRow = Math.max(-activeScrollback, earliestWanted);
            truncated = minRow > -activeScrollback;
        }

        StringBuilder out = new StringBuilder(Math.max(256, (maxRow - minRow + 1) * 48));
        for (int row = minRow; row <= maxRow; row++) {
            boolean isCursorRow = includeCursor && cursorVisible && row == cursorRow;
            boolean wrapped = !alternateScreen && unwrapLines && screen.getScriptLineWrap(row);
            appendRow(out, screen, row, columns, defaultStyle, isCursorRow ? cursorCol : -1, ansi, wrapped);
            if (!wrapped && row < maxRow) {
                out.append('\n');
            }
        }
        if (alternateScreen || preserveBlankScreen) {
            // Keep final row when screen ends on a blank row.
            out.append('\n');
        }

        return new TerminalSnapshot(
                out.toString(),
                truncated,
                columns,
                rows,
                cursorCol,
                cursorRow,
                cursorVisible,
                alternateScreen,
                appCursorKeys,
                title == null ? "" : title,
                clearSeq,
                mouseTrackingMode,
                mouseSgr,
                bracketedPaste
        );
    }

    private static boolean hasVisibleContent(TranscriptScreen screen, int row, int columns, int defaultStyle) {
        char[] line = screen.getScriptLine(row);
        if (line == null) return false;
        StyleRow color = screen.getScriptLineColor(row);
        int col = 0;
        for (int i = 0; i < line.length && line[i] != 0 && col < columns; ) {
            int cp = Character.codePointAt(line, i);
            int cc = Character.charCount(cp);
            int w = Math.max(0, UnicodeTranscript.charWidth(cp));
            int style = color != null ? color.get(col) : defaultStyle;
            if (cp != ' ' || style != defaultStyle) {
                return true;
            }
            col += w;
            i += cc;
        }
        return false;
    }

    private static void appendRow(
            StringBuilder out,
            TranscriptScreen screen,
            int row,
            int columns,
            int defaultStyle,
            int cursorCol,
            boolean ansi,
            boolean keepTrailingSpaces) {
        char[] line = screen.getScriptLine(row);
        StyleRow color = screen.getScriptLineColor(row);

        // Determine last column that actually needs to be emitted.
        int lastColToEmit = -1;
        if (keepTrailingSpaces) {
            lastColToEmit = columns - 1;
        } else {
            if (line != null) {
                int col = 0;
                for (int i = 0; i < line.length && line[i] != 0 && col < columns; ) {
                    int cp = Character.codePointAt(line, i);
                    int cc = Character.charCount(cp);
                    int w = Math.max(0, UnicodeTranscript.charWidth(cp));
                    int style = color != null ? color.get(col) : defaultStyle;
                    if (cp != ' ' || (ansi && hasStyledBackgroundOrUnderline(style))) {
                        lastColToEmit = Math.max(lastColToEmit, col + Math.max(0, w - 1));
                    }
                    col += w;
                    i += cc;
                }
            }
            if (cursorCol >= 0) {
                lastColToEmit = Math.max(lastColToEmit, cursorCol);
            }
        }

        if (lastColToEmit < 0) {
            return;
        }

        int activeFg = TextStyle.ciForeground;
        int activeBg = TextStyle.ciBackground;
        int activeFx = TextStyle.fxNormal;
        boolean hasOpenStyle = false;

        int emittedCol = 0;
        if (line != null) {
            for (int i = 0; i < line.length && line[i] != 0 && emittedCol <= lastColToEmit; ) {
                int cp = Character.codePointAt(line, i);
                int cc = Character.charCount(cp);
                int w = Math.max(0, UnicodeTranscript.charWidth(cp));
                int rawStyle = color != null ? color.get(Math.min(emittedCol, columns - 1)) : defaultStyle;
                int fg = TextStyle.decodeForeColor(rawStyle);
                int bg = TextStyle.decodeBackColor(rawStyle);
                int fx = TextStyle.decodeEffect(rawStyle);

                if (w > 0 && emittedCol == cursorCol) {
                    fx ^= TextStyle.fxInverse;
                }

                if (ansi && (fg != activeFg || bg != activeBg || fx != activeFx)) {
                    emitSgrDelta(out, activeFg, activeBg, activeFx, fg, bg, fx);
                    activeFg = fg;
                    activeBg = bg;
                    activeFx = fx;
                    hasOpenStyle = (fg != TextStyle.ciForeground || bg != TextStyle.ciBackground || fx != TextStyle.fxNormal);
                }

                out.appendCodePoint(cp);
                emittedCol += w;
                i += cc;
            }
        }

        while (emittedCol <= lastColToEmit) {
            int fg = TextStyle.ciForeground;
            int bg = TextStyle.ciBackground;
            int fx = (emittedCol == cursorCol) ? TextStyle.fxInverse : TextStyle.fxNormal;
            if (ansi && (fg != activeFg || bg != activeBg || fx != activeFx)) {
                emitSgrDelta(out, activeFg, activeBg, activeFx, fg, bg, fx);
                activeFg = fg;
                activeBg = bg;
                activeFx = fx;
                hasOpenStyle = (fg != TextStyle.ciForeground || bg != TextStyle.ciBackground || fx != TextStyle.fxNormal);
            }
            out.append(' ');
            emittedCol++;
        }

        if (ansi && hasOpenStyle) {
            out.append("\033[0m");
        }
    }

    private static boolean hasStyledBackgroundOrUnderline(int style) {
        int bg = TextStyle.decodeBackColor(style);
        int fx = TextStyle.decodeEffect(style);
        return bg != TextStyle.ciBackground
                || (fx & (TextStyle.fxUnderline | TextStyle.fxInverse)) != 0;
    }

    private static void emitSgrDelta(
            StringBuilder out,
            int oldFg, int oldBg, int oldFx,
            int newFg, int newBg, int newFx) {
        if (newFg == TextStyle.ciForeground && newBg == TextStyle.ciBackground && newFx == TextStyle.fxNormal) {
            out.append("\033[0m");
            return;
        }
        // If attributes were turned off, emit clean reset + active attrs to stay simple & unambiguous.
        boolean attrCleared = (oldFx & ~newFx) != 0;
        out.append("\033[");
        boolean first = true;
        if (attrCleared) {
            out.append('0');
            first = false;
            oldFg = TextStyle.ciForeground;
            oldBg = TextStyle.ciBackground;
            oldFx = TextStyle.fxNormal;
        }

        if ((newFx & TextStyle.fxBold) != 0 && (oldFx & TextStyle.fxBold) == 0) {
            first = appendParam(out, first, 1);
        }
        if ((newFx & TextStyle.fxItalic) != 0 && (oldFx & TextStyle.fxItalic) == 0) {
            first = appendParam(out, first, 3);
        }
        if ((newFx & TextStyle.fxUnderline) != 0 && (oldFx & TextStyle.fxUnderline) == 0) {
            first = appendParam(out, first, 4);
        }
        if ((newFx & TextStyle.fxInverse) != 0 && (oldFx & TextStyle.fxInverse) == 0) {
            first = appendParam(out, first, 7);
        }

        if (newFg != oldFg) {
            first = appendColor(out, first, newFg, true);
        }
        if (newBg != oldBg) {
            appendColor(out, first, newBg, false);
        }
        out.append('m');
    }

    private static boolean appendParam(StringBuilder out, boolean first, int code) {
        if (!first) out.append(';');
        out.append(code);
        return false;
    }

    private static boolean appendColor(StringBuilder out, boolean first, int color, boolean fg) {
        if (!first) out.append(';');
        if (color == TextStyle.ciForeground || color == TextStyle.ciBackground || color > 255) {
            out.append(fg ? 39 : 49);
        } else if (color < 8) {
            out.append((fg ? 30 : 40) + color);
        } else if (color < 16) {
            out.append((fg ? 90 : 100) + (color - 8));
        } else {
            out.append(fg ? "38;5;" : "48;5;").append(color);
        }
        return false;
    }
}
