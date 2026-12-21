#!/usr/bin/env bash
# ============================================================
#  BOUNCE BASH  –  Nokia-Bounce-style terminal game
#  Handbook refs: ULSAH 5e ch.2 (shell), ch.3 (stty/tput),
#                 ch.9 (signals), ch.28 (process management)
#  Controls:  A/D = move | Space/W = jump | Q = quit
#             Ctrl+C/Ctrl+Z are ignored in-game (-isig); press Q to quit.
#             External SIGINT/SIGTERM/SIGHUP exit cleanly and restore tty.
#  Cheat:     type  787898  → toggle invincibility
# ============================================================
# ULSAH §2.9: (( expr )) exits non-zero when result is 0 (boolean-false),
# which is fatal under 'set -e'. A game loop is full of such expressions
# (collision/velocity checks), so we keep only nounset + pipefail.
set -o nounset -o pipefail

# ── Require bash 4+ ─────────────────────────────────────────
[[ ${BASH_VERSINFO[0]} -ge 4 ]] || { echo "bash 4+ required" >&2; exit 1; }

# Issue #15: UTF-8 locale guard
[[ "${LANG:-}${LC_ALL:-}" == *UTF-8* || "${LANG:-}${LC_ALL:-}" == *utf-8* ]] || \
  echo "Warning: non-UTF-8 locale detected — glyphs may not render correctly" >&2

# ── Terminal executable, TERM, and capability checks ────────
# Validate environment and capabilities BEFORE opening/modifying /dev/tty.
command -v tput >/dev/null 2>&1 || {
  echo "Required command 'tput' is not installed." >&2
  exit 1
}
command -v stty >/dev/null 2>&1 || {
  echo "Required command 'stty' is not installed." >&2
  exit 1
}

[[ -n "${TERM:-}" && "$TERM" != "dumb" ]] || {
  echo "Unsupported terminal: TERM is unset or dumb." >&2
  exit 1
}

_cup_rc=0
tput cup 0 0 >/dev/null 2>&1 || _cup_rc=$?
if (( _cup_rc == 3 )); then
  echo "Unknown terminal or missing terminfo entry for TERM='$TERM'." >&2
  exit 1
elif (( _cup_rc != 0 )); then
  echo "Terminal lacks cursor positioning (cup)." >&2
  exit 1
fi
# Verify cup emits standard 1-based ANSI CSI positioning before using _cup/move_to
_cup_probe=$(tput cup 1 2 2>/dev/null) || true
if [[ -n "$_cup_probe" && "$_cup_probe" != $'\e[2;3H' ]]; then
  echo "Terminal cursor positioning (cup) is not ANSI-compatible for TERM='$TERM'." >&2
  exit 1
fi
unset _cup_rc _cup_probe

# ── Performance mode pre-init (AUTO|HIGH|NORMAL|LOW|MONO) ──
PERF_MODE="${BOUNCE_PERF_MODE:-AUTO}"
PERF_MODE="${PERF_MODE^^}"
case "$PERF_MODE" in
  AUTO|HIGH|NORMAL|LOW|MONO) ;;
  *) PERF_MODE="AUTO" ;;
esac
if [[ "$PERF_MODE" == "MONO" ]]; then
  BA_COLOR_MODE="mono"
  BOUNCE_GLYPH_MODE="ascii"
fi

# Optional seedable PRNG for reproducible procedural levels
if [[ -n "${BOUNCE_SEED:-}" ]]; then
  if [[ "$BOUNCE_SEED" =~ ^[0-9]+$ ]]; then
    RANDOM="$BOUNCE_SEED"
  else
    echo "Warning: ignoring invalid BOUNCE_SEED='$BOUNCE_SEED' (expected non-negative integer)." >&2
  fi
fi

if [[ "${BA_COLOR_MODE:-auto}" != "mono" && -z "${NO_COLOR:-}" ]]; then
  tput setaf 196 >/dev/null 2>&1 || {
    echo "Terminal lacks foreground colour support (setaf). Set BA_COLOR_MODE=mono for monochrome." >&2
    exit 1
  }
fi

for cap in sgr0 civis cnorm clear; do
  tput "$cap" >/dev/null 2>&1 || {
    echo "Terminal lacks '$cap' capability." >&2
    exit 1
  }
done

# ── Guard: must have a controlling terminal (ULSAH §3)
# Test /dev/tty directly – fd 0/1 may be redirected (e.g. bash -x ... 2>err)
# yet the process still has a controlling terminal via /dev/tty.
# fd 3: terminal input & stty; fd 5: terminal rendering output.
declare -i _FD3_OPEN=0 _FD5_OPEN=0 _FD4_OPEN=0
declare -i _STTY_CHANGED=0 _IN_ALT_SCREEN=0 _CURSOR_HIDDEN=0 _CLEANED_UP=0
SAVED_STTY=""
FIFO_DIR=""
_FIFO_PATH=""

exec 3<>/dev/tty || { echo "No controlling terminal (/dev/tty unavailable)." >&2; exit 1; }
_FD3_OPEN=1
exec 5>/dev/tty  || { exec 3>&- 2>/dev/null || true; echo "Unable to open controlling terminal for output (/dev/tty)." >&2; exit 1; }
_FD5_OPEN=1

# ── Terminal size query & minimum-size check ────────────────
readonly MIN_COLS=72 MIN_ROWS=24
declare -i ROWS=0 COLS=0 SCALE_X=1 SCALE_Y=1
declare -i RESIZE_PENDING=0 TERM_TOO_SMALL=0 NEED_CLEAR_RENDER=0

update_term_size() {
  local _sz="" _r="" _c=""
  if _sz=$(stty size <&3 2>/dev/null) && read -r _r _c <<< "$_sz" && (( _r > 0 && _c > 0 )); then
    ROWS=$_r
    COLS=$_c
  else
    ROWS=$(tput lines <&3 2>/dev/null || echo 0)
    COLS=$(tput cols <&3 2>/dev/null || echo 0)
  fi
}

update_term_size
if (( ROWS < MIN_ROWS || COLS < MIN_COLS )); then
  echo "Terminal too small (${COLS}x${ROWS}). Minimum required size is ${MIN_COLS}x${MIN_ROWS}." >&2
  exec 5>&- 2>/dev/null || true
  exec 3>&- 2>/dev/null || true
  exit 1
fi

# ── Cache all tput codes at startup (ULSAH §2 – avoid fork loops) ──────────
# Read-only terminfo queries before any terminal state modification.
T_CLR=$(tput clear)
T_BOLD=$(tput bold 2>/dev/null || true)
T_RST=$(tput sgr0)
T_CIVIS=$(tput civis)
T_CNORM=$(tput cnorm)
T_SMCUP=$(tput smcup 2>/dev/null || true)
T_RMCUP=$(tput rmcup 2>/dev/null || true)
T_EL=$(tput el 2>/dev/null || true)

# ── Optional Neon Terminal Asset Pack (presentation only) ──
# Sourced once at startup; missing or malformed packs degrade safely to built-in defaults.
_SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
_ASSET_DIR="${BOUNCE_ASSET_DIR:-$_SCRIPT_DIR/assets}"
_LEVEL_DIR="${BOUNCE_LEVEL_DIR:-$_SCRIPT_DIR/levels}"
if [[ -r "$_ASSET_DIR/neon_assets.sh" ]]; then
  if ( set -o nounset; source "$_ASSET_DIR/neon_assets.sh" &&
       declare -f bounce_assets_init >/dev/null &&
       declare -p BA_PALETTE_256 BA_PALETTE_BASIC >/dev/null ) >/dev/null 2>&1; then
    # shellcheck source=assets/neon_assets.sh
    source "$_ASSET_DIR/neon_assets.sh"
    bounce_assets_init
  else
    echo "Warning: ignoring malformed asset pack in '$_ASSET_DIR' — using built-in theme." >&2
  fi
fi

# Cache foreground colour codes (tput setaf N); supports 256-color, basic 8-color, and mono.
declare -A TC   # TC[role_or_index] = cached escape string (zero forks at render time)
declare ACTIVE_COLOR_MODE="256"
declare -Ai _C8=(
  [196]=1 [214]=3 [226]=3 [240]=7 [51]=6 [88]=1 [27]=4
  [33]=4  [46]=2  [202]=1 [160]=1 [220]=3 [255]=7 [7]=7
)
cache_colors() {
  local idx role ncolors
  local -A _setaf_cache=()
  TC=()

  if [[ "${BA_COLOR_MODE:-auto}" == "mono" || -n "${NO_COLOR:-}" ]]; then
    ACTIVE_COLOR_MODE="mono"
  else
    ncolors=$(tput colors 2>/dev/null || echo 0)
    if (( ncolors < 8 )); then
      ACTIVE_COLOR_MODE="mono"
    elif [[ "${BA_COLOR_MODE:-auto}" == "basic" ]] || (( ncolors < 256 )); then
      ACTIVE_COLOR_MODE="basic"
    else
      ACTIVE_COLOR_MODE="256"
    fi
  fi

  if [[ -n "${BA_ASSETS_LOADED:-}" ]]; then
    for role in "${!BA_PALETTE_256[@]}"; do
      if [[ "$ACTIVE_COLOR_MODE" == "mono" ]]; then
        TC[$role]=""
      else
        if [[ "$ACTIVE_COLOR_MODE" == "256" ]]; then
          idx="${BA_PALETTE_256[$role]}"
        else
          idx="${BA_PALETTE_BASIC[$role]:-7}"
        fi
        if [[ -z "${_setaf_cache[$idx]:-}" ]]; then
          _setaf_cache[$idx]=$(tput setaf "$idx" 2>/dev/null || true)
        fi
        TC[$role]="${_setaf_cache[$idx]}"
      fi
    done
  fi

  # Also cache legacy numeric keys so missing-asset fallback works seamlessly
  for idx in 196 214 226 240 51 88 27 33 46 202 160 220 255 7; do
    if [[ "$ACTIVE_COLOR_MODE" == "mono" ]]; then
      TC[$idx]=""
    else
      local target=$idx
      [[ "$ACTIVE_COLOR_MODE" == "basic" ]] && target="${_C8[$idx]:-7}"
      if [[ -z "${_setaf_cache[$target]:-}" ]]; then
        _setaf_cache[$target]=$(tput setaf "$target" 2>/dev/null || true)
      fi
      TC[$idx]="${_setaf_cache[$target]}"
    fi
  done
}
cache_colors

# Performance mode targets: identical gameplay physics across all modes.
declare -i TARGET_FPS=30 FRAME_DT_US=33333 FX_LEVEL=2
configure_perf_mode() {
  case "${PERF_MODE:-AUTO}" in
    HIGH)   TARGET_FPS=60; FRAME_DT_US=16667; FX_LEVEL=3 ;;
    NORMAL) TARGET_FPS=30; FRAME_DT_US=33333; FX_LEVEL=2 ;;
    LOW)    TARGET_FPS=15; FRAME_DT_US=66667; FX_LEVEL=1 ;;
    MONO)   TARGET_FPS=20; FRAME_DT_US=50000; FX_LEVEL=0 ;;
    AUTO|*)
      if [[ "${ACTIVE_COLOR_MODE:-256}" == "mono" ]]; then
        TARGET_FPS=20; FRAME_DT_US=50000; FX_LEVEL=0
      elif [[ "${ACTIVE_COLOR_MODE:-256}" == "basic" ]]; then
        TARGET_FPS=30; FRAME_DT_US=33333; FX_LEVEL=1
      else
        TARGET_FPS=30; FRAME_DT_US=33333; FX_LEVEL=2
      fi
      ;;
  esac
}
configure_perf_mode

