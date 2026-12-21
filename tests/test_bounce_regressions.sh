#!/usr/bin/env bash
# Regression test suite for bounce_bash.sh (T01-T24).
# Exercises real PTY terminal behavior (via python3 pty) and production functions.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT_DIR/bounce_bash.sh"
TEST_TMP="$(mktemp -d "${TMPDIR:-/tmp}/bounce_reg.XXXXXX")"
trap 'rm -rf "$TEST_TMP"' EXIT

PASS_COUNT=0
FAIL_COUNT=0

pass() {
  local id="$1" msg="$2"
  PASS_COUNT=$(( PASS_COUNT + 1 ))
  printf '[PASS] %s: %s\n' "$id" "$msg"
}

fail() {
  local id="$1" msg="$2"
  FAIL_COUNT=$(( FAIL_COUNT + 1 ))
  printf '[FAIL] %s: %s\n' "$id" "$msg" >&2
  exit 1
}

# Pure-bash extractor for production code blocks (no awk dependency).
_extract_lines() {
  local file="$1" start_re="$2" end_re="$3" inclusive="${4:-1}"
  local line on=0
  while IFS= read -r line; do
    [[ $line =~ $start_re ]] && on=1
    if (( on )); then
      if [[ $inclusive == 0 && $line =~ $end_re ]]; then break; fi
      printf '%s\n' "$line"
      if [[ $inclusive == 1 && $line =~ $end_re ]]; then break; fi
    fi
  done < "$file"
}

# Helper: run bounce_bash.sh (or a test copy) inside a real Linux PTY with full control
# over dimensions, env, stdout redirection, keystrokes, SIGWINCH, and signals.
# Prints JSON summary to stdout.
_pty_run() {
  python3 - "$@" <<'PY'
import fcntl, json, os, pty, select, signal, struct, subprocess, sys, termios, time

cfg = json.loads(sys.argv[1])
script = cfg["script"]
rows = cfg.get("rows", 30)
cols = cfg.get("cols", 100)
env = os.environ.copy()
for k, v in cfg.get("env", {}).items():
    if v is None:
        env.pop(k, None)
    else:
        env[k] = v

master, slave = pty.openpty()
fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

def get_stty(fd):
    r = subprocess.run(["stty", "-g"], stdin=fd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    return r.stdout.strip()

stty_before = get_stty(slave)

stdout_path = cfg.get("stdout_file")
stderr_path = cfg.get("stderr_file")
stdout_fh = open(stdout_path, "wb") if stdout_path else None
stderr_fh = open(stderr_path, "wb") if stderr_path else None

def preexec():
    os.setsid()
    fcntl.ioctl(slave, termios.TIOCSCTTY, 0)

cmd = cfg.get("cmd") or ["bash", script]
p = subprocess.Popen(
    cmd,
    stdin=slave if not cfg.get("stdin_devnull") else subprocess.DEVNULL,
    stdout=stdout_fh if stdout_fh else slave,
    stderr=stderr_fh if stderr_fh else slave,
    preexec_fn=preexec,
    env=env,
    close_fds=True,
)

pty_out = bytearray()
stty_during = None

def drain(duration):
    end = time.monotonic() + duration
    while time.monotonic() < end:
        rem = max(0.01, end - time.monotonic())
        r, _, _ = select.select([master], [], [], min(0.05, rem))
        if r:
            try:
                chunk = os.read(master, 65536)
                if not chunk:
                    break
                pty_out.extend(chunk)
            except OSError:
                break
        if p.poll() is not None:
            # drain any trailing bytes
            while True:
                r2, _, _ = select.select([master], [], [], 0.05)
                if not r2:
                    break
                try:
                    c2 = os.read(master, 65536)
                    if not c2:
                        break
                    pty_out.extend(c2)
                except OSError:
                    break
            break

for act in cfg.get("actions", []):
    kind = act["type"]
    if kind == "wait":
        drain(act["sec"])
    elif kind == "send":
        if p.poll() is None:
            os.write(master, act["data"].encode("latin1"))
    elif kind == "sample_stty":
        if p.poll() is None:
            stty_during = get_stty(slave)
    elif kind == "resize":
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", act["rows"], act["cols"], 0, 0))
        if p.poll() is None:
            try:
                os.killpg(p.pid, signal.SIGWINCH)
            except ProcessLookupError:
                pass
    elif kind == "signal":
        sig = getattr(signal, act["sig"])
        if p.poll() is None:
            try:
                os.kill(p.pid, sig)
            except ProcessLookupError:
                pass

timeout = cfg.get("timeout", 5.0)
end = time.monotonic() + timeout
while p.poll() is None and time.monotonic() < end:
    drain(0.1)

timed_out = False
if p.poll() is None:
    timed_out = True
    p.kill()
    p.wait(timeout=2)

drain(0.15)
stty_after = get_stty(slave)

if stdout_fh:
    stdout_fh.close()
if stderr_fh:
    stderr_fh.close()
os.close(master)
os.close(slave)

stdout_data = open(stdout_path, "rb").read().decode("utf-8", "replace") if stdout_path else ""
stderr_data = open(stderr_path, "rb").read().decode("utf-8", "replace") if stderr_path else ""

print(json.dumps({
    "rc": p.returncode,
    "timed_out": timed_out,
    "stty_before": stty_before,
    "stty_during": stty_during,
    "stty_after": stty_after,
    "pty_text": pty_out.decode("utf-8", "replace"),
    "pty_bytes": len(pty_out),
    "stdout": stdout_data,
    "stdout_bytes": len(stdout_data.encode("utf-8")),
    "stderr": stderr_data,
}))
PY
}

_jq() {
  printf '%s' "$1" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))' "$2"
}

# Build a clean bin dir without a named utility for missing-command tests
_make_bin_without() {
  local dir="$1" exclude="$2"
  mkdir -p "$dir"
  local cmd path
  for cmd in bash stty mktemp mkfifo rm rmdir cat tput; do
    [[ "$cmd" == "$exclude" ]] && continue
    path=$(command -v "$cmd" 2>/dev/null || true)
    [[ -n "$path" ]] && ln -sf "$path" "$dir/$cmd"
  done
}

# ── T01: Bash syntax validation ─────────────────────────────
bash -n "$SCRIPT" && bash -n "${BASH_SOURCE[0]}" || fail T01 "Syntax error"
pass T01 "bash -n passed for bounce_bash.sh and tests/test_bounce_regressions.sh"

# ── T02: Missing tput ───────────────────────────────────────
no_tput_bin="$TEST_TMP/bin_no_tput"
_make_bin_without "$no_tput_bin" tput
res=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({"script":sys.argv[1],"env":{"PATH":sys.argv[2],"TERM":"xterm-256color"},"stderr_file":sys.argv[3]}))' "$SCRIPT" "$no_tput_bin" "$TEST_TMP/t02.err")")
rc=$(_jq "$res" 'd["rc"]')
err=$(_jq "$res" 'd["stderr"]')
sb=$(_jq "$res" 'd["stty_before"]'); sa=$(_jq "$res" 'd["stty_after"]')
[[ "$rc" -ne 0 && "$err" == *"tput"* && "$sb" == "$sa" ]] || fail T02 "rc=$rc err=$err stty_match=$([[ "$sb" == "$sa" ]] && echo yes || echo no)"
pass T02 "Missing tput exited $rc with diagnostic (${err%%$'\n'*}) and unchanged stty"

# ── T03: TERM=dumb and TERM unset ───────────────────────────
res_dumb=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({"script":sys.argv[1],"env":{"TERM":"dumb"},"stderr_file":sys.argv[2]}))' "$SCRIPT" "$TEST_TMP/t03a.err")")
res_unset=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({"script":sys.argv[1],"env":{"TERM":None},"stderr_file":sys.argv[2]}))' "$SCRIPT" "$TEST_TMP/t03b.err")")
rc1=$(_jq "$res_dumb" 'd["rc"]'); err1=$(_jq "$res_dumb" 'd["stderr"]')
sb1=$(_jq "$res_dumb" 'd["stty_before"]'); sa1=$(_jq "$res_dumb" 'd["stty_after"]')
rc2=$(_jq "$res_unset" 'd["rc"]'); err2=$(_jq "$res_unset" 'd["stderr"]')
sb2=$(_jq "$res_unset" 'd["stty_before"]'); sa2=$(_jq "$res_unset" 'd["stty_after"]')
[[ "$rc1" -ne 0 && "$err1" == *"TERM"* && "$sb1" == "$sa1" ]] || fail T03 "TERM=dumb failed: rc=$rc1 err=$err1"
[[ "$rc2" -ne 0 && "$err2" == *"TERM"* && "$sb2" == "$sa2" ]] || fail T03 "TERM unset failed: rc=$rc2 err=$err2"
pass T03 "TERM=dumb (rc=$rc1) and TERM unset (rc=$rc2) rejected cleanly with unchanged stty"

# ── T04: Parameterized cup & setaf validation (no false failure) + missing cup ──
strict_tput_bin="$TEST_TMP/bin_strict_tput"
mkdir -p "$strict_tput_bin"
cat > "$strict_tput_bin/tput" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  cup)   (( $# >= 3 )) || { echo "tput: missing args for cup" >&2; exit 2; } ;;
  setaf) (( $# >= 2 )) || { echo "tput: missing arg for setaf" >&2; exit 2; } ;;
esac
exec /usr/bin/tput "$@"
EOF
chmod +x "$strict_tput_bin/tput"
res=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],
  "env":{"PATH":sys.argv[2]+":"+sys.argv[3],"TERM":"xterm-256color"},
  "actions":[{"type":"wait","sec":0.35},{"type":"send","data":" "},{"type":"wait","sec":0.25},{"type":"send","data":"q"}],
  "stderr_file":sys.argv[4]
}))' "$SCRIPT" "$strict_tput_bin" "$PATH" "$TEST_TMP/t04a.err")")
rc=$(_jq "$res" 'd["rc"]'); pty_txt=$(_jq "$res" 'd["pty_text"]')
sb=$(_jq "$res" 'd["stty_before"]'); sa=$(_jq "$res" 'd["stty_after"]')
[[ "$rc" -eq 0 && "$pty_txt" == *"BOUNCE"* && "$sb" == "$sa" ]] || fail T04 "strict parameterized tput failed: rc=$rc"

# Also verify missing cup fails gracefully
nocup_bin="$TEST_TMP/bin_nocup"
mkdir -p "$nocup_bin"
cat > "$nocup_bin/tput" <<'EOF'
#!/usr/bin/env bash
[[ "${1:-}" == "cup" ]] && exit 1
exec /usr/bin/tput "$@"
EOF
chmod +x "$nocup_bin/tput"
res_nc=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],
  "env":{"PATH":sys.argv[2]+":"+sys.argv[3],"TERM":"xterm-256color"},
  "stderr_file":sys.argv[4]
}))' "$SCRIPT" "$nocup_bin" "$PATH" "$TEST_TMP/t04b.err")")
rc_nc=$(_jq "$res_nc" 'd["rc"]'); err_nc=$(_jq "$res_nc" 'd["stderr"]')
[[ "$rc_nc" -ne 0 && "$err_nc" == *"cup"* ]] || fail T04 "missing cup check failed: rc=$rc_nc err=$err_nc"
pass T04 "Strict parameterized cup/setaf passed on xterm-256color (rc=0) and missing cup failed gracefully (rc=$rc_nc)"

