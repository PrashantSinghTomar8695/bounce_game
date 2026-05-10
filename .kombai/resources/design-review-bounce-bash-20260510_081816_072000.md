# Design Review Results: Bounce Bash Terminal UI

**Review Date**: 2026-05-10  
**Scope**: Full terminal game (title screen · HUD · gameplay · game-over · win screen)  
**Focus Areas**: Visual Design · UX/Usability · Accessibility · Performance · All of the above  
**Known Issues Flagged by Engineer**: flickering/rendering glitches · unresponsive controls · hard-to-read score display

> **Note**: This review was conducted through static code analysis only. Visual inspection via live terminal would provide additional insights into actual rendering behaviour, colour rendering, and interactive feel.

---

## Summary

`bounce_bash.sh` is a well-structured terminal game with solid use of alternate-screen buffers, frame buffering, and cached tput escape codes. However, the most critical issue is that neither the ball nor moving enemies erase their previous render positions — this is the direct cause of the reported flickering/ghosting. The HUD is crammed onto a single uncleared line (causing stale text artefacts), physics collision helpers use subshells in the hot path (causing the reported input lag), and several UX polish gaps exist (missing portal notification, misleading key prompt, visible cheat code).

---

## Issues

| # | Issue | Criticality | Category | Location |
|---|-------|-------------|----------|----------|
| 1 | **Ghost trails: ball position never erased.** `render_ball()` writes the ball glyph at its new position but never blanks the old cell. At every frame the previous position persists, producing a growing trail of `●`/`◉` glyphs across the map — the primary cause of the reported flickering/ghosting artefacts. Fix: before drawing ball at new `(tr, tc)`, emit a space at the *previous* `(prev_tr, prev_tc)`. | 🔴 Critical | Visual Design | `bounce_bash.sh:533-545` |
| 2 | **Ghost trails: mover enemies never erased.** `render_movers()` draws `◆` at the new position each tick without clearing the old cell. Enemies leave a horizontal smear of diamonds as they oscillate. Same root cause as #1. Fix: track last-rendered position per mover and emit a space there before redrawing. | 🔴 Critical | Visual Design | `bounce_bash.sh:522-531` |
| 3 | **Subshell per collision cell in the physics hot path.** `is_solid()` uses `local c; c=$(map_cell "$1" "$2")` which forks a subshell on every call. `check_dir()` calls `is_solid` up to `2*ball_r + 1` times per direction × 4 directions × 12 fps = **≥96 subshells/second** at minimum. These accumulate latency that manifests as the reported unresponsive controls. Fix: inline the map lookup — `local line="${LEVEL_MAP[$r]}"; local cell="${line:$c:1}"` — zero forks. Same applies to `check_interactions()` which calls `cell=$(map_cell $r $c)` inside a double nested loop. | 🔴 Critical | Performance | `bounce_bash.sh:261, 265-274, 355-371` |
| 4 | **HUD row not cleared before redraw — stale status text persists.** `render_hud()` overwrites row 1 from column 1 but does not erase to end-of-line. When `[INVINCIBLE]` or `[LARGE]` status disappears, its characters remain on screen until something else overwrites them. Fix: append `\e[K` (erase-to-EOL) at the end of each HUD row write. | 🔴 Critical | Visual Design | `bounce_bash.sh:470-489` |
| 5 | **Cheat code displayed in plain text on the title screen.** Line 672 explicitly prints `"Cheat: type 787898 → invincibility"` for all players to see. This defeats the purpose of a hidden cheat code and spoils discovery. Remove the line; the accumulator logic at `:580-583` remains intact so the cheat still works. | 🟠 High | UX/Usability | `bounce_bash.sh:672` |
| 6 | **No visual feedback when all rings are collected and portal opens.** When `rings_left` reaches 0, `portal_open=1` is set and the exit tile changes from `○` to `✦`. There is no announcement to the player. On a busy map this change is easy to miss, leaving players confused about progression. Fix: add a brief timed overlay (`notify_portal_open`) — e.g. centre a box `"✦ PORTAL OPENED! Find the exit ✦"` for ~1.5 s using `sleep` while rendering continues, or flash for 3 frames. | 🟠 High | UX/Usability | `bounce_bash.sh:361` |
| 7 | **All HUD information on one unpadded line with no visual hierarchy.** Title, lives, rings, score, level, and status flags are concatenated on row 1 with only double-space separators. On terminals narrower than ~90 columns the status flags `[INVINCIBLE]` and `[LARGE]` are silently truncated off the right edge. Colours: all white (`C_HUD=255`) except lives hearts — no differentiation for rings vs score vs level vs status. Fix: split into two rows (see wireframe) and use `│` delimiters per section. | 🟠 High | Visual Design | `bounce_bash.sh:470-489` |
| 8 | **Title screen says "Press ENTER to start!" but accepts any key.** `read -rsn1 <&3` reads one byte and returns regardless of which key is pressed. The prompt is therefore misleading — pressing `a`, `q`, or space all start the game. Fix: change the displayed string to `"Press any key to play!"`. | 🟡 Medium | UX/Usability | `bounce_bash.sh:673-674` |
| 9 | **No gameplay control reminder after title screen.** Once the game starts, the control mapping is gone. There is no pause screen and no HUD footer. A player who forgets that `W`/`Space` jumps and `A`/`D` moves has no reference. Fix: add a persistent footer row below the map (see wireframe), e.g. `A/D: Move │ Space/W: Jump │ Q: Quit`. | 🟡 Medium | UX/Usability | `bounce_bash.sh:680-698` |
| 10 | **`game_over_screen()` provides minimal feedback.** The game-over panel is a single printf line: `"★ GAME OVER ★ Score: X"` with no border, no level reached, no rings breakdown, and no visual weight. The restart/quit prompt is also bare text. For a game with 3 levels and ring collection as core mechanic, showing `Level Reached: X/3`, `Rings: Y/15`, and `Final Score: XXXXX` in a boxed panel would significantly improve the end-of-run feel. | 🟡 Medium | UX/Usability | `bounce_bash.sh:424-438` |
| 11 | **`sleep "$FRAME_DELAY"` forks a new process every tick.** Even though the rendering path is carefully fork-free, the game loop ends with `sleep 0.08` — a child process fork+exec each of the ~12 frames per second. On Linux this is a real syscall cost. Fix: use `read -t 0.08 </dev/null` instead — it's a pure kernel sleep with no child process. | 🟡 Medium | Performance | `bounce_bash.sh:698` |
| 12 | **`move_to()` still uses a `tput cup` subprocess in some code paths.** The hot-path render functions (`render_hud`, `render_map`, etc.) correctly use the fork-free `_cup` helper. However `move_to()` at line 81 uses `tput cup $(( $1-1 )) $(( $2-1 ))` and is still called in `game_over_screen()`, `title_screen()`, and `next_level()`. These are not in the frame loop so impact is minor, but the `_cup` pattern should be used consistently for correctness. | ⚪ Low | Performance | `bounce_bash.sh:81, 428-429, 665-675, 443-445` |
| 13 | **Arrow-key escape sequence read uses a 20 ms hard-coded timeout.** `read -rsn2 -t 0.02` is used to capture the `[A`/`[C`/`[D` suffix after an ESC byte. Over high-latency connections (SSH with >20 ms RTT), the sequence may be split across the timeout boundary, causing arrow keys to be silently dropped and replaced by a bare ESC (which is discarded). Fix: increase to `-t 0.05` or document the SSH latency limitation. | ⚪ Low | UX/Usability | `bounce_bash.sh:600` |
| 14 | **Score field limited to 5 digits (`%05d`).** Scores above 99 999 will print as 6+ characters, breaking the fixed-width HUD layout. With 100 pts/ring × 15 rings + any future scoring this ceiling is reachable. Fix: use `%06d` or dynamic `printf` width. | ⚪ Low | Visual Design | `bounce_bash.sh:481` |
| 15 | **Unicode glyphs (♥ ♡ ◎ ● ◉ ▲ ≈ ░ ✦) assume UTF-8 locale.** If the terminal locale is not UTF-8, glyphs render as multi-byte garbage or question marks. There is no locale guard at startup. Fix: add `[[ "$LANG" == *UTF-8* || "$LC_ALL" == *UTF-8* ]] || echo "Warning: non-UTF-8 locale, glyphs may not render correctly" >&2` after the bash version check. | ⚪ Low | Accessibility | `bounce_bash.sh:14-25` |

