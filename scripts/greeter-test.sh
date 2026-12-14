#!/bin/sh
# Runs the login screen in a headless `waystep --locked` with two outputs
# (the second at scale 2) against scripts/fake-daemon.py, which accepts
# the password "secret". Types a wrong password, then the right one, and
# checks that the login screen fades to the preview the daemon sends,
# cropped to each output, and tells the daemon it is ready.
#
# Usage: scripts/greeter-test.sh
#
# Needs WayStep built in ../waystep/zig-out, waystep-greeter built here
# (zig build) and Python 3. Runs WayStep with a fresh HOME and prints one
# line per check; exits 1 if any failed. Captures go to
# .amp/in/artifacts/greeter-*.png.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WS=$(cd "$ROOT/../waystep" && pwd)
ART=$ROOT/.amp/in/artifacts
CTL=$WS/zig-out/bin/waystepctl
GREETER=$ROOT/zig-out/bin/waystep-greeter

if [ "${1:-}" != --inner ]; then
	for f in "$WS/zig-out/bin/waystep" "$CTL" "$GREETER"; do
		[ -x "$f" ] || { echo "missing $f; run zig build" >&2; exit 2; }
	done
	mkdir -p "$ART"
	TMP=$(mktemp -d "$ROOT/.amp/in/greeter-test.XXXXXX")
	trap 'rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home"
	# Only HOME is written: no XDG directories from the caller.
	unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_DATA_HOME
	export XDG_CONFIG_DIRS=/nonexistent
	export WAYSTEP_PKGDATADIR="$WS/zig-out/share/waystep" WAYSTEP_PKGCONFDIR="$WS/zig-out/etc/waystep"
	printf 'show_users = yes\ndefault_session = waystep\n' >"$TMP/waystep-dm.conf"
	env -u DISPLAY HOME="$TMP/home" GT_TMP="$TMP" timeout 120 "$WS/zig-out/bin/waystep" \
		--locked --headless 1024x768,800x600@2 --system-fontconfig --no-xwayland \
		-s "exec sh '$0' --inner" >"$TMP/waystep.log" 2>&1 || true
	if [ ! -f "$TMP/result" ]; then
		tail -n 30 "$TMP/waystep.log" >&2
		echo "waystep stopped before the checks finished" >&2
		exit 2
	fi
	cp "$TMP/greeter.log" "$TMP/daemon.log" "$ART/" 2>/dev/null || true
	cat "$TMP/result"
	grep -q '^FAIL' "$TMP/result" && exit 1
	exit 0
fi

# ---- inside waystep ----
TMP=${GT_TMP:?}
OUT=$TMP/out
: >"$OUT"
trap '"$CTL" quit >/dev/null 2>&1 || true; mv "$OUT" "$TMP/result"' EXIT

check() { # check NAME EXPECTED ACTUAL
	if [ "$2" = "$3" ]; then
		echo "ok   $1" >>"$OUT"
	else
		printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3" >>"$OUT"
	fi
}
ctl() { "$CTL" "$@" >/dev/null; }
running() { if kill -0 "$1" 2>/dev/null; then echo yes; else echo no; fi; }
# The capture is at scale 2: logical (x, y) is (2x, 2y).
px() { python3 -I "$ROOT/scripts/pixel.py" "$1" "$2" "$3"; }
typed() { for k in "$@"; do ctl key "$k"; done; }

python3 -I "$ROOT/scripts/fake-daemon.py" "$TMP/dm.sock" "$TMP/daemon.log" &
i=0
while [ ! -S "$TMP/dm.sock" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
WAYSTEP_DM_SOCKET="$TMP/dm.sock" WAYSTEP_DM_CONFIG="$TMP/waystep-dm.conf" "$GREETER" >"$TMP/greeter.log" 2>&1 &
PID=$!

# Locked black before the greeter draws, then it fades in.
sleep 2.5
ctl capture "$ART/greeter-initial.png"
check "the greeter runs" yes "$(running $PID)"
check "it asks the daemon to log in the first user" login "$(head -n 1 "$TMP/daemon.log" | cut -d' ' -f1)"
# The panel's left edge on the first output, beside the field.
check "the panel shows on the first output" d8d8d8 "$(px "$ART/greeter-initial.png" 600 860)"

typed w r o n g Return
sleep 1.5
ctl capture "$ART/greeter-wrong.png"
check "a wrong answer is sent" "answer 5" "$(grep '^answer' "$TMP/daemon.log" | head -n 1)"
check "after a failure it logs in again" 2 "$(grep -c '^login' "$TMP/daemon.log")"
check "still running after a wrong password" yes "$(running $PID)"

# "Other..." asks for a name; Return logs it in. The panel is centred on
# the first output, its two tiles side by side in the middle.
ctl motion 561 333
ctl button 1 click
sleep 0.5
check "choosing Other... abandons the login" cancel "$(tail -n 1 "$TMP/daemon.log")"
typed n o b o d y
sleep 0.3
ctl capture "$ART/greeter-other.png"
ctl key Return
sleep 0.5
check "a typed name is logged in" "login nobody" "$(tail -n 1 "$TMP/daemon.log")"
ctl motion 461 333
ctl button 1 click
sleep 0.5
check "choosing a user again logs them in" "login" "$(tail -n 1 "$TMP/daemon.log" | cut -d' ' -f1)"

typed s e c r e t Return
sleep 2.5
ctl capture "$ART/greeter-preview.png"
check "the session starts with both outputs" "start waystep 0 0 1024 768 1024 0 800 600" "$(grep '^start' "$TMP/daemon.log")"
check "it tells the daemon once faded" ready "$(grep -x ready "$TMP/daemon.log" || true)"
check "the first output shows the preview's left half" 008080 "$(px "$ART/greeter-preview.png" 200 200)"
check "the second output shows its right half" ff8000 "$(px "$ART/greeter-preview.png" 2848 600)"
check "the panel has faded out" 008080 "$(px "$ART/greeter-preview.png" 600 860)"
check "the last login is remembered" 2 "$(wc -l <"$TMP/home/last-login" | tr -d ' ')"
kill $PID 2>/dev/null || true
