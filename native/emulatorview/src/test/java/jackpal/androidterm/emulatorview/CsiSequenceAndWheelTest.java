/* Copyright (C) 2026 ThothTerm. Licensed under the Apache License, Version 2.0. */
package jackpal.androidterm.emulatorview;

import static org.junit.Assert.assertEquals;
import static org.junit.Assert.assertFalse;
import static org.junit.Assert.assertNotNull;
import static org.junit.Assert.assertNull;
import static org.junit.Assert.assertTrue;

import org.junit.Test;

import java.nio.charset.StandardCharsets;

public class CsiSequenceAndWheelTest {
    private static TerminalEmulator newEmulator() {
        TermSession session = new TermSession();
        session.setDefaultUTF8Mode(true);
        TranscriptScreen screen = new TranscriptScreen(80, 100, 24,
                new ColorScheme(0xffffffff, 0xff000000));
        return new TerminalEmulator(session, screen, 80, 24,
                new ColorScheme(0xffffffff, 0xff000000));
    }

    private static String render(String input) {
        TerminalEmulator emulator = newEmulator();
        byte[] bytes = input.getBytes(StandardCharsets.UTF_8);
        emulator.append(bytes, 0, bytes.length);
        return emulator.getScreen().getTranscriptText().trim();
    }

    @Test
    public void fishPrivateCsiSequencesDoNotPrintTailText() {
        String input = "thoth@localhost ~> \u001b[>4;1m\u001b[=5u\u001b[>5u\u001b[?u\u001b[<u\u001b[>0q";
        assertEquals("thoth@localhost ~>", render(input));
    }

    @Test
    public void nvimDecscusrDoesNotLeakQAfterColon() {
        String input = ":\u001b[2 q\u001b[6 q\u001b[0 q";
        assertEquals(":", render(input));
    }

    @Test
    public void decrqmAndOtherIntermediateCsiAreConsumedCleanly() {
        String input = "ok\u001b[?2026$p!";
        assertEquals("ok!", render(input));
    }

    @Test
    public void malformedCsiIsConsumedUntilFinalByte() {
        String input = "A\u001b[1>2mB\u001b[2 3qC";
        assertEquals("ABC", render(input));
    }

    @Test
    public void oversizedOscDoesNotLeakTrailingPayload() {
        StringBuilder sb = new StringBuilder();
        sb.append("A\u001b]8;;https://example.com/");
        for (int i = 0; i < 700; i++) {
            sb.append('x');
        }
        sb.append("\u0007B");
        assertEquals("AB", render(sb.toString()));
    }

    @Test
    public void normalSgrAndPrivateDecsetContinueWorking() {
        TerminalEmulator emulator = newEmulator();
        byte[] bytes = "\u001b[38;2;255;0;0mhi\u001b[?1049;1002;1006h"
                .getBytes(StandardCharsets.UTF_8);
        emulator.append(bytes, 0, bytes.length);

        assertTrue(emulator.isAlternateScreen());
        assertEquals(1002, emulator.getMouseTrackingMode());
        assertTrue(emulator.isMouseSgrMode());

        TerminalSnapshot snap = VirtualTerminalSnapshotter.capture(
                emulator, "opencode", 300, true, false, true, false);
        assertTrue(snap.alternateScreen);
        assertEquals(1002, snap.mouseTrackingMode);
        assertTrue(snap.mouseSgr);

        byte[] off = "\u001b[?1006;1002;1049l".getBytes(StandardCharsets.UTF_8);
        emulator.append(off, 0, off.length);
        snap = VirtualTerminalSnapshotter.capture(
                emulator, "bash", 300, true, false, true, false);
        assertFalse(snap.alternateScreen);
        assertEquals(0, snap.mouseTrackingMode);
        assertFalse(snap.mouseSgr);
    }