---

## Criticality Legend

| Symbol | Level | Meaning |
|--------|-------|---------|
| 🔴 | **Critical** | Breaks gameplay experience or causes visible rendering corruption |
| 🟠 | **High** | Significantly impacts player experience or discoverability |
| 🟡 | **Medium** | Noticeable polish gap that should be addressed |
| ⚪ | **Low** | Nice-to-have improvement or edge-case robustness |

---

## Issue Count by Category

```mermaid
pie title Issues by Category
  "Visual Design" : 4
  "UX / Usability" : 6
  "Performance" : 3
  "Accessibility" : 1
  "Micro-interactions" : 1
```

---

## Next Steps (Recommended Priority Order)

| Priority | Issue(s) | Effort | Impact |
|----------|----------|--------|--------|
| 1 | Fix ghost trails for ball and movers (#1, #2) | Low — track prev pos, emit space | Eliminates reported flickering |
| 2 | Inline map_cell lookups in physics (#3) | Medium — refactor is_solid + check_interactions | Eliminates reported input lag |
| 3 | Clear HUD rows with `\e[K` each frame (#4) | Low — 2-line change | Eliminates stale status text |
| 4 | Remove cheat hint from title screen (#5) | Trivial — delete 1 line | Restores cheat as a secret |
| 5 | Add portal-opened notification (#6) | Low — new helper function | Fixes major progression confusion |
| 6 | Redesign HUD to 2-row layout (#7) | Medium — rework render_hud | Better scannability, no truncation |
| 7 | Fix "Press ENTER" prompt text (#8) | Trivial — 1 word change | Correct UX expectation |
| 8 | Add gameplay footer control hint (#9) | Low — new render_footer() | Helps new players |
| 9 | Improve game-over screen panel (#10) | Low — rework game_over_screen() | Better end-of-run feedback |
| 10 | Replace sleep with read -t (#11) | Trivial — 1 line change | Small performance win |
| 11 | Remaining low-priority items (#12–15) | Low | Robustness and polish |

---

*Companion wireframe*: `.kombai/resources/lofi-wireframe-20260510_081816_072000-option-1.html`
