#!/usr/bin/env bash
# ============================================================
#  BOUNCE BASH  –  Nokia-Bounce-style terminal game
#  Handbook refs: ULSAH 5e ch.2 (shell), ch.3 (stty/tput),
#                 ch.9 (signals), ch.28 (process management)
#  Controls:  A/D = move | Space/W = jump | Q = quit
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

# ── Guard: must have a controlling terminal (ULSAH §3)
# Test /dev/tty directly – fd 0/1 may be redirected (e.g. bash -x ... 2>err)
# yet the process still has a controlling terminal via /dev/tty.
exec 3<>/dev/tty || { echo "No controlling terminal (/dev/tty unavailable)." >&2; exit 1; }

# ── Terminal capability checks ──────────────────────────────
for cap in cup setaf sgr0 smcup rmcup civis cnorm; do
  tput "$cap" &>/dev/null || { echo "Terminal lacks '$cap' capability." >&2; exit 1; }
done

# ════════════════════════════════════════════════════════════
#  TERMINAL SETUP / TEARDOWN   (ULSAH §3 – stty, tput)
# ════════════════════════════════════════════════════════════
SAVED_STTY=$(stty -g <&3)      # save full terminal state on /dev/tty
_CLEANED_UP=0

term_setup() {
  tput smcup                   # alternate screen buffer
  tput civis                   # hide cursor
  # min 1: blocking reads block correctly (title screen, game-over prompt).
  # -isig/-ixon/-ixoff: prevent Ctrl+C/Z/\/S/Q from signaling or freezing tty.
  stty -echo -icanon -isig -ixon -ixoff min 1 time 0 <&3

  # fd 4: fork-free sleep via a self-deleting FIFO.
  # read -t N <&4 blocks for N seconds on an empty pipe — no child process,
  # and crucially never reads from the keyboard (fd 3). (issue #11)
  local _fifo; _fifo=$(mktemp -u)
  mkfifo "$_fifo"
  exec 4<>"$_fifo"             # open read+write; keeps pipe alive after rm
  rm -f "$_fifo"               # unlink name; fd 4 holds the inode open

  cache_colors                 # cache all tput escape codes (ULSAH §2)
  trap term_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP
  trap handle_winch SIGWINCH
}

term_cleanup() {
  if (( _CLEANED_UP )); then
    return 0
  fi
  _CLEANED_UP=1
  { stty "$SAVED_STTY" <&3; } 2>/dev/null || true
  tput rmcup 2>/dev/null || true
  tput cnorm 2>/dev/null || true
  exec 4>&-  2>/dev/null || true   # close sleep FIFO
}

handle_winch() {               # SIGWINCH – re-query size (ULSAH §9)
  ROWS=$(tput lines)
  COLS=$(tput cols)
  recalc_scale
  full_render
}

# ── Cache all tput codes at startup (ULSAH §2 – avoid fork loops) ──────────
# tput is called ONCE per code here; variables hold the raw escape bytes.
# In the render hot-path we just printf "$T_xxx" – zero forks.
T_CUP_BASE=$(tput cup 0 0 | head -c -4 2>/dev/null || true)  # prefix before row/col
T_CLR=$(tput clear)
T_BOLD=$(tput bold)
T_RST=$(tput sgr0)
T_CIVIS=$(tput civis)
T_CNORM=$(tput cnorm)

# Cache 256-colour foreground codes  (tput setaf N)
# We only cache the palette indices actually used by the game.
declare -A TC   # TC[palette_index] = escape string
cache_colors() {
  local idx
  for idx in 196 214 226 240 51 88 27 33 46 202 160 220 255 46 7; do
    TC[$idx]=$(tput setaf "$idx")
  done
}

# Inline cursor-positioning using tput cup (zero-based internally)
# Uses printf with the cached clear/color strings; actual cup still needs tput
# because the row/col args vary – but we call it once per logical cell, not
# once per color change inside the cell.
move_to()  { tput cup $(( $1 - 1 )) $(( $2 - 1 )); }   # 1-based row,col
clr_scr()  { printf '%s' "$T_CLR"; }
attr_bold(){ printf '%s' "$T_BOLD"; }
attr_rst() { printf '%s' "$T_RST"; }
fg()       { printf '%s' "${TC[$1]:-}"; }  # zero forks – just print cached string