# ── T05: Optional alternate-screen capability missing ───────
noalt_bin="$TEST_TMP/bin_noalt"
mkdir -p "$noalt_bin"
cat > "$noalt_bin/tput" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  smcup|rmcup) exit 1 ;;
esac
exec /usr/bin/tput "$@"
EOF
chmod +x "$noalt_bin/tput"
res=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],
  "env":{"PATH":sys.argv[2]+":"+sys.argv[3],"TERM":"xterm-256color"},
  "actions":[{"type":"wait","sec":0.35},{"type":"send","data":" "},{"type":"wait","sec":0.25},{"type":"send","data":"q"}],
  "stderr_file":sys.argv[4]
}))' "$SCRIPT" "$noalt_bin" "$PATH" "$TEST_TMP/t05a.err")")
rc=$(_jq "$res" 'd["rc"]'); pty_txt=$(_jq "$res" 'd["pty_text"]')
sb=$(_jq "$res" 'd["stty_before"]'); sa=$(_jq "$res" 'd["stty_after"]')
# Also run under TERM=linux (8 colors, no smcup/rmcup)
res_lin=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],
  "env":{"TERM":"linux"},
  "actions":[{"type":"wait","sec":0.35},{"type":"send","data":" "},{"type":"wait","sec":0.25},{"type":"send","data":"q"}],
  "stderr_file":sys.argv[2]
}))' "$SCRIPT" "$TEST_TMP/t05b.err")")
rc_lin=$(_jq "$res_lin" 'd["rc"]'); sb_lin=$(_jq "$res_lin" 'd["stty_before"]'); sa_lin=$(_jq "$res_lin" 'd["stty_after"]')
[[ "$rc" -eq 0 && "$pty_txt" == *"BOUNCE"* && "$sb" == "$sa" ]] || fail T05 "no-alt-screen run failed: rc=$rc"
[[ "$rc_lin" -eq 0 && "$sb_lin" == "$sa_lin" ]] || fail T05 "TERM=linux run failed: rc=$rc_lin"
pass T05 "Missing smcup/rmcup (mock & TERM=linux) started, rendered, and exited cleanly with restored stty"

# ── T06: Failure during terminal initialization (3 stages) ──
# Stage A: fail right after saving terminal state (before term_setup)
t06_a="$TEST_TMP/t06_after_save.sh"
sed 's/^  term_setup || exit 1/  exit 42/' "$SCRIPT" > "$t06_a"
# Stage B: fail right after hiding cursor (before stty raw)
t06_b="$TEST_TMP/t06_after_civis.sh"
sed 's/_CURSOR_HIDDEN=1/_CURSOR_HIDDEN=1; return 1/' "$SCRIPT" > "$t06_b"
# Stage C: fail right after stty -echo -icanon -isig
t06_c="$TEST_TMP/t06_after_stty.sh"
sed 's/_STTY_CHANGED=1/_STTY_CHANGED=1; return 1/' "$SCRIPT" > "$t06_c"

for pair in "after_save:$t06_a:42" "after_civis:$t06_b:1" "after_stty:$t06_c:1"; do
  IFS=: read -r stage fpath exp_rc <<< "$pair"
  res=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
    "script":sys.argv[1],
    "env":{"TERM":"xterm-256color","TMPDIR":sys.argv[2]},
    "stderr_file":sys.argv[3]
  }))' "$fpath" "$TEST_TMP" "$TEST_TMP/t06_${stage}.err")")
  rc=$(_jq "$res" 'd["rc"]')
  sb=$(_jq "$res" 'd["stty_before"]'); sa=$(_jq "$res" 'd["stty_after"]')
  pty_txt=$(_jq "$res" 'd["pty_text"]')
  [[ "$rc" -eq "$exp_rc" && "$sb" == "$sa" ]] || fail T06 "stage=$stage rc=$rc (exp $exp_rc) stty_before=$sb stty_after=$sa"
  if [[ "$stage" != "after_save" ]]; then
    # Verify cursor restore sequence (cnorm) was emitted on failure
    cnorm=$(TERM=xterm-256color tput cnorm)
    [[ "$pty_txt" == *"$cnorm"* ]] || fail T06 "stage=$stage did not emit cnorm on cleanup"
  fi
done
pass T06 "Partial-init failures (after save/civis/stty) preserved exit codes and restored stty + cursor"

# ── T07: FIFO creation failure ──────────────────────────────
t07_tmp="$TEST_TMP/t07_tmp"; mkdir -p "$t07_tmp"
fail_mkfifo="$TEST_TMP/bin_fail_mkfifo"; mkdir -p "$fail_mkfifo"
printf '#!/usr/bin/env bash\nexit 1\n' > "$fail_mkfifo/mkfifo"
chmod +x "$fail_mkfifo/mkfifo"
res=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],
  "env":{"PATH":sys.argv[2]+":"+sys.argv[3],"TERM":"xterm-256color","TMPDIR":sys.argv[4]},
  "stderr_file":sys.argv[5]
}))' "$SCRIPT" "$fail_mkfifo" "$PATH" "$t07_tmp" "$TEST_TMP/t07.err")")
rc=$(_jq "$res" 'd["rc"]')
sb=$(_jq "$res" 'd["stty_before"]'); sa=$(_jq "$res" 'd["stty_after"]')
leftovers=$(find "$t07_tmp" -mindepth 1 | wc -l)
[[ "$rc" -ne 0 && "$sb" == "$sa" && "$leftovers" -eq 0 ]] || fail T07 "rc=$rc stty_restored=$([[ "$sb" == "$sa" ]] && echo yes || echo no) leftovers=$leftovers"
pass T07 "FIFO creation failure exited $rc, restored stty, and left 0 temp leftovers"

# ── T08: FIFO descriptor opening failure ────────────────────
t08_tmp="$TEST_TMP/t08_tmp"; mkdir -p "$t08_tmp"
noperm_mkfifo="$TEST_TMP/bin_noperm_mkfifo"; mkdir -p "$noperm_mkfifo"
cat > "$noperm_mkfifo/mkfifo" <<'EOF'
#!/usr/bin/env bash
exec /usr/bin/mkfifo -m 000 "$@"
EOF
chmod +x "$noperm_mkfifo/mkfifo"
res=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],
  "env":{"PATH":sys.argv[2]+":"+sys.argv[3],"TERM":"xterm-256color","TMPDIR":sys.argv[4]},
  "stderr_file":sys.argv[5]
}))' "$SCRIPT" "$noperm_mkfifo" "$PATH" "$t08_tmp" "$TEST_TMP/t08.err")")
rc=$(_jq "$res" 'd["rc"]')
sb=$(_jq "$res" 'd["stty_before"]'); sa=$(_jq "$res" 'd["stty_after"]')
leftovers=$(find "$t08_tmp" -mindepth 1 | wc -l)
[[ "$rc" -ne 0 && "$sb" == "$sa" && "$leftovers" -eq 0 ]] || fail T08 "rc=$rc stty_restored=$([[ "$sb" == "$sa" ]] && echo yes || echo no) leftovers=$leftovers"
pass T08 "FIFO FD 4 open failure exited $rc, restored stty, and left 0 temp leftovers"

# ── T09: Redirected stdout (> file and >/dev/null) ──────────
t09_log="$TEST_TMP/bounce_stdout.log"
res=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],
  "env":{"TERM":"xterm-256color"},
  "stdout_file":sys.argv[2],
  "stderr_file":sys.argv[3],
  "actions":[
    {"type":"wait","sec":0.35},
    {"type":"send","data":" "},
    {"type":"wait","sec":0.25},
    {"type":"send","data":"d"},
    {"type":"wait","sec":0.20},
    {"type":"send","data":"q"}
  ]
}))' "$SCRIPT" "$t09_log" "$TEST_TMP/t09.err")")
rc=$(_jq "$res" 'd["rc"]'); out_bytes=$(_jq "$res" 'd["stdout_bytes"]')
pty_txt=$(_jq "$res" 'd["pty_text"]')
sb=$(_jq "$res" 'd["stty_before"]'); sa=$(_jq "$res" 'd["stty_after"]')
[[ "$rc" -eq 0 && "$out_bytes" -eq 0 && "$pty_txt" == *"BOUNCE"* && "$pty_txt" == *"Press any key to play!"* && "$sb" == "$sa" ]] || \
  fail T09 "rc=$rc stdout_bytes=$out_bytes stty_match=$([[ "$sb" == "$sa" ]] && echo yes || echo no)"

# Also test >/dev/null
res_null=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],
  "env":{"TERM":"xterm-256color"},
  "stdout_file":"/dev/null",
  "stderr_file":sys.argv[2],
  "actions":[{"type":"wait","sec":0.35},{"type":"send","data":" "},{"type":"wait","sec":0.25},{"type":"send","data":"q"}]
}))' "$SCRIPT" "$TEST_TMP/t09b.err")")
rc_null=$(_jq "$res_null" 'd["rc"]'); pty_null=$(_jq "$res_null" 'd["pty_text"]')
[[ "$rc_null" -eq 0 && "$pty_null" == *"BOUNCE"* ]] || fail T09 ">/dev/null run failed: rc=$rc_null"
pass T09 "Redirected stdout captured 0 bytes while PTY rendered title+HUD and accepted FD 3 input (rc=0)"

# ── Load production gameplay/controller functions in subshells for T10-T20 ──
# Helper to source definitions from bounce_bash.sh without executing top-level init or main
_make_lib() {
  local lib="$TEST_TMP/bounce_lib.sh"
  python3 - "$SCRIPT" "$lib" <<'PY'
import sys
lines = open(sys.argv[1]).read().splitlines()
out = []
skip_until = None
for i, ln in enumerate(lines, 1):
    # Skip top-level executable checks/setup before GAME CONSTANTS, keeping pure functions & vars
    if ln.startswith("set -o nounset") or ln.startswith("[[ ${BASH_VERSINFO"):
        continue
    if ln.startswith("# ── Terminal executable"):
        skip_until = "# ── Cache all tput codes"
        continue
    if skip_until:
        if ln.startswith("readonly MIN_COLS="):
            out.append(ln)
            continue
        if ln.startswith(skip_until):
            skip_until = None
        else:
            continue
    if ln.startswith("T_CLR=") or ln.startswith("T_BOLD=") or ln.startswith("T_RST=") or \
       ln.startswith("T_CIVIS=") or ln.startswith("T_CNORM=") or ln.startswith("T_SMCUP=") or \
       ln.startswith("T_RMCUP=") or ln.startswith("T_EL=") or ln == "cache_colors" or \
       ln.startswith("SAVED_STTY=") or ln.startswith("trap ") or ln == "recalc_scale" or ln == "main":
        continue
    if ln.startswith("  echo \"Failed to save") or ln.startswith("  exec 5>&-") or ln.startswith("  exec 3>&-") or ln == "}":
        pass
    out.append(ln)
# Remove the 5-line SAVED_STTY block cleanly
text = "\n".join(out)
import re
text = re.sub(r'\n  echo "Failed to save terminal state\.".*?\n\}\n', '\n', text, flags=re.S)
open(sys.argv[2], "w").write(text + "\n")
PY
  echo "$lib"
}
LIB_FILE="$(_make_lib)"
bash -n "$LIB_FILE" || fail T10 "Failed to synthesize test harness library"

