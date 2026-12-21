# Neon Arcade semantic palette — data only.
# Source this file; map these roles to the game's existing validated color cache.
# 256-color indices are suggestions, not a requirement.

# shellcheck shell=bash

declare -gA BA_PALETTE_256=(
    [background]=16
    [panel]=17
    [text]=255
    [muted]=244
    [player]=46
    [player_accent]=51
    [platform]=39
    [platform_edge]=45
    [wall]=27
    [wall_edge]=33
    [ring]=226
    [ring_glow]=220
    [portal]=129
    [portal_accent]=201
    [hazard]=202
    [hazard_accent]=196
    [mover]=51
    [pipe]=33
    [checkpoint]=82
    [success]=118
    [warning]=214
    [damage]=196
    [hud_title]=51
    [hud_value]=226
)

# Basic 8-color fallback indices for terminals without a 256-color palette.
# These values are semantic fallbacks; map them through existing tput cache.
declare -gA BA_PALETTE_BASIC=(
    [background]=0
    [panel]=0
    [text]=7
    [muted]=7
    [player]=2
    [player_accent]=6
    [platform]=6
    [platform_edge]=6
    [wall]=4
    [wall_edge]=4
    [ring]=3
    [ring_glow]=3
    [portal]=5
    [portal_accent]=5
    [hazard]=1
    [hazard_accent]=1
    [mover]=6
    [pipe]=4
    [checkpoint]=2
    [success]=2
    [warning]=3
    [damage]=1
    [hud_title]=6
    [hud_value]=3
)
