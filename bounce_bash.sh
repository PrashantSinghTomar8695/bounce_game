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
SAVED_STTY=$(stty -g)          # save full terminal state

term_setup() {
  tput smcup                   # alternate screen buffer
  tput civis                   # hide cursor
  stty -echo -icanon -isig min 0 time 0   # raw; min 0 = non-blocking reads
  # (min 1 ignores bash read -t timeout on Linux — ULSAH §3)
  cache_colors                 # cache all tput escape codes (ULSAH §2 – avoid fork loops)
  trap term_cleanup EXIT INT TERM HUP
  trap handle_winch SIGWINCH
}

term_cleanup() {
  stty "$SAVED_STTY"           # restore terminal state
  tput rmcup                   # restore primary screen
  tput cnorm                   # show cursor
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

is_solid() { local c; c=$(map_cell "$1" "$2"); [[ "$c" == '#' || "$c" == 'T' ]]; }
is_water_cell() { local c; c=$(map_cell "$1" "$2"); [[ "$c" == '~' || "$c" == '=' ]]; }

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
    [[ "$(map_cell $bot $(( bx+dc )))" == 'T' ]] && return 0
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
  local r c cell
  for (( r=by-ball_r; r<=by+ball_r; r++ )); do
    for (( c=bx-ball_r; c<=bx+ball_r; c++ )); do
      cell=$(map_cell $r $c)
      case "$cell" in
        O) set_cell $r $c ' '; (( rings_left-- )); (( score+=100 ))
           (( rings_left == 0 )) && portal_open=1 ;;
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
#  DEATH / RESPAWN
# ════════════════════════════════════════════════════════════
do_pop() {
  (( lives-- ))
  render_hud
  sleep 0.4
  if (( lives <= 0 )); then
    game_over_screen
  else
    bx=$cx; by=$cy; bvx=0; bvy=0
  fi
}

