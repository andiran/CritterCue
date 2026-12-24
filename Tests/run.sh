#!/bin/sh
# Checks the built app without touching your own settings: everything happens in a temporary folder.
# Run `sh build.sh` first.
set -e
cd "$(dirname "$0")/.."
BIN="$PWD/dist/CritterCue.app/Contents/MacOS"
[ -x "$BIN/CritterCue" ] || { echo "run: sh build.sh"; exit 1; }
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export CLAUDE_CONFIG_DIR="$T/config" CRITTERCUE_DIR="$T/sessions"
unset CLAUDE_PID
mkdir -p "$CLAUDE_CONFIG_DIR"
SETTINGS="$CLAUDE_CONFIG_DIR/settings.json"
fail() { echo "FAIL: $1"; exit 1; }
json() { python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(eval(sys.argv[2]), sort_keys=True))' "$1" "$2"; }

# Connecting keeps other settings, never duplicates hooks, and disconnecting restores the original.
echo '{"model":"opus","hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo mine"}]}]}}' > "$SETTINGS"
cp "$SETTINGS" "$T/original.json"
"$BIN/CritterCue" --connect > /dev/null; "$BIN/CritterCue" --connect > /dev/null
[ "$(json "$SETTINGS" 'len(d["hooks"])')" = 14 ] || fail "14 events expected"
[ "$(json "$SETTINGS" 'len(d["hooks"]["Stop"])')" = 2 ] || fail "duplicate or lost hooks"
cmp -s "$SETTINGS.crittercue-backup" "$T/original.json" || fail "backup differs"
"$BIN/CritterCue" --disconnect > /dev/null
[ "$(json "$SETTINGS" 'd')" = "$(json "$T/original.json" 'd')" ] || fail "settings not restored"
echo "ok: connect and disconnect"

# Hooks left by the version with the old name are replaced, not doubled.
echo '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"/old/claude-pet-hook"}]}]}}' > "$SETTINGS"
"$BIN/CritterCue" --connect > /dev/null
[ "$(json "$SETTINGS" 'len(d["hooks"]["Stop"])')" = 1 ] || fail "old hook kept"
if grep -q claude-pet-hook "$SETTINGS"; then fail "old hook kept"; fi
echo "ok: old name replaced"

# Settings it cannot read are left alone.
echo '{broken' > "$SETTINGS"
if "$BIN/CritterCue" --connect > /dev/null; then fail "accepted broken settings"; fi
[ "$(cat "$SETTINGS")" = '{broken' ] || fail "changed broken settings"
echo "ok: unreadable settings untouched"

# Each event leads to the right state, and nothing private is stored.
send() { printf '{"session_id":"test","cwd":"/tmp/demo","hook_event_name":"%s"%s}' "$1" "$2" | "$BIN/crittercue-hook"; }
expect() {
  got=$(json "$CRITTERCUE_DIR/test.json" 'd["state"]' | tr -d '"')
  [ "$got" = "$1" ] || fail "expected $1, got $got"
}
send SessionStart; expect idle
send UserPromptSubmit ',"prompt":"SECRET"'; expect thinking
send PreToolUse ',"tool_name":"Bash","tool_input":{"command":"SECRET"}'; expect working
send PermissionRequest ',"tool_name":"Bash"'; expect waiting
send PostToolUse ',"tool_name":"Bash"'; expect thinking
send PreCompact; expect compacting
send PostCompact; expect thinking
send StopFailure; expect error
send Stop; expect done
if grep -q SECRET "$CRITTERCUE_DIR/test.json"; then fail "stored private text"; fi
send SessionEnd; [ ! -e "$CRITTERCUE_DIR/test.json" ] || fail "session file left behind"
echo garbage | "$BIN/crittercue-hook" || fail "garbage input must not fail"
echo "ok: session states"

# The interface follows the chosen language.
send UserPromptSubmit; send Stop
case "$("$BIN/CritterCue" --status -interfaceLanguage en)" in *"Done!"*) ;; *) fail "English label" ;; esac
case "$("$BIN/CritterCue" --status -interfaceLanguage zh-Hant-TW)" in *"完成了！"*) ;; *) fail "Chinese label" ;; esac
echo "ok: two languages"

# Every pet can be drawn.
for pet in classic cat dog bear panda chick otter owl seal leopard deer raccoon; do
  "$BIN/CritterCue" --render "$T/$pet.png" "$pet"; [ -s "$T/$pet.png" ] || fail "cannot draw $pet"
done
echo "ok: 12 pets"
