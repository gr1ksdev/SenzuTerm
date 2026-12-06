#!/usr/bin/env bash
set -euo pipefail

# Non-destructive ADB smoke test for SenzuTerm (dev.senzu.term).
# Verifies app launch, live process stability, runtime state transitions, and
# absence of fatal Android/Flutter exceptions in logcat.
# Never modifies or uninstalls unrelated packages (e.g. DamasBOT, dev.herdrmobile.herdr_mobile).

PKG="dev.senzu.term"
ACTIVITY="$PKG/.MainActivity"
SERIAL="${ADB_SERIAL:-}"

ADB=(adb)
if [[ -n "$SERIAL" ]]; then
  ADB+=( -s "$SERIAL" )
fi

echo "==> Checking connected ADB device..."
STATE=$("${ADB[@]}" get-state 2>/dev/null || true)
if [[ "$STATE" != "device" ]]; then
  echo "ERROR: No Android device in 'device' state (got '$STATE')." >&2
  exit 1
fi
echo "Device: $("${ADB[@]}" get-serialno)"

echo "==> Checking installed package $PKG..."
if ! "${ADB[@]}" shell pm path "$PKG" >/dev/null 2>&1; then
  echo "ERROR: Package $PKG is not installed." >&2
  exit 1
fi

echo "==> Clearing logcat buffer and launching $ACTIVITY..."
"${ADB[@]}" logcat -c
"${ADB[@]}" shell am start -W -n "$ACTIVITY"

sleep 4

PID=$("${ADB[@]}" shell pidof -s "$PKG" 2>/dev/null || true)
if [[ -z "$PID" ]]; then
  echo "ERROR: $PKG is not running after launch!" >&2
  "${ADB[@]}" logcat -d -s AndroidRuntime:E flutter:E | tail -n 60 >&2
  exit 1
fi
echo "==> App alive with PID $PID"

echo "==> Checking logcat for fatal crashes or unhandled Flutter errors..."
ERRORS=$("${ADB[@]}" logcat -d -v brief AndroidRuntime:E flutter:E *:S | grep -E "FATAL EXCEPTION|EXCEPTION CAUGHT BY|Unhandled Exception" || true)
if [[ -n "$ERRORS" ]]; then
  echo "ERROR: Detected fatal errors in logcat:" >&2
  echo "$ERRORS" >&2
  exit 1
fi

echo "==> Cycling background/foreground lifecycle..."
"${ADB[@]}" shell input keyevent KEYCODE_HOME
sleep 2
"${ADB[@]}" shell am start -W -n "$ACTIVITY" >/dev/null
sleep 2

PID_AFTER=$("${ADB[@]}" shell pidof -s "$PKG" 2>/dev/null || true)
if [[ -z "$PID_AFTER" ]]; then
  echo "ERROR: $PKG died across background/foreground cycle!" >&2
  exit 1
fi

echo "==> Smoke test PASSED (PID: $PID -> $PID_AFTER, zero fatal logcat errors)."