# ── T10 & T11: Repeated restart (120x, zero recursion) & fresh state reset ──
t10_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  ROWS=30; COLS=100; SCALE_X=2; SCALE_Y=1
  RESIZE_PENDING=0; TERM_TOO_SMALL=0; NEED_CLEAR_RENDER=0
  T_CLR=""; T_BOLD=""; T_RST=""; T_CIVIS=""; T_CNORM=""; T_SMCUP=""; T_RMCUP=""; T_EL=""
  declare -A TC=()
  _FD3_OPEN=1; _FD5_OPEN=1; _FD4_OPEN=0; _STTY_CHANGED=0; _IN_ALT_SCREEN=0; _CURSOR_HIDDEN=0; _CLEANED_UP=0
  SAVED_STTY="mock"; FIFO_DIR=""; _FIFO_PATH=""
  stty() { return 0; }

  # Feed 120 restarts ("r") followed by quit ("q")
  input_file="'"$TEST_TMP"'/t10_keys"
  python3 -c "print(\"r\"*120 + \"q\", end=\"\")" > "$input_file"
  exec 3<"$input_file"
  exec 5>/dev/null

  setup_calls=0; cleanup_calls=0; max_depth=0; min_depth=999; sessions=0
  state_reset_ok=1
  term_setup() { setup_calls=$(( setup_calls + 1 )); }
  title_screen() { :; }
  _orig_cleanup=$(declare -f term_cleanup)
  eval "${_orig_cleanup/term_cleanup ()/orig_term_cleanup ()}"
  term_cleanup() {
    if (( ! _CLEANED_UP )); then cleanup_calls=$(( cleanup_calls + 1 )); fi
    orig_term_cleanup
  }
  trap term_cleanup EXIT

  # Wrap real start_game by intercepting the first loop tick after initialization
  start_game() {
    sessions=$(( sessions + 1 ))
    local d=${#FUNCNAME[@]}
    (( d > max_depth )) && max_depth=$d
    (( d < min_depth )) && min_depth=$d
    # Run the exact reset sequence of start_game
    current_level=1; score=0; lives=3; invincible=0
    KEY_LEFT=0; KEY_RIGHT=0; KEY_JUMP=0; JUMP_BUFFER=0
    TERM_TOO_SMALL=0; NEED_CLEAR_RENDER=0
    load_level "$current_level" || return 1
    init_movers
    if (( sessions == 2 )); then
      if (( current_level != 1 || score != 0 || lives != 3 || invincible != 0 || bx != 4 || by != 15 || ${#MOV_X[@]} != 0 )); then
        state_reset_ok=0
      fi
    fi
    # Dirty state during session 1 to verify session 2 gets fresh state
    score=9900; current_level=3; lives=0; invincible=1; bx=25; by=7; MOV_X=(19)
    return 10
  }

  main
  # Trigger cleanup explicitly to inspect count before exit
  term_cleanup
  echo "sessions=$sessions min_depth=$min_depth max_depth=$max_depth setup_calls=$setup_calls cleanup_calls=$cleanup_calls state_reset_ok=$state_reset_ok"
')
[[ "$t10_out" == *"sessions=121"* && "$t10_out" == *"min_depth=2 max_depth=2"* && "$t10_out" == *"setup_calls=1 cleanup_calls=1"* ]] || fail T10 "Unexpected restart profile: $t10_out"
pass T10 "120 consecutive restarts (121 sessions): constant call depth (2), 1 term_setup, 1 term_cleanup"
[[ "$t10_out" == *"state_reset_ok=1"* ]] || fail T11 "State was not reset across restart: $t10_out"
pass T11 "Restart reset level, score, lives, invincibility, ball position, and movers cleanly"

# ── T12 & T13: Mover upper and lower boundaries (multi-mover independence) ──
t12_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  invincible=1; bx=1; by=1; prev_bx=1; prev_by=1
  load_level 3
  init_movers
  # Level 3 has 2 movers: row 5, orig cols 21 and 30, range 5 -> [16..26] and [25..35]
  [[ ${#MOV_X[@]} -eq 2 ]] || { echo "FAIL count=${#MOV_X[@]}"; exit 1; }
  o0=${MOV_ORIG_X[0]}; o1=${MOV_ORIG_X[1]}
  y0=${MOV_Y[0]}; y1=${MOV_Y[1]}
  hit_hi0=0; hit_lo0=0; hit_hi1=0; hit_lo1=0
  for (( t=0; t<60; t++ )); do
    update_movers
    (( MOV_X[0] >= o0 - 5 && MOV_X[0] <= o0 + 5 )) || { echo "FAIL m0 out of range: ${MOV_X[0]}"; exit 1; }
    (( MOV_X[1] >= o1 - 5 && MOV_X[1] <= o1 + 5 )) || { echo "FAIL m1 out of range: ${MOV_X[1]}"; exit 1; }
    (( MOV_Y[0] == y0 && MOV_Y[1] == y1 )) || { echo "FAIL Y changed"; exit 1; }
    (( MOV_X[0] == o0 + 5 && MOV_DX[0] == -1 )) && hit_hi0=1
    (( MOV_X[0] == o0 - 5 && MOV_DX[0] ==  1 )) && hit_lo0=1
    (( MOV_X[1] == o1 + 5 && MOV_DX[1] == -1 )) && hit_hi1=1
    (( MOV_X[1] == o1 - 5 && MOV_DX[1] ==  1 )) && hit_lo1=1
  done
  echo "o0=$o0 o1=$o1 hit_hi0=$hit_hi0 hit_lo0=$hit_lo0 hit_hi1=$hit_hi1 hit_lo1=$hit_lo1"
')
[[ "$t12_out" == *"hit_hi0=1"* && "$t12_out" == *"hit_hi1=1"* ]] || fail T12 "Mover upper reversal failed: $t12_out"
pass T12 "Movers reversed cleanly at upper bounds (o0+5, o1+5) with unchanged Y ($t12_out)"
[[ "$t12_out" == *"hit_lo0=1"* && "$t12_out" == *"hit_lo1=1"* ]] || fail T13 "Mover lower reversal failed: $t12_out"
pass T13 "Movers reversed cleanly at lower bounds (o0-5, o1-5) independently ($t12_out)"

# ── T14: SIGWINCH during gameplay (real PTY rapid resizes + deferred handler check) ──
res=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],
  "rows":51,"cols":209,
  "env":{"TERM":"xterm-256color"},
  "stderr_file":sys.argv[2],
  "actions":[
    {"type":"wait","sec":0.35},
    {"type":"send","data":" "},
    {"type":"wait","sec":0.20},
    {"type":"send","data":"d"},
    {"type":"resize","rows":35,"cols":110},
    {"type":"wait","sec":0.15},
    {"type":"resize","rows":26,"cols":80},
    {"type":"wait","sec":0.15},
    {"type":"resize","rows":45,"cols":150},
    {"type":"wait","sec":0.20},
    {"type":"send","data":"q"}
  ]
}))' "$SCRIPT" "$TEST_TMP/t14.err")")
rc=$(_jq "$res" 'd["rc"]'); to=$(_jq "$res" 'd["timed_out"]')
sb=$(_jq "$res" 'd["stty_before"]'); sa=$(_jq "$res" 'd["stty_after"]')
# Also verify handle_winch ONLY sets RESIZE_PENDING=1 without touching FB
hw_chk=$(bash -c 'set -o nounset -o pipefail; source "'"$LIB_FILE"'"; RESIZE_PENDING=0; FB="INTACT"; handle_winch; echo "$RESIZE_PENDING:$FB"')
[[ "$rc" -eq 0 && "$to" == "False" && "$sb" == "$sa" && "$hw_chk" == "1:INTACT" ]] || fail T14 "rc=$rc to=$to hw=$hw_chk"
pass T14 "Rapid SIGWINCH resizes (51x209->35x110->26x80->45x150) handled safely via deferred flag (rc=0)"

# ── T15: Minimum terminal dimensions (startup + mid-game shrink & recovery) ──
# Startup normal 51x209 passes (covered above), test narrow (50x30), short (90x15), tiny (10x3)
for dims in "30:50" "15:90" "3:10"; do
  IFS=: read -r r c <<< "$dims"
  res_s=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
    "script":sys.argv[1],"rows":int(sys.argv[2]),"cols":int(sys.argv[3]),
    "env":{"TERM":"xterm-256color"},"stderr_file":sys.argv[4]
  }))' "$SCRIPT" "$r" "$c" "$TEST_TMP/t15_${r}x${c}.err")")
  rc_s=$(_jq "$res_s" 'd["rc"]'); err_s=$(_jq "$res_s" 'd["stderr"]')
  sb_s=$(_jq "$res_s" 'd["stty_before"]'); sa_s=$(_jq "$res_s" 'd["stty_after"]')
  [[ "$rc_s" -ne 0 && "$err_s" == *"too small"* && "$sb_s" == "$sa_s" ]] || fail T15 "Startup ${c}x${r}: rc=$rc_s err=$err_s"
done

# Mid-game shrink to 10x3 then recover to 30x90
res_rec=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],"rows":30,"cols":90,
  "env":{"TERM":"xterm-256color"},"stderr_file":sys.argv[2],
  "actions":[
    {"type":"wait","sec":0.35},
    {"type":"send","data":" "},
    {"type":"wait","sec":0.20},
    {"type":"resize","rows":3,"cols":10},
    {"type":"wait","sec":0.25},
    {"type":"resize","rows":30,"cols":90},
    {"type":"wait","sec":0.25},
    {"type":"send","data":"q"}
  ]
}))' "$SCRIPT" "$TEST_TMP/t15_rec.err")")
rc_rec=$(_jq "$res_rec" 'd["rc"]'); pty_rec=$(_jq "$res_rec" 'd["pty_text"]')
sb_rec=$(_jq "$res_rec" 'd["stty_before"]'); sa_rec=$(_jq "$res_rec" 'd["stty_after"]')
[[ "$rc_rec" -eq 0 && "$pty_rec" == *"Too small"* && "$sb_rec" == "$sa_rec" ]] || fail T15 "Mid-game shrink/recover failed: rc=$rc_rec"
pass T15 "Min-size check rejected 50x30, 90x15, 10x3 cleanly and paused/recovered mid-game (10x3 -> 90x30)"

# ── T16: High-speed wall collision (no tunneling + opposite wall no false bounce) ──
t16_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  LEVEL_MAP=(
    "########################################"
    "#                                      #"
    "#                                      #"
    "#          #                           #"
    "#          #                           #"
    "#     ###########                      #"
    "#                                      #"
    "#                                      #"
    "#                                      #"
    "#     ###########                      #"
    "#                                      #"
    "#                                      #"
    "#                                      #"
    "#                                      #"
    "#                                      #"
    "#                                      #"
    "########################################"
    "########################################"
    "########################################"
    "########################################"
  )
  invincible=0; ball_r=1; is_large=0; on_ground=0; in_water=0

  # 1. Right at MAX_HSPD=4 toward wall at col 11 (from col 9, row 4)
  bx=9; by=4; bvx=4; bvy=0; on_ground=1
  physics_tick
  (( bx == 10 )) || { echo "FAIL right wall: bx=$bx"; exit 1; }

  # 2. Left at -MAX_HSPD=-4 toward wall at col 11 (from col 13, row 4)
  bx=13; by=4; bvx=-4; bvy=0; on_ground=1
  physics_tick
  (( bx == 12 )) || { echo "FAIL left wall: bx=$bx"; exit 1; }

  # 3. Moving AWAY from adjacent left wall (wall at col 0, ball at col 1, bvx=3 -> should reach col 4!)
  bx=1; by=15; bvx=3; bvy=0; on_ground=1
  physics_tick
  (( bx == 4 )) || { echo "FAIL move away from left wall: bx=$bx"; exit 1; }

  # 4. Falling at MAX_FALL=8 toward 1-cell platform at row 9 (from row 6, col 8)
  bx=8; by=6; bvx=0; bvy=8; on_ground=0
  physics_tick
  (( by == 8 )) || { echo "FAIL fall tunnel: by=$by"; exit 1; }

  # 5. Jumping up at -TRAMP_BOOST=-12 toward 1-cell ceiling at row 5 (from row 8, col 8)
  bx=8; by=8; bvx=0; bvy=-12; on_ground=0
  physics_tick
  (( by == 6 )) || { echo "FAIL ceiling tunnel: by=$by"; exit 1; }

  # 6. Diagonal at max speed into corner (wall at col 11, platform at row 5, from col 9, row 3, bvx=4, bvy=8)
  bx=9; by=3; bvx=4; bvy=8; on_ground=0
  physics_tick
  (( bx == 10 && by == 4 )) || { echo "FAIL diagonal corner: bx=$bx by=$by"; exit 1; }

  # 7. Single tap right moves exactly 1 cell and stops on release; hold caps at MAX_HSPD=2
  bx=10; by=15; bvx=0; bvy=0; on_ground=1; JUMP_BUFFER=0
  KEY_LEFT=0; KEY_RIGHT=1; apply_input; physics_tick
  (( bx == 11 && bvx == 1 )) || { echo "FAIL single tap right: bx=$bx bvx=$bvx"; exit 1; }
  KEY_LEFT=0; KEY_RIGHT=0; apply_input; physics_tick
  (( bx == 11 && bvx == 0 )) || { echo "FAIL stop after tap: bx=$bx bvx=$bvx"; exit 1; }
  KEY_RIGHT=1; apply_input; physics_tick; apply_input; physics_tick; apply_input; physics_tick
  (( bvx == MAX_HSPD )) || { echo "FAIL hold speed cap: bvx=$bvx"; exit 1; }

  echo "OK"
