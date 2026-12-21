#!/usr/bin/env bash
# Strict-mode regression tests for bounce_bash.sh input handling & cleanup (Issue #1).
set -euo pipefail

SCRIPT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/bounce_bash.sh"

# 1. Syntax check both script and tests
bash -n "$SCRIPT"
bash -n "${BASH_SOURCE[0]}"

# Extract input-handling functions and term_cleanup directly from bounce_bash.sh
# so tests validate the actual production functions under set -euo pipefail.
eval "$(awk '
  /^declare -i KEY_LEFT=0/ { on=1 }
  /^apply_input\(\)/ { on=0 }
  on { print }
' "$SCRIPT")"

eval "$(awk '
  /^term_cleanup\(\)/ { on=1 }
  on { print }
  on && /^}/ { on=0 }
' "$SCRIPT")"

eval "$(awk '
  /^_wait_title_key\(\)/ { on=1 }
  on { print }
  on && /^}/ { on=0 }
' "$SCRIPT")"

declare -i invincible=0
declare cheat_str=""
declare -i _CLEANED_UP=0
declare SAVED_STTY="mock-saved-stty"
declare -i _STTY_RESTORE_CALLS=0

# Stub terminal commands for deterministic non-TTY testing
stty() { _STTY_RESTORE_CALLS=$(( _STTY_RESTORE_CALLS + 1 )); return 0; }
tput() { return 0; }

_feed_frame() {
  local payload="$1"
  local tmp
  tmp=$(mktemp)
  printf '%b' "$payload" > "$tmp"
  exec 3<"$tmp"
  read_input
  exec 3<&-
  rm -f "$tmp"
}

_assert() {
  local cond_desc="$1"
  shift
  if ! "$@"; then
    echo "FAIL: $cond_desc (STATE=$_ESC_STATE L=$KEY_LEFT R=$KEY_RIGHT J=$KEY_JUMP B=$JUMP_BUFFER inv=$invincible)" >&2
    exit 1
  fi
}

# ── Standard movement & jump ────────────────────────────────
_reset_esc_parser; _feed_frame '\e[D'
_assert "CSI Left" test "$KEY_LEFT" -eq 1 -a "$KEY_RIGHT" -eq 0 -a "$_ESC_STATE" = "NORMAL"

_reset_esc_parser; _feed_frame '\e[C'
_assert "CSI Right" test "$KEY_RIGHT" -eq 1 -a "$KEY_LEFT" -eq 0

_reset_esc_parser; _feed_frame '\e[A'
_assert "CSI Up" test "$KEY_JUMP" -eq 1 -a "$JUMP_BUFFER" -eq $(( JUMP_BUFFER_TICKS - 1 ))

_reset_esc_parser; _feed_frame 'a'
_assert "key a" test "$KEY_LEFT" -eq 1

_reset_esc_parser; _feed_frame 'd'
_assert "key d" test "$KEY_RIGHT" -eq 1

_reset_esc_parser; _feed_frame 'w'
_assert "key w" test "$KEY_JUMP" -eq 1

_reset_esc_parser; _feed_frame ' '
_assert "key space" test "$KEY_JUMP" -eq 1

# ── All four SS3 arrows (Up/Down/Right/Left) ────────────────
_reset_esc_parser; _feed_frame '\eOD'
_assert "SS3 Left" test "$KEY_LEFT" -eq 1 -a "$_ESC_STATE" = "NORMAL"

_reset_esc_parser; _feed_frame '\eOC'
_assert "SS3 Right" test "$KEY_RIGHT" -eq 1 -a "$_ESC_STATE" = "NORMAL"

_reset_esc_parser; _feed_frame '\eOA'
_assert "SS3 Up" test "$KEY_JUMP" -eq 1 -a "$_ESC_STATE" = "NORMAL"

_reset_esc_parser; _feed_frame '\eOB'
_assert "SS3 Down ignored" test "$KEY_LEFT" -eq 0 -a "$KEY_RIGHT" -eq 0 -a "$KEY_JUMP" -eq 0 -a "$_ESC_STATE" = "NORMAL"

# ── F1-F4, Kitty Ctrl, modified arrows, CSI ending in q, Alt+q, raw ctrl bytes ─
for seq in \
  '\eOP' '\eOQ' '\eOR' '\eOS' \
  '\e[57442u' '\e[57448u' '\e[57442;1:3u' \
  '\e[1;5D' '\e[1;5C' '\e[1;5A' '\e[1;5B' \
  '\e[2 q' '\e[5q' '\eq' \
  '\x03' '\x04' '\x11' '\x13' '\x1a' '\x1c' '\x00'
do
  _reset_esc_parser
  _feed_frame "$seq"
  _assert "ignored sequence $seq" test "$KEY_LEFT" -eq 0 -a "$KEY_RIGHT" -eq 0 -a "$KEY_JUMP" -eq 0 -a "$_ESC_STATE" = "NORMAL"
done

# ── Fragmented CSI sequences across separate game-loop frames (M1) ─
_reset_esc_parser
_feed_frame '\e'
_assert "frag CSI frame 1 in ESC" test "$_ESC_STATE" = "ESC"
_feed_frame '[5'
_assert "frag CSI frame 2 in CSI" test "$_ESC_STATE" = "CSI"
_feed_frame 'q'
_assert "frag CSI ending in q did not quit" test "$_ESC_STATE" = "NORMAL" -a "$KEY_LEFT" -eq 0 -a "$KEY_RIGHT" -eq 0

