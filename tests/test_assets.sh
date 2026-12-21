#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
ASSET_ENTRY="$ROOT/assets/neon_assets.sh"

[[ -r "$ASSET_ENTRY" ]] || {
    printf 'FAIL: missing %s\n' "$ASSET_ENTRY" >&2
    exit 1
}

# Test forced ASCII mode.
(
    export BOUNCE_GLYPH_MODE=ascii
    export TERM=xterm-256color
    export LANG=C
    source "$ASSET_ENTRY"
    bounce_assets_init
    [[ "$BA_GLYPH_MODE" == ascii ]]
    [[ "$BA_GLYPH_PLAYER_RIGHT" == '>' ]]
    [[ "${BA_PALETTE_256[ring]}" == 226 ]]
    [[ "${BA_PALETTE_BASIC[ring]}" == 3 ]]
)

# Test Unicode mode with UTF-8 locale.
(
    export BOUNCE_GLYPH_MODE=unicode
    export TERM=xterm-256color
    export LANG=C.UTF-8
    source "$ASSET_ENTRY"
    bounce_assets_init
    [[ "$BA_GLYPH_MODE" == unicode ]]
    [[ -n "$BA_GLYPH_RING" ]]
)

# Test explicit Unicode request safely falls back without UTF-8 locale.
(
    export BOUNCE_GLYPH_MODE=unicode
    export TERM=xterm-256color
    export LANG=C
    source "$ASSET_ENTRY"
    bounce_assets_init
    [[ "$BA_GLYPH_MODE" == ascii ]]
)

# Test auto mode falls back on dumb terminal.
(
    unset BOUNCE_GLYPH_MODE || true
    export TERM=dumb
    export LANG=C.UTF-8
    source "$ASSET_ENTRY"
    bounce_assets_init
    [[ "$BA_GLYPH_MODE" == ascii ]]
)

printf 'PASS: neon terminal asset library smoke tests\n'
