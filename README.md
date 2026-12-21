# Bounce Bash

A Nokia-Bounce-style neon arcade platformer written in pure Bash (Bash 4+, no external runtime dependencies beyond standard terminal utilities).

## Requirements

- **Bash 4+** (Linux, WSL, or macOS with Homebrew Bash 4+)
- **UTF-8 terminal** (`>= 72x24` minimum size; larger terminals scale the playfield automatically)
- Standard utilities: `tput`, `stty`, `mktemp`, `mkfifo`
- Controlling terminal (`/dev/tty`) for input and rendering (works even when stdout is redirected)

## Quick Start

### Install with DNF / YUM (Fedora, RHEL, Rocky, AlmaLinux)

```bash
sudo curl -fsSL https://prashantsinghtomar8695.github.io/bounce_game/bounce-bash.repo \
  -o /etc/yum.repos.d/bounce-bash.repo
sudo dnf install -y bounce-bash   # or: sudo yum install -y bounce-bash
bounce-bash
```

To build the RPM and local repo metadata yourself (requires `rpm-build` and `createrepo_c`):

```bash
bash packaging/build-rpm.sh
```

### Run from Source

```bash
git clone https://github.com/PrashantSinghTomar8695/bounce_game.git
cd bounce_game
bash bounce_bash.sh
```

Common launch options:

```bash
BOUNCE_PERF_MODE=HIGH bash bounce_bash.sh     # 60 FPS target, full effects & patrol rails
BOUNCE_SEED=42 bash bounce_bash.sh            # reproducible procedural levels (4+)
BOUNCE_PERF_MODE=MONO bash bounce_bash.sh     # monochrome ASCII mode
```

## Controls

| Key | Action |
|---|---|
| `A` / `←` | Move left |
| `D` / `→` | Move right |
| `Space` / `W` / `↑` | Jump / swim upward underwater |
| `S` | Toggle spikes ON/OFF (title & game-over screens) |
| `R` | Restart (game-over screen) |
| `Q` | Quit cleanly and restore terminal state |

`Ctrl+C` and `Ctrl+Z` are intentionally ignored in-game (`-isig`) so stray keys do not corrupt the terminal. External `SIGINT`, `SIGTERM`, and `SIGHUP` exit cleanly and restore terminal settings.

## Gameplay & Elements

- **Ball sizes:** Small (`1×1`) and large (`3×3`) physics with water buoyancy.
- **Map tiles:**
  - `#` — Solid wall / platform
  - `T` — Trampoline bounce pad
  - `I` / `D` — Inflate / deflate size pipes
  - `~` / `=` — Water surface / body
  - `O` — Ring (collect all rings to unlock the exit portal)
  - `E` — Exit portal
  - `C` — Checkpoint
  - `^` — Spikes (toggleable with `S` on the menu)
  - `M` — Moving obstacle (patrol range clamped to adjacent walls)
- **Levels:** 3 handcrafted levels followed by endless reachability-aware procedural levels cycling 4 themes (`trampoline_tower`, `water_basin`, `mover_gauntlet`, `spike_run`).

## Environment Variables

| Variable | Values | Description |
|---|---|---|
| `BOUNCE_PERF_MODE` | `AUTO` (default), `HIGH`, `NORMAL`, `LOW`, `MONO` | Render target & effects level (`HIGH`: 60 FPS + patrol rails, `NORMAL`: 30 FPS, `LOW`: 15 FPS, `MONO`: 20 FPS monochrome ASCII) |
| `BOUNCE_GLYPH_MODE` | `auto` (default), `unicode`, `ascii` | Force Unicode neon glyphs or pure ASCII fallback |
| `BA_COLOR_MODE` | `auto` (default), `basic`, `mono` | Color palette mode (also honors standard `NO_COLOR`) |
| `BOUNCE_SEED` | Non-negative integer | Seed the PRNG for reproducible procedural levels |
| `BOUNCE_ASSET_DIR` | Directory path | Override neon terminal asset pack location (default `./assets`) |
| `BOUNCE_LEVEL_DIR` | Directory path | Override external `.lvl` level pack directory (default `./levels`) |

## Custom Level Packs (`.lvl`)

Place `01.lvl` (or `1.lvl`), `02.lvl`, etc. in `./levels/` or set `BOUNCE_LEVEL_DIR`.

Format:
- Optional `;` comment lines and `key=value` headers before the grid:
  - `name=<title>`
  - `theme=<label>`
  - `mover_range=<non-negative int>`
  - `rings=<expected O count>`
- A `20×40` character grid containing `@` (exactly one spawn), `E` (at least one unboxed exit), `O` (at least one ring), and any supported tiles (`#`, `T`, `I`, `D`, `~`, `=`, `C`, `^`, `M`).

External files are validated on load (dimensions, spawn/exit clearance, and ring count). Missing or malformed files emit a warning and fall back to built-in or procedural levels.

## Running Tests

```bash
bash tests/test_assets.sh              # Neon asset pack smoke tests
bash tests/test_bounce_regressions.sh  # 44 PTY & engine regression tests (requires python3 + Linux/WSL PTY)
bash tests/test_input.sh               # Strict-mode escape-sequence & cleanup tests (requires awk)
```

## Project Layout

```text
.
├── bounce_bash.sh                 # Main game script & engine
├── LICENSE                        # MIT License
├── assets/                        # Optional neon palette, glyphs & effects pack
│   ├── neon_assets.sh
│   ├── neon_effects.sh
│   ├── neon_glyphs.sh
│   └── neon_palette.sh
├── packaging/                     # RPM spec and repo builder
│   ├── bounce-bash.spec
│   └── build-rpm.sh
├── .github/workflows/
│   └── rpm-repo.yml               # GitHub Pages DNF/YUM repo publisher
└── tests/
    ├── test_assets.sh
    ├── test_bounce_regressions.sh
    └── test_input.sh
```