# Colour index constants (xterm-256)
C_BALL_S=196; C_BALL_L=214; C_RING=226; C_PORTAL_OFF=240; C_PORTAL_ON=51
C_WALL=88;    C_TRAMP=27;   C_SPIKE=196; C_WATER=33; C_PIPE_U=46; C_PIPE_D=202
C_ENEMY=160;  C_CHKPT=220;  C_HUD=255;  C_LIVES=196; C_WIN=46

# ════════════════════════════════════════════════════════════
#  GAME CONSTANTS
# ════════════════════════════════════════════════════════════
readonly BALL_R_SMALL=1  BALL_R_LARGE=2
readonly JUMP_SMALL=5    JUMP_LARGE=9
readonly GRAVITY=1       MAX_FALL=8   MAX_HSPD=4
readonly BUOY_LARGE=2    BUOY_SMALL=1
readonly TRAMP_BOOST=12
readonly LG_W=40         LG_H=20      MAP_TOP=3
readonly FRAME_DELAY=0.08   # ~12 fps

# ════════════════════════════════════════════════════════════
#  GLOBAL STATE
# ════════════════════════════════════════════════════════════
declare -i ROWS COLS SCALE_X SCALE_Y
ROWS=$(tput lines); COLS=$(tput cols)

declare -i bx=5 by=15 bvx=0 bvy=0
declare -i ball_r=$BALL_R_SMALL is_large=0
declare -i on_ground=0 in_water=0
declare -i lives=3 score=0
declare -i rings_total=0 rings_left=0
declare -i current_level=1
declare -i invincible=0 portal_open=0
declare -i cx=5 cy=15          # checkpoint
declare cheat_str=""

declare -a LEVEL_MAP=()
declare -a MOV_X=() MOV_Y=() MOV_DX=() MOV_RANGE=()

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
    "#######################################"
    "########################################"
    "########################################"
    "########################################"
  )
  rings_total=5; rings_left=5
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
    "#######################################"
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
    "#  ======================================#"
    "#                                      #"
    "#  ###    ###    ###    ###    ###      #"
    "#                                      #"
    "#  I                   D               #"
    "#              C                       #"
    "#                              E       #"
    "#  @           ###########             #"
    "#######################################"
    "########################################"
    "########################################"
    "########################################"
    "########################################"
  )
  rings_total=4; rings_left=4
}

load_level() {
  local lvl=$1
  case $lvl in
    1) define_level_1 ;;
    2) define_level_2 ;;
    3) define_level_3 ;;
    *) return 1 ;;
  esac

  # Fast @ scan: use bash regex on each row string — no inner char loop
  # (the char-by-char [[ ]] loop over 800 cells was causing the freeze)
  local r line
  for r in "${!LEVEL_MAP[@]}"; do
    line="${LEVEL_MAP[$r]}"
    if [[ "$line" == *'@'* ]]; then
      # Find column with bash string ops — no subshell
      local before="${line%%@*}"
      local c=${#before}
      bx=$c; by=$r; cx=$c; cy=$r
      LEVEL_MAP[$r]="${line:0:c} ${line:c+1}"
      break
    fi
  done

  bvx=0; bvy=0; ball_r=$BALL_R_SMALL; is_large=0
  on_ground=0; in_water=0; portal_open=0; cheat_str=""
  # Reset ghost-trail trackers so old positions from previous level aren't erased
  PREV_BALL_TR=-1; PREV_BALL_TC=-1
  PREV_MOV_TR=(); PREV_MOV_TC=()
}