    @Test
    public void encodeMouseWheelCoversSgrX10AndAltScreenFallbacks() {
        TerminalEmulator emulator = newEmulator();

        // Main screen without mouse tracking: no wheel override needed.
        assertNull(TermSession.encodeMouseWheel(emulator, 10, 5, -1));

        // Alternate screen without mouse tracking: falls back to arrows.
        byte[] altOnly = "\u001b[?1049h".getBytes(StandardCharsets.US_ASCII);
        emulator.append(altOnly, 0, altOnly.length);
        byte[] upArrows = TermSession.encodeMouseWheel(emulator, 10, 5, -2);
        assertNotNull(upArrows);
        assertEquals("\u001b[A\u001b[A", new String(upArrows, StandardCharsets.US_ASCII));

        // Application cursor keys enabled.
        byte[] appCursor = "\u001b[?1h".getBytes(StandardCharsets.US_ASCII);
        emulator.append(appCursor, 0, appCursor.length);
        byte[] downApp = TermSession.encodeMouseWheel(emulator, 10, 5, 1);
        assertNotNull(downApp);
        assertEquals("\u001bOB", new String(downApp, StandardCharsets.US_ASCII));

        // SGR mouse tracking (e.g. OpenCode).
        byte[] sgrOn = "\u001b[?1002;1006h".getBytes(StandardCharsets.US_ASCII);
        emulator.append(sgrOn, 0, sgrOn.length);
        byte[] sgrUp = TermSession.encodeMouseWheel(emulator, 999, 999, -1);
        assertNotNull(sgrUp);
        // Clamped to 80x24.
        assertEquals("\u001b[<64;80;24M", new String(sgrUp, StandardCharsets.US_ASCII));

        // X10 mouse tracking without SGR.
        byte[] sgrOff = "\u001b[?1006l".getBytes(StandardCharsets.US_ASCII);
        emulator.append(sgrOff, 0, sgrOff.length);
        byte[] x10Down = TermSession.encodeMouseWheel(emulator, 10, 5, 1);
        assertNotNull(x10Down);
        assertEquals("\u001b[M" + (char) (32 + 65) + (char) (32 + 10) + (char) (32 + 5),
                new String(x10Down, StandardCharsets.ISO_8859_1));
    }

    @Test
    public void bracketedPasteAndScreenRevisionAndLockFreeCursorModeWork() {
        TerminalEmulator emulator = newEmulator();
        long initialRev = emulator.getScreenRevision();
        assertFalse(emulator.isBracketedPasteMode());
        assertFalse(emulator.isCursorKeysApplicationMode());

        byte[] on = "\u001b[?2004;1hhello".getBytes(StandardCharsets.US_ASCII);
        emulator.append(on, 0, on.length);
        assertTrue(emulator.isBracketedPasteMode());
        assertTrue(emulator.isCursorKeysApplicationMode());
        assertTrue(emulator.getScreenRevision() > initialRev);

        TerminalSnapshot snap = VirtualTerminalSnapshotter.capture(
                emulator, "bash", 300, true, false, true, false);
        assertTrue(snap.bracketedPaste);

        long beforeOff = emulator.getScreenRevision();
        byte[] off = "\u001b[?2004;1l".getBytes(StandardCharsets.US_ASCII);
        emulator.append(off, 0, off.length);
        assertFalse(emulator.isBracketedPasteMode());
        assertFalse(emulator.isCursorKeysApplicationMode());
        assertTrue(emulator.getScreenRevision() > beforeOff);

        snap = VirtualTerminalSnapshotter.capture(
                emulator, "bash", 300, true, false, true, false);
        assertFalse(snap.bracketedPaste);

        // Reset clears bracketed paste and increments revision.
        emulator.append("\u001b[?2004h".getBytes(StandardCharsets.US_ASCII), 0, 8);
        assertTrue(emulator.isBracketedPasteMode());
        long beforeReset = emulator.getScreenRevision();
        emulator.reset();
        assertFalse(emulator.isBracketedPasteMode());
        assertFalse(emulator.isCursorKeysApplicationMode());
        assertTrue(emulator.getScreenRevision() > beforeReset);
    }

    @Test
    public void eraseAndExplicitLinefeedClearLineWrapBeforeUnwrapSnapshot() {
        TerminalEmulator emulator = newEmulator();
        // Fill exact 80-column row, then end with CR+LF: line did not wrap.
        String exact80 = " https://accounts.google.com/o/oauth2/auth?" + "a".repeat(37);
        assertEquals(80, exact80.length());
        byte[] first = (exact80 + "\r\nnext\r\n").getBytes(StandardCharsets.US_ASCII);
        emulator.append(first, 0, first.length);

        TerminalSnapshot snap = VirtualTerminalSnapshotter.capture(
                emulator, "bash", 300, true, true, false, false);
        assertEquals(exact80 + "\nnext", snap.text.replaceAll("\n+$", ""));

        // Wrap row 0 past 80 cols, then CSI 2 J clear screen and write short rows.
        String wrapped = "x".repeat(90) + "\r\n";
        emulator.append(wrapped.getBytes(StandardCharsets.US_ASCII), 0, wrapped.length());
        byte[] cleared = "\u001b[H\u001b[2J https://example.com/a\r\n =b\r\n"
                .getBytes(StandardCharsets.US_ASCII);
        emulator.append(cleared, 0, cleared.length);

        snap = VirtualTerminalSnapshotter.capture(
                emulator, "bash", 300, true, true, false, false);
        assertEquals(" https://example.com/a\n =b", snap.text.replaceAll("\n+$", ""));
    }
}