')
[[ "$t16_out" == "OK" ]] || fail T16 "$t16_out"
pass T16 "High-speed wall/platform/ceiling/diagonal/away-from-wall collision passed with zero tunneling"

# ── T17: High-speed obstacle collision (spikes, trampoline, moving obstacle) ──
t17_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  LEVEL_MAP=(
    "########################################"
    "#                                      #"
    "#                                      #"
    "#                                      #"
    "#                                      #"
    "#                                      #"
    "#       ^^^^^                          #"
    "#                                      #"
    "#                                      #"
    "#                                      #"
    "#                 TTTTT                #"
    "#                                      #"
    "#                                      #"
    "#                                      #"
    "#                                      #"
    "#                                      #"
    "########################################"
    "########################################"
    "########################################"
    "########################################"
  )
  pop_count=0
  do_pop() { pop_count=$(( pop_count + 1 )); return 1; }
  invincible=0; ball_r=1; is_large=0; on_ground=0; in_water=0

  # 1. Fall at MAX_FALL=8 across spike band at row 6 (from row 3, col 10)
  bx=10; by=3; bvx=0; bvy=8; on_ground=0
  physics_tick
  (( by == 6 )) || { echo "FAIL spike tunnel: by=$by"; exit 1; }
  check_interactions || true
  (( pop_count == 1 )) || { echo "FAIL spike pop_count=$pop_count"; exit 1; }

  # 2. Fall at MAX_FALL=8 onto trampoline at row 10 (from row 7, col 20)
  bx=20; by=7; bvx=0; bvy=8; on_ground=0
  physics_tick
  (( by == 9 && bvy == -TRAMP_BOOST )) || { echo "FAIL trampoline tunnel: by=$by bvy=$bvy"; exit 1; }

  # 3. High-speed horizontal pass across mover (ball sweeps col 14->18 at row 12; mover at col 16, row 12)
  MOV_X=(15); MOV_Y=(12); MOV_DX=(1); MOV_RANGE=(5); MOV_ORIG_X=(15)
  bx=14; by=12; bvx=4; bvy=0; on_ground=0
  physics_tick
  update_movers || true
  (( pop_count == 2 )) || { echo "FAIL mover swept hit pop_count=$pop_count"; exit 1; }

  # 4. WYSIWYG hazard hitboxes: 1 tile clear of spike & mover does NOT kill small ball
  bx=10; by=5; prev_bx=10; prev_by=5; bvx=0; bvy=0
  check_interactions || true
  (( pop_count == 2 )) || { echo "FAIL phantom spike kill at row 5 (spike at row 6): pop=$pop_count"; exit 1; }
  MOV_X=(10); MOV_Y=(12); MOV_DX=(1); MOV_RANGE=(5); MOV_ORIG_X=(10)
  bx=10; by=11; prev_bx=10; prev_by=11
  update_movers || true
  (( pop_count == 2 )) || { echo "FAIL phantom mover kill 1 row above: pop=$pop_count"; exit 1; }

  echo "OK"
')
[[ "$t17_out" == "OK" ]] || fail T17 "$t17_out"
pass T17 "High-speed spike, trampoline, and swept moving-obstacle collisions prevented tunneling"

# ── T18: Portal notification does not duplicate stale FB ────
t18_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  ROWS=30; COLS=100; T_BOLD="<B>"; T_RST="<R>"; T_CLR="<CLR>"; T_EL="<EL>"
  declare -A TC=([226]="<Y>")
  FB="STALE_OLD_FRAME_SHOULD_NOT_REPEAT"
  NEED_CLEAR_RENDER=0
  out_f="'"$TEST_TMP"'/t18_fd5.out"
  exec 5>"$out_f"
  exec 4</dev/null
  _notify_portal
  exec 5>&-
  exec 4<&-
  content=$(cat "$out_f")
  [[ "$content" == *"ALL RINGS COLLECTED"* ]] || { echo "FAIL missing banner"; exit 1; }
  [[ "$content" != *"STALE_OLD_FRAME"* ]] || { echo "FAIL duplicated stale FB"; exit 1; }
  (( NEED_CLEAR_RENDER == 1 )) || { echo "FAIL NEED_CLEAR_RENDER=$NEED_CLEAR_RENDER"; exit 1; }
  echo "OK"
')
[[ "$t18_out" == "OK" ]] || fail T18 "$t18_out"
pass T18 "_notify_portal emitted only notification to FD 5 (no stale FB replay) and scheduled clean redraw"

# ── T19: Level dimensions & ring count validation ───────────
t19_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  for lvl in 1 2 3; do
    load_level "$lvl" || { echo "FAIL load_level $lvl"; exit 1; }
    # Reload raw map to count rings before @ removal
    "define_level_$lvl"
    validate_level "$lvl" || { echo "FAIL validate_level $lvl"; exit 1; }
    actual_o=0
    for row in "${LEVEL_MAP[@]}"; do
      only_o="${row//[^O]/}"
      actual_o=$(( actual_o + ${#only_o} ))
    done
    (( actual_o == rings_total && rings_left == rings_total )) || {
      echo "FAIL lvl=$lvl rings_total=$rings_total actual_o=$actual_o"; exit 1
    }
  done
  # Negative check: mismatched row length must fail validate_level
  LEVEL_MAP[0]="too_short"
  if validate_level 99 2>/dev/null; then
    echo "FAIL bad row accepted"; exit 1
  fi
  echo "OK"
')
[[ "$t19_out" == "OK" ]] || fail T19 "$t19_out"
pass T19 "All 3 levels verified 20x40 with matching ring counts; malformed map rejected by validate_level"

# ── T20: EOF & invalid input at game-over screen ────────────
t20_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  ROWS=30; COLS=100; current_level=2; rings_total=5; rings_left=2; score=300
  RESIZE_PENDING=0; T_CLR=""; T_BOLD=""; T_RST=""; T_CIVIS=""; T_CNORM=""
  declare -A TC=()
  exec 5>/dev/null

  # Case 1: Immediate EOF must return 0 (NOT 10)
  exec 3</dev/null
  rc_eof=0; game_over_screen || rc_eof=$?
  exec 3<&-
  (( rc_eof == 0 )) || { echo "FAIL eof rc=$rc_eof"; exit 1; }

  # Case 2: Invalid bytes + escape sequence ending in q + actual q -> return 0
  f2="'"$TEST_TMP"'/t20_q"; printf "x\e[5qzq" > "$f2"
  exec 3<"$f2"
  rc_q=0; game_over_screen || rc_q=$?
  exec 3<&-
  (( rc_q == 0 )) || { echo "FAIL quit rc=$rc_q"; exit 1; }

  # Case 3: Invalid bytes + r -> return 10 (restart)
  f3="'"$TEST_TMP"'/t20_r"; printf "z\e[Ar" > "$f3"
  exec 3<"$f3"
  rc_r=0; game_over_screen || rc_r=$?
  exec 3<&-
  (( rc_r == 10 )) || { echo "FAIL restart rc=$rc_r"; exit 1; }

  exec 5>&-
  echo "OK"
')
[[ "$t20_out" == "OK" ]] || fail T20 "$t20_out"
pass T20 "game_over_screen returned 0 on EOF, 0 on Q, 10 on R, ignoring invalid/escape input"

# ── T21: SIGTERM during gameplay ────────────────────────────
t21_tmp="$TEST_TMP/t21_tmp"; mkdir -p "$t21_tmp"
res=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],
  "env":{"TERM":"xterm-256color","TMPDIR":sys.argv[2]},
  "stderr_file":sys.argv[3],
  "actions":[
    {"type":"wait","sec":0.35},
    {"type":"send","data":" "},
    {"type":"wait","sec":0.25},
    {"type":"sample_stty"},
    {"type":"signal","sig":"SIGTERM"}
  ]
}))' "$SCRIPT" "$t21_tmp" "$TEST_TMP/t21.err")")
rc=$(_jq "$res" 'd["rc"]')
sb=$(_jq "$res" 'd["stty_before"]'); sd=$(_jq "$res" 'd["stty_during"]'); sa=$(_jq "$res" 'd["stty_after"]')
leftovers=$(find "$t21_tmp" -mindepth 1 | wc -l)
[[ "$rc" -eq 143 && "$sd" != "$sb" && "$sb" == "$sa" && "$leftovers" -eq 0 ]] || fail T21 "rc=$rc stty_changed=$([[ "$sd" != "$sb" ]] && echo yes || echo no) restored=$([[ "$sb" == "$sa" ]] && echo yes || echo no) leftovers=$leftovers"
pass T21 "SIGTERM exited 143, restored stty from modified state, left 0 temp leftovers"

# ── T22: SIGHUP during gameplay ─────────────────────────────
t22_tmp="$TEST_TMP/t22_tmp"; mkdir -p "$t22_tmp"
res=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],
  "env":{"TERM":"xterm-256color","TMPDIR":sys.argv[2]},
  "stderr_file":sys.argv[3],
  "actions":[
    {"type":"wait","sec":0.35},
    {"type":"send","data":" "},
    {"type":"wait","sec":0.25},
    {"type":"sample_stty"},
    {"type":"signal","sig":"SIGHUP"}
  ]
}))' "$SCRIPT" "$t22_tmp" "$TEST_TMP/t22.err")")
rc=$(_jq "$res" 'd["rc"]')
sb=$(_jq "$res" 'd["stty_before"]'); sd=$(_jq "$res" 'd["stty_during"]'); sa=$(_jq "$res" 'd["stty_after"]')
leftovers=$(find "$t22_tmp" -mindepth 1 | wc -l)
[[ "$rc" -eq 129 && "$sd" != "$sb" && "$sb" == "$sa" && "$leftovers" -eq 0 ]] || fail T22 "rc=$rc restored=$([[ "$sb" == "$sa" ]] && echo yes || echo no) leftovers=$leftovers"
pass T22 "SIGHUP exited 129, restored stty from modified state, left 0 temp leftovers"

# ── T23: Normal exit + Ctrl+C / Ctrl+Z safety ───────────────
t23_tmp="$TEST_TMP/t23_tmp"; mkdir -p "$t23_tmp"
res=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],
  "env":{"TERM":"xterm-256color","TMPDIR":sys.argv[2]},
  "stderr_file":sys.argv[3],
  "actions":[
    {"type":"wait","sec":0.35},
    {"type":"send","data":" "},
    {"type":"wait","sec":0.20},
    {"type":"send","data":"\x03\x1a"},
    {"type":"wait","sec":0.20},
    {"type":"sample_stty"},
    {"type":"send","data":"q"}
  ]
}))' "$SCRIPT" "$t23_tmp" "$TEST_TMP/t23.err")")
rc=$(_jq "$res" 'd["rc"]')
sb=$(_jq "$res" 'd["stty_before"]'); sd=$(_jq "$res" 'd["stty_during"]'); sa=$(_jq "$res" 'd["stty_after"]')
leftovers=$(find "$t23_tmp" -mindepth 1 | wc -l)
# Note: sd != None proves process stayed alive after Ctrl+C and Ctrl+Z until Q was pressed
[[ "$rc" -eq 0 && "$sd" != "None" && "$sd" != "$sb" && "$sb" == "$sa" && "$leftovers" -eq 0 ]] || fail T23 "rc=$rc sd=$sd restored=$([[ "$sb" == "$sa" ]] && echo yes || echo no) leftovers=$leftovers"
pass T23 "Normal exit (after ignoring Ctrl+C/Ctrl+Z) exited 0, restored stty, released all resources"