# ════════════════════════════════════════════════════════════
#  MAP HELPERS
# ════════════════════════════════════════════════════════════
map_cell() {          # map_cell row col
  local r=$1 c=$2
  (( r < 0 || r >= ${#LEVEL_MAP[@]} )) && echo '#' && return
  (( c < 0 || c >= LG_W ))             && echo '#' && return
  local line="${LEVEL_MAP[$r]}"
  echo "${line:c:1}"
}

set_cell() {          # set_cell row col char
  local r=$1 c=$2 ch=$3
  local line="${LEVEL_MAP[$r]}"
  LEVEL_MAP[$r]="${line:0:c}${ch}${line:c+1}"
}

# Issue #3 fix: inline map lookups — zero subshells in physics hot path
# (was: is_solid uses c=$(map_cell) = fork per cell = ≥96 forks/sec)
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

# Circle–box sweep: check all edge cells in direction
check_dir() {
  local dir=$1 r=$ball_r
  case $dir in
    D) for (( dc=-r; dc<=r; dc++ )); do is_solid $(( by+r )) $(( bx+dc )) && return 0; done ;;
    U) for (( dc=-r; dc<=r; dc++ )); do is_solid $(( by-r )) $(( bx+dc )) && return 0; done ;;
    L) for (( dr=-r; dr<=r; dr++ )); do is_solid $(( by+dr )) $(( bx-r )) && return 0; done ;;
    R) for (( dr=-r; dr<=r; dr++ )); do is_solid $(( by+dr )) $(( bx+r )) && return 0; done ;;
  esac
  return 1
}

check_trampoline() {
  local bot=$(( by + ball_r )) dc
  for (( dc=-ball_r; dc<=ball_r; dc++ )); do
    _cell_at $bot $(( bx+dc ))
    [[ "$_CA" == 'T' ]] && return 0
  done
  return 1
}

# ════════════════════════════════════════════════════════════
#  PHYSICS
# ════════════════════════════════════════════════════════════
physics_tick() {
  # Water check
  if is_water_cell $by $bx; then
    in_water=1
  else
    in_water=0
  fi

  # Gravity / buoyancy
  if (( in_water )); then
    if (( is_large )); then
      (( bvy -= BUOY_LARGE ))
    else
      (( bvy += BUOY_SMALL ))
    fi
    (( bvy = bvy / 2 ))
    (( bvx = bvx * 3 / 4 ))
  else
    if (( !on_ground )); then
      (( bvy += GRAVITY ))
      (( bvy > MAX_FALL )) && bvy=$MAX_FALL
    fi
  fi

  # Horizontal
  if check_dir L || check_dir R; then
    (( bvx = -bvx / 2 ))
  fi
  (( bx += bvx ))
  (( bx < ball_r ))                && bx=$ball_r                       && (( bvx = -bvx ))
  (( bx > LG_W - 1 - ball_r ))    && bx=$(( LG_W - 1 - ball_r ))     && (( bvx = -bvx ))

  # Vertical
  on_ground=0
  if (( bvy >= 0 )); then
    if check_trampoline; then
      bvy=$(( -TRAMP_BOOST )); on_ground=0
    elif check_dir D; then
      bvy=$(( -bvy / 2 ))
      (( ${bvy#-} < 2 )) && bvy=0 && on_ground=1
    else
      (( by += bvy ))
    fi
  else
    if check_dir U; then
      bvy=$(( -bvy / 3 ))
    else
      (( by += bvy ))
    fi
  fi

  (( by < MAP_TOP + ball_r ))         && by=$(( MAP_TOP + ball_r ))          && (( bvy = -bvy / 2 ))
  (( by > LG_H - 1 - ball_r ))        && by=$(( LG_H - 1 - ball_r ))         && bvy=0 && on_ground=1
}

# ════════════════════════════════════════════════════════════
#  INTERACTIONS
# ════════════════════════════════════════════════════════════
try_inflate() {
  local dr dc clear=1
  for (( dr=1; dr<=BALL_R_LARGE; dr++ )); do
    for (( dc=-BALL_R_LARGE; dc<=BALL_R_LARGE; dc++ )); do
      [[ "$(map_cell $(( by-dr )) $(( bx+dc )))" == '#' ]] && clear=0 && break 2
    done
  done
  (( clear )) && ball_r=$BALL_R_LARGE && is_large=1
}

check_interactions() {
  local r c
  for (( r=by-ball_r; r<=by+ball_r; r++ )); do
    for (( c=bx-ball_r; c<=bx+ball_r; c++ )); do
      _cell_at $r $c   # inline — no subshell (issue #3)
      case "$_CA" in
        O) set_cell $r $c ' '; (( rings_left-- )); (( score+=100 ))
           if (( rings_left == 0 )); then
             portal_open=1
             _notify_portal   # issue #6: portal-opened notification
           fi ;;
        '^') (( invincible )) || { do_pop; return 1; } ;;
        E)   (( portal_open )) && { next_level; return 2; } ;;
        I)   try_inflate ;;
        D)   ball_r=$BALL_R_SMALL; is_large=0 ;;
        C)   cx=$bx; cy=$by; set_cell $r $c ' ' ;;
      esac
    done
  done
  return 0
}