game_over_screen() {
  clr_scr
  move_to 10 15; fg $C_LIVES; attr_bold
  printf "  ★  GAME OVER  ★   Score: %d" "$score"
  attr_rst
  move_to 12 15; printf "Press R to restart or Q to quit"
  tput cnorm
  local k
  while IFS= read -rsn1 k <&3; do   # fd 3 = controlling terminal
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

# _cup: append ANSI cursor-position directly — no tput subshell (ULSAH §2)
# We verified 'cup' capability at startup, so \e[r;cH is safe to use directly.
_cup() { printf -v _s '\e[%d;%dH' "$1" "$2"; FB+="$_s"; }  # 1-based row,col
_fg()  { FB+="${TC[$1]:-}"; }                                 # zero forks
_rst() { FB+="$T_RST"; }
_bld() { FB+="$T_BOLD"; }
_str() { FB+="$*"; }

render_hud() {
  local i
  printf -v _s '\e[1;1H'; FB+="$_s"   # row 1, col 1 — no subshell
  _fg  $C_HUD; _bld
  _str "BOUNCE BASH  "
  _fg  $C_LIVES
  for (( i=0; i<lives; i++ ));  do _str "♥ "; done
  for (( i=lives; i<3; i++ ));  do _str "♡ "; done
  _fg  $C_HUD
  local hud_str
  printf -v hud_str "  Rings: %d/%d  Score: %05d  Lvl: %d" \
    $(( rings_total - rings_left )) "$rings_total" "$score" "$current_level"
  _str "$hud_str"
  (( invincible )) && { _fg 226; _str "  [INVINCIBLE]"; }
  (( is_large ))   && { _fg $C_BALL_L; _str "  [LARGE]"; }
  _rst
  printf -v _s '\e[2;1H'; FB+="$_s"   # row 2
  local sep; printf -v sep '%*s' "$COLS" ''; sep="${sep// /─}"
  _str "$sep"
}

render_map() {
  # ULSAH §2: avoid per-cell subshells – use inline arithmetic and cached colours.
  local r c tr tc cell line
  for (( r=0; r<LG_H; r++ )); do
    (( tr = MAP_TOP + r * SCALE_Y ))
    (( tr > ROWS )) && break
    line="${LEVEL_MAP[$r]}"
    for (( c=0; c<LG_W; c++ )); do
      (( tc = 1 + c * SCALE_X ))
      (( tc > COLS )) && break
      cell="${line:$c:1}"    # explicit $c (ULSAH §2 clarity)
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

render_movers() {
  local i tr tc
  for (( i=0; i<${#MOV_X[@]}; i++ )); do
    (( tr = MAP_TOP + MOV_Y[i] * SCALE_Y ))
    (( tc = 1      + MOV_X[i] * SCALE_X ))
    (( tr < MAP_TOP || tr > ROWS || tc < 1 || tc > COLS )) && continue
    printf -v _s '\e[%d;%dH' "$tr" "$tc"; FB+="$_s"
    _fg $C_ENEMY; _bld; _str '◆'; _rst
  done
}

render_ball() {
  local tr tc
  (( tr = MAP_TOP + by * SCALE_Y ))
  (( tc = 1      + bx * SCALE_X ))
  (( tr < MAP_TOP || tr > ROWS || tc < 1 || tc > COLS )) && return
  printf -v _s '\e[%d;%dH' "$tr" "$tc"; FB+="$_s"
  if (( is_large )); then
    _fg $C_BALL_L; _bld; _str '◉'
  else
    _fg $C_BALL_S; _bld; _str '●'
  fi
  _rst
}

full_render() {
  # Build the entire frame in FB, then flush in a single write (ULSAH §2)
  FB=""
  render_hud
  render_map
  render_movers
  render_ball
  printf '%s' "$FB"   # one write(2) syscall for the whole frame
}

# ════════════════════════════════════════════════════════════
#  INPUT  (ULSAH §3 – stty raw; fd 3 = controlling terminal,
#          opened once at startup with  exec 3<>/dev/tty )
# ════════════════════════════════════════════════════════════
declare -i inp_left=0 inp_right=0 inp_jump=0

read_input() {
  inp_left=0; inp_right=0; inp_jump=0
  local k esc
  # Non-blocking read from fd 3 (pre-opened /dev/tty – ULSAH §3)
  IFS= read -rsn1 -t 0.001 k <&3 2>/dev/null || return 0

  # Escape sequence (arrow keys)
  if [[ "$k" == $'\e' ]]; then
    IFS= read -rsn2 -t 0.05 esc <&3 2>/dev/null || true
    case "$esc" in
      '[D') inp_left=1  ;;
      '[C') inp_right=1 ;;
      '[A') inp_jump=1  ;;
    esac
    return 0
  fi

  # Cheat-code accumulator
  if [[ "$k" =~ ^[0-9]$ ]]; then
    cheat_str="${cheat_str}${k}"
    (( ${#cheat_str} > 6 )) && cheat_str="${cheat_str: -6}"
    [[ "$cheat_str" == "787898" ]] && (( invincible = 1 - invincible )) && cheat_str=""
  fi

  case "${k,,}" in
    a)      inp_left=1  ;;
    d)      inp_right=1 ;;
    ' '|w)  inp_jump=1  ;;
    q)      term_cleanup; exit 0 ;;
  esac
}

apply_input() {
  if (( inp_left )); then
    (( bvx -= 2 )); (( bvx < -MAX_HSPD )) && bvx=$(( -MAX_HSPD ))
  elif (( inp_right )); then
    (( bvx += 2 )); (( bvx > MAX_HSPD ))  && bvx=$MAX_HSPD
  else
    (( bvx > 0 )) && (( bvx-- ))
    (( bvx < 0 )) && (( bvx++ ))
  fi

  if (( inp_jump )); then
    if (( on_ground )); then
      bvy=$(( is_large ? -JUMP_LARGE : -JUMP_SMALL ))
    elif (( in_water )); then
      (( bvy -= 3 ))
    fi
  fi
}

# ════════════════════════════════════════════════════════════
#  TITLE SCREEN
# ════════════════════════════════════════════════════════════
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
  move_to 17 15; fg 226;  printf "Cheat: type 787898 → invincibility"; attr_rst
  move_to 19 15; fg $C_WIN; attr_bold; printf "Press ENTER to start!"; attr_rst
  IFS= read -rsn1 <&3   # fd 3 = controlling terminal (ULSAH §3)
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
    sleep "$FRAME_DELAY"
  done
}

main() {
  term_setup
  title_screen
  start_game
}

main