# Fragmented valid arrow across 3 frames must still move left
_reset_esc_parser
_feed_frame '\e'
_feed_frame '['
_feed_frame 'D'
_assert "frag CSI Left across 3 frames" test "$KEY_LEFT" -eq 1 -a "$_ESC_STATE" = "NORMAL"

# ── Fragmented SS3 sequences across frames (M1) ─────────────
_reset_esc_parser
_feed_frame '\e'
_feed_frame 'O'
_assert "frag SS3 frame 2 in SS3" test "$_ESC_STATE" = "SS3"
_feed_frame 'Q'
_assert "frag SS3 F2 (Q) did not quit" test "$_ESC_STATE" = "NORMAL" -a "$KEY_LEFT" -eq 0

_reset_esc_parser
_feed_frame '\eO'
_feed_frame 'C'
_assert "frag SS3 Right across 2 frames" test "$KEY_RIGHT" -eq 1 -a "$_ESC_STATE" = "NORMAL"

# ── Long CSI overflow (>32 param bytes) + clean recovery (M2) ─
long_params=$(printf '1;%.0s' {1..40})  # 80 parameter bytes (> _ESC_MAX_BUF=32)
_reset_esc_parser
_feed_frame "\e[${long_params}"
_assert "long CSI entered CSI_DISCARD" test "$_ESC_STATE" = "CSI_DISCARD"
_feed_frame 'q'
_assert "long CSI final byte q discarded safely" test "$_ESC_STATE" = "NORMAL" -a "$KEY_LEFT" -eq 0
_feed_frame 'd'
_assert "recovery after overflow" test "$KEY_RIGHT" -eq 1

# Overflow + final byte + next normal key all in a single frame
_reset_esc_parser
_feed_frame "\e[${long_params}qa"
_assert "single-frame overflow + trailing key a" test "$KEY_LEFT" -eq 1 -a "$_ESC_STATE" = "NORMAL"

# ── Malformed CSI & overflow+malformed byte must not leak trailing q (M1) ─
_reset_esc_parser
_feed_frame '\e[\x01'
_assert "malformed CSI transitions to CSI_DISCARD" test "$_ESC_STATE" = "CSI_DISCARD"
_feed_frame 'q'
_assert "malformed CSI trailing q ignored" test "$_ESC_STATE" = "NORMAL" -a "$KEY_LEFT" -eq 0

_reset_esc_parser
_feed_frame "\e[${long_params}"
_feed_frame '\x01'
_assert "overflow malformed byte stays in CSI_DISCARD" test "$_ESC_STATE" = "CSI_DISCARD"
_feed_frame 'q'
_assert "overflow malformed trailing q ignored" test "$_ESC_STATE" = "NORMAL" -a "$KEY_LEFT" -eq 0

# ── Title-screen-to-gameplay fragmented escape preservation (M2) ─
_reset_esc_parser
tmp_title=$(mktemp)
printf '%b' '\e' > "$tmp_title"
exec 3<"$tmp_title"
_wait_title_key
exec 3<&-
rm -f "$tmp_title"
_assert "title screen preserves incomplete ESC state" test "$_ESC_STATE" = "ESC"
_feed_frame '[5q'
_assert "delayed title-screen CSI bytes safely discarded in gameplay" test "$_ESC_STATE" = "NORMAL" -a "$KEY_LEFT" -eq 0 -a "$KEY_RIGHT" -eq 0

# ── Bare ESC expiration across idle frames ──────────────────
_reset_esc_parser
_feed_frame '\e'
_assert "bare ESC enters ESC" test "$_ESC_STATE" = "ESC"
_feed_frame ''
_feed_frame ''
_assert "bare ESC expires to NORMAL" test "$_ESC_STATE" = "NORMAL"
_feed_frame 'a'
_assert "input works after bare ESC expiry" test "$KEY_LEFT" -eq 1

# ── Multiple consecutive sequences in one frame ─────────────
_reset_esc_parser
_feed_frame '\e[57442u\eOQ\e[1;5D\e[C'
_assert "consecutive ignored + CSI Right" test "$KEY_RIGHT" -eq 1 -a "$KEY_LEFT" -eq 0 -a "$_ESC_STATE" = "NORMAL"

# ── Cheat code works normally, NOT triggered by digits inside CSI ─
_reset_esc_parser; invincible=0; cheat_str=""
_feed_frame '\e[787898u'
_assert "digits inside CSI do not trigger cheat" test "$invincible" -eq 0

_feed_frame '787898'
_assert "cheat code 787898 toggles invincibility" test "$invincible" -eq 1

# ── Explicit q/Q still exits cleanly ────────────────────────
if ( _reset_esc_parser; _feed_frame 'q'; echo "DID_NOT_EXIT" ) | grep -q "DID_NOT_EXIT"; then
  echo "FAIL: explicit q did not exit" >&2
  exit 1
fi
if ( _reset_esc_parser; _feed_frame 'Q'; echo "DID_NOT_EXIT" ) | grep -q "DID_NOT_EXIT"; then
  echo "FAIL: explicit Q did not exit" >&2
  exit 1
fi

# ── Idempotent term_cleanup (N3) ────────────────────────────
_CLEANED_UP=0; _STTY_RESTORE_CALLS=0
exec 3</dev/null
term_cleanup
term_cleanup
exec 3<&-
_assert "term_cleanup runs stty restore exactly once" test "$_STTY_RESTORE_CALLS" -eq 1 -a "$_CLEANED_UP" -eq 1

echo "ALL bounce_bash.sh STRICT-MODE INPUT & CLEANUP TESTS PASSED"