# ════════════════════════════════════════════════════════════
#  MOVING OBSTACLES
# ════════════════════════════════════════════════════════════
init_movers() {
  MOV_X=(); MOV_Y=(); MOV_DX=(); MOV_RANGE=()
  local r c line
  for (( r=0; r<${#LEVEL_MAP[@]}; r++ )); do
    line="${LEVEL_MAP[$r]}"
    for (( c=0; c<${#line}; c++ )); do
      if [[ "${line:c:1}" == 'M' ]]; then
        MOV_X+=($c); MOV_Y+=($r); MOV_DX+=(1); MOV_RANGE+=(5)
        set_cell $r $c ' '
      fi
    done
  done
}

declare -a MOV_ORIG_X=()
update_movers() {
  local i mx my dist_x dist_y
  for (( i=0; i<${#MOV_X[@]}; i++ )); do
    (( MOV_X[i] += MOV_DX[i] ))
    # simple left-right oscillation around spawn (stored in MOV_Y as we don't move vertically)
    local orig=${MOV_RANGE[$i]}   # reuse RANGE slot as origin offset guard
    (( MOV_X[i] > MOV_Y[i] + 5 || MOV_X[i] < MOV_Y[i] - 5 )) && MOV_DX[$i]=$(( -MOV_DX[i] ))

    mx=${MOV_X[$i]}; my=${MOV_Y[$i]}
    dist_x=$(( mx - bx )); (( dist_x < 0 )) && dist_x=$(( -dist_x ))
    dist_y=$(( my - by )); (( dist_y < 0 )) && dist_y=$(( -dist_y ))
    if (( dist_x <= ball_r+1 && dist_y <= ball_r+1 )); then
      (( invincible )) || { do_pop; return 1; }
    fi
  done
  return 0
}

# ════════════════════════════════════════════════════════════
#  NOTIFICATIONS  (issue #6)
# ════════════════════════════════════════════════════════════
_notify_portal() {
  local msg="  ✦  ALL RINGS COLLECTED — PORTAL OPEN!  ✦  "
  local col=$(( (COLS - ${#msg}) / 2 ))
  local row=$(( (ROWS) / 2 ))
  printf -v _s '\e[%d;%dH' "$row" "$col"; FB+="$_s"
  FB+="${TC[226]}${T_BOLD}${msg}${T_RST}"
  printf '%s' "$FB"
  read -t 1.5 <&4 2>/dev/null || true   # FIFO sleep: never steals a keypress
  FB=""
}

# ════════════════════════════════════════════════════════════
#  DEATH / RESPAWN
# ════════════════════════════════════════════════════════════
do_pop() {
  (( lives-- ))
  render_hud
  read -t 0.4 <&4 2>/dev/null || true   # FIFO sleep: never steals a keypress
  if (( lives <= 0 )); then
    game_over_screen
  else
    bx=$cx; by=$cy; bvx=0; bvy=0
  fi
}

# ════════════════════════════════════════════════════════════
#  GAME-OVER SCREEN  (issue #10 — richer panel)
# ════════════════════════════════════════════════════════════
game_over_screen() {
  local rings_got=$(( rings_total - rings_left ))
  clr_scr
  local r=$(( ROWS/2 - 3 )) c=$(( COLS/2 - 20 ))
  move_to $r          $c; fg 196; attr_bold; printf '┌%s┐' "$(printf '─%.0s' {1..40})"
  move_to $(( r+1 ))  $c; printf '│'; fg 196; printf '  ★  GAME OVER  ★  '; fg 240; printf '%21s' ''; fg 196; printf '│'
  move_to $(( r+2 ))  $c; printf '├%s┤' "$(printf '─%.0s' {1..40})"
  move_to $(( r+3 ))  $c; fg 255; attr_rst; printf '│  Level Reached : %d / 3%*s│' "$current_level" 22 ''
  move_to $(( r+4 ))  $c; printf '│  Rings Collected: %d / %d%*s│' "$rings_got" "$rings_total" 20 ''
  move_to $(( r+5 ))  $c; printf '│  Final Score   : %06d%*s│' "$score" 22 ''
  move_to $(( r+6 ))  $c; fg 196; printf '├%s┤' "$(printf '─%.0s' {1..40})"
  move_to $(( r+7 ))  $c; fg 46;  printf '│  R → Restart   │   Q → Quit%*s│' 17 ''
  move_to $(( r+8 ))  $c; fg 196; printf '└%s┘' "$(printf '─%.0s' {1..40})"
  attr_rst; tput cnorm
  _reset_esc_parser
  local k=""
  while IFS= read -rsn1 k <&3; do
    if [[ "$_ESC_STATE" != "NORMAL" || "$k" == $'\e' ]]; then
      _feed_esc_byte "$k"
      continue
    fi
    case "${k,,}" in
      r) tput civis; start_game; return ;;
      q) term_cleanup; exit 0 ;;
    esac
  done
}

next_level() {
  (( current_level++ ))
  if ! load_level "$current_level" 2>/dev/null; then
    clr_scr; move_to 10 10; fg $C_WIN; attr_bold
    printf "  🎉  YOU WIN!  All levels complete!  Final score: %d" "$score"
    attr_rst; sleep 3; term_cleanup; exit 0
  fi
  init_movers
  clr_scr
}

# ════════════════════════════════════════════════════════════
#  RENDERING  (ULSAH §2 – minimise fork/exec; single write per frame)
# ════════════════════════════════════════════════════════════
# Inline coordinate math – no subshells in the hot path.
# lg2tr / lg2tc write into caller-provided variable via printf -v.
lg2tr_v() { printf -v "$1" '%d' $(( MAP_TOP + $2 * SCALE_Y )); }  # lg2tr_v varname row
lg2tc_v() { printf -v "$1" '%d' $(( 1     + $2 * SCALE_X )); }  # lg2tc_v varname col

# Frame buffer: accumulate the entire frame into FB, flush once.
declare FB=""   # frame buffer

# Previous ball/mover positions for ghost-trail erasing (issues #1, #2)
declare -i PREV_BALL_TR=-1 PREV_BALL_TC=-1
declare -a PREV_MOV_TR=() PREV_MOV_TC=()

_cup() { printf -v _s '\e[%d;%dH' "$1" "$2"; FB+="$_s"; }  # 1-based row,col
_fg()  { FB+="${TC[$1]:-}"; }                                 # zero forks
_rst() { FB+="$T_RST"; }
_bld() { FB+="$T_BOLD"; }
_str() { FB+="$*"; }
_eol() { FB+=$'\e[K'; }   # erase to end-of-line (issue #4)

# Issue #7: 2-row HUD with │ delimiters and per-section colours
render_hud() {
  local i lives_str rings_str score_str status_str

  # Row 1: title │ lives │ rings │ score │ level
  printf -v _s '\e[1;1H'; FB+="$_s"
  _fg $C_HUD; _bld; _str "BOUNCE"; _rst
  _fg $C_HUD; _str "  "

  _fg $C_LIVES
  for (( i=0; i<lives; i++ ));  do _str "♥ "; done
  for (( i=lives; i<3; i++ ));  do _str "♡ "; done

  _fg 240; _str " │ "
  _fg $C_RING
  printf -v rings_str "Rings %d/%d" $(( rings_total - rings_left )) "$rings_total"
  _str "$rings_str"

  _fg 240; _str " │ "
  _fg 226
  printf -v score_str "Score %06d" "$score"   # issue #14: 6-digit score
  _str "$score_str"

  _fg 240; _str " │ "
  _fg $C_HUD; _str "Lvl ${current_level}/3"

  if (( invincible )); then _fg 240; _str " │ "; _fg 226; _bld; _str "INVINCIBLE"; _rst; fi
  if (( is_large   )); then _fg 240; _str " │ "; _fg $C_BALL_L; _str "LARGE"; fi
  _rst; _eol   # issue #4: clear stale status flags to EOL

  # Row 2: separator
  printf -v _s '\e[2;1H'; FB+="$_s"
  local sep; printf -v sep '%*s' "$COLS" ''; sep="${sep// /─}"
  _fg 240; _str "$sep"; _rst
}

render_map() {
  local r c tr tc cell line
  for (( r=0; r<LG_H; r++ )); do
    (( tr = MAP_TOP + r * SCALE_Y ))
    (( tr > ROWS )) && break
    line="${LEVEL_MAP[$r]}"
    for (( c=0; c<LG_W; c++ )); do
      (( tc = 1 + c * SCALE_X ))
      (( tc > COLS )) && break
      cell="${line:$c:1}"
      printf -v _s '\e[%d;%dH' "$tr" "$tc"; FB+="$_s"
      case "$cell" in
        '#') _fg $C_WALL;        _str '█' ;;
        'T') _fg $C_TRAMP;       _str '▬' ;;
        '^') _fg $C_SPIKE;       _str '▲' ;;
        '~') _fg $C_WATER;       _str '≈' ;;
        '=') _fg $C_WATER;       _str '░' ;;
        'O') _fg $C_RING;        _str '◎' ;;
        'E') if (( portal_open )); then _fg $C_PORTAL_ON; _str '✦'
             else _fg $C_PORTAL_OFF; _str '○'; fi ;;
        'I') _fg $C_PIPE_U;      _str '↑' ;;
        'D') _fg $C_PIPE_D;      _str '↓' ;;
        'C') _fg $C_CHKPT;       _str '⚑' ;;
        *)   _str ' ' ;;
      esac
      _rst
    done
  done
}