# Monotonic microsecond clock (zero forks: EPOCHREALTIME on Bash 5+, /proc/uptime on Linux Bash 4).
declare -i _NOW_US=0 _LAST_MONO_US=0
_now_us() {
  local _rt _s _u
  if [[ -n "${EPOCHREALTIME:-}" ]]; then
    _rt="${EPOCHREALTIME/,/.}"
    _s="${_rt%%.*}"; _u="${_rt#*.}000000"; _u="${_u:0:6}"
    _NOW_US=$(( 10#$_s * 1000000 + 10#$_u ))
  elif [[ -r /proc/uptime ]] && IFS=' ' read -r _rt _ </proc/uptime; then
    _rt="${_rt/,/.}"
    _s="${_rt%%.*}"; _u="${_rt#*.}000000"; _u="${_u:0:6}"
    _NOW_US=$(( 10#$_s * 1000000 + 10#$_u ))
  else
    _NOW_US=$(( SECONDS * 1000000 ))
  fi
  if (( _NOW_US < _LAST_MONO_US )); then
    _NOW_US=$_LAST_MONO_US
  else
    _LAST_MONO_US=$_NOW_US
  fi
}

# ════════════════════════════════════════════════════════════
#  TERMINAL SETUP / TEARDOWN   (ULSAH §3 – stty, tput)
# ════════════════════════════════════════════════════════════
SAVED_STTY=$(stty -g <&3) || {
  echo "Failed to save terminal state." >&2
  exec 5>&- 2>/dev/null || true
  exec 3>&- 2>/dev/null || true
  exit 1
}

term_cleanup() {
  local _rc=$?
  if (( _CLEANED_UP )); then
    return "$_rc"
  fi
  _CLEANED_UP=1
  if (( ${_STTY_CHANGED:-1} )) && [[ -n "${SAVED_STTY:-}" ]] && (( ${_FD3_OPEN:-1} )); then
    { stty "$SAVED_STTY" <&3; } 2>/dev/null || true
    _STTY_CHANGED=0
  fi
  if (( ${_IN_ALT_SCREEN:-0} )) && [[ -n "${T_RMCUP:-}" ]] && (( ${_FD5_OPEN:-0} )); then
    { printf '%s' "$T_RMCUP" >&5; } 2>/dev/null || true
    _IN_ALT_SCREEN=0
  fi
  if (( ${_CURSOR_HIDDEN:-0} )) && (( ${_FD5_OPEN:-0} )); then
    if [[ -n "${T_CNORM:-}" ]]; then
      { printf '%s' "$T_CNORM" >&5; } 2>/dev/null || true
    else
      { tput cnorm >&5; } 2>/dev/null || true
    fi
    _CURSOR_HIDDEN=0
  fi
  if [[ -n "${T_RST:-}" ]] && (( ${_FD5_OPEN:-0} )); then
    { printf '%s' "$T_RST" >&5; } 2>/dev/null || true
  fi
  if (( ${_FD4_OPEN:-0} )); then
    exec 4>&- 2>/dev/null || true   # close sleep FIFO
    _FD4_OPEN=0
  fi
  if [[ -n "${_FIFO_PATH:-}" ]]; then
    rm -f "$_FIFO_PATH" 2>/dev/null || true
    _FIFO_PATH=""
  fi
  if [[ -n "${FIFO_DIR:-}" ]]; then
    rmdir "$FIFO_DIR" 2>/dev/null || rm -rf "$FIFO_DIR" 2>/dev/null || true
    FIFO_DIR=""
  fi
  if (( ${_FD5_OPEN:-0} )); then
    exec 5>&- 2>/dev/null || true
    _FD5_OPEN=0
  fi
  if (( ${_FD3_OPEN:-0} )); then
    exec 3>&- 2>/dev/null || true
    _FD3_OPEN=0
  fi
  return "$_rc"
}

handle_winch() {               # SIGWINCH – defer resize work to main loop (ULSAH §9)
  RESIZE_PENDING=1
}

# Install cleanup traps immediately after saving terminal state, before any modifications.
trap term_cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
trap '' TSTP
trap handle_winch SIGWINCH

term_setup() {
  _CLEANED_UP=0
  if [[ -n "$T_SMCUP" && -n "$T_RMCUP" ]]; then
    printf '%s' "$T_SMCUP" >&5 || return 1   # alternate screen buffer (when supported)
    _IN_ALT_SCREEN=1
  fi
  printf '%s' "$T_CIVIS" >&5 || return 1     # hide cursor
  _CURSOR_HIDDEN=1
  # min 1: blocking reads block correctly (title screen, game-over prompt).
  # -isig/-ixon/-ixoff: prevent Ctrl+C/Z/\/S/Q from signaling or freezing tty.
  stty -echo -icanon -isig -ixon -ixoff min 1 time 0 <&3 || return 1
  _STTY_CHANGED=1

  # fd 4: fork-free sleep via a FIFO inside a private temporary directory.
  # read -t N <&4 blocks for N seconds on an empty pipe — no child process,
  # and crucially never reads from the keyboard (fd 3). (issue #11)
  FIFO_DIR=$(mktemp -d "${TMPDIR:-/tmp}/bounce.XXXXXX") || return 1
  _FIFO_PATH="$FIFO_DIR/sleep"
  mkfifo "$_FIFO_PATH" || return 1
  exec 4<>"$_FIFO_PATH" || return 1          # open read+write; keeps pipe alive after rm
  _FD4_OPEN=1
  rm -f "$_FIFO_PATH"                        # unlink name; fd 4 holds the inode open
  _FIFO_PATH=""
  rmdir "$FIFO_DIR" 2>/dev/null || true
  FIFO_DIR=""
}

# Zero-fork cursor positioning & terminal output helpers (FD 5 = /dev/tty).
# ANSI CSI positioning was verified against terminfo cup at startup.
move_to()  { printf '\e[%d;%dH' "$1" "$2" >&5; }   # 1-based row,col
clr_scr()  { printf '%s' "$T_CLR" >&5; }
attr_bold(){ printf '%s' "$T_BOLD" >&5; }
attr_rst() { printf '%s' "$T_RST" >&5; }
fg()       { printf '%s' "${TC[$1]:-}" >&5; }      # zero forks – cached string

# Colour role keys (semantic neon palette when asset pack loaded; numeric fallback otherwise)
if [[ -n "${BA_ASSETS_LOADED:-}" ]]; then
  C_BALL_S=player;      C_BALL_L=player_accent; C_RING=ring;        C_RING_GLOW=ring_glow
  C_PORTAL_OFF=muted;   C_PORTAL_ON=portal;     C_PORTAL_ACC=portal_accent
  C_WALL=wall;          C_PLATFORM=platform;    C_TRAMP=platform_edge
  C_SPIKE=hazard;       C_WATER=wall_edge;      C_PIPE_U=pipe;      C_PIPE_D=warning
  C_ENEMY=mover;        C_CHKPT=checkpoint;     C_HUD=text;         C_HUD_TITLE=hud_title
  C_HUD_VAL=hud_value;  C_MUTED=muted;          C_LIVES=damage;     C_WIN=success
  C_WARN=warning
else
  C_BALL_S=196;         C_BALL_L=214;           C_RING=226;         C_RING_GLOW=220
  C_PORTAL_OFF=240;     C_PORTAL_ON=51;         C_PORTAL_ACC=51
  C_WALL=88;            C_PLATFORM=88;          C_TRAMP=27
  C_SPIKE=196;          C_WATER=33;             C_PIPE_U=46;        C_PIPE_D=202
  C_ENEMY=160;          C_CHKPT=220;            C_HUD=255;          C_HUD_TITLE=255
  C_HUD_VAL=226;        C_MUTED=240;            C_LIVES=196;        C_WIN=46
  C_WARN=214
fi

# Presentation glyphs (selected by neon_assets.sh when loaded; safe defaults otherwise)
G_PLAYER_R="${BA_GLYPH_PLAYER_RIGHT:-●}"
G_PLAYER_L="${BA_GLYPH_PLAYER_LEFT:-●}"
G_PLAYER_IDLE="${BA_GLYPH_PLAYER_IDLE:-●}"
G_PLAYER_JUMP="${BA_GLYPH_PLAYER_JUMP:-●}"
G_PLAYER_HURT="${BA_GLYPH_PLAYER_HURT:-✦}"
G_RING="${BA_GLYPH_RING:-◎}"
G_RING_EMPTY="${BA_GLYPH_RING_EMPTY:-○}"
G_RING_COLLECT="${BA_GLYPH_RING_COLLECT:-*}"
G_PORTAL_IN="${BA_GLYPH_PORTAL_IN:-✦}"
G_WALL="${BA_GLYPH_WALL:-█}"
G_PLATFORM="${BA_GLYPH_PLATFORM:-█}"
G_TRAMP="${BA_GLYPH_PLATFORM_EDGE:-▬}"
G_HAZARD="${BA_GLYPH_HAZARD:-▲}"
G_MOVER="${BA_GLYPH_MOVER:-◆}"
G_PIPE_U="${BA_GLYPH_ARROW_UP:-↑}"
G_PIPE_D="${BA_GLYPH_ARROW_DOWN:-↓}"
G_CHKPT="${BA_GLYPH_CHECKPOINT:-⚑}"
G_ARROW_L="${BA_GLYPH_ARROW_LEFT:-←}"
G_ARROW_R="${BA_GLYPH_ARROW_RIGHT:-→}"
G_ARROW_U="${BA_GLYPH_ARROW_UP:-↑}"
G_HEART_FULL="${BA_GLYPH_HEART_FULL:-♥}"
G_HEART_EMPTY="${BA_GLYPH_HEART_EMPTY:-♡}"
G_SEP="${BA_GLYPH_SEPARATOR:-│}"
G_STAR="${BA_GLYPH_STAR:-✦}"
if [[ "${BA_GLYPH_MODE:-unicode}" == "ascii" ]]; then
  G_WATER_TOP='~'; G_WATER_ALT='-'; G_WATER_WAVE='~'; G_WATER_FILL=':'; G_HLINE='-'; G_DASH='-'
  G_PLAT_TOP='=';  G_PLAT_BOT='-';  G_SPIKE_BASE='^'; G_BALL_SQUASH='='
  G_BALL_SIDE='O'; G_BALL_CORNER='.'; G_TRAIL_1='.'; G_TRAIL_2='.'
  G_BAR_FULL='#';  G_BAR_EMPTY='.'; G_MOVER_ALT='#'
  G_BOX_TL='+'; G_BOX_TR='+'; G_BOX_BL='+'; G_BOX_BR='+'; G_BOX_ML='+'; G_BOX_MR='+'
  G_BOX_V='|';  G_BOX_H='-'
else
  G_WATER_TOP='≈'; G_WATER_ALT='~'; G_WATER_WAVE='∽'; G_WATER_FILL='░'; G_HLINE='─'; G_DASH='—'
  G_PLAT_TOP='▀';  G_PLAT_BOT='▄';  G_SPIKE_BASE='▁'; G_BALL_SQUASH='▬'
  G_BALL_SIDE='◉'; G_BALL_CORNER='•'; G_TRAIL_1='•'; G_TRAIL_2='·'
  G_BAR_FULL='█';  G_BAR_EMPTY='░'; G_MOVER_ALT='◆'
  G_BOX_TL='┌'; G_BOX_TR='┐'; G_BOX_BL='└'; G_BOX_BR='┘'; G_BOX_ML='├'; G_BOX_MR='┤'
  G_BOX_V='│';  G_BOX_H='─'
fi

# Bounded presentation-only animation state (fixed capacity, zero forks)
if [[ -z "${BA_ASSETS_LOADED:-}" ]]; then
  declare -a BA_EFFECT_RING_FRAMES=('+' '*' '*')
  declare -a BA_EFFECT_PORTAL_FRAMES=('o' 'O' '@')
  declare -a BA_EFFECT_LEVEL_CLEAR_FRAMES=('+' '*' '*' '*')
  declare -A BA_NOTIFICATIONS=()
fi
declare -i GAME_TICK=0 ANIM_TICK=0 FX_RING_R=-1 FX_RING_C=-1 FX_RING_TTL=0
declare FX_RING_COL=""
declare -i SCORE_FLASH_TTL=0 BALL_FX_TTL=0
declare BALL_FX_KIND=""
# Bounded motion trail ring (max 4 slots)
readonly _TRAIL_MAX=4
declare -a _TRAIL_R=(-1 -1 -1 -1) _TRAIL_C=(-1 -1 -1 -1) _TRAIL_TTL=(0 0 0 0)
declare -i _TRAIL_HEAD=0
# Bounded particle pool (max 8 slots — shared by ring bursts & trampoline sparks)
readonly _PT_MAX=8
declare -a _PT_R=(0 0 0 0 0 0 0 0) _PT_C=(0 0 0 0 0 0 0 0)
declare -a _PT_DR=(0 0 0 0 0 0 0 0) _PT_DC=(0 0 0 0 0 0 0 0)
declare -a _PT_TTL=(0 0 0 0 0 0 0 0) _PT_COL=("" "" "" "" "" "" "" "")
# Bounded single floating score/status popup
declare -i _FLOAT_R=-1 _FLOAT_C=-1 _FLOAT_TTL=0
declare _FLOAT_TXT="" _FLOAT_COL=""

# ════════════════════════════════════════════════════════════
#  GAME CONSTANTS
# ════════════════════════════════════════════════════════════
readonly BALL_R_SMALL=1  BALL_R_LARGE=2
readonly JUMP_SMALL=5    JUMP_LARGE=9
readonly GRAVITY=1       MAX_FALL=8   MAX_HSPD=2
readonly BUOY_LARGE=2    BUOY_SMALL=1
readonly TRAMP_BOOST=12
readonly LG_W=40         LG_H=20      MAP_TOP=3
readonly FRAME_DELAY=0.08   # legacy fallback constant
readonly FP_SCALE=100    FP_HALF=50
readonly PHYS_DT_US=80000 MAX_ACCUM_US=240000

# ════════════════════════════════════════════════════════════
#  GLOBAL STATE
# ════════════════════════════════════════════════════════════
declare -i bx=5 by=15 prev_bx=5 prev_by=15 bvx=0 bvy=0
declare -i fpx=550 fpy=1550 prev_fpx=550 prev_fpy=1550 fpvx=0 fpvy=0
declare -i _SYNC_BX=5 _SYNC_BY=15 _SYNC_BVX=0 _SYNC_BVY=0
declare -i _ACCUM_US=0 _RENDER_ALPHA=0 _PHYS_STEPS_TOTAL=0 _FRAME_COUNT=0
declare -i ball_r=$BALL_R_SMALL is_large=0
declare -i on_ground=0 in_water=0
declare -i lives=3 score=0
declare -i rings_total=0 rings_left=0
declare -i current_level=1
declare -i invincible=0 portal_open=0 spikes_enabled=1
declare -i cx=5 cy=15          # checkpoint
declare cheat_str=""

declare -a LEVEL_MAP=()
declare LEVEL_NAME="" LEVEL_THEME=""
declare -i LEVEL_MOVER_RANGE=5 _FOUND_R=-1 _FOUND_C=-1
declare -a MOV_X=() MOV_Y=() MOV_DX=() MOV_RANGE=() MOV_ORIG_X=()
# Static animated-tile index lists (populated once per level in load_level)
declare -a _WATER_R=() _WATER_C=() _PORTAL_R=() _PORTAL_C=() _CHKPT_R=() _CHKPT_C=() _TRAMP_R=() _TRAMP_C=()

recalc_scale() {
  SCALE_X=$(( (COLS - 2) / LG_W ))
  SCALE_Y=$(( (ROWS - MAP_TOP - 1) / LG_H ))
  # ULSAH §2.9: guard (( )) boolean tests with || true to prevent
  # exit under pipefail when the arithmetic result is zero (false)
  [[ $SCALE_X -lt 1 ]] && SCALE_X=1
  [[ $SCALE_Y -lt 1 ]] && SCALE_Y=1
}
recalc_scale

# ════════════════════════════════════════════════════════════
#  LEVEL DATA
# ════════════════════════════════════════════════════════════
# Map chars: # wall  T trampoline  ^ spike  ~ water-surface  = water-fill
#            O ring  E exit  I inflator  D deflator  M mover  C checkpoint  @ start

define_level_1() {
  LEVEL_MAP=(
    "########################################"
    "#                                      #"
    "#   O      O          O                #"
    "#                         ###          #"
    "#  ###           O                     #"
    "#                                      #"
    "#       ###   ^^^^^                    #"
    "#                         O    E       #"
    "#                      #########       #"
    "# O                                    #"
    "#       ~~~~~~~~~~~~~~~~~~~~           #"
    "#       ============================   #"
    "#  ###                          ###    #"
    "#                  I                   #"
    "#        C                             #"
    "#   @              D                   #"
    "########################################"
    "########################################"
    "########################################"
    "########################################"
  )
  rings_total=6; rings_left=6
}

define_level_2() {
  LEVEL_MAP=(
    "########################################"
    "#                                      #"
    "# O         O      O        O     O    #"
    "#   ###               ###              #"
    "#         M                   ###      #"
    "#                                      #"
    "#  ^^^^       ~~~~~~~~~~~~~~~~~~~~     #"
    "#             ======================== #"
    "#  ###        ======================== #"
    "#                                      #"
    "#        I              D              #"
    "#                                      #"
    "#  C                          E        #"
    "#              ###########             #"
    "#                                      #"
    "#  @                                   #"
    "########################################"
    "########################################"
    "########################################"
    "########################################"
  )
  rings_total=5; rings_left=5
}

define_level_3() {
  LEVEL_MAP=(
    "########################################"
    "#                O       O             #"
    "#  ###                        ###      #"
    "#       O                 O            #"
    "#            ^^^                       #"
    "#                    M        M        #"
    "#  ~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~#"
    "#  ====================================#"
    "#                                      #"
    "#  ###    ###    ###    ###    ###     #"
    "#                                      #"
    "#  I                   D               #"
    "#              C                       #"
    "#                              E       #"
    "#  @           ###########             #"
    "########################################"
    "########################################"
    "########################################"
    "########################################"
    "########################################"
  )
  rings_total=4; rings_left=4
}

# Zero-fork level building primitives (safe for handcrafted and procedural levels)
_fill_rect() {         # _fill_rect r1 c1 r2 c2 ch
  local -i r1=$1 c1=$2 r2=$3 c2=$4 r w
  local ch=$5 run line
  (( r1 < 0 )) && r1=0; (( r2 >= LG_H )) && r2=$(( LG_H - 1 ))
  (( c1 < 0 )) && c1=0; (( c2 >= LG_W )) && c2=$(( LG_W - 1 ))
  (( r1 > r2 || c1 > c2 )) && return 0
  w=$(( c2 - c1 + 1 ))
  printf -v run '%*s' "$w" ''
  [[ "$ch" != ' ' ]] && run="${run// /$ch}"
  for (( r=r1; r<=r2; r++ )); do
    line="${LEVEL_MAP[$r]}"
    LEVEL_MAP[$r]="${line:0:c1}${run}${line:c2+1}"
  done
}

_place_platform() {    # _place_platform r c w [O|^]
  local -i r=$1 c=$2 w=$3 c2=$(( $2 + $3 - 1 )) mid
  local opt="${4:-}"
  (( w < 1 )) && return 0
  _fill_rect "$r" "$c" "$r" "$c2" '#'
  if [[ -n "$opt" && $r -ge 2 ]]; then
    mid=$(( c + w / 2 ))
    _cell_at $(( r - 1 )) "$mid"
    [[ "$_CA" == ' ' ]] && set_cell $(( r - 1 )) "$mid" "$opt"
  fi
}

_find_empty_near() {   # _find_empty_near r c radius [need_3x3] -> sets _FOUND_R, _FOUND_C
  local -i cr=$1 cc=$2 rad=$3 need3=${4:-0} d r c r1 c1 r2 c2 ok tr tc
  _FOUND_R=-1; _FOUND_C=-1
  for (( d=0; d<=rad; d++ )); do
    r1=$(( cr - d )); r2=$(( cr + d ))
    c1=$(( cc - d )); c2=$(( cc + d ))
    (( r1 < 1 )) && r1=1; (( r2 > LG_H - 2 )) && r2=$(( LG_H - 2 ))
    (( c1 < 1 )) && c1=1; (( c2 > LG_W - 2 )) && c2=$(( LG_W - 2 ))
    for (( r=r1; r<=r2; r++ )); do
      for (( c=c1; c<=c2; c++ )); do
        (( d > 0 && r > cr - d && r < cr + d && c > cc - d && c < cc + d )) && continue
        _cell_at "$r" "$c"
        [[ "$_CA" != ' ' ]] && continue
        if (( need3 )); then
          ok=1
          for (( tr=r-1; tr<=r+1; tr++ )); do
            for (( tc=c-1; tc<=c+1; tc++ )); do
              _cell_at "$tr" "$tc"
              [[ "$_CA" != ' ' ]] && { ok=0; break 2; }
            done
          done
          (( ok )) || continue
        fi
        _FOUND_R=$r; _FOUND_C=$c
        return 0
      done
    done
  done
  return 1
}

validate_level() {     # validate_level lvl [raw|post]
  local lvl=$1 mode="${2:-raw}" r c line ch
  local -i at_cnt=0 at_r=-1 at_c=-1 exit_cnt=0 ring_cnt=0 blocked
  local -a exit_rs=() exit_cs=()

  if (( ${#LEVEL_MAP[@]} != LG_H )); then
    echo "Invalid level $lvl: expected $LG_H rows, got ${#LEVEL_MAP[@]}." >&2
    return 1
  fi
  for (( r=0; r<LG_H; r++ )); do
    line="${LEVEL_MAP[$r]}"
    if (( ${#line} != LG_W )); then
      echo "Invalid level $lvl row $r: expected $LG_W cols, got ${#line}." >&2
      return 1
    fi
    for (( c=0; c<LG_W; c++ )); do
      ch="${line:$c:1}"
      case "$ch" in
        '@') at_cnt=$(( at_cnt + 1 )); at_r=$r; at_c=$c ;;
        'E') exit_cnt=$(( exit_cnt + 1 )); exit_rs+=("$r"); exit_cs+=("$c") ;;
        'O') ring_cnt=$(( ring_cnt + 1 )) ;;
      esac
    done
  done

  if [[ "$mode" == "raw" ]]; then
    if (( at_cnt != 1 )); then
      echo "Invalid level $lvl: expected exactly 1 spawn '@', got $at_cnt." >&2
      return 1
    fi
    _cell_at $(( at_r - 1 )) "$at_c"
    if [[ "$_CA" == '#' || "$_CA" == '^' ]]; then
      echo "Invalid level $lvl: spawn '@' at ($at_r,$at_c) blocked above by '$_CA'." >&2
      return 1
    fi
  fi

  if (( exit_cnt < 1 )); then
    echo "Invalid level $lvl: missing exit portal 'E'." >&2
    return 1
  fi
  for (( r=0; r<exit_cnt; r++ )); do
    blocked=1
    _cell_at $(( exit_rs[r] - 1 )) "${exit_cs[$r]}"; [[ "$_CA" != '#' ]] && blocked=0
    _cell_at $(( exit_rs[r] + 1 )) "${exit_cs[$r]}"; [[ "$_CA" != '#' ]] && blocked=0
    _cell_at "${exit_rs[$r]}" $(( exit_cs[r] - 1 )); [[ "$_CA" != '#' ]] && blocked=0
    _cell_at "${exit_rs[$r]}" $(( exit_cs[r] + 1 )); [[ "$_CA" != '#' ]] && blocked=0
    if (( blocked )); then
      echo "Invalid level $lvl: exit 'E' at (${exit_rs[$r]},${exit_cs[$r]}) is boxed in on all 4 sides." >&2
      return 1
    fi
  done

  if (( rings_total < 1 || ring_cnt != rings_total )); then
    echo "Invalid level $lvl: ring count mismatch (map=$ring_cnt, declared=$rings_total)." >&2
    return 1
  fi
}

# Reachability-aware procedural level generator for lvl >= 4.
# Builds a climbable spine (delta-row <= 3) first, then layers themed features.
generate_level() {
  local -i lvl=$1 r c w start_c i tries placed=0
  local -i infl_r=-1 infl_c=-1 exit_r=7 exit_c=33
  local solid_row empty_row theme
  local -a themes=(trampoline_tower water_basin mover_gauntlet spike_run)
  local -a tramp_cols=()
  theme="${themes[$(( (lvl - 4) % 4 ))]}"
  LEVEL_THEME="$theme"
  LEVEL_NAME="Level $lvl: ${theme//_/ }"
  LEVEL_MOVER_RANGE=5

  printf -v solid_row '%*s' "$LG_W" ''; solid_row="${solid_row// /#}"
  printf -v empty_row '%*s' $(( LG_W - 2 )) ''; empty_row="#${empty_row}#"

  LEVEL_MAP=()
  LEVEL_MAP[0]="$solid_row"
  for (( r=1; r<=15; r++ )); do LEVEL_MAP[$r]="$empty_row"; done
  for (( r=16; r<LG_H; r++ )); do LEVEL_MAP[$r]="$solid_row"; done

  # Safe spawn on floor left
  set_cell 15 3 '@'

  # Guaranteed climbable spine (rows 12, 9, 6, 3 => delta-row = 3 <= JUMP_SMALL clearance)
  local -a tiers=(12 9 6 3)
  local -i spine_c=5 step_dir=1 next_c extra_w extra_c
  for r in "${tiers[@]}"; do
    w=$(( 5 + (RANDOM % 3) ))
    start_c=$spine_c
    (( start_c + w > LG_W - 2 )) && start_c=$(( LG_W - 2 - w ))
    (( start_c < 2 )) && start_c=2
    _place_platform "$r" "$start_c" "$w"
    # Optional secondary ledge on the same tier
    if (( RANDOM % 2 == 0 )); then
      extra_w=$(( 4 + (RANDOM % 3) ))
      extra_c=$(( 2 + (RANDOM % (LG_W - extra_w - 3)) ))
      _place_platform "$r" "$extra_c" "$extra_w"
    fi
    # Advance spine horizontally within comfortable single-jump reach
    next_c=$(( start_c + step_dir * (6 + (RANDOM % 5)) ))
    if (( next_c > 28 )); then step_dir=-1; next_c=$(( start_c - 7 )); fi
    if (( next_c < 3 ));  then step_dir=1;  next_c=$(( start_c + 7 )); fi
    spine_c=$next_c
  done

  # Theme-specific layout features
  case "$theme" in
    trampoline_tower)
      start_c=$(( 9 + (RANDOM % 18) ))
      _fill_rect 16 "$start_c" 16 $(( start_c + 1 )) 'T'
      tramp_cols+=("$start_c" "$(( start_c + 1 ))")
      start_c=$(( (start_c + 10) % 20 + 10 ))
      if (( start_c + 1 <= LG_W - 3 )); then
        _fill_rect 16 "$start_c" 16 $(( start_c + 1 )) 'T'
        tramp_cols+=("$start_c" "$(( start_c + 1 ))")
      fi
      ;;
    water_basin)
      start_c=$(( 9 + (RANDOM % 18) ))
      _fill_rect 16 "$start_c" 16 $(( start_c + 1 )) 'T'
      tramp_cols+=("$start_c" "$(( start_c + 1 ))")
      w=$(( 12 + (RANDOM % 11) ))
      start_c=$(( 8 + (RANDOM % (LG_W - w - 10)) ))
      for (( c=start_c; c<start_c+w; c++ )); do
        _cell_at 10 "$c"; [[ "$_CA" == ' ' ]] && set_cell 10 "$c" '~'
        _cell_at 11 "$c"; [[ "$_CA" == ' ' ]] && set_cell 11 "$c" '='
      done
      # Place inflator with strict 3x3 clearance (row 14 is open between spine row 12 and floor 16)
      if _find_empty_near 14 14 6 1; then
        infl_r=$_FOUND_R; infl_c=$_FOUND_C
      else
        infl_r=14; infl_c=14
        _fill_rect $(( infl_r - 1 )) $(( infl_c - 1 )) $(( infl_r + 1 )) $(( infl_c + 1 )) ' '
      fi
      set_cell "$infl_r" "$infl_c" 'I'
      if _find_empty_near 15 26 6 0; then
        set_cell "$_FOUND_R" "$_FOUND_C" 'D'
      fi
      ;;
    *)
      start_c=$(( 9 + (RANDOM % 22) ))
      _fill_rect 16 "$start_c" 16 $(( start_c + 1 )) 'T'
      tramp_cols+=("$start_c" "$(( start_c + 1 ))")
      ;;
  esac

  # Exit portal in upper-right with guaranteed 3x3 clearance
  if _find_empty_near 6 33 5 1 && (( _FOUND_C >= 24 && _FOUND_C <= 37 )); then
    exit_r=$_FOUND_R; exit_c=$_FOUND_C
  else
    exit_r=7; exit_c=33
    _fill_rect $(( exit_r - 1 )) $(( exit_c - 1 )) $(( exit_r + 1 )) $(( exit_c + 1 )) ' '
  fi
  set_cell "$exit_r" "$exit_c" 'E'

  # Checkpoint in lower-middle open cell (outside E/I 3x3)
  if _find_empty_near 13 19 6 0; then
    r=$_FOUND_R; c=$_FOUND_C
    if ! (( (r >= exit_r - 1 && r <= exit_r + 1 && c >= exit_c - 1 && c <= exit_c + 1) ||
            (infl_r >= 0 && r >= infl_r - 1 && r <= infl_r + 1 && c >= infl_c - 1 && c <= infl_c + 1) )); then
      set_cell "$r" "$c" 'C'
    fi
  fi

  # Rings: 6..8 scaling gradually with level (outside E/I 3x3)
  local -i target_rings=$(( 4 + (lvl > 8 ? 4 : lvl / 2) ))
  for (( tries=0; tries<160 && placed<target_rings; tries++ )); do
    r=$(( 2 + (RANDOM % 12) )); c=$(( 2 + (RANDOM % 35) ))
    _cell_at "$r" "$c"
    [[ "$_CA" != ' ' ]] && continue
    (( r >= exit_r - 1 && r <= exit_r + 1 && c >= exit_c - 1 && c <= exit_c + 1 )) && continue
    (( infl_r >= 0 && r >= infl_r - 1 && r <= infl_r + 1 && c >= infl_c - 1 && c <= infl_c + 1 )) && continue
    set_cell "$r" "$c" 'O'
    placed=$(( placed + 1 ))
  done
  if (( placed == 0 )); then
    _find_empty_near 2 10 8 0 && { set_cell "$_FOUND_R" "$_FOUND_C" 'O'; placed=1; }
  fi
  rings_total=$placed; rings_left=$placed

  # Spikes: keep clear of spawn cols 1..7, E 3x3, I 3x3, and trampoline landing cols +-1
  local -i n_spikes=$(( 1 + (lvl - 4) / 2 ))
  [[ "$theme" == "spike_run" ]] && n_spikes=$(( n_spikes + 1 ))
  (( n_spikes > 4 )) && n_spikes=4
  local -i ok tc
  for (( i=0; i<n_spikes; i++ )); do
    w=$(( 2 + (RANDOM % 3) ))
    for (( tries=0; tries<35; tries++ )); do
      r=$(( 4 + (RANDOM % 10) )); start_c=$(( 8 + (RANDOM % (LG_W - w - 10)) ))
      ok=1
      for (( c=start_c; c<start_c+w; c++ )); do
        _cell_at "$r" "$c"
        [[ "$_CA" != ' ' ]] && { ok=0; break; }
        (( c >= 1 && c <= 7 )) && { ok=0; break; }
        (( r >= exit_r - 1 && r <= exit_r + 1 && c >= exit_c - 1 && c <= exit_c + 1 )) && { ok=0; break; }
        (( infl_r >= 0 && r >= infl_r - 1 && r <= infl_r + 1 && c >= infl_c - 1 && c <= infl_c + 1 )) && { ok=0; break; }
        if (( ${#tramp_cols[@]} > 0 )); then
          for tc in "${tramp_cols[@]}"; do
            (( c >= tc - 1 && c <= tc + 1 )) && { ok=0; break 2; }
          done
        fi
      done
      if (( ok )); then
        for (( c=start_c; c<start_c+w; c++ )); do set_cell "$r" "$c" '^'; done
        break
      fi
    done
  done

  # Moving obstacles: 1..4 (extra on mover_gauntlet), outside E/I 3x3
  local -i n_movers=$(( 1 + (lvl - 3) / 2 ))
  [[ "$theme" == "mover_gauntlet" ]] && n_movers=$(( n_movers + 1 ))
  (( n_movers > 4 )) && n_movers=4
  local -a mover_rows=(4 5 7 8 11)
  for (( i=0; i<n_movers; i++ )); do
    r="${mover_rows[$(( (i + lvl) % ${#mover_rows[@]} ))]}"
    for (( tries=0; tries<30; tries++ )); do
      c=$(( 8 + (RANDOM % 24) ))
      _cell_at "$r" "$c"
      [[ "$_CA" != ' ' ]] && continue
      (( r >= exit_r - 1 && r <= exit_r + 1 && c >= exit_c - 1 && c <= exit_c + 1 )) && continue
      (( infl_r >= 0 && r >= infl_r - 1 && r <= infl_r + 1 && c >= infl_c - 1 && c <= infl_c + 1 )) && continue
      set_cell "$r" "$c" 'M'; break
    done
  done
}

# Load an external .lvl file (optional name/theme/mover_range/rings headers + 20x40 grid)
load_external_level() {
  local fpath=$1 lvl=$2 line key val oo
  local -i in_map=0 decl_rings=-1 actual_rings=0
  local -a map_rows=()
  local saved_name="$LEVEL_NAME" saved_theme="$LEVEL_THEME"
  local -i saved_mr=$LEVEL_MOVER_RANGE saved_rt=$rings_total saved_rl=$rings_left
  LEVEL_NAME=""; LEVEL_THEME=""; LEVEL_MOVER_RANGE=5

  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    if (( ! in_map )); then
      [[ -z "$line" || "$line" == ';'* ]] && continue
      if [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
        key="${BASH_REMATCH[1],,}"; val="${BASH_REMATCH[2]}"
        case "$key" in
          name)  LEVEL_NAME="$val" ;;
          theme) LEVEL_THEME="$val" ;;
          mover_range)
            if [[ "$val" =~ ^[0-9]+$ ]]; then LEVEL_MOVER_RANGE=$val; fi ;;
          rings)
            if [[ "$val" =~ ^[0-9]+$ ]]; then decl_rings=$val; fi ;;
        esac
        continue
      fi
      in_map=1
    fi
    map_rows+=("$line")
    oo="${line//[^O]/}"
    actual_rings=$(( actual_rings + ${#oo} ))
  done < "$fpath"

  LEVEL_MAP=("${map_rows[@]+"${map_rows[@]}"}")
  if (( decl_rings >= 0 )); then
    rings_total=$decl_rings
  else
    rings_total=$actual_rings
  fi
  rings_left=$rings_total

  if ! validate_level "$lvl" raw; then
    LEVEL_NAME="$saved_name"; LEVEL_THEME="$saved_theme"
    LEVEL_MOVER_RANGE=$saved_mr; rings_total=$saved_rt; rings_left=$saved_rl
    return 1
  fi
  return 0
}

load_level() {
  local lvl=$1 _ldir="${BOUNCE_LEVEL_DIR:-${_LEVEL_DIR:-}}" _pad _cand=""
  local -i _loaded=0
  LEVEL_NAME=""; LEVEL_THEME=""; LEVEL_MOVER_RANGE=5

  if [[ -n "$_ldir" && "$lvl" =~ ^[0-9]+$ ]]; then
    printf -v _pad '%02d.lvl' "$lvl"
    if [[ -r "$_ldir/$_pad" ]]; then
      _cand="$_ldir/$_pad"
    elif [[ -r "$_ldir/${lvl}.lvl" ]]; then
      _cand="$_ldir/${lvl}.lvl"
    fi
    if [[ -n "$_cand" ]]; then
      if load_external_level "$_cand" "$lvl"; then
        _loaded=1
      else
        echo "Warning: ignoring invalid level file '$_cand' — falling back to built-in/generated level." >&2
      fi
    fi
  fi

  if (( ! _loaded )); then
    case $lvl in
      1) define_level_1 ;;
      2) define_level_2 ;;
      3) define_level_3 ;;
      *)
        [[ "$lvl" =~ ^[0-9]+$ ]] && (( lvl >= 4 )) || return 1
        generate_level "$lvl"
        ;;
    esac
    validate_level "$lvl" raw || return 1
  fi

  # Scan once per level for @ spawn and animated map tiles (~, E, C, T)
  _WATER_R=(); _WATER_C=(); _PORTAL_R=(); _PORTAL_C=(); _CHKPT_R=(); _CHKPT_C=(); _TRAMP_R=(); _TRAMP_C=()
  local r c line ch
  for r in "${!LEVEL_MAP[@]}"; do
    line="${LEVEL_MAP[$r]}"
    if [[ "$line" == *'@'* ]]; then
      local before="${line%%@*}"
      c=${#before}
      cx=$c; cy=$r
      _set_ball_pos "$r" "$c"
      LEVEL_MAP[$r]="${line:0:c} ${line:c+1}"
      line="${LEVEL_MAP[$r]}"
    fi
    if [[ "$line" == *'~'* || "$line" == *'E'* || "$line" == *'C'* || "$line" == *'T'* ]]; then
      for (( c=0; c<LG_W; c++ )); do
        ch="${line:$c:1}"
        case "$ch" in
          '~') _WATER_R+=("$r"); _WATER_C+=("$c") ;;
          'E') _PORTAL_R+=("$r"); _PORTAL_C+=("$c") ;;
          'C') _CHKPT_R+=("$r"); _CHKPT_C+=("$c") ;;
          'T') _TRAMP_R+=("$r"); _TRAMP_C+=("$c") ;;
        esac
      done
    fi
  done

  ball_r=$BALL_R_SMALL; is_large=0
  on_ground=0; in_water=0; portal_open=0; cheat_str=""
  reset_animations
  PREV_BALL_TR=-1; PREV_BALL_TC=-1
  PREV_MOV_TR=(); PREV_MOV_TC=()
  _SCREEN_INIT=0
}

