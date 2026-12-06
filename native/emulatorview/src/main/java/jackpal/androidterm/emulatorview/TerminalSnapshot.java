package jackpal.androidterm.emulatorview;

/**
 * Immutable snapshot of a {@link TermSession} virtual terminal screen.
 */
public final class TerminalSnapshot {
    public final String text;
    public final boolean truncated;
    public final int columns;
    public final int rows;
    public final int cursorCol;
    public final int cursorRow;
    public final boolean cursorVisible;
    public final boolean alternateScreen;
    public final boolean cursorKeysApplicationMode;
    public final String title;
    public final int clearSeq;
    public final int mouseTrackingMode;
    public final boolean mouseSgr;
    public final boolean bracketedPaste;

    public TerminalSnapshot(
            String text,
            boolean truncated,
            int columns,
            int rows,
            int cursorCol,
            int cursorRow,
            boolean cursorVisible,
            boolean alternateScreen,
            boolean cursorKeysApplicationMode,
            String title) {
        this(
                text,
                truncated,
                columns,
                rows,
                cursorCol,
                cursorRow,
                cursorVisible,
                alternateScreen,
                cursorKeysApplicationMode,
                title,
                0,
                0,
                false,
                false);
    }

    public TerminalSnapshot(
            String text,
            boolean truncated,
            int columns,
            int rows,
            int cursorCol,
            int cursorRow,
            boolean cursorVisible,
            boolean alternateScreen,
            boolean cursorKeysApplicationMode,
            String title,
            int clearSeq) {
        this(
                text,
                truncated,
                columns,
                rows,
                cursorCol,
                cursorRow,
                cursorVisible,
                alternateScreen,
                cursorKeysApplicationMode,
                title,
                clearSeq,
                0,
                false,
                false);
    }

    public TerminalSnapshot(
            String text,
            boolean truncated,
            int columns,
            int rows,
            int cursorCol,
            int cursorRow,
            boolean cursorVisible,
            boolean alternateScreen,
            boolean cursorKeysApplicationMode,
            String title,
            int clearSeq,
            int mouseTrackingMode,
            boolean mouseSgr) {
        this(
                text,
                truncated,
                columns,
                rows,
                cursorCol,
                cursorRow,
                cursorVisible,
                alternateScreen,
                cursorKeysApplicationMode,
                title,
                clearSeq,
                mouseTrackingMode,
                mouseSgr,
                false);
    }

    public TerminalSnapshot(
            String text,
            boolean truncated,
            int columns,
            int rows,
            int cursorCol,
            int cursorRow,
            boolean cursorVisible,
            boolean alternateScreen,
            boolean cursorKeysApplicationMode,
            String title,
            int clearSeq,
            int mouseTrackingMode,
            boolean mouseSgr,
            boolean bracketedPaste) {
        this.text = text;
        this.truncated = truncated;
        this.columns = columns;
        this.rows = rows;
        this.cursorCol = cursorCol;
        this.cursorRow = cursorRow;
        this.cursorVisible = cursorVisible;
        this.alternateScreen = alternateScreen;
        this.cursorKeysApplicationMode = cursorKeysApplicationMode;
        this.title = title;
        this.clearSeq = clearSeq;
        this.mouseTrackingMode = mouseTrackingMode;
        this.mouseSgr = mouseSgr;
        this.bracketedPaste = bracketedPaste;
    }

    public static TerminalSnapshot empty() {
        return new TerminalSnapshot("", false, 80, 24, 0, 0, false, false, false, "", 0, 0, false, false);
    }
}