# Issue #2: erase previous mover positions before redrawing
render_movers() {
  local i tr tc
  for (( i=0; i<${#MOV_X[@]}; i++ )); do
    (( tr = MAP_TOP + MOV_Y[i] * SCALE_Y ))
    (( tc = 1      + MOV_X[i] * SCALE_X ))
    # Erase previous position if it changed
    if [[ -n "${PREV_MOV_TR[$i]:-}" ]] &&
       (( PREV_MOV_TR[i] != tr || PREV_MOV_TC[i] != tc )); then
      printf -v _s '\e[%d;%dH' "${PREV_MOV_TR[$i]}" "${PREV_MOV_TC[$i]}"; FB+="$_s"
      _str ' '
    fi
    PREV_MOV_TR[$i]=$tr; PREV_MOV_TC[$i]=$tc
    (( tr < MAP_TOP || tr > ROWS || tc < 1 || tc > COLS )) && continue
    printf -v _s '\e[%d;%dH' "$tr" "$tc"; FB+="$_s"
    _fg $C_ENEMY; _bld; _str '◆'; _rst
  done
}

# Issue #1: erase previous ball position before redrawing
render_ball() {
  local tr tc
  (( tr = MAP_TOP + by * SCALE_Y ))
  (( tc = 1      + bx * SCALE_X ))
  # Erase old position
  if (( PREV_BALL_TR >= MAP_TOP && (PREV_BALL_TR != tr || PREV_BALL_TC != tc) )); then
    printf -v _s '\e[%d;%dH' "$PREV_BALL_TR" "$PREV_BALL_TC"; FB+="$_s"
    _str ' '
  fi
  PREV_BALL_TR=$tr; PREV_BALL_TC=$tc
  (( tr < MAP_TOP || tr > ROWS || tc < 1 || tc > COLS )) && return
  printf -v _s '\e[%d;%dH' "$tr" "$tc"; FB+="$_s"
  if (( is_large )); then
    _fg $C_BALL_L; _bld; _str '◉'
  else
    _fg $C_BALL_S; _bld; _str '●'
  fi
  _rst
}

# Issue #9: persistent footer with control hints
render_footer() {
  printf -v _s '\e[%d;1H' "$ROWS"; FB+="$_s"
  _fg 240
  _str "  A/D:Move │ Space/W:Jump │ I/D-pipe:Size │ Rings:"
  _fg $C_RING; _str "◎"; _fg 240; _str "│Portal:"; _fg $C_PORTAL_ON; _str "✦"; _fg 240
  _str "  Q:Quit"; _eol; _rst
}

full_render() {
  FB=""
  render_hud
  render_map
  render_movers
  render_ball
  render_footer
  printf '%s' "$FB"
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
  # Horizontal: snappier acceleration (step 3, not 2)
  if (( KEY_LEFT )); then
    (( bvx -= 3 ))
    [[ $bvx -lt -MAX_HSPD ]] && bvx=$(( -MAX_HSPD ))
  elif (( KEY_RIGHT )); then
    (( bvx += 3 ))
    [[ $bvx -gt MAX_HSPD ]] && bvx=$MAX_HSPD
  else
    # Friction: decay toward 0 faster (step 2)
    if (( bvx > 0 )); then
      (( bvx -= 2 )); (( bvx < 0 )) && bvx=0
    elif (( bvx < 0 )); then
      (( bvx += 2 )); (( bvx > 0 )) && bvx=0
    fi
  fi

  # Jump: use buffer so pressing jump slightly before landing still works
  if (( JUMP_BUFFER > 0 )); then
    if (( on_ground )); then
      bvy=$(( is_large ? -JUMP_LARGE : -JUMP_SMALL ))
      JUMP_BUFFER=0    # consume buffer
    elif (( in_water )); then
      (( bvy -= 3 ))
      JUMP_BUFFER=0
    fi
  fi
}

# ════════════════════════════════════════════════════════════
#  TITLE SCREEN
# ════════════════════════════════════════════════════════════
_wait_title_key() {
  # Read the initial keypress on the title screen and preserve any incomplete
  # escape state so delayed CSI/SS3 bytes arriving in gameplay are safely consumed.
  local _any=""
  IFS= read -rsn1 _any <&3 || return 0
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
  clr_scr
  move_to 3 8; fg 226; attr_bold
  cat <<'TITLE'
  ██████╗  ██████╗ ██╗   ██╗███╗   ██╗ ██████╗███████╗
  ██╔══██╗██╔═══██╗██║   ██║████╗  ██║██╔════╝██╔════╝
  ██████╔╝██║   ██║██║   ██║██╔██╗ ██║██║     █████╗
  ██╔══██╗██║   ██║██║   ██║██║╚██╗██║██║     ██╔══╝
  ██████╔╝╚██████╔╝╚██████╔╝██║ ╚████║╚██████╗███████╗
  ╚═════╝  ╚═════╝  ╚═════╝ ╚═╝  ╚═══╝ ╚═════╝╚══════╝
TITLE
  attr_rst
  move_to 11 15; fg $C_BALL_S; printf '●'; attr_rst
  printf ' Small   '; fg $C_BALL_L; printf '◉'; attr_rst; printf ' Large'
  move_to 13 15; printf "A / ←   Move left"
  move_to 14 15; printf "D / →   Move right"
  move_to 15 15; printf "Space/W/↑  Jump | Swim underwater"
  move_to 16 15; fg $C_RING; printf '◎'; attr_rst; printf " Collect all rings to unlock "; fg $C_PORTAL_ON; printf '✦'; attr_rst; printf " portal"
  # issue #5: cheat code removed from display (accumulator still works)
  move_to 19 15; fg $C_WIN; attr_bold; printf "Press any key to play!"; attr_rst   # issue #8
  _wait_title_key
}

# ════════════════════════════════════════════════════════════
#  MAIN LOOP
# ════════════════════════════════════════════════════════════
start_game() {
  current_level=1; score=0; lives=3
  load_level "$current_level"
  init_movers
  clr_scr

  local result
  while true; do
    read_input
    apply_input
    physics_tick
    update_movers; result=$?
    if (( result == 0 )); then
      check_interactions; result=$?
    fi
    (( result == 2 )) && { init_movers; clr_scr; }
    full_render
    read -t "$FRAME_DELAY" <&4 2>/dev/null || true  # fork-free sleep on FIFO (issue #11)
  done
}

main() {
  term_setup
  title_screen
  start_game
}

main