# ════════════════════════════════════════════════════════════
#  MAP HELPERS
# ════════════════════════════════════════════════════════════
set_cell() {          # set_cell row col char
  local r=$1 c=$2 ch=$3
  local line="${LEVEL_MAP[$r]}"
  LEVEL_MAP[$r]="${line:0:c}${ch}${line:c+1}"
  _DIRTY_MR+=("$r"); _DIRTY_MC+=("$c")
}

# Issue #3 fix: inline map lookups — zero subshells in physics hot path
_cell_at() {   # _cell_at row col → sets global _CA
  local _r=$1 _c=$2
  if (( _r < 0 || _r >= ${#LEVEL_MAP[@]} || _c < 0 || _c >= LG_W )); then
    _CA='#'; return
  fi
  local _ln="${LEVEL_MAP[$_r]}"
  _CA="${_ln:$_c:1}"
}

is_solid() {
  _cell_at "$1" "$2"
  [[ "$_CA" == '#' || "$_CA" == 'T' ]]
}
is_water_cell() {
  _cell_at "$1" "$2"
  [[ "$_CA" == '~' || "$_CA" == '=' ]]
}

# Check whether ball footprint (1x1 small, 3x3 large) hits a tile kind (solid|T|^)
_footprint_has() {
  local kind=$1 cr=$2 cc=$3 rad=$(( ball_r - 1 )) dr dc
  for (( dr=-rad; dr<=rad; dr++ )); do
    for (( dc=-rad; dc<=rad; dc++ )); do
      _cell_at $(( cr + dr )) $(( cc + dc ))
      case "$kind" in
        solid) [[ "$_CA" == '#' || "$_CA" == 'T' ]] && return 0 ;;
        *)     [[ "$_CA" == "$kind" ]] && return 0 ;;
      esac
    done
  done
  return 1
}

# ════════════════════════════════════════════════════════════
#  FIXED-POINT SUB-CELL PHYSICS  (FP_SCALE=100, zero floats)
# ════════════════════════════════════════════════════════════
_set_ball_pos() {      # _set_ball_pos row col
  local -i r=$1 c=$2
  bx=$c; by=$r; prev_bx=$c; prev_by=$r
  fpx=$(( c * FP_SCALE + FP_HALF )); fpy=$(( r * FP_SCALE + FP_HALF ))
  prev_fpx=$fpx; prev_fpy=$fpy
  bvx=0; bvy=0; fpvx=0; fpvy=0
  _SYNC_BX=$bx; _SYNC_BY=$by; _SYNC_BVX=0; _SYNC_BVY=0
}

_sync_fp_in() {
  (( bx  != _SYNC_BX  )) && fpx=$(( bx * FP_SCALE + FP_HALF ))
  (( by  != _SYNC_BY  )) && fpy=$(( by * FP_SCALE + FP_HALF ))
  (( bvx != _SYNC_BVX )) && fpvx=$(( bvx * FP_SCALE ))
  (( bvy != _SYNC_BVY )) && fpvy=$(( bvy * FP_SCALE ))
}

_sync_fp_out() {
  bx=$(( fpx / FP_SCALE ))
  by=$(( fpy / FP_SCALE ))
  bvx=$(( fpvx / FP_SCALE ))
  bvy=$(( fpvy / FP_SCALE ))
  _SYNC_BX=$bx; _SYNC_BY=$by; _SYNC_BVX=$bvx; _SYNC_BVY=$bvy
}

physics_tick() {
  _sync_fp_in
  prev_bx=$bx; prev_by=$by
  prev_fpx=$fpx; prev_fpy=$fpy

  # Water check
  if is_water_cell $by $bx; then
    in_water=1
  else
    in_water=0
  fi

  # Gravity / buoyancy (fixed-point retains fractional velocity)
  if (( in_water )); then
    if (( is_large )); then
      (( fpvy -= BUOY_LARGE * FP_SCALE ))
    else
      (( fpvy += BUOY_SMALL * FP_SCALE ))
    fi
    (( fpvy = fpvy / 2 ))
    (( ${fpvx#-} > FP_SCALE )) && (( fpvx = fpvx * 3 / 4 ))
  else
    if (( !on_ground )); then
      (( fpvy += GRAVITY * FP_SCALE ))
      (( fpvy > MAX_FALL * FP_SCALE )) && fpvy=$(( MAX_FALL * FP_SCALE ))
    fi
  fi

  local -i target_fpx target_fpy target_bx target_by sx sy nx ny blocked spike_hit=0
  local -i rad=$(( ball_r - 1 ))
  local -i min_fp=$(( rad * FP_SCALE + FP_HALF ))
  local -i max_fpx=$(( (LG_W - 1 - rad) * FP_SCALE + FP_HALF ))
  local -i max_fpy=$(( (LG_H - 1 - rad) * FP_SCALE + FP_HALF ))

  # Horizontal swept fixed-point movement (1 cell per substep; prevents tunneling)
  if (( fpvx != 0 )); then
    target_fpx=$(( fpx + fpvx ))
    (( target_fpx < 0 )) && target_fpx=0
    target_bx=$(( target_fpx / FP_SCALE ))
    blocked=0
    if (( target_bx != bx )); then
      sx=$(( target_bx > bx ? 1 : -1 ))
      while (( bx != target_bx )); do
        nx=$(( bx + sx ))
        if _footprint_has solid "$by" "$nx"; then
          fpx=$(( bx * FP_SCALE + FP_HALF ))
          fpvx=$(( -fpvx / 2 ))
          blocked=1
          break
        fi
        bx=$nx
        if (( spikes_enabled && !invincible )) && _footprint_has '^' "$by" "$bx"; then
          fpx=$(( bx * FP_SCALE + FP_HALF ))
          spike_hit=1; blocked=1
          break
        fi
      done
    fi
    (( !blocked )) && fpx=$target_fpx
  fi

  # Vertical swept fixed-point movement (1 cell per substep; prevents tunneling)
  on_ground=0
  if (( !spike_hit )); then
    if (( fpvy != 0 )); then
      target_fpy=$(( fpy + fpvy ))
      (( target_fpy < 0 )) && target_fpy=0
      target_by=$(( target_fpy / FP_SCALE ))
      blocked=0
      if (( target_by != by )); then
        sy=$(( target_by > by ? 1 : -1 ))
        while (( by != target_by )); do
          ny=$(( by + sy ))
          if (( sy > 0 )) && _footprint_has 'T' "$ny" "$bx"; then
            fpy=$(( by * FP_SCALE + FP_HALF ))
            fpvy=$(( -TRAMP_BOOST * FP_SCALE ))
            on_ground=0; blocked=1
            BALL_FX_KIND="STRETCH"; BALL_FX_TTL=3
            _spawn_burst "$ny" "$bx" "$C_TRAMP" 4
            break
          elif _footprint_has solid "$ny" "$bx"; then
            fpy=$(( by * FP_SCALE + FP_HALF ))
            if (( sy > 0 )); then
              (( fpvy >= 2 * FP_SCALE )) && { BALL_FX_KIND="SQUASH"; BALL_FX_TTL=3; }
              fpvy=$(( -fpvy / 2 ))
              (( ${fpvy#-} < 2 * FP_SCALE )) && fpvy=0 && on_ground=1
            else
              fpvy=$(( -fpvy / 3 ))
            fi
            blocked=1
            break
          fi
          by=$ny
          if (( spikes_enabled && !invincible )) && _footprint_has '^' "$by" "$bx"; then
            fpy=$(( by * FP_SCALE + FP_HALF ))
            blocked=1
            break
          fi
        done
      fi
      (( !blocked )) && fpy=$target_fpy
    else
      if _footprint_has 'T' $(( by + 1 )) "$bx"; then
        fpvy=$(( -TRAMP_BOOST * FP_SCALE )); on_ground=0
        BALL_FX_KIND="STRETCH"; BALL_FX_TTL=3
        _spawn_burst $(( by + 1 )) "$bx" "$C_TRAMP" 4
      elif _footprint_has solid $(( by + 1 )) "$bx"; then
        on_ground=1
      fi
    fi
  fi

  (( fpx < min_fp ))  && fpx=$min_fp  && (( fpvx = -fpvx ))
  (( fpx > max_fpx )) && fpx=$max_fpx && (( fpvx = -fpvx ))
  (( fpy < min_fp ))  && fpy=$min_fp  && (( fpvy = -fpvy / 2 ))
  (( fpy > max_fpy )) && fpy=$max_fpy && fpvy=0 && on_ground=1

  _sync_fp_out

  # Record motion trail when cell changes (presentation only; disabled in LOW/MONO)
  if (( FX_LEVEL >= 2 && (bx != prev_bx || by != prev_by) )); then
    _push_trail "$prev_by" "$prev_bx"
  fi
}

# ════════════════════════════════════════════════════════════
#  BOUNDED NEON ANIMATION ENGINE (presentation only, zero forks)
# ════════════════════════════════════════════════════════════
reset_animations() {
  GAME_TICK=0; ANIM_TICK=0
  FX_RING_R=-1; FX_RING_C=-1; FX_RING_TTL=0; FX_RING_COL=""
  SCORE_FLASH_TTL=0; BALL_FX_TTL=0; BALL_FX_KIND=""
  _TRAIL_R=(-1 -1 -1 -1); _TRAIL_C=(-1 -1 -1 -1); _TRAIL_TTL=(0 0 0 0); _TRAIL_HEAD=0
  _PT_TTL=(0 0 0 0 0 0 0 0)
  _FLOAT_R=-1; _FLOAT_C=-1; _FLOAT_TTL=0; _FLOAT_TXT=""; _FLOAT_COL=""
}

_push_trail() {
  _TRAIL_R[$_TRAIL_HEAD]=$1
  _TRAIL_C[$_TRAIL_HEAD]=$2
  _TRAIL_TTL[$_TRAIL_HEAD]=$(( FX_LEVEL >= 3 ? 6 : 4 ))
  _TRAIL_HEAD=$(( (_TRAIL_HEAD + 1) % _TRAIL_MAX ))
}

_spawn_burst() {       # _spawn_burst row col color count
  (( FX_LEVEL < 2 )) && return 0
  local -i r=$1 c=$2 cnt=${4:-4} spawned=0 i
  local col=$3
  local -a drs=(-1 0 1 0 -1 1 -1 1) dcs=(0 1 0 -1 1 -1 -1 1)
  (( cnt > _PT_MAX )) && cnt=$_PT_MAX
  for (( i=0; i<_PT_MAX && spawned<cnt; i++ )); do
    if (( _PT_TTL[i] <= 0 )); then
      _PT_R[$i]=$(( r + drs[spawned] ))
      _PT_C[$i]=$(( c + dcs[spawned] ))
      _PT_DR[$i]=${drs[$spawned]}
      _PT_DC[$i]=${dcs[$spawned]}
      _PT_TTL[$i]=$(( FX_LEVEL >= 3 ? 6 : 4 ))
      _PT_COL[$i]="$col"
      spawned=$(( spawned + 1 ))
    fi
  done
}

_spawn_float() {       # _spawn_float row col text color
  (( FX_LEVEL < 2 )) && return 0
  local -i r=$1 c=$2
  (( r < 1 )) && r=1
  (( r > LG_H - 2 )) && r=$(( LG_H - 2 ))
  (( c < 1 )) && c=1
  (( c > LG_W - 2 )) && c=$(( LG_W - 2 ))
  _FLOAT_R=$r; _FLOAT_C=$c; _FLOAT_TXT="$3"; _FLOAT_COL="$4"
  _FLOAT_TTL=10
}

update_animations() {
  ANIM_TICK=$(( (ANIM_TICK + 1) % 60000 ))
  (( SCORE_FLASH_TTL > 0 )) && SCORE_FLASH_TTL=$(( SCORE_FLASH_TTL - 1 ))
  (( BALL_FX_TTL > 0 )) && BALL_FX_TTL=$(( BALL_FX_TTL - 1 ))
  local -i i
  if (( FX_LEVEL >= 2 )); then
    for (( i=0; i<_TRAIL_MAX; i++ )); do
      (( _TRAIL_TTL[i] > 0 )) && _TRAIL_TTL[$i]=$(( _TRAIL_TTL[i] - 1 ))
    done
    for (( i=0; i<_PT_MAX; i++ )); do
      if (( _PT_TTL[i] > 0 )); then
        _PT_TTL[$i]=$(( _PT_TTL[i] - 1 ))
        if (( ANIM_TICK % 2 == 0 )); then
          _PT_R[$i]=$(( _PT_R[i] + _PT_DR[i] ))
          _PT_C[$i]=$(( _PT_C[i] + _PT_DC[i] ))
        fi
      fi
    done
    if (( _FLOAT_TTL > 0 )); then
      _FLOAT_TTL=$(( _FLOAT_TTL - 1 ))
      if (( _FLOAT_TTL % 4 == 0 && _FLOAT_R > 1 )); then
        _FLOAT_R=$(( _FLOAT_R - 1 ))
      fi
    fi
  fi
}

# ════════════════════════════════════════════════════════════
#  INTERACTIONS
# ════════════════════════════════════════════════════════════
try_inflate() {
  (( is_large )) && return 0
  local dr dc
  # Verify 3x3 large-ball footprint is clear of solid cells — zero subshells
  for (( dr=-1; dr<=1; dr++ )); do
    for (( dc=-1; dc<=1; dc++ )); do
      is_solid $(( by + dr )) $(( bx + dc )) && return 0
    done
  done
  ball_r=$BALL_R_LARGE
  is_large=1
  _spawn_float $(( by - 1 )) "$bx" "LARGE" "$C_BALL_L"
}

check_interactions() {
  # Spikes use the exact visual ball footprint (no invisible death aura)
  if (( spikes_enabled && !invincible )) && _footprint_has '^' "$by" "$bx"; then
    do_pop
    return $?
  fi
  local r c
  for (( r=by-ball_r; r<=by+ball_r; r++ )); do
    for (( c=bx-ball_r; c<=bx+ball_r; c++ )); do
      _cell_at $r $c   # inline — no subshell (issue #3)
      case "$_CA" in
        O) set_cell $r $c ' '; (( rings_left-- )); (( score+=100 ))
           SCORE_FLASH_TTL=8
           FX_RING_R=$r; FX_RING_C=$c; FX_RING_COL="$C_RING_GLOW"
           FX_RING_TTL=${#BA_EFFECT_RING_FRAMES[@]}
           _spawn_burst "$r" "$c" "$C_RING_GLOW" 4
           _spawn_float "$r" "$c" "+100" "$C_RING_GLOW"
           if (( rings_left == 0 )); then
             portal_open=1
             _notify_portal   # issue #6: portal-opened notification
           fi ;;
        E)   (( portal_open )) && return 2 ;;
        I)   try_inflate ;;
        D)   ball_r=$BALL_R_SMALL; is_large=0 ;;
        C)   cx=$bx; cy=$by; set_cell $r $c ' '
             FX_RING_R=$r; FX_RING_C=$c; FX_RING_COL="$C_CHKPT"
             FX_RING_TTL=${#BA_EFFECT_RING_FRAMES[@]}
             _spawn_burst "$r" "$c" "$C_CHKPT" 4
             _spawn_float "$r" "$c" "${BA_NOTIFICATIONS[checkpoint]:-CKPT}" "$C_CHKPT" ;;
      esac
    done
  done
  return 0
}

# ════════════════════════════════════════════════════════════
#  MOVING OBSTACLES
# ════════════════════════════════════════════════════════════
init_movers() {
  MOV_X=(); MOV_Y=(); MOV_DX=(); MOV_RANGE=(); MOV_ORIG_X=()
  local -i r c base_r="${LEVEL_MOVER_RANGE:-5}" lc rc d mrange
  local line
  (( base_r < 0 )) && base_r=0
  for (( r=0; r<${#LEVEL_MAP[@]}; r++ )); do
    line="${LEVEL_MAP[$r]}"
    for (( c=0; c<${#line}; c++ )); do
      if [[ "${line:c:1}" == 'M' ]]; then
        lc=0; rc=0
        for (( d=1; d<=base_r; d++ )); do
          is_solid "$r" $(( c - d )) && break
          lc=$d
        done
        for (( d=1; d<=base_r; d++ )); do
          is_solid "$r" $(( c + d )) && break
          rc=$d
        done
        mrange=$(( lc < rc ? lc : rc ))
        MOV_X+=("$c"); MOV_Y+=("$r"); MOV_DX+=(1); MOV_RANGE+=("$mrange"); MOV_ORIG_X+=("$c")
        set_cell "$r" "$c" ' '
      fi
    done
  done
}

update_movers() {
  local i prev_mx mx my mx_min mx_max
  # Match visual ball footprint (0 small 1x1, 1 large 3x3) so movers have no invisible kill aura
  local pad=$(( ball_r - 1 ))
  local bx_min=$(( prev_bx < bx ? prev_bx : bx ))
  local bx_max=$(( prev_bx > bx ? prev_bx : bx ))
  local by_min=$(( prev_by < by ? prev_by : by ))
  local by_max=$(( prev_by > by ? prev_by : by ))
  local hit=0

  for (( i=0; i<${#MOV_X[@]}; i++ )); do
    prev_mx=${MOV_X[$i]}
    (( MOV_X[i] += MOV_DX[i] ))

    if (( MOV_X[i] >= MOV_ORIG_X[i] + MOV_RANGE[i] )); then
      MOV_X[i]=$(( MOV_ORIG_X[i] + MOV_RANGE[i] ))
      MOV_DX[i]=-1
    elif (( MOV_X[i] <= MOV_ORIG_X[i] - MOV_RANGE[i] )); then
      MOV_X[i]=$(( MOV_ORIG_X[i] - MOV_RANGE[i] ))
      MOV_DX[i]=1
    fi

    mx=${MOV_X[$i]}; my=${MOV_Y[$i]}
    mx_min=$(( prev_mx < mx ? prev_mx : mx ))
    mx_max=$(( prev_mx > mx ? prev_mx : mx ))

    # Swept L-path collision check (horizontal leg at prev_by, vertical leg at bx)
    hit=0
    if (( bx_min - pad <= mx_max && mx_min - pad <= bx_max &&
          prev_by - pad <= my && my - pad <= prev_by )); then
      hit=1
    elif (( bx - pad <= mx_max && mx_min - pad <= bx &&
            by_min - pad <= my && my - pad <= by_max )); then
      hit=1
    fi
    if (( hit )); then
      (( invincible )) || { do_pop; return $?; }
    fi
  done
  return 0
}

# ════════════════════════════════════════════════════════════
#  NOTIFICATIONS  (issue #6)
# ════════════════════════════════════════════════════════════
_notify_portal() {
  local label="${BA_NOTIFICATIONS[portal]:-PORTAL OPEN}"
  local msg="  ${G_STAR}  ALL RINGS COLLECTED ${G_DASH} ${label}!  ${G_STAR}  "
  local col=$(( (COLS - ${#msg}) / 2 ))
  local row=$(( ROWS / 2 ))
  (( col < 1 )) && col=1
  (( row < 1 )) && row=1
  local _buf=""
  local _col_esc="${TC[$C_PORTAL_ACC]:-${TC[226]:-}}"
  printf -v _buf '\e[%d;%dH%s%s%s%s' "$row" "$col" "$_col_esc" "$T_BOLD" "${msg:0:COLS}" "$T_RST"
  printf '%s' "$_buf" >&5
  read -t 1.5 <&4 2>/dev/null || true   # FIFO sleep: never steals a keypress
  NEED_CLEAR_RENDER=1
}

# ════════════════════════════════════════════════════════════
#  DEATH / RESPAWN
# ════════════════════════════════════════════════════════════
do_pop() {
  (( lives-- ))
  local -i tr=$(( MAP_TOP + by * SCALE_Y )) tc=$(( 1 + bx * SCALE_X ))
  if (( FX_LEVEL >= 2 && ${_FD4_OPEN:-0} )); then
    local -a frames=("$G_PLAYER_HURT" "*" "$G_RING_COLLECT")
    local f
    for f in "${frames[@]}"; do
      FB=""
      _FRAME_OV=()
      render_hud 0
      _put_overlay "$tr" "$tc" "${TC[$C_LIVES]:-}${T_BOLD}${f}${T_RST}"
      _put_overlay $(( tr - 1 )) "$tc" "${TC[$C_WARN]:-}${f}${T_RST}"
      _put_overlay $(( tr + 1 )) "$tc" "${TC[$C_WARN]:-}${f}${T_RST}"
      _put_overlay "$tr" $(( tc - 1 )) "${TC[$C_WARN]:-}${f}${T_RST}"
      _put_overlay "$tr" $(( tc + 1 )) "${TC[$C_WARN]:-}${f}${T_RST}"
      _flush_overlays
      [[ -n "$FB" ]] && printf '%s' "$FB" >&5
      FB=""
      read -t 0.12 <&4 2>/dev/null || true
      (( RESIZE_PENDING )) && break
    done
  else
    FB=""
    _FRAME_OV=()
    render_hud 0
    _put_overlay "$tr" "$tc" "${TC[$C_LIVES]:-}${T_BOLD}${G_PLAYER_HURT}${T_RST}"
    _flush_overlays
    [[ -n "$FB" ]] && printf '%s' "$FB" >&5
    FB=""
    (( ${_FD4_OPEN:-0} )) && { read -t 0.4 <&4 2>/dev/null || true; }
  fi
  if (( lives <= 0 )); then
    return 10
  else
    _set_ball_pos "$cy" "$cx"
    on_ground=0; in_water=0
    reset_animations
    # Staged death burst cells are cleanly restored on next dirty-cell frame (zero full-screen flicker)
    return 1
  fi
}

# ════════════════════════════════════════════════════════════
#  GAME-OVER SCREEN  (issue #10 — richer panel)
# ════════════════════════════════════════════════════════════
_draw_game_over() {
  local rings_got=$(( rings_total - rings_left ))
  local rings_lbl="${rings_got} / ${rings_total}"
  local spikes_lbl="ON"
  (( spikes_enabled )) || spikes_lbl="OFF"
  local r=$(( ROWS/2 - 4 )) c=$(( COLS/2 - 20 ))
  (( r < 1 )) && r=1
  (( c < 1 )) && c=1
  local bar; printf -v bar '%*s' 40 ''; bar="${bar// /$G_BOX_H}"
  {
    clr_scr
    move_to $r          $c; fg $C_LIVES; attr_bold; printf '%s%s%s' "$G_BOX_TL" "$bar" "$G_BOX_TR"
    move_to $(( r+1 ))  $c; printf '%s' "$G_BOX_V"; fg $C_LIVES; printf '  %s  GAME OVER  %s  ' "$G_STAR" "$G_STAR"; fg $C_MUTED; printf '%21s' ''; fg $C_LIVES; printf '%s' "$G_BOX_V"
    move_to $(( r+2 ))  $c; printf '%s%s%s' "$G_BOX_ML" "$bar" "$G_BOX_MR"
    move_to $(( r+3 ))  $c; fg $C_HUD; attr_rst; printf '%s  Level Reached  : %-6d%*s%s' "$G_BOX_V" "$current_level" 15 '' "$G_BOX_V"
    move_to $(( r+4 ))  $c; printf '%s  Rings Collected: %-10s%*s%s' "$G_BOX_V" "$rings_lbl" 11 '' "$G_BOX_V"
    move_to $(( r+5 ))  $c; printf '%s  Final Score    : %06d%*s%s' "$G_BOX_V" "$score" 15 '' "$G_BOX_V"
    move_to $(( r+6 ))  $c; printf '%s  S %s Spikes     : %-3s%*s%s' "$G_BOX_V" "$G_ARROW_R" "$spikes_lbl" 18 '' "$G_BOX_V"
    move_to $(( r+7 ))  $c; fg $C_LIVES; printf '%s%s%s' "$G_BOX_ML" "$bar" "$G_BOX_MR"
    move_to $(( r+8 ))  $c; fg $C_WIN;   printf '%s  R %s Restart   %s   Q %s Quit%*s%s' "$G_BOX_V" "$G_ARROW_R" "$G_SEP" "$G_ARROW_R" 12 '' "$G_BOX_V"
    move_to $(( r+9 ))  $c; fg $C_LIVES; printf '%s%s%s' "$G_BOX_BL" "$bar" "$G_BOX_BR"
    attr_rst
    printf '%s' "$T_CNORM"
  } >&5
  _CURSOR_HIDDEN=0
}

game_over_screen() {
  if (( ROWS < MIN_ROWS || COLS < MIN_COLS )); then
    render_too_small
  else
    _draw_game_over
  fi
  _reset_esc_parser
  local k=""
  while true; do
    if (( RESIZE_PENDING )); then
      RESIZE_PENDING=0
      update_term_size
      recalc_scale
      if (( ROWS < MIN_ROWS || COLS < MIN_COLS )); then
        render_too_small
      else
        _draw_game_over
      fi
    fi
    if ! IFS= read -rsn1 k <&3; then
      (( RESIZE_PENDING )) && continue
      return 0
    fi
    if [[ "$_ESC_STATE" != "NORMAL" || "$k" == $'\e' ]]; then
      _feed_esc_byte "$k"
      continue
    fi
    case "${k,,}" in
      r) printf '%s' "$T_CIVIS" >&5; _CURSOR_HIDDEN=1; return 10 ;;
      s) spikes_enabled=$(( 1 - spikes_enabled )); _draw_game_over ;;
      q) return 0 ;;
    esac
  done
}

_animate_level_clear() {
  (( FX_LEVEL < 2 || !${_FD4_OPEN:-0} )) && return 0
  local label="${BA_NOTIFICATIONS[level_clear]:-LEVEL CLEAR}"
  local f tr=$(( ROWS / 2 )) tc msg
  for f in "${BA_EFFECT_LEVEL_CLEAR_FRAMES[@]}"; do
    [[ "${BA_GLYPH_MODE:-unicode}" == "ascii" && "$f" != [[:ascii:]] ]] && f='*'
    msg="  ${f}  ${label} ${G_DASH} LEVEL $(( current_level + 1 ))  ${f}  "
    tc=$(( (COLS - ${#msg}) / 2 )); (( tc < 1 )) && tc=1
    printf '\e[%d;%dH%s%s%s%s' "$tr" "$tc" "${TC[$C_WIN]:-}" "$T_BOLD" "${msg:0:COLS}" "$T_RST" >&5
    read -t 0.12 <&4 2>/dev/null || true
    (( RESIZE_PENDING )) && break
  done
}

next_level() {
  _animate_level_clear
  (( current_level++ ))
  if ! load_level "$current_level" 2>/dev/null; then
    {
      clr_scr; move_to 10 10; fg $C_WIN; attr_bold
      printf "  %s  YOU WIN!  All levels complete!  Final score: %d  %s" "$G_STAR" "$score" "$G_STAR"
      attr_rst
    } >&5
    read -t 3 <&4 2>/dev/null || true
    return 20
  fi
  init_movers
  return 0
}

# ════════════════════════════════════════════════════════════
#  DIRTY-CELL RENDERING ENGINE (zero forks; single flush/frame)
# ════════════════════════════════════════════════════════════
declare FB=""   # frame buffer

# Previous rendered screen cache (flat index tr * _SCR_STRIDE + tc)
declare -a SCREEN_CELL=()
declare -i _SCR_STRIDE=82 _SCREEN_INIT=0
declare _PREV_HUD1="" _PREV_FOOTER=""
# Dynamic overlay cells: staged per frame in _FRAME_OV so stationary overlays emit 0 bytes.
declare -a _OV_TR=() _OV_TC=()
declare -A _FRAME_OV=()
# Map cells mutated by set_cell() since last frame
declare -a _DIRTY_MR=() _DIRTY_MC=()

# Legacy ghost-trail trackers kept synced for resize/test compatibility
declare -i PREV_BALL_TR=-1 PREV_BALL_TC=-1
declare -a PREV_MOV_TR=() PREV_MOV_TC=()

_cup() { printf -v _s '\e[%d;%dH' "$1" "$2"; FB+="$_s"; }  # 1-based row,col
_fg()  { FB+="${TC[$1]:-}"; }                                 # zero forks
_rst() { FB+="$T_RST"; }
_bld() { FB+="$T_BOLD"; }
_str() { FB+="$*"; }
_eol() { FB+="$T_EL"; }   # erase to end-of-line via cached terminfo el (issue #4)

# Write one cell into FB only if its rendered bytes differ from SCREEN_CELL cache.
_put_cell() {
  local -i tr=$1 tc=$2 k
  (( tr < 1 || tr >= ROWS || tc < 1 || tc > COLS )) && return 0
  k=$(( tr * _SCR_STRIDE + tc ))
  if [[ "${SCREEN_CELL[$k]:-}" != "$3" ]]; then
    SCREEN_CELL[$k]="$3"
    printf -v _s '\e[%d;%dH' "$tr" "$tc"
    FB+="${_s}$3"
  fi
}

_put_overlay() {
  local -i tr=$1 tc=$2
  (( tr < MAP_TOP || tr >= ROWS || tc < 1 || tc > COLS )) && return 0
  _FRAME_OV["$tr:$tc"]="$3"
}

# Render one logical map cell (r, c) into its SCALE_X x SCALE_Y tile footprint via _put_cell.
_draw_map_cell() {
  local -i r=$1 c=$2 tr tc dx dy
  (( r < 0 || r >= LG_H || c < 0 || c >= LG_W )) && return 0
  (( tr = MAP_TOP + r * SCALE_Y ))
  (( tc = 1 + c * SCALE_X ))
  (( tr < MAP_TOP || tr >= ROWS || tc < 1 || tc > COLS )) && return 0
  local line="${LEVEL_MAP[$r]}"
  local cell="${line:$c:1}" out="" out_bot="" w_g
  case "$cell" in
    '#')
      if (( r > 0 && r < 15 && c > 0 && c < LG_W - 1 )); then
        if (( SCALE_Y >= 2 )); then
          out="${TC[$C_PLATFORM]:-}${G_PLAT_TOP}${T_RST}"
          out_bot="${TC[$C_WALL]:-}${G_PLAT_BOT}${T_RST}"
        else
          out="${TC[$C_PLATFORM]:-}${G_PLATFORM}${T_RST}"
        fi
        for (( dx=0; dx<SCALE_X; dx++ )); do
          _put_cell "$tr" $(( tc + dx )) "$out"
          if (( SCALE_Y >= 2 )); then
            for (( dy=1; dy<SCALE_Y-1; dy++ )); do _put_cell $(( tr + dy )) $(( tc + dx )) "$out"; done
            _put_cell $(( tr + SCALE_Y - 1 )) $(( tc + dx )) "$out_bot"
          fi
        done
      else
        out="${TC[$C_WALL]:-}${G_WALL}${T_RST}"
        for (( dy=0; dy<SCALE_Y; dy++ )); do
          for (( dx=0; dx<SCALE_X; dx++ )); do
            _put_cell $(( tr + dy )) $(( tc + dx )) "$out"
          done
        done
      fi
      return 0 ;;
    'T')
      local t_col="$C_TRAMP"
      (( FX_LEVEL >= 2 && (ANIM_TICK / 5) % 2 )) && t_col="$C_HUD_VAL"
      out="${TC[$t_col]:-}${T_BOLD}${G_TRAMP}${T_RST}"
      if (( SCALE_Y >= 2 )); then
        out_bot="${TC[$C_TRAMP]:-}${G_PLAT_TOP}${T_RST}"
        for (( dx=0; dx<SCALE_X; dx++ )); do
          _put_cell "$tr" $(( tc + dx )) "$out_bot"
          _put_cell $(( tr + 1 )) $(( tc + dx )) "$out"
        done
      else
        for (( dx=0; dx<SCALE_X; dx++ )); do
          _put_cell "$tr" $(( tc + dx )) "$out"
        done
      fi
      return 0 ;;
    '^')
      if (( spikes_enabled )); then
        _put_cell "$tr" "$tc" "${TC[$C_SPIKE]:-}${T_BOLD}${G_HAZARD}${T_RST}"
        if (( SCALE_X >= 2 )); then
          for (( dx=1; dx<SCALE_X; dx++ )); do
            _put_cell "$tr" $(( tc + dx )) "${TC[$C_LIVES]:-}${G_SPIKE_BASE}${T_RST}"
          done
        fi
        if (( SCALE_Y >= 2 )); then
          for (( dx=0; dx<SCALE_X; dx++ )); do
            _put_cell $(( tr + SCALE_Y - 1 )) $(( tc + dx )) "${TC[$C_LIVES]:-}${G_SPIKE_BASE}${T_RST}"
          done
        fi
      else
        for (( dy=0; dy<SCALE_Y; dy++ )); do
          for (( dx=0; dx<SCALE_X; dx++ )); do _put_cell $(( tr + dy )) $(( tc + dx )) " "; done
        done
      fi
      return 0 ;;
    '~')
      if (( FX_LEVEL >= 2 )); then
        case $(( (c + ANIM_TICK / 3) % 3 )) in
          0) w_g="$G_WATER_TOP"; out="${TC[$C_PLATFORM]:-}${w_g}${T_RST}" ;;
          1) w_g="$G_WATER_ALT"; out="${TC[$C_WATER]:-}${w_g}${T_RST}" ;;
          *) w_g="$G_WATER_WAVE"; out="${TC[$C_PLATFORM]:-}${w_g}${T_RST}" ;;
        esac
      else
        out="${TC[$C_WATER]:-}${G_WATER_TOP}${T_RST}"
      fi
      for (( dx=0; dx<SCALE_X; dx++ )); do
        _put_cell "$tr" $(( tc + dx )) "$out"
      done
      return 0 ;;
    '=')
      # Deeper water body tint than the brighter meniscus (~)
      out="${TC[$C_WALL]:-}${G_WATER_FILL}${T_RST}"
      for (( dy=0; dy<SCALE_Y; dy++ )); do
        for (( dx=0; dx<SCALE_X; dx++ )); do
          _put_cell $(( tr + dy )) $(( tc + dx )) "$out"
        done
      done
      return 0 ;;
    'O') out="${TC[$C_RING]:-}${G_RING}${T_RST}" ;;
    'E') if (( portal_open )); then
           local p_g="$G_PORTAL_IN" p_c="$C_PORTAL_ON"
           if (( ${#BA_EFFECT_PORTAL_FRAMES[@]} > 0 )); then
             p_g="${BA_EFFECT_PORTAL_FRAMES[ (ANIM_TICK / 3) % ${#BA_EFFECT_PORTAL_FRAMES[@]} ]}"
           fi
           (( (ANIM_TICK / 3) % 2 )) && p_c="$C_PORTAL_ACC"
           out="${TC[$p_c]:-}${T_BOLD}${p_g}${T_RST}"
         elif (( rings_left == 1 )); then
           # Telegraph: 1 ring left — pulse portal in warning/glow cue
           if (( (ANIM_TICK / 3) % 2 )); then
             out="${TC[$C_WARN]:-}${T_BOLD}${G_PORTAL_IN}${T_RST}"
           else
             out="${TC[$C_RING_GLOW]:-}${G_RING_EMPTY}${T_RST}"
           fi
         else
           out="${TC[$C_PORTAL_OFF]:-}${G_RING_EMPTY}${T_RST}"
         fi ;;
    'I') out="${TC[$C_PIPE_U]:-}${T_BOLD}${G_PIPE_U}${T_RST}" ;;
    'D') out="${TC[$C_PIPE_D]:-}${T_BOLD}${G_PIPE_D}${T_RST}" ;;
    'C') if (( FX_LEVEL >= 2 && (ANIM_TICK / 6) % 2 )); then
           out="${TC[$C_WIN]:-}${T_BOLD}${G_CHKPT}${T_RST}"
         else
           out="${TC[$C_CHKPT]:-}${G_CHKPT}${T_RST}"
         fi ;;
    *)   out=" " ;;
  esac
  _put_cell "$tr" "$tc" "$out"
}

# Diff previous overlays against _FRAME_OV: restore only vacated cells (including scaled sub-cells).
_flush_overlays() {
  local -i i tr tc mr mc
  local key
  for (( i=0; i<${#_OV_TR[@]}; i++ )); do
    tr=${_OV_TR[$i]}; tc=${_OV_TC[$i]}
    [[ -n "${_FRAME_OV[$tr:$tc]:-}" ]] && continue
    if (( tr >= MAP_TOP && tr < ROWS && tc >= 1 && tc <= COLS )); then
      mr=$(( (tr - MAP_TOP) / SCALE_Y ))
      mc=$(( (tc - 1) / SCALE_X ))
      if (( mr >= 0 && mr < LG_H && mc >= 0 && mc < LG_W )); then
        if (( (tr - MAP_TOP) % SCALE_Y == 0 && (tc - 1) % SCALE_X == 0 )); then
          _draw_map_cell "$mr" "$mc"
        else
          _cell_at "$mr" "$mc"
          case "$_CA" in
            '#'|'T'|'^'|'~'|'=') _draw_map_cell "$mr" "$mc" ;;
            *) _put_cell "$tr" "$tc" " " ;;
          esac
        fi
        continue
      fi
    fi
    _put_cell "$tr" "$tc" " "
  done
  _OV_TR=(); _OV_TC=()
  for key in "${!_FRAME_OV[@]}"; do
    tr="${key%%:*}"; tc="${key#*:}"
    _OV_TR+=("$tr"); _OV_TC+=("$tc")
    _put_cell "$tr" "$tc" "${_FRAME_OV[$key]}"
  done
  _FRAME_OV=()
}

# Neon arcade HUD: strictly width-bounded to COLS to prevent wrapping on 72-79 col terminals.
render_hud() {
  local -i force=${1:-0} i got=$(( rings_total - rings_left )) filled=0 vis=0
  (( rings_total > 0 )) && filled=$(( got * 4 / rings_total ))
  (( filled > 4 )) && filled=4
  (( filled < 0 )) && filled=0

  local bar="" rings_str score_str lvl_str size_lbl="SM" score_col="$C_HUD_VAL"
  for (( i=0; i<filled; i++ )); do bar+="$G_BAR_FULL"; done
  for (( i=filled; i<4; i++ )); do bar+="$G_BAR_EMPTY"; done
  (( is_large )) && size_lbl="LG"
  (( SCORE_FLASH_TTL > 0 && SCORE_FLASH_TTL % 2 == 0 )) && score_col="$C_WIN"
  printf -v rings_str "%d/%d" "$got" "$rings_total"
  printf -v score_str "Score %06d" "$score"
  lvl_str="Lvl ${current_level}"

  local hud=""
  hud+="${TC[$C_HUD_TITLE]:-}${T_BOLD}BOUNCE${T_RST} "; vis=7
  hud+="${TC[$C_LIVES]:-}"
  for (( i=0; i<lives; i++ )); do hud+="${G_HEART_FULL} "; done
  for (( i=lives; i<3; i++ )); do hud+="${G_HEART_EMPTY} "; done
  vis=$(( vis + 6 ))

  hud+="${TC[$C_MUTED]:-}${G_SEP} ${TC[$C_RING]:-}${G_RING} ${TC[$C_HUD_VAL]:-}${rings_str} "
  vis=$(( vis + 5 + ${#rings_str} ))
  if (( portal_open )); then
    hud+="${TC[$C_PORTAL_ACC]:-}${T_BOLD}[OPEN]${T_RST}"
  else
    hud+="${TC[$C_MUTED]:-}[${TC[$C_RING]:-}${bar}${TC[$C_MUTED]:-}]"
  fi
  vis=$(( vis + 6 ))

  if (( vis + 3 + ${#score_str} <= COLS )); then
    hud+=" ${TC[$C_MUTED]:-}${G_SEP} ${TC[$score_col]:-}"
    (( SCORE_FLASH_TTL > 0 )) && hud+="$T_BOLD"
    hud+="${score_str}${T_RST}"
    vis=$(( vis + 3 + ${#score_str} ))
  fi
  if (( vis + 3 + ${#lvl_str} <= COLS )); then
    hud+=" ${TC[$C_MUTED]:-}${G_SEP} ${TC[$C_HUD]:-}${lvl_str}"
    vis=$(( vis + 3 + ${#lvl_str} ))
  fi
  if (( vis + 5 <= COLS )); then
    hud+=" ${TC[$C_MUTED]:-}${G_SEP} "
    if (( is_large )); then
      hud+="${TC[$C_BALL_L]:-}${T_BOLD}${size_lbl}${T_RST}"
    else
      hud+="${TC[$C_BALL_S]:-}${size_lbl}${T_RST}"
    fi
    vis=$(( vis + 5 ))
  fi
  if (( invincible && vis + 6 <= COLS )); then
    hud+=" ${TC[$C_MUTED]:-}${G_SEP} ${TC[$C_HUD_VAL]:-}"
    (( ANIM_TICK / 4 % 2 == 0 )) && hud+="$T_BOLD"
    hud+="INV${T_RST}"
  fi

  if (( force )) || [[ "$hud" != "$_PREV_HUD1" ]]; then
    _PREV_HUD1="$hud"
    _cup 1 1; FB+="${hud}${T_RST}${T_EL}"
  fi

  if (( force )); then
    _cup 2 1
    local sep; printf -v sep '%*s' "$COLS" ''; sep="${sep// /$G_HLINE}"
    _fg $C_MUTED; _str "$sep"; _rst
  fi
}

render_map() {
  local -i r c
  for (( r=0; r<LG_H; r++ )); do
    (( MAP_TOP + r * SCALE_Y >= ROWS )) && break
    for (( c=0; c<LG_W; c++ )); do
      (( 1 + c * SCALE_X > COLS )) && break
      _draw_map_cell "$r" "$c"
    done
  done
  _DIRTY_MR=(); _DIRTY_MC=()
}

# Incremental dirty-cell map update: redraws only changed cells + animated tiles.
render_dirty_map() {
  local -i i
  for (( i=0; i<${#_DIRTY_MR[@]}; i++ )); do
    _draw_map_cell "${_DIRTY_MR[$i]}" "${_DIRTY_MC[$i]}"
  done
  _DIRTY_MR=(); _DIRTY_MC=()

  if (( FX_LEVEL >= 2 && ANIM_TICK % 3 == 0 )); then
    for (( i=0; i<${#_WATER_R[@]}; i++ )); do
      _draw_map_cell "${_WATER_R[$i]}" "${_WATER_C[$i]}"
    done
  fi
  if (( (portal_open || rings_left == 1) && ANIM_TICK % 3 == 0 )); then
    for (( i=0; i<${#_PORTAL_R[@]}; i++ )); do
      _draw_map_cell "${_PORTAL_R[$i]}" "${_PORTAL_C[$i]}"
    done
  fi
  if (( FX_LEVEL >= 2 && ANIM_TICK % 5 == 0 )); then
    for (( i=0; i<${#_TRAMP_R[@]}; i++ )); do
      _draw_map_cell "${_TRAMP_R[$i]}" "${_TRAMP_C[$i]}"
    done
  fi
  if (( FX_LEVEL >= 2 && ANIM_TICK % 6 == 0 )); then
    for (( i=0; i<${#_CHKPT_R[@]}; i++ )); do
      _draw_map_cell "${_CHKPT_R[$i]}" "${_CHKPT_C[$i]}"
    done
  fi
}

# Bounded tick-driven effects: trails, shockwaves, particles, clamped floating popups.
render_effects() {
  local -i i tr tc r c
  # 1. Ball motion trails (bounds-checked before terminal projection)
  if (( FX_LEVEL >= 2 )); then
    for (( i=0; i<_TRAIL_MAX; i++ )); do
      if (( _TRAIL_TTL[i] > 0 )); then
        r=${_TRAIL_R[$i]}; c=${_TRAIL_C[$i]}
        (( r < 0 || r >= LG_H || c < 0 || c >= LG_W )) && continue
        tr=$(( MAP_TOP + r * SCALE_Y ))
        tc=$(( 1 + c * SCALE_X ))
        if (( _TRAIL_TTL[i] > 2 )); then
          _put_overlay "$tr" "$tc" "${TC[$C_BALL_L]:-}${G_TRAIL_1}${T_RST}"
        else
          _put_overlay "$tr" "$tc" "${TC[$C_MUTED]:-}${G_TRAIL_2}${T_RST}"
        fi
      fi
    done
  fi

  # 2. Ring & checkpoint pickup flash + 1-step cardinal shockwave (FX_LEVEL >= 2)
  if (( FX_RING_TTL > 0 )); then
    local -i n=${#BA_EFFECT_RING_FRAMES[@]}
    local rcol="${FX_RING_COL:-$C_RING_GLOW}"
    if (( n > 0 && FX_RING_R >= 0 && FX_RING_R < LG_H && FX_RING_C >= 0 && FX_RING_C < LG_W )); then
      local -i idx=$(( n - FX_RING_TTL ))
      (( idx < 0 )) && idx=0
      (( idx >= n )) && idx=$(( n - 1 ))
      tr=$(( MAP_TOP + FX_RING_R * SCALE_Y ))
      tc=$(( 1 + FX_RING_C * SCALE_X ))
      local g="${BA_EFFECT_RING_FRAMES[$idx]}"
      [[ "${BA_GLYPH_MODE:-unicode}" == "ascii" && "$g" != [[:ascii:]] ]] && g="$G_RING_COLLECT"
      _put_overlay "$tr" "$tc" "${TC[$rcol]:-}${T_BOLD}${g}${T_RST}"
      if (( FX_LEVEL >= 2 )); then
        local sw_g="+" pair
        (( FX_RING_TTL == 1 )) && sw_g="$G_TRAIL_2"
        local -i sr sc
        for pair in "-1:0" "1:0" "0:-1" "0:1"; do
          sr=$(( FX_RING_R + ${pair%:*} ))
          sc=$(( FX_RING_C + ${pair#*:} ))
          (( sr < 0 || sr >= LG_H || sc < 0 || sc >= LG_W )) && continue
          is_solid "$sr" "$sc" && continue
          _put_overlay $(( MAP_TOP + sr * SCALE_Y )) $(( 1 + sc * SCALE_X )) "${TC[$rcol]:-}${sw_g}${T_RST}"
        done
      fi
    fi
    FX_RING_TTL=$(( FX_RING_TTL - 1 ))
  fi

  # 3. Particle bursts (ring bursts & trampoline sparks)
  if (( FX_LEVEL >= 2 )); then
    for (( i=0; i<_PT_MAX; i++ )); do
      if (( _PT_TTL[i] > 0 )); then
        r=${_PT_R[$i]}; c=${_PT_C[$i]}
        (( r < 0 || r >= LG_H || c < 0 || c >= LG_W )) && continue
        tr=$(( MAP_TOP + r * SCALE_Y ))
        tc=$(( 1 + c * SCALE_X ))
        local pg="$G_RING_COLLECT"
        (( _PT_TTL[i] <= 2 )) && pg="$G_TRAIL_2"
        _put_overlay "$tr" "$tc" "${TC[${_PT_COL[$i]}]:-}${T_BOLD}${pg}${T_RST}"
      fi
    done
  fi

  # 4. Floating score / status popup (strictly clamped inside [MAP_TOP..ROWS-1] x [1..COLS])
  if (( FX_LEVEL >= 2 && _FLOAT_TTL > 0 && _FLOAT_R >= 0 )); then
    local -i len=${#_FLOAT_TXT} ch_i
    tr=$(( MAP_TOP + _FLOAT_R * SCALE_Y ))
    tc=$(( 1 + _FLOAT_C * SCALE_X ))
    (( tr < MAP_TOP )) && tr=$MAP_TOP
    (( tr >= ROWS )) && tr=$(( ROWS - 1 ))
    (( tc + len - 1 > COLS )) && tc=$(( COLS - len + 1 ))
    (( tc < 1 )) && tc=1
    for (( ch_i=0; ch_i<len; ch_i++ )); do
      _put_overlay "$tr" $(( tc + ch_i )) "${TC[$_FLOAT_COL]:-}${T_BOLD}${_FLOAT_TXT:$ch_i:1}${T_RST}"
    done
  fi
}

render_movers() {
  local -i i tr tc mc_i lo hi
  local mg="$G_MOVER" mc="$C_ENEMY"
  if (( FX_LEVEL >= 2 && (ANIM_TICK / 4) % 2 )); then
    mg="$G_MOVER_ALT"
    mc="$C_SPIKE"
  fi
  for (( i=0; i<${#MOV_X[@]}; i++ )); do
    (( tr = MAP_TOP + MOV_Y[i] * SCALE_Y ))
    # Telegraph patrol rails in HIGH mode (FX_LEVEL >= 3) on empty cells only
    if (( FX_LEVEL >= 3 )); then
      lo=$(( MOV_ORIG_X[i] - MOV_RANGE[i] )); (( lo < 1 )) && lo=1
      hi=$(( MOV_ORIG_X[i] + MOV_RANGE[i] )); (( hi > LG_W - 2 )) && hi=$(( LG_W - 2 ))
      for (( mc_i=lo; mc_i<=hi; mc_i++ )); do
        (( mc_i == MOV_X[i] )) && continue
        _cell_at "${MOV_Y[$i]}" "$mc_i"
        [[ "$_CA" == ' ' ]] && _put_overlay "$tr" $(( 1 + mc_i * SCALE_X )) "${TC[$C_MUTED]:-}${G_TRAIL_2}${T_RST}"
      done
    fi
    (( tc = 1 + MOV_X[i] * SCALE_X ))
    PREV_MOV_TR[$i]=$tr; PREV_MOV_TC[$i]=$tc
    _put_overlay "$tr" "$tc" "${TC[$mc]:-}${T_BOLD}${mg}${T_RST}"
  done
}

# Render ball: supports sub-cell interpolation for BOTH small & large ball + squash/stretch feedback.
render_ball() {
  local -i ctr ctc tr tc dr dc rr cc
  local pg bcol="$C_BALL_S"
  if (( bvx > 0 || fpvx > 0 )); then
    pg="$G_PLAYER_R"
  elif (( bvx < 0 || fpvx < 0 )); then
    pg="$G_PLAYER_L"
  elif (( (bvy < 0 || fpvy < 0) && !on_ground )); then
    pg="$G_PLAYER_JUMP"
  else
    pg="$G_PLAYER_IDLE"
  fi

  # Squash/stretch visual feedback on landing impact or jump/trampoline launch (2-3 ticks)
  if (( BALL_FX_TTL > 0 && FX_LEVEL >= 2 )); then
    if [[ "$BALL_FX_KIND" == "SQUASH" ]]; then
      pg="$G_BALL_SQUASH"
      bcol="$C_HUD_VAL"
    elif [[ "$BALL_FX_KIND" == "STRETCH" ]]; then
      pg="$G_PLAYER_JUMP"
      bcol="$C_BALL_L"
    fi
  fi

  if (( is_large )); then
    local lcol="$C_BALL_L"
    [[ "$BALL_FX_KIND" == "SQUASH" && "$BALL_FX_TTL" -gt 0 && "$FX_LEVEL" -ge 2 ]] && lcol="$C_HUD_VAL"
    ctr=$(( MAP_TOP + by * SCALE_Y ))
    ctc=$(( 1 + bx * SCALE_X ))
    PREV_BALL_TR=$ctr; PREV_BALL_TC=$ctc
    # Keep 3x3 visual footprint strictly anchored to logical (by+dr, bx+dc) so _flush_overlays matches 1:1
    for (( dr=-1; dr<=1; dr++ )); do
      for (( dc=-1; dc<=1; dc++ )); do
        rr=$(( by + dr )); cc=$(( bx + dc ))
        (( rr < 0 || rr >= LG_H || cc < 0 || cc >= LG_W )) && continue
        is_solid "$rr" "$cc" && continue
        tr=$(( MAP_TOP + rr * SCALE_Y ))
        tc=$(( 1 + cc * SCALE_X ))
        if (( dr == 0 && dc == 0 )); then
          _put_overlay "$tr" "$tc" "${TC[$lcol]:-}${T_BOLD}${pg}${T_RST}"
        elif (( dr == 0 || dc == 0 )); then
          _put_overlay "$tr" "$tc" "${TC[$C_BALL_S]:-}${T_BOLD}${G_BALL_SIDE}${T_RST}"
        else
          _put_overlay "$tr" "$tc" "${TC[$lcol]:-}${G_BALL_CORNER}${T_RST}"
        fi
      done
    done
    # Only add tracked horizontal rim when SCALE_X >= 3 and adjacent logical cells are open
    if (( SCALE_X >= 3 )); then
      (( bx > 0 )) && ! is_solid "$by" $(( bx - 1 )) && _put_overlay "$ctr" $(( ctc - 1 )) "${TC[$C_BALL_S]:-}${G_BALL_CORNER}${T_RST}"
      (( bx < LG_W - 1 )) && ! is_solid "$by" $(( bx + 1 )) && _put_overlay "$ctr" $(( ctc + 1 )) "${TC[$C_BALL_S]:-}${G_BALL_CORNER}${T_RST}"
    fi
  else
    # Display-only sub-cell interpolation for 1x1 ball when SCALE > 1 (never clips into solid tiles)
    if (( FX_LEVEL >= 2 && (SCALE_X > 1 || SCALE_Y > 1) && _RENDER_ALPHA > 0 )); then
      local -i disp_x=$(( prev_fpx + (fpx - prev_fpx) * _RENDER_ALPHA / 100 ))
      local -i disp_y=$(( prev_fpy + (fpy - prev_fpy) * _RENDER_ALPHA / 100 ))
      ctr=$(( MAP_TOP + (disp_y - FP_HALF) * SCALE_Y / FP_SCALE ))
      ctc=$(( 1 + (disp_x - FP_HALF) * SCALE_X / FP_SCALE ))
    else
      ctr=$(( MAP_TOP + by * SCALE_Y ))
      ctc=$(( 1 + bx * SCALE_X ))
    fi
    PREV_BALL_TR=$ctr; PREV_BALL_TC=$ctc
    _put_overlay "$ctr" "$ctc" "${TC[$bcol]:-}${T_BOLD}${pg}${T_RST}"
  fi
}

# Issue #9: persistent footer with dedicated dirty check & exact display-column threshold (68 cols).
render_footer() {
  local -i force=${1:-0}
  local ftr=""
  if (( COLS >= 68 )); then
    ftr="${TC[$C_MUTED]:-}  A/D:Move ${G_SEP} Space/W:Jump ${G_SEP} I/D-pipe:Size ${G_SEP} Rings:"
    ftr+="${TC[$C_RING]:-}${G_RING}${TC[$C_MUTED]:-}${G_SEP}Portal:${TC[$C_PORTAL_ON]:-}${G_PORTAL_IN}${TC[$C_MUTED]:-}  Q:Quit"
  else
    local short="  A/D:Move ${G_SEP} Space/W:Jump ${G_SEP} Q:Quit"
    ftr="${TC[$C_MUTED]:-}${short:0:COLS}"
  fi
  if (( force )) || [[ "$ftr" != "$_PREV_FOOTER" ]]; then
    _PREV_FOOTER="$ftr"
    _cup "$ROWS" 1; FB+="${ftr}${T_RST}${T_EL}"
  fi
}

render_too_small() {
  local l1="Too small: ${COLS}x${ROWS} (min ${MIN_COLS}x${MIN_ROWS})"
  local l2="Resize terminal or press Q to quit."
  FB="$T_CLR"
  if (( COLS > 0 && ROWS > 0 )); then
    _cup 1 1; _fg $C_LIVES; _bld; _str "${l1:0:COLS}"; _rst
    if (( ROWS >= 2 )); then
      _cup 2 1; _fg $C_MUTED; _str "${l2:0:COLS}"; _rst
    fi
  fi
  printf '%s' "$FB" >&5
  FB=""
  _SCREEN_INIT=0
}

full_render() {
  local -i clear_first=${1:-0}
  FB=""
  _FRAME_OV=()
  if (( clear_first || NEED_CLEAR_RENDER || !_SCREEN_INIT )); then
    SCREEN_CELL=()
    _OV_TR=(); _OV_TC=()
    _DIRTY_MR=(); _DIRTY_MC=()
    _PREV_HUD1=""; _PREV_FOOTER=""
    _SCR_STRIDE=$(( COLS + 2 ))
    _SCREEN_INIT=1
    NEED_CLEAR_RENDER=0
    FB+="$T_CLR"
    render_hud 1
    render_map
    render_effects
    render_movers
    render_ball
    _flush_overlays
    render_footer 1
  else
    render_dirty_map
    render_hud 0
    render_effects
    render_movers
    render_ball
    _flush_overlays
    render_footer 0
  fi
  if [[ -n "$FB" ]]; then
    printf '%s' "$FB" >&5
    FB=""
  fi
}

# ════════════════════════════════════════════════════════════
#  INPUT  (ULSAH §3 – stty raw; fd 3 = controlling terminal,
#          opened once at startup with  exec 3<>/dev/tty )
# ════════════════════════════════════════════════════════════

# Held-key state (persist across frames for smooth movement)
declare -i KEY_LEFT=0 KEY_RIGHT=0 KEY_JUMP=0

# Jump buffer: number of ticks the jump input remains active
# ("coyote time" — forgives pressing jump a frame before landing)
declare -i JUMP_BUFFER=0
readonly JUMP_BUFFER_TICKS=4

_process_key() {              # handle one decoded key string
  local k="$1"
  case "$k" in
    LEFT)  KEY_LEFT=1  ;;
    RIGHT) KEY_RIGHT=1 ;;
    JUMP)  KEY_JUMP=1; JUMP_BUFFER=$JUMP_BUFFER_TICKS ;;
    QUIT)  term_cleanup; exit 0 ;;
  esac

  # Cheat-code accumulator (only on printable single chars)
  if [[ "${#k}" -eq 1 && "$k" =~ ^[0-9]$ ]]; then
    cheat_str="${cheat_str}${k}"
    if (( ${#cheat_str} > 6 )); then
      cheat_str="${cheat_str: -6}"
    fi
    if [[ "$cheat_str" == "787898" ]]; then
      invincible=$(( 1 - invincible ))
      cheat_str=""
    fi
  fi
}

# Stateful escape-sequence parser (survives fragmented reads across frames).
# States: NORMAL | ESC | SS3 | CSI | CSI_DISCARD
declare _ESC_STATE="NORMAL"
declare _ESC_BUF=""
declare _ESC_KEY=""
declare -i _ESC_IDLE_TICKS=0
readonly _ESC_MAX_BUF=32

_reset_esc_parser() {
  _ESC_STATE="NORMAL"
  _ESC_BUF=""
  _ESC_KEY=""
  _ESC_IDLE_TICKS=0
}

# Feed one byte into the escape state machine. Sets _ESC_KEY to LEFT/RIGHT/JUMP or "".
# Never emits raw bytes from incomplete, malformed, or overflowed sequences to normal input.
_feed_esc_byte() {
  local ch="$1" _ord=0
  _ESC_KEY=""
  _ESC_IDLE_TICKS=0

  if [[ "$ch" == $'\e' ]]; then
    _ESC_STATE="ESC"
    _ESC_BUF=""
    return 0
  fi

  case "$_ESC_STATE" in
    ESC)
      if [[ "$ch" == '[' ]]; then
        _ESC_STATE="CSI"
        _ESC_BUF=""
      elif [[ "$ch" == 'O' ]]; then
        _ESC_STATE="SS3"
        _ESC_BUF=""
      else
        # 2-byte ESC sequence (e.g. Alt+q): safely discarded.
        _ESC_STATE="NORMAL"
        _ESC_BUF=""
      fi
      ;;
    SS3)
      case "$ch" in
        D) _ESC_KEY="LEFT"  ;;
        C) _ESC_KEY="RIGHT" ;;
        A) _ESC_KEY="JUMP"  ;;
        # SS3 Down (B) and F1-F4 (P/Q/R/S) are consumed and ignored.
      esac
      _ESC_STATE="NORMAL"
      _ESC_BUF=""
      ;;
    CSI)
      if [[ -z "$ch" ]]; then
        # Malformed/NUL byte inside CSI: stay in discard mode until CSI final byte or new ESC.
        _ESC_STATE="CSI_DISCARD"
        _ESC_BUF=""
        return 0
      fi
      printf -v _ord '%d' "'$ch"
      if (( _ord >= 0x40 && _ord <= 0x7E )); then
        # Complete ECMA-48 CSI sequence: parameters/intermediates + final byte.
        local seq="${_ESC_BUF}${ch}"
        case "$seq" in
          D) _ESC_KEY="LEFT"  ;;
          C) _ESC_KEY="RIGHT" ;;
          A) _ESC_KEY="JUMP"  ;;
          # Modified arrows (1;5D), Kitty Ctrl (57442u/57448u), CSI ending in 'q', etc. ignored.
        esac
        _ESC_STATE="NORMAL"
        _ESC_BUF=""
      elif (( _ord >= 0x20 && _ord <= 0x3F )); then
        if (( ${#_ESC_BUF} < _ESC_MAX_BUF )); then
          _ESC_BUF+="$ch"
        else
          # Overflow: enter discard state until CSI final byte; never leak bytes to gameplay.
          _ESC_STATE="CSI_DISCARD"
          _ESC_BUF=""
        fi
      else
        # Malformed byte inside CSI: enter discard state so trailing bytes (e.g. 'q') never leak.
        _ESC_STATE="CSI_DISCARD"
        _ESC_BUF=""
      fi
      ;;
    CSI_DISCARD)
      if [[ -z "$ch" ]]; then
        return 0
      fi
      printf -v _ord '%d' "'$ch"
      # Remain in CSI_DISCARD until a valid ECMA-48 final byte (or new ESC handled above).
      if (( _ord >= 0x40 && _ord <= 0x7E )); then
        _ESC_STATE="NORMAL"
      fi
      ;;
    *)
      _ESC_STATE="NORMAL"
      _ESC_BUF=""
      ;;
  esac
}

read_input() {
  # Reset held keys each frame then re-assert from queued input
  # (keys not seen this frame will naturally go to 0)
  KEY_LEFT=0; KEY_RIGHT=0; KEY_JUMP=0

  local raw=""
  local -i count=0
  # Poll fd 3 with read -t 0 (never consumes bytes), then consume 1 byte per step.
  # Cap per frame so held keys cannot starve rendering.
  while (( count < 128 )) && read -t 0 <&3 2>/dev/null; do
    IFS= read -rsn1 -t 0.02 raw <&3 2>/dev/null || break
    count=$(( count + 1 ))
    if [[ "$_ESC_STATE" != "NORMAL" || "$raw" == $'\e' ]]; then
      _feed_esc_byte "$raw"
      if [[ -n "$_ESC_KEY" ]]; then
        _process_key "$_ESC_KEY"
      fi
    else
      case "${raw,,}" in
        a) _process_key LEFT  ;;
        d) _process_key RIGHT ;;
        'w'|' ') _process_key JUMP ;;
        q) _process_key QUIT ;;
        [0-9]) _process_key "$raw" ;;
        # Ignore control characters (Ctrl+C/D/Q/S/Z/NUL, etc.) and unbound keys.
      esac
    fi
  done

  # Expire abandoned escape states if no bytes arrive for consecutive frames
  # (2 frames ~= 160ms for bare ESC; 4 frames ~= 320ms for fragmented CSI/SS3).
  if (( count == 0 )) && [[ "$_ESC_STATE" != "NORMAL" ]]; then
    _ESC_IDLE_TICKS=$(( _ESC_IDLE_TICKS + 1 ))
    local -i max_idle=4
    if [[ "$_ESC_STATE" == "ESC" ]]; then
      max_idle=2
    fi
    if (( _ESC_IDLE_TICKS >= max_idle )); then
      _reset_esc_parser
    fi
  fi

  # Decay jump buffer each tick (errexit-safe arithmetic assignment)
  if (( JUMP_BUFFER > 0 )); then
    JUMP_BUFFER=$(( JUMP_BUFFER - 1 ))
  fi
}

apply_input() {
  _sync_fp_in
  local -i max_fp=$(( MAX_HSPD * FP_SCALE ))
  # Horizontal: 1-cell tap precision in fixed-point, snappy reversal, smooth decay
  if (( KEY_LEFT )); then
    (( fpvx -= (fpvx > 0 ? 2 * FP_SCALE : FP_SCALE) ))
    (( fpvx < -max_fp )) && fpvx=$(( -max_fp ))
  elif (( KEY_RIGHT )); then
    (( fpvx += (fpvx < 0 ? 2 * FP_SCALE : FP_SCALE) ))
    (( fpvx > max_fp )) && fpvx=$max_fp
  else
    if (( fpvx > FP_SCALE )); then
      (( fpvx -= FP_SCALE ))
    elif (( fpvx < -FP_SCALE )); then
      (( fpvx += FP_SCALE ))
    else
      fpvx=0
    fi
  fi

  # Jump: use buffer so pressing jump slightly before landing still works
  if (( JUMP_BUFFER > 0 )); then
    if (( on_ground )); then
      fpvy=$(( (is_large ? -JUMP_LARGE : -JUMP_SMALL) * FP_SCALE ))
      BALL_FX_KIND="STRETCH"; BALL_FX_TTL=2
      JUMP_BUFFER=0
    elif (( in_water )); then
      (( fpvy -= 3 * FP_SCALE ))
      BALL_FX_KIND="STRETCH"; BALL_FX_TTL=2
      JUMP_BUFFER=0
    fi
  fi
  bvx=$(( fpvx / FP_SCALE ))
  bvy=$(( fpvy / FP_SCALE ))
  _SYNC_BVX=$bvx; _SYNC_BVY=$bvy
}

# ════════════════════════════════════════════════════════════
#  TITLE SCREEN
# ════════════════════════════════════════════════════════════
_wait_title_key() {
  # Read the initial keypress on the title screen and preserve any incomplete
  # escape state so delayed CSI/SS3 bytes arriving in gameplay are safely consumed.
  local _any=""
  _TITLE_KEY=""
  IFS= read -rsn1 _any <&3 || return 0
  _TITLE_KEY="$_any"
  if [[ "$_any" == $'\e' ]]; then
    _feed_esc_byte "$_any"
    local _drain=""
    local -i _d=0
    while (( _d < 64 )) && [[ "$_ESC_STATE" != "NORMAL" ]] && read -t 0 <&3 2>/dev/null; do
      IFS= read -rsn1 -t 0.02 _drain <&3 2>/dev/null || break
      _d=$(( _d + 1 ))
      _feed_esc_byte "$_drain"
    done
  fi
}

title_screen() {
  local _spikes_lbl _spikes_col
  local -a _logo=()
  local -i logo_w logo_c menu_c li
  while true; do
    if (( spikes_enabled )); then
      _spikes_lbl="ON "; _spikes_col=$C_SPIKE
    else
      _spikes_lbl="OFF"; _spikes_col=$C_WIN
    fi
    if [[ "${BA_GLYPH_MODE:-unicode}" == "ascii" ]]; then
      _logo=(
        "####    ###   #   #  #   #   ####  #####"
        "#   #  #   #  #   #  ##  #  #      #    "
        "####   #   #  #   #  # # #  #      #### "
        "#   #  #   #  #   #  #  ##  #      #    "
        "####    ###    ###   #   #   ####  #####"
      )
      logo_w=40
    else
      _logo=(
        "██████╗  ██████╗ ██╗   ██╗███╗   ██╗ ██████╗███████╗"
        "██╔══██╗██╔═══██╗██║   ██║████╗  ██║██╔════╝██╔════╝"
        "██████╔╝██║   ██║██║   ██║██╔██╗ ██║██║     █████╗  "
        "██╔══██╗██║   ██║██║   ██║██║╚██╗██║██║     ██╔══╝  "
        "██████╔╝╚██████╔╝╚██████╔╝██║ ╚████║╚██████╗███████╗"
        "╚═════╝  ╚═════╝  ╚═════╝ ╚═╝  ╚═══╝ ╚═════╝╚══════╝"
      )
      logo_w=52
    fi
    logo_c=$(( (COLS - logo_w) / 2 + 1 )); (( logo_c < 1 )) && logo_c=1
    menu_c=$(( (COLS - 50) / 2 + 1 ));     (( menu_c < 2 )) && menu_c=2
    {
      clr_scr
      fg $C_HUD_TITLE; attr_bold
      for (( li=0; li<${#_logo[@]}; li++ )); do
        move_to $(( 2 + li )) "$logo_c"; printf '%s' "${_logo[$li]}"
      done
      attr_rst
      move_to 10 "$menu_c"; fg $C_BALL_S; attr_bold; printf '%s' "$G_PLAYER_IDLE"; attr_rst
      printf ' Small   '; fg $C_BALL_L; attr_bold; printf '%s' "$G_PLAYER_IDLE"; attr_rst; printf ' Large   '
      fg $C_TRAMP; attr_bold; printf '%s' "$G_TRAMP"; attr_rst; printf ' Bounce  '
      fg $C_PIPE_U; printf '%s' "$G_PIPE_U"; attr_rst; printf '/'; fg $C_PIPE_D; printf '%s' "$G_PIPE_D"; attr_rst; printf ' Size  '
      fg $C_ENEMY; attr_bold; printf '%s' "$G_MOVER"; attr_rst; printf ' Mover'
      move_to 12 "$menu_c"; printf "A / %s      Move left" "$G_ARROW_L"
      move_to 13 "$menu_c"; printf "D / %s      Move right" "$G_ARROW_R"
      move_to 14 "$menu_c"; printf "Space/W/%s  Jump | Swim underwater" "$G_ARROW_U"
      move_to 15 "$menu_c"; fg $C_RING; printf '%s' "$G_RING"; attr_rst; printf " Collect all rings to unlock "; fg $C_PORTAL_ON; printf '%s' "$G_PORTAL_IN"; attr_rst; printf " portal"
      move_to 17 "$menu_c"; printf "S          Spikes: "; fg "$_spikes_col"; attr_bold; printf '[%s]' "$_spikes_lbl"; attr_rst
      # issue #5: cheat code removed from display (accumulator still works)
      move_to 19 "$menu_c"; fg $C_WIN; attr_bold; printf "Press any key to play!"; attr_rst   # issue #8
    } >&5
    _wait_title_key
    if [[ "${_TITLE_KEY,,}" == "s" ]]; then
      spikes_enabled=$(( 1 - spikes_enabled ))
      continue
    fi
    break
  done
}

# ════════════════════════════════════════════════════════════
#  MAIN LOOP
# ════════════════════════════════════════════════════════════
# Fixed-timestep physics accumulator + deadline-paced render loop (zero drift, zero forks)
_pace_frame() {
  local -i sleep_us
  local slp
  _now_us
  _NEXT_DEADLINE_US=$(( _NEXT_DEADLINE_US + FRAME_DT_US ))
  if (( _NEXT_DEADLINE_US < _NOW_US - FRAME_DT_US * 2 )); then
    _NEXT_DEADLINE_US=$(( _NOW_US + FRAME_DT_US ))
  fi
  sleep_us=$(( _NEXT_DEADLINE_US - _NOW_US ))
  if (( sleep_us > 1000 )); then
    printf -v slp '%d.%06d' $(( sleep_us / 1000000 )) $(( sleep_us % 1000000 ))
    read -t "$slp" <&4 2>/dev/null || true
  fi
}

start_game() {
  current_level=1; score=0; lives=3; invincible=0
  KEY_LEFT=0; KEY_RIGHT=0; KEY_JUMP=0; JUMP_BUFFER=0
  TERM_TOO_SMALL=0; NEED_CLEAR_RENDER=0
  _ACCUM_US=0; _RENDER_ALPHA=0; _PHYS_STEPS_TOTAL=0; _FRAME_COUNT=0
  load_level "$current_level" || return 1
  init_movers
  full_render 1

  local -i result=0 dt_us=0 lat_left=0 lat_right=0 lat_jump=0
  local -i _PREV_LOOP_US=0 _NEXT_DEADLINE_US=0
  _now_us
  _PREV_LOOP_US=$_NOW_US
  _NEXT_DEADLINE_US=$_NOW_US

  while true; do
    # 1. Deferred resize handling
    if (( RESIZE_PENDING )); then
      RESIZE_PENDING=0
      update_term_size
      if (( ROWS < MIN_ROWS || COLS < MIN_COLS )); then
        TERM_TOO_SMALL=1
        render_too_small
      else
        TERM_TOO_SMALL=0
        recalc_scale
        PREV_BALL_TR=-1
        PREV_BALL_TC=-1
        PREV_MOV_TR=()
        PREV_MOV_TC=()
        full_render 1
      fi
    fi

    # 2. High-rate input polling (30/60 Hz) latched for fixed physics ticks
    read_input
    (( KEY_LEFT  )) && lat_left=1
    (( KEY_RIGHT )) && lat_right=1
    (( KEY_JUMP  )) && lat_jump=1

    if (( TERM_TOO_SMALL )); then
      _pace_frame
      _now_us; _PREV_LOOP_US=$_NOW_US; _ACCUM_US=0
      continue
    fi

    # 3. Fixed-timestep accumulator with lag clamp (no spiral of death)
    _now_us
    dt_us=$(( _NOW_US - _PREV_LOOP_US ))
    _PREV_LOOP_US=$_NOW_US
    (( dt_us < 0 )) && dt_us=0
    (( dt_us > MAX_ACCUM_US )) && dt_us=$MAX_ACCUM_US
    _ACCUM_US=$(( _ACCUM_US + dt_us ))

    # 4. Physics, collision, and interaction updates at fixed PHYS_DT_US
    result=0
    while (( _ACCUM_US >= PHYS_DT_US )); do
      _ACCUM_US=$(( _ACCUM_US - PHYS_DT_US ))
      GAME_TICK=$(( (GAME_TICK + 1) % 60000 ))
      _PHYS_STEPS_TOTAL=$(( _PHYS_STEPS_TOTAL + 1 ))

      KEY_LEFT=$lat_left; KEY_RIGHT=$lat_right
      if (( lat_jump )); then
        JUMP_BUFFER=$JUMP_BUFFER_TICKS
      fi
      lat_left=0; lat_right=0; lat_jump=0

      apply_input
      physics_tick
      update_movers; result=$?
      if (( result == 0 )); then
        check_interactions; result=$?
      fi
      (( result == 10 || result == 2 )) && break
      # If respawn paused via do_pop (result == 1), resync clocks so no catch-up burst occurs
      if (( result == 1 )); then
        _ACCUM_US=0
        _now_us; _PREV_LOOP_US=$_NOW_US; _NEXT_DEADLINE_US=$_NOW_US
        break
      fi
    done

    if (( result == 10 )); then
      return 10
    elif (( result == 2 )); then
      next_level; result=$?
      (( result == 20 )) && return 0
      full_render 1
      _ACCUM_US=0
      _now_us; _PREV_LOOP_US=$_NOW_US; _NEXT_DEADLINE_US=$_NOW_US
      continue
    fi

    # 5. Presentation-only interpolation alpha, animations, and dirty-cell render
    _RENDER_ALPHA=$(( _ACCUM_US * 100 / PHYS_DT_US ))
    update_animations
    full_render 0
    _FRAME_COUNT=$(( _FRAME_COUNT + 1 ))

    # 6. Drift-free deadline frame pacing
    _pace_frame
  done
}

main() {
  term_setup || exit 1
  title_screen
  local rc=0
  while true; do
    start_game
    rc=$?
    if (( rc == 10 )); then
      game_over_screen
      rc=$?
      (( rc == 10 )) && continue
    fi
    break
  done
}

main