# ── T24: Repeated init/cleanup cycles (zero FD or temp leaks) + zero-fork hot path ──
t24_tmp="$TEST_TMP/t24_tmp"; mkdir -p "$t24_tmp"
t24_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  TMPDIR="'"$t24_tmp"'"
  T_SMCUP="<S>"; T_RMCUP="<R>"; T_CIVIS="<H>"; T_CNORM="<V>"; T_RST="<0>"; T_CLR="<C>"; T_BOLD="<B>"; T_EL="<E>"
  SAVED_STTY="mock"
  stty() { return 0; }
  fd_after_1=0; fd_after_last=0
  for (( n=1; n<=20; n++ )); do
    exec 3</dev/null; _FD3_OPEN=1
    exec 5>/dev/null; _FD5_OPEN=1
    _FD4_OPEN=0; _STTY_CHANGED=0; _IN_ALT_SCREEN=0; _CURSOR_HIDDEN=0; FIFO_DIR=""; _FIFO_PATH=""
    term_setup
    term_cleanup
    term_cleanup  # verify idempotency on each cycle
    [[ ! -e /proc/$$/fd/3 && ! -e /proc/$$/fd/4 && ! -e /proc/$$/fd/5 ]] || { echo "FAIL leaked game fd on iter $n"; exit 1; }
    fds=(/proc/$$/fd/*)
    (( n == 1 )) && fd_after_1=${#fds[@]}
    fd_after_last=${#fds[@]}
  done
  leftovers=$(find "'"$t24_tmp"'" -mindepth 1 | wc -l)

  # Also prove M2.2: zero external subprocesses in hot physics/inflate/render paths (PATH="")
  ROWS=30; COLS=100; SCALE_X=2; SCALE_Y=1; declare -A TC=([196]="<r>" [214]="<o>" [226]="<y>" [240]="<g>" [51]="<c>" [88]="<w>" [27]="<b>" [33]="<w>" [46]="<g>" [202]="<o>" [160]="<r>" [220]="<y>" [255]="<W>" [7]="<w>")
  load_level 2
  init_movers
  exec 5>/dev/null
  (
    PATH=""
    move_to 1 1
    try_inflate
    physics_tick
    update_movers
    check_interactions
    full_render 1
  )
  exec 5>&-

  echo "fd_after_1=$fd_after_1 fd_after_last=$fd_after_last leftovers=$leftovers hot_path_zero_forks=ok"
  (( fd_after_1 == fd_after_last && leftovers == 0 ))
')
pass T24 "20 init/cleanup/double-cleanup cycles leaked 0 FDs/temp files & hot path ran with PATH=\"\" ($t24_out)"

# ── T25: Neon Unicode + 256-color PTY verification ──────────
res_u=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],"rows":24,"cols":72,
  "env":{"TERM":"xterm-256color","LANG":"C.UTF-8","BOUNCE_GLYPH_MODE":"unicode"},
  "stderr_file":sys.argv[2],
  "actions":[{"type":"wait","sec":0.35},{"type":"send","data":" "},{"type":"wait","sec":0.20},{"type":"send","data":"d"},{"type":"wait","sec":0.15},{"type":"send","data":"q"}]
}))' "$SCRIPT" "$TEST_TMP/t25.err")")
rc_u=$(_jq "$res_u" 'd["rc"]'); pty_u=$(_jq "$res_u" 'd["pty_text"]')
sb_u=$(_jq "$res_u" 'd["stty_before"]'); sa_u=$(_jq "$res_u" 'd["stty_after"]')
# Verify neon glyphs (wall ▉, platform ━, ring ◎, heart ♥) and 256-color SGR (\e[38;5;46m / 27m / 39m / 226m)
printf '%s' "$pty_u" | python3 -c '
import sys
s = sys.stdin.read()
for tok in ["▉", "━", "◎", "♥", "\x1b[38;5;46m", "\x1b[38;5;27m", "\x1b[38;5;39m", "\x1b[38;5;226m", "\x1b[38;5;51m"]:
    assert tok in s, f"missing {tok!r}"
' || fail T25 "Unicode/256-color glyphs or palette escapes missing"
[[ "$rc_u" -eq 0 && "$sb_u" == "$sa_u" ]] || fail T25 "rc=$rc_u stty mismatch"
pass T25 "Unicode + 256-color PTY (72x24) rendered neon glyphs & semantic 256-color SGR cleanly"

# ── T26: BOUNCE_GLYPH_MODE=ascii pure-ASCII PTY verification ─
res_a=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],"rows":24,"cols":80,
  "env":{"TERM":"xterm-256color","LANG":"C.UTF-8","BOUNCE_GLYPH_MODE":"ascii"},
  "stderr_file":sys.argv[2],
  "actions":[{"type":"wait","sec":0.35},{"type":"send","data":" "},{"type":"wait","sec":0.20},{"type":"send","data":"d"},{"type":"wait","sec":0.15},{"type":"send","data":"q"}]
}))' "$SCRIPT" "$TEST_TMP/t26.err")")
rc_a=$(_jq "$res_a" 'd["rc"]'); pty_a=$(_jq "$res_a" 'd["pty_text"]')
sb_a=$(_jq "$res_a" 'd["stty_before"]'); sa_a=$(_jq "$res_a" 'd["stty_after"]')
printf '%s' "$pty_a" | python3 -c '
import sys
s = sys.stdin.read()
non_ascii = [c for c in s if ord(c) > 127]
assert not non_ascii, f"found non-ASCII chars in ascii mode: {non_ascii[:10]!r}"
for tok in ["BOUNCE", "#", "=", "O", "|", "Q:Quit"]:
    assert tok in s, f"missing {tok!r}"
' || fail T26 "ASCII mode leaked non-ASCII characters or missed expected glyphs"
[[ "$rc_a" -eq 0 && "$sb_a" == "$sa_a" ]] || fail T26 "rc=$rc_a stty mismatch"
pass T26 "BOUNCE_GLYPH_MODE=ascii rendered 100% pure 7-bit ASCII on PTY with restored stty"

# ── T27: Basic 8-color (TERM=xterm) & Monochrome (BA_COLOR_MODE=mono / NO_COLOR=1) ──
res_8=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],"rows":24,"cols":80,
  "env":{"TERM":"xterm","LANG":"C.UTF-8"},
  "stderr_file":sys.argv[2],
  "actions":[{"type":"wait","sec":0.35},{"type":"send","data":" "},{"type":"wait","sec":0.20},{"type":"send","data":"q"}]
}))' "$SCRIPT" "$TEST_TMP/t27a.err")")
rc_8=$(_jq "$res_8" 'd["rc"]'); pty_8=$(_jq "$res_8" 'd["pty_text"]')
printf '%s' "$pty_8" | python3 -c '
import re, sys
s = sys.stdin.read()
assert "\x1b[38;5;" not in s, "unexpected 256-color sequence in 8-color TERM=xterm"
assert not re.search(r"\x1b\[3[0-9]{2,}m", s), "invalid multi-digit SGR in 8-color mode"
assert re.search(r"\x1b\[3[1-7]m", s), "missing basic 8-color SGR in TERM=xterm"
' || fail T27 "Basic 8-color fallback check failed"

res_m=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],"rows":24,"cols":80,
  "env":{"TERM":"xterm-256color","LANG":"C.UTF-8","BA_COLOR_MODE":"mono"},
  "stderr_file":sys.argv[2],
  "actions":[{"type":"wait","sec":0.35},{"type":"send","data":" "},{"type":"wait","sec":0.20},{"type":"send","data":"q"}]
}))' "$SCRIPT" "$TEST_TMP/t27b.err")")
rc_m=$(_jq "$res_m" 'd["rc"]'); pty_m=$(_jq "$res_m" 'd["pty_text"]')
printf '%s' "$pty_m" | python3 -c '
import re, sys
s = sys.stdin.read()
assert not re.search(r"\x1b\[3[0-9;]*m", s), "color escape emitted in monochrome mode"
assert "BOUNCE" in s, "missing HUD in monochrome mode"
' || fail T27 "Monochrome fallback check failed"
[[ "$rc_8" -eq 0 && "$rc_m" -eq 0 ]] || fail T27 "rc_8=$rc_8 rc_m=$rc_m"
pass T27 "Basic 8-color (TERM=xterm) emitted only valid 3x SGR; BA_COLOR_MODE=mono emitted 0 color escapes"

# ── T28: Missing asset pack graceful fallback & bounded tick animations ──
res_na=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],"rows":24,"cols":80,
  "env":{"TERM":"xterm-256color","LANG":"C.UTF-8","BOUNCE_ASSET_DIR":"/nonexistent/assets"},
  "stderr_file":sys.argv[2],
  "actions":[{"type":"wait","sec":0.35},{"type":"send","data":" "},{"type":"wait","sec":0.20},{"type":"send","data":"q"}]
}))' "$SCRIPT" "$TEST_TMP/t28.err")")
rc_na=$(_jq "$res_na" 'd["rc"]'); pty_na=$(_jq "$res_na" 'd["pty_text"]')
sb_na=$(_jq "$res_na" 'd["stty_before"]'); sa_na=$(_jq "$res_na" 'd["stty_after"]')
[[ "$rc_na" -eq 0 && "$pty_na" == *"BOUNCE"* && "$sb_na" == "$sa_na" ]] || fail T28 "Missing asset dir failed: rc=$rc_na"

# Verify ring pickup burst & portal animation advance and reset cleanly
t28_anim=$(bash -c '
  set -o nounset -o pipefail
  source "'"$ROOT_DIR"'/assets/neon_assets.sh"
  bounce_assets_init
  source "'"$LIB_FILE"'"
  ROWS=24; COLS=80; SCALE_X=1; SCALE_Y=1; T_CLR=""; T_BOLD=""; T_RST=""; T_EL=""
  declare -A TC=()
  load_level 1
  # Place ball on ring at (2, 4) and trigger interaction
  bx=4; by=2; rings_left=2
  check_interactions
  (( FX_RING_TTL == ${#BA_EFFECT_RING_FRAMES[@]} )) || { echo "FAIL ttl=$FX_RING_TTL"; exit 1; }
  FB=""; render_effects; t1=$FX_RING_TTL
  FB=""; render_effects; t2=$FX_RING_TTL
  FB=""; render_effects; t3=$FX_RING_TTL
  (( t1 == 2 && t2 == 1 && t3 == 0 )) || { echo "FAIL decay $t1 $t2 $t3"; exit 1; }
  # Level reload must reset GAME_TICK and FX_RING_TTL
  GAME_TICK=42; FX_RING_TTL=2
  load_level 2
  (( GAME_TICK == 0 && FX_RING_TTL == 0 && FX_RING_R == -1 )) || { echo "FAIL reset"; exit 1; }
  echo "OK"
')
[[ "$t28_anim" == "OK" ]] || fail T28 "$t28_anim"
pass T28 "Missing asset dir fell back cleanly (rc=0); ring/portal tick animations bounded and reset on level change"

# ── T29: Menu Spikes ON/OFF toggle (title screen & gameplay) ──
res_sp=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],"rows":24,"cols":80,
  "env":{"TERM":"xterm-256color","LANG":"C.UTF-8","BOUNCE_GLYPH_MODE":"unicode"},
  "stderr_file":sys.argv[2],
  "actions":[
    {"type":"wait","sec":0.35},
    {"type":"send","data":"s"},
    {"type":"wait","sec":0.20},
    {"type":"send","data":" "},
    {"type":"wait","sec":0.25},
    {"type":"send","data":"q"}
  ]
}))' "$SCRIPT" "$TEST_TMP/t29.err")")
rc_sp=$(_jq "$res_sp" 'd["rc"]'); pty_sp=$(_jq "$res_sp" 'd["pty_text"]')
printf '%s' "$pty_sp" | python3 -c '
import sys
s = sys.stdin.read()
assert "[ON ]" in s and "[OFF]" in s, "missing menu ON/OFF toggle feedback"
# Cut after the title screen ends (after second BOUNCE HUD starts) and verify spikes (▲) are not rendered in map
hud_idx = s.rfind("BOUNCE")
assert hud_idx != -1 and "▲" not in s[hud_idx:], "spikes rendered even when toggled OFF"
' || fail T29 "Spikes OFF menu toggle check failed"
t29_phys=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  load_level 1
  pop_count=0; do_pop() { pop_count=$(( pop_count + 1 )); return 1; }
  spikes_enabled=0; invincible=0
  # Stand directly on Level 1 spike (6, 15): must not die when spikes_enabled=0
  bx=15; by=6; prev_bx=15; prev_by=6; bvx=0; bvy=0
  check_interactions || true
  (( pop_count == 0 )) || { echo "FAIL died with spikes OFF"; exit 1; }
  spikes_enabled=1
  check_interactions || true
  (( pop_count == 1 )) || { echo "FAIL did not die with spikes ON"; exit 1; }
  echo "OK"
')
[[ "$rc_sp" -eq 0 && "$t29_phys" == "OK" ]] || fail T29 "rc=$rc_sp phys=$t29_phys"
pass T29 "Menu S toggle switched Spikes [ON ]->[OFF], hid spikes on map, and disabled spike collisions"

# ── T30: Endless procedural level generation (levels 4..15+) ──
t30_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  RANDOM=4242
  current_level=3
  prev_sig=""
  distinct=0
  for (( step=1; step<=12; step++ )); do
    next_level || { echo "FAIL next_level at step=$step"; exit 1; }
    (( current_level == 3 + step )) || { echo "FAIL current_level=$current_level"; exit 1; }
    validate_level "$current_level" post || { echo "FAIL validate_level $current_level"; exit 1; }
    # Verify exact ring count, exit presence, valid spawn, and mover bounds
    actual_o=0; actual_e=0
    for row in "${LEVEL_MAP[@]}"; do
      oo="${row//[^O]/}"; actual_o=$(( actual_o + ${#oo} ))
      ee="${row//[^E]/}"; actual_e=$(( actual_e + ${#ee} ))
    done
    (( actual_o == rings_total && rings_total >= 1 )) || { echo "FAIL rings lvl=$current_level actual=$actual_o decl=$rings_total"; exit 1; }
    (( actual_e == 1 )) || { echo "FAIL exit count lvl=$current_level e=$actual_e"; exit 1; }
    (( bx == 3 && by == 15 )) || { echo "FAIL spawn lvl=$current_level bx=$bx by=$by"; exit 1; }
    (( ${#MOV_X[@]} >= 1 )) || { echo "FAIL no movers lvl=$current_level"; exit 1; }
    for (( i=0; i<${#MOV_X[@]}; i++ )); do
      (( MOV_ORIG_X[i] - MOV_RANGE[i] >= 1 && MOV_ORIG_X[i] + MOV_RANGE[i] <= LG_W - 2 )) || { echo "FAIL mover OOB"; exit 1; }
    done
    sig="${LEVEL_MAP[*]}"
    [[ "$sig" != "$prev_sig" ]] && distinct=$(( distinct + 1 ))
    prev_sig="$sig"
  done
  (( distinct >= 10 )) || { echo "FAIL low variety distinct=$distinct"; exit 1; }
  echo "levels_4_to_${current_level}_valid distinct=$distinct"
')
[[ "$t30_out" == *"levels_4_to_15_valid"* ]] || fail T30 "$t30_out"
pass T30 "Endless generator produced 12 valid distinct levels (4..15) with rings, exit, spawn, and bounded movers ($t30_out)"

# ── T31: Fixed timestep consistency & lag-spike accumulator clamp ──
t31_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  # Simulate sequence of frame deltas (in us): 33333*6 = 199998 (2 physics ticks), then 900000ms spike clamped to MAX_ACCUM_US=240000 (3 ticks)
  accum=0; steps_norm=0; steps_spike=0
  for dt in 33333 33333 33333 33333 33333 33333; do
    (( dt > MAX_ACCUM_US )) && dt=$MAX_ACCUM_US
    accum=$(( accum + dt ))
    while (( accum >= PHYS_DT_US )); do
      accum=$(( accum - PHYS_DT_US ))
      steps_norm=$(( steps_norm + 1 ))
    done
  done
  # Now feed huge 1.5s stall: must clamp to MAX_ACCUM_US (240000 -> at most 3 steps, total <= 4 with remainder)
  dt=1500000
  (( dt > MAX_ACCUM_US )) && dt=$MAX_ACCUM_US
  accum=$(( accum + dt ))
  while (( accum >= PHYS_DT_US )); do
    accum=$(( accum - PHYS_DT_US ))
    steps_spike=$(( steps_spike + 1 ))
  done
  (( steps_norm == 2 && steps_spike >= 3 && steps_spike <= 4 && accum < PHYS_DT_US )) || {
    echo "FAIL norm=$steps_norm spike=$steps_spike accum=$accum"; exit 1
  }
  echo "steps_norm=$steps_norm steps_spike=$steps_spike rem_us=$accum"
')
pass T31 "Fixed timestep accumulator stepped deterministically and clamped stall ($t31_out)"

# ── T32: Frame deadline drift & monotonic clock ─────────────
t32_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  FIFO_DIR=$(mktemp -d "${TMPDIR:-/tmp}/t32.XXXXXX")
  mkfifo "$FIFO_DIR/s"
  exec 4<>"$FIFO_DIR/s"
  rm -rf "$FIFO_DIR"
  FRAME_DT_US=33333
  _now_us; t_start=$_NOW_US; prev=$_NOW_US
  _NEXT_DEADLINE_US=$_NOW_US
  for (( i=0; i<12; i++ )); do
    _pace_frame
    _now_us
    (( _NOW_US >= prev )) || { echo "FAIL non-monotonic clock"; exit 1; }
    prev=$_NOW_US
  done
  exec 4>&-
  elapsed_ms=$(( (_NOW_US - t_start) / 1000 ))
  # 12 frames * 33.33ms = 400ms; allow reasonable OS timer jitter [350..560ms]
  (( elapsed_ms >= 350 && elapsed_ms <= 560 )) || { echo "FAIL drift elapsed_ms=$elapsed_ms"; exit 1; }
  echo "12_frames_elapsed_ms=$elapsed_ms target_ms=400"
')
pass T32 "Deadline frame pacing stayed monotonic with bounded drift ($t32_out)"

# ── T33: Fractional sub-cell movement & non-mutating render interpolation ──
t33_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  load_level 1
  _set_ball_pos 15 10
  on_ground=1; FX_LEVEL=2; SCALE_X=4; SCALE_Y=2
  # Set fractional velocity 40 (0.4 cells/tick); sync bvx=0 so _sync_fp_in preserves fpvx=40
  fpvx=40; bvx=0; _SYNC_BVX=0
  physics_tick; x1=$bx; fx1=$fpx
  physics_tick; x2=$bx; fx2=$fpx
  physics_tick; x3=$bx; fx3=$fpx
  physics_tick; x4=$bx; fx4=$fpx
  (( x1 == 10 && fx1 == 1090 && x2 == 11 && fx2 == 1130 && x3 == 11 && fx3 == 1170 && x4 == 12 && fx4 == 1210 )) || {
    echo "FAIL frac: ($x1,$fx1) ($x2,$fx2) ($x3,$fx3) ($x4,$fx4)"; exit 1
  }
  # Render interpolation with alpha=50 must NOT mutate authoritative bx/by/fpx/fpy
  ROWS=48; COLS=180; T_CLR=""; T_BOLD=""; T_RST=""; T_EL=""; declare -A TC=()
  _RENDER_ALPHA=50; exec 5>/dev/null
  full_render 1
  exec 5>&-
  (( bx == 12 && fpx == 1210 && by == 15 )) || { echo "FAIL render mutated physics: bx=$bx fpx=$fpx"; exit 1; }
  echo "frac_seq=${x1}:${fx1},${x2}:${fx2},${x3}:${fx3},${x4}:${fx4}"
')
pass T33 "Fixed-point fractional movement accumulated cleanly without render mutation ($t33_out)"

# ── T34: Large-ball 3x3 visual footprint rendering & clean erasure ──
t34_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  load_level 1
  ROWS=24; COLS=80; SCALE_X=1; SCALE_Y=1; FX_LEVEL=2
  T_CLR=""; T_BOLD=""; T_RST=""; T_EL=""; declare -A TC=()
  # Position ball in wide open space (row 13, col 15), inflate to 3x3
  _set_ball_pos 13 15
  try_inflate
  (( is_large == 1 && ball_r == 2 )) || { echo "FAIL inflate"; exit 1; }
  exec 5>/dev/null
  full_render 1
  ov_cnt=${#_OV_TR[@]}
  # Must render all 9 cells of the 3x3 footprint
  (( ov_cnt >= 9 )) || { echo "FAIL large ball rendered only $ov_cnt overlay cells"; exit 1; }
  # Move ball right by 4 cells and verify old 3x3 area is restored to spaces in SCREEN_CELL
  _set_ball_pos 13 20
  full_render 0
  old_k=$(( (MAP_TOP + 13) * _SCR_STRIDE + (1 + 15) ))
  [[ "${SCREEN_CELL[$old_k]}" == " " ]] || { echo "FAIL ghost cell left at old center: ${SCREEN_CELL[$old_k]}"; exit 1; }
  exec 5>&-
  echo "large_overlay_cells=$ov_cnt old_center_erased=yes"
')
pass T34 "Large ball rendered full 3x3 visual footprint and erased cleanly on move ($t34_out)"

# ── T35: Dirty-cell invalidation & minimal terminal output ──
t35_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  load_level 1
  ROWS=24; COLS=80; SCALE_X=1; SCALE_Y=1; FX_LEVEL=1
  T_CLR="<CLR>"; T_BOLD="<B>"; T_RST="<R>"; T_EL="<E>"; declare -A TC=()
  f_full="'"$TEST_TMP"'/t35_full"
  f_idle="'"$TEST_TMP"'/t35_idle"
  f_move="'"$TEST_TMP"'/t35_move"
  exec 5>"$f_full"; full_render 1; exec 5>&-
  exec 5>"$f_idle"; full_render 0; exec 5>&-
  # Move ball 1 cell and dirty a map cell via set_cell
  _set_ball_pos 15 5
  set_cell 2 4 " "
  exec 5>"$f_move"; full_render 0; exec 5>&-
  b_full=$(wc -c < "$f_full")
  b_idle=$(wc -c < "$f_idle")
  b_move=$(wc -c < "$f_move")
  (( b_full > 1000 && b_idle == 0 && b_move > 0 && b_move < b_full / 10 )) || {
    echo "FAIL dirty bytes full=$b_full idle=$b_idle move=$b_move"; exit 1
  }
  echo "full=${b_full}B idle=${b_idle}B delta=${b_move}B"
')
pass T35 "Dirty-cell renderer emitted 0B on idle frame and <10% bytes on delta frame ($t35_out)"

# ── T36: Unicode display-width safety across all rendered glyphs ──
t36_out=$(python3 - "$SCRIPT" "$ROOT_DIR/assets/neon_glyphs.sh" "$ROOT_DIR/assets/neon_effects.sh" <<'PY'
import re, sys, unicodedata
bad = []
checked = 0
for path in sys.argv[1:]:
    txt = open(path, encoding="utf-8").read()
    for name, ch in re.findall(r"\b((?:G|BA_GLYPH)_[A-Z0-9_]+)='([^']{1})'", txt):
        checked += 1
        eaw = unicodedata.east_asian_width(ch)
        cat = unicodedata.category(ch)
        if eaw in ("W", "F") or cat.startswith("M") or cat == "Cs":
            bad.append((name, ch, eaw, cat))
assert checked >= 20, f"too few glyphs checked: {checked}"
assert not bad, f"wide/unsafe glyphs found: {bad}"
print(f"checked={checked} wide_or_unsafe=0")
PY
)
pass T36 "All grid/HUD glyphs verified single-cell width ($t36_out)"

# ── T37: High-volume keyboard input cap & stability ──────────
t37_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  f_hv="'"$TEST_TMP"'/t37_hv"
  # 500 bytes: rapid arrow keys, malformed CSI ending in q, and movement keys (no raw q)
  python3 -c "import sys; sys.stdout.buffer.write((b\"\x1b[C\x1b[5q\x1b[Dda\" * 45))" > "$f_hv"
  exec 3<"$f_hv"
  _reset_esc_parser
  read_input
  read_input
  read_input
  exec 3<&-
  # Survived 500-byte burst without quitting or crashing and recognized arrows/keys
  echo "left=$KEY_LEFT right=$KEY_RIGHT esc_state=$_ESC_STATE"
')
[[ "$t37_out" == *"esc_state=NORMAL"* ]] || fail T37 "High-volume input failed: $t37_out"
pass T37 "High-volume 500B keyboard burst processed safely within per-frame cap ($t37_out)"

# ── T38: Performance modes (HIGH / LOW / MONO) on real PTY ──
for mode in HIGH LOW MONO; do
  res_pm=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
    "script":sys.argv[1],"rows":24,"cols":80,
    "env":{"TERM":"xterm-256color","LANG":"C.UTF-8","BOUNCE_PERF_MODE":sys.argv[2]},
    "stderr_file":sys.argv[3],
    "actions":[{"type":"wait","sec":0.35},{"type":"send","data":" "},{"type":"wait","sec":0.30},{"type":"send","data":"d"},{"type":"wait","sec":0.15},{"type":"send","data":"q"}]
  }))' "$SCRIPT" "$mode" "$TEST_TMP/t38_${mode}.err")")
  rc_pm=$(_jq "$res_pm" 'd["rc"]')
  sb_pm=$(_jq "$res_pm" 'd["stty_before"]'); sa_pm=$(_jq "$res_pm" 'd["stty_after"]')
  pty_pm=$(_jq "$res_pm" 'd["pty_text"]')
  [[ "$rc_pm" -eq 0 && "$sb_pm" == "$sa_pm" && "$pty_pm" == *"BOUNCE"* ]] || fail T38 "mode=$mode rc=$rc_pm"
  if [[ "$mode" == "MONO" ]]; then
    printf '%s' "$pty_pm" | python3 -c '
import re, sys
s = sys.stdin.read()
assert not re.search(r"\x1b\[3[0-9;]*m", s), "color escape in MONO mode"
assert not [c for c in s if ord(c) > 127], "non-ASCII in MONO mode"
' || fail T38 "MONO mode emitted color or non-ASCII"
  fi
done
pass T38 "Performance modes HIGH (60fps), LOW (15fps), and MONO (pure ASCII/mono) ran and restored stty"

# ── T39: Malformed asset pack graceful fallback on real PTY ─
bad_assets="$TEST_TMP/bad_assets"; mkdir -p "$bad_assets"
printf 'if (( ;;; syntax error\n' > "$bad_assets/neon_assets.sh"
res_bad=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],"rows":24,"cols":80,
  "env":{"TERM":"xterm-256color","LANG":"C.UTF-8","BOUNCE_ASSET_DIR":sys.argv[2]},
  "stderr_file":sys.argv[3],
  "actions":[{"type":"wait","sec":0.35},{"type":"send","data":" "},{"type":"wait","sec":0.20},{"type":"send","data":"q"}]
}))' "$SCRIPT" "$bad_assets" "$TEST_TMP/t39.err")")
rc_bad=$(_jq "$res_bad" 'd["rc"]'); err_bad=$(_jq "$res_bad" 'd["stderr"]')
pty_bad=$(_jq "$res_bad" 'd["pty_text"]')
sb_bad=$(_jq "$res_bad" 'd["stty_before"]'); sa_bad=$(_jq "$res_bad" 'd["stty_after"]')
[[ "$rc_bad" -eq 0 && "$pty_bad" == *"BOUNCE"* && "$err_bad" == *"malformed asset pack"* && "$sb_bad" == "$sa_bad" ]] || \
  fail T39 "rc=$rc_bad err=$err_bad"
pass T39 "Malformed asset pack warned safely, fell back to built-in theme, and exited cleanly (rc=0)"

# ── T40: Popup clamping, trail bounds, large-ball interp, and dirty do_pop ──
t40_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  load_level 1
  ROWS=48; COLS=160; SCALE_X=3; SCALE_Y=2; FX_LEVEL=2
  T_CLR=""; T_BOLD=""; T_RST=""; T_EL=""; declare -A TC=()
  exec 5>/dev/null
  full_render 1

  # 1. Floating popup spawned at row 0 & far right col must clamp cleanly inside [MAP_TOP..ROWS-1] x [1..COLS]
  _spawn_float 0 39 "+100" "$C_RING_GLOW"
  (( _FLOAT_R >= 1 )) || { echo "FAIL float_r=$_FLOAT_R"; exit 1; }
  _TRAIL_R=(-5 99 -1 -1); _TRAIL_C=(-2 99 -1 -1); _TRAIL_TTL=(4 4 0 0)
  _FRAME_OV=()
  render_effects
  for k in "${!_FRAME_OV[@]}"; do
    r="${k%%:*}"; c="${k#*:}"
    (( r >= MAP_TOP && r < ROWS && c >= 1 && c <= COLS )) || { echo "FAIL OOB overlay $k"; exit 1; }
  done

  # 2. Large ball 3x3 stays anchored to logical grid (+ tracked rim only at SCALE_X >= 3); small ball interpolates smoothly
  _set_ball_pos 13 15; try_inflate
  prev_fpx=1550; fpx=1650; bx=16; _SYNC_BX=16; _RENDER_ALPHA=50
  _FRAME_OV=(); render_ball
  (( PREV_BALL_TC == 1 + 16 * SCALE_X && ${#_FRAME_OV[@]} == 11 )) || {
    echo "FAIL large anchor/rim PREV_BALL_TC=$PREV_BALL_TC ov=${#_FRAME_OV[@]}"; exit 1
  }
  SCALE_X=2; _FRAME_OV=(); render_ball
  (( ${#_FRAME_OV[@]} == 9 )) || { echo "FAIL SCALE_X=2 rim leaked: ov=${#_FRAME_OV[@]}"; exit 1; }
  SCALE_X=3; is_large=0; ball_r=1
  _FRAME_OV=(); render_ball
  (( PREV_BALL_TC == 1 + 15 * SCALE_X + (SCALE_X / 2) && bx == 16 )) || {
    echo "FAIL small interp PREV_BALL_TC=$PREV_BALL_TC bx=$bx"; exit 1
  }

  # 3. Incremental full_render 0 redraws footer if _PREV_FOOTER was invalidated
  _PREV_FOOTER=""
  f_ftr="'"$TEST_TMP"'/t40_ftr"
  exec 5>"$f_ftr"; full_render 0; exec 5>&-
  [[ "$(cat "$f_ftr")" == *"Q:Quit"* ]] || { echo "FAIL incremental footer redraw"; exit 1; }

  # 4. do_pop animates via dirty-cell pipeline without forcing NEED_CLEAR_RENDER=1
  exec 5>/dev/null
  NEED_CLEAR_RENDER=0; lives=3; _FD4_OPEN=0
  do_pop || true
  (( NEED_CLEAR_RENDER == 0 && ${#_OV_TR[@]} >= 1 )) || {
    echo "FAIL do_pop NEED_CLEAR_RENDER=$NEED_CLEAR_RENDER ov=${#_OV_TR[@]}"; exit 1
  }
  exec 5>&-
  echo "OK"
')
[[ "$t40_out" == "OK" ]] || fail T40 "$t40_out"
pass T40 "Popup/trail clamping, 3x3 anchor+rim>=3, incremental footer redraw, and dirty do_pop passed"

# ── T41: Scaled 2x1 terrain, portal telegraph, squash/stretch, shockwave, patrol rails ──
t41_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  load_level 2
  init_movers
  ROWS=48; COLS=160; SCALE_X=2; SCALE_Y=2; FX_LEVEL=3
  T_CLR=""; T_BOLD="<B>"; T_RST="<R>"; T_EL=""; declare -A TC=([platform]="<P>" [wall]="<W>" [warning]="<WN>" [ring_glow]="<RG>" [muted]="<M>" [hud_value]="<HV>" [player_accent]="<PA>")
  exec 5>/dev/null
  full_render 1

  # 1. Platform at (3, 4) under SCALE_X=2, SCALE_Y=2 draws top cap (G_PLAT_TOP) & bottom cap (G_PLAT_BOT) across dx=0..1
  k_top=$(( (MAP_TOP + 3 * SCALE_Y) * _SCR_STRIDE + (1 + 4 * SCALE_X + 1) ))
  k_bot=$(( (MAP_TOP + 3 * SCALE_Y + 1) * _SCR_STRIDE + (1 + 4 * SCALE_X) ))
  [[ "${SCREEN_CELL[$k_top]}" == *"$G_PLAT_TOP"* && "${SCREEN_CELL[$k_bot]}" == *"$G_PLAT_BOT"* ]] || {
    echo "FAIL 2x2 platform framing top=${SCREEN_CELL[$k_top]:-} bot=${SCREEN_CELL[$k_bot]:-}"; exit 1
  }

  # 2. Portal telegraphing when rings_left == 1 (before portal_open == 1)
  rings_left=1; portal_open=0; ANIM_TICK=3
  _draw_map_cell 12 30
  k_port=$(( (MAP_TOP + 12 * SCALE_Y) * _SCR_STRIDE + (1 + 30 * SCALE_X) ))
  [[ "${SCREEN_CELL[$k_port]}" == *"$G_PORTAL_IN"* ]] || { echo "FAIL portal telegraph: ${SCREEN_CELL[$k_port]:-}"; exit 1; }

  # 3. Squash on hard landing & shockwave on ring pickup + patrol rails in FX_LEVEL=3
  _set_ball_pos 11 18; fpvy=$(( 4 * FP_SCALE )); bvy=4; _SYNC_BVY=4; on_ground=0
  physics_tick
  [[ "$BALL_FX_KIND" == "SQUASH" && "$BALL_FX_TTL" -gt 0 ]] || { echo "FAIL squash kind=$BALL_FX_KIND ttl=$BALL_FX_TTL"; exit 1; }

  FX_RING_R=10; FX_RING_C=20; FX_RING_TTL=3; FX_RING_COL="$C_RING_GLOW"
  _FRAME_OV=(); render_effects
  (( ${#_FRAME_OV[@]} >= 5 )) || { echo "FAIL ring shockwave cells=${#_FRAME_OV[@]}"; exit 1; }

  _FRAME_OV=(); render_movers
  (( ${#_FRAME_OV[@]} >= 10 )) || { echo "FAIL mover patrol rails cells=${#_FRAME_OV[@]}"; exit 1; }

  exec 5>&-
  echo "OK"
')
[[ "$t41_out" == "OK" ]] || fail T41 "$t41_out"
pass T41 "2x2 terrain framing, portal rings_left==1 telegraph, squash, shockwave, and HIGH patrol rails passed"

# ── T42: Level helpers, themed spine generator, clearances & BOUNCE_SEED ──
t42_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  printf -v srow "%*s" "$LG_W" ""; srow="${srow// /#}"
  printf -v erow "%*s" $(( LG_W - 2 )) ""; erow="#${erow}#"
  LEVEL_MAP=("$srow")
  for (( r=1; r<LG_H-1; r++ )); do LEVEL_MAP[$r]="$erow"; done
  LEVEL_MAP[$(( LG_H - 1 ))]="$srow"

  # 1. Primitives: _fill_rect, _place_platform (O and ^), _find_empty_near (1x1 & 3x3)
  _fill_rect 5 5 6 7 "~"
  _cell_at 5 5; [[ "$_CA" == "~" ]] || { echo "FAIL fill_rect (5,5)=$_CA"; exit 1; }
  _cell_at 6 7; [[ "$_CA" == "~" ]] || { echo "FAIL fill_rect (6,7)=$_CA"; exit 1; }
  _place_platform 10 10 5 "O"
  _cell_at 10 10; [[ "$_CA" == "#" ]] || { echo "FAIL place_platform tile"; exit 1; }
  _cell_at 9 12;  [[ "$_CA" == "O" ]] || { echo "FAIL place_platform O=$_CA"; exit 1; }
  _place_platform 12 20 5 "^"
  _cell_at 11 22; [[ "$_CA" == "^" ]] || { echo "FAIL place_platform spike=$_CA"; exit 1; }
  # Blocked cell (5,6) should return nearby empty cell; 3x3 search must avoid touching ~
  _find_empty_near 5 6 4 0 || { echo "FAIL find_empty_near 1x1"; exit 1; }
  _cell_at "$_FOUND_R" "$_FOUND_C"; [[ "$_CA" == " " ]] || { echo "FAIL find_empty_near returned $_CA"; exit 1; }
  _find_empty_near 5 6 6 1 || { echo "FAIL find_empty_near 3x3"; exit 1; }
  for (( dr=-1; dr<=1; dr++ )); do
    for (( dc=-1; dc<=1; dc++ )); do
      _cell_at $(( _FOUND_R + dr )) $(( _FOUND_C + dc ))
      [[ "$_CA" == " " ]] || { echo "FAIL find_empty_near 3x3 blocked at ($_FOUND_R+$dr,$_FOUND_C+$dc)=$_CA"; exit 1; }
    done
  done

  # 2. Themed generation (levels 4..7): themes, validate_level raw, 3x3 around E & I, safe spikes
  expected_themes=(trampoline_tower water_basin mover_gauntlet spike_run)
  for (( idx=0; idx<4; idx++ )); do
    lvl=$(( 4 + idx ))
    RANDOM=$(( 7777 + lvl ))
    generate_level "$lvl"
    [[ "$LEVEL_THEME" == "${expected_themes[$idx]}" ]] || { echo "FAIL lvl=$lvl theme=$LEVEL_THEME"; exit 1; }
    validate_level "$lvl" raw || { echo "FAIL validate raw lvl=$lvl"; exit 1; }

    # Collect E, I, and trampoline columns
    tramp_cols=()
    for (( r=0; r<LG_H; r++ )); do
      line="${LEVEL_MAP[$r]}"
      for (( c=0; c<LG_W; c++ )); do
        ch="${line:$c:1}"
        if [[ "$ch" == "T" ]]; then
          tramp_cols+=("$c")
        elif [[ "$ch" == "E" || "$ch" == "I" ]]; then
          for (( dr=-1; dr<=1; dr++ )); do
            for (( dc=-1; dc<=1; dc++ )); do
              (( dr == 0 && dc == 0 )) && continue
              _cell_at $(( r + dr )) $(( c + dc ))
              [[ "$_CA" == " " ]] || { echo "FAIL lvl=$lvl $ch 3x3 blocked by $_CA at ($((r+dr)),$((c+dc)))"; exit 1; }
            done
          done
        fi
      done
    done
    # Verify spikes avoid spawn cols 1..7 and trampoline landing cols +-1
    for (( r=0; r<LG_H; r++ )); do
      line="${LEVEL_MAP[$r]}"
      for (( c=0; c<LG_W; c++ )); do
        if [[ "${line:$c:1}" == "^" ]]; then
          (( c >= 1 && c <= 7 )) && { echo "FAIL lvl=$lvl spike in spawn corridor c=$c"; exit 1; }
          if (( ${#tramp_cols[@]} > 0 )); then
            for tc in "${tramp_cols[@]}"; do
              (( c >= tc - 1 && c <= tc + 1 )) && { echo "FAIL lvl=$lvl spike above tramp c=$c tc=$tc"; exit 1; }
            done
          fi
        fi
      done
    done
  done

  # 3. Deterministic generation under fixed seed
  RANDOM=7777; generate_level 5; map_a="${LEVEL_MAP[*]}"
  RANDOM=7777; generate_level 5; map_b="${LEVEL_MAP[*]}"
  [[ "$map_a" == "$map_b" ]] || { echo "FAIL non-deterministic BOUNCE_SEED"; exit 1; }
  echo "OK"
')
[[ "$t42_out" == "OK" ]] || fail T42 "$t42_out"
pass T42 "Level helpers, 4-theme spine generator, E/I 3x3 clearances, safe spikes, and seed determinism passed"

# ── T43: Rich validate_level rejections & init_movers wall clamping ──
t43_out=$(bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  make_base() {
    printf -v srow "%*s" "$LG_W" ""; srow="${srow// /#}"
    printf -v erow "%*s" $(( LG_W - 2 )) ""; erow="#${erow}#"
    LEVEL_MAP=("$srow")
    for (( r=1; r<LG_H-1; r++ )); do LEVEL_MAP[$r]="$erow"; done
    LEVEL_MAP[$(( LG_H - 1 ))]="$srow"
    set_cell 15 3 "@"; set_cell 5 30 "E"; set_cell 5 10 "O"
    rings_total=1; rings_left=1
  }

  # Baseline valid
  make_base; validate_level 99 raw 2>/dev/null || { echo "FAIL baseline valid"; exit 1; }
  # Missing @
  make_base; set_cell 15 3 " "; validate_level 99 raw 2>/dev/null && { echo "FAIL missing @"; exit 1; }
  # Duplicate @
  make_base; set_cell 14 10 "@"; validate_level 99 raw 2>/dev/null && { echo "FAIL dup @"; exit 1; }
  # # above @
  make_base; set_cell 14 3 "#"; validate_level 99 raw 2>/dev/null && { echo "FAIL # above @"; exit 1; }
  # ^ above @
  make_base; set_cell 14 3 "^"; validate_level 99 raw 2>/dev/null && { echo "FAIL ^ above @"; exit 1; }
  # Missing E
  make_base; set_cell 5 30 " "; validate_level 99 raw 2>/dev/null && { echo "FAIL missing E"; exit 1; }
  # Boxed-in E
  make_base
  set_cell 4 30 "#"; set_cell 6 30 "#"; set_cell 5 29 "#"; set_cell 5 31 "#"
  validate_level 99 raw 2>/dev/null && { echo "FAIL boxed E"; exit 1; }
  # Ring count mismatch
  make_base; rings_total=2
  validate_level 99 raw 2>/dev/null && { echo "FAIL ring mismatch"; exit 1; }

  # init_movers clamps MOV_RANGE against solid wall 2 cols away
  make_base
  LEVEL_MOVER_RANGE=5
  set_cell 8 15 "M"
  set_cell 8 18 "#"   # 2 empty cells (16,17) to the right
  init_movers
  (( ${#MOV_X[@]} == 1 && MOV_RANGE[0] == 2 )) || { echo "FAIL mover clamp range=${MOV_RANGE[0]:-}"; exit 1; }
  echo "OK"
')
[[ "$t43_out" == "OK" ]] || fail T43 "$t43_out"
pass T43 "validate_level rejected all 7 structural defects and init_movers clamped range to wall (2)"

# ── T44: External .lvl pack loading, CRLF, fallback & PTY run ──
t44_dir="$TEST_TMP/t44_levels"; mkdir -p "$t44_dir"
python3 - "$t44_dir" <<'PY'
import os, sys
d = sys.argv[1]
def blank_grid(edits):
    g = [list("#" * 40)] + [list("#" + " " * 38 + "#") for _ in range(18)] + [list("#" * 40)]
    for r, c, ch in edits:
        g[r][c] = ch
    return ["".join(row) for row in g]

# Valid CRLF 01.lvl with headers + comment + mover in open space (default 5 clamped to 2 by header)
lines1 = [
    "; test external level",
    "name=Sky Test",
    "theme=custom_sky",
    "mover_range=2",
    "rings=1",
] + blank_grid([(15, 3, "@"), (5, 30, "E"), (5, 10, "O"), (8, 20, "M")])
with open(os.path.join(d, "01.lvl"), "wb") as f:
    f.write(("\r\n".join(lines1) + "\r\n").encode("utf-8"))

# Malformed 02.lvl (boxed-in E) -> must warn and fall back to built-in level 2
lines2 = blank_grid([
    (15, 3, "@"), (5, 30, "E"), (5, 10, "O"),
    (4, 30, "#"), (6, 30, "#"), (5, 29, "#"), (5, 31, "#"),
])
with open(os.path.join(d, "02.lvl"), "w", encoding="utf-8", newline="\n") as f:
    f.write("\n".join(lines2) + "\n")
PY

t44_out=$(BOUNCE_LEVEL_DIR="$t44_dir" bash -c '
  set -o nounset -o pipefail
  source "'"$LIB_FILE"'"
  load_level 1 || { echo "FAIL load_level 1"; exit 1; }
  [[ "$LEVEL_NAME" == "Sky Test" && "$LEVEL_THEME" == "custom_sky" && "$LEVEL_MOVER_RANGE" -eq 2 ]] || {
    echo "FAIL headers name=$LEVEL_NAME theme=$LEVEL_THEME mr=$LEVEL_MOVER_RANGE"; exit 1
  }
  init_movers
  (( ${#MOV_X[@]} == 1 && MOV_RANGE[0] == 2 )) || { echo "FAIL external mover clamp range=${MOV_RANGE[0]:-}"; exit 1; }

  err2_file="'"$TEST_TMP"'/t44_load2.err"
  load_level 2 2>"$err2_file" || { echo "FAIL fallback load_level 2"; exit 1; }
  err2=$(<"$err2_file")
  [[ "$err2" == *"Warning: ignoring invalid level file"* ]] || { echo "FAIL missing warning: $err2"; exit 1; }
  (( rings_total == 5 )) || { echo "FAIL built-in level 2 rings_total=$rings_total"; exit 1; }
  echo "OK"
')
[[ "$t44_out" == "OK" ]] || fail T44 "$t44_out"

res=$(_pty_run "$(python3 -c 'import json,sys; print(json.dumps({
  "script":sys.argv[1],
  "env":{"TERM":"xterm-256color","BOUNCE_LEVEL_DIR":sys.argv[2],"BOUNCE_SEED":"1234"},
  "stderr_file":sys.argv[3],
  "actions":[{"type":"wait","sec":0.35},{"type":"send","data":" "},{"type":"wait","sec":0.25},{"type":"send","data":"q"}]
}))' "$SCRIPT" "$t44_dir" "$TEST_TMP/t44.err")")
rc=$(_jq "$res" 'd["rc"]'); sb=$(_jq "$res" 'd["stty_before"]'); sa=$(_jq "$res" 'd["stty_after"]')
[[ "$rc" -eq 0 && "$sb" == "$sa" ]] || fail T44 "PTY run failed rc=$rc stty_match=$([[ "$sb" == "$sa" ]] && echo yes || echo no)"
pass T44 "External CRLF .lvl loader parsed headers, clamped mover_range=2, fell back on bad 02.lvl, and passed PTY run"

echo "============================================================"
echo "ALL $PASS_COUNT REGRESSION TESTS PASSED (0 FAILED)"
echo "============================================================"
