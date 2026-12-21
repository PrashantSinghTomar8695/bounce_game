# Deterministic terminal effect frames. These are presentation sequences only.
# Render one frame per existing game tick; do not create a separate timer/process.

# Ring pickup: short, low-cost three-frame sequence.
declare -ga BA_EFFECT_RING_FRAMES=('+' '*' '✧')
declare -ga BA_EFFECT_PORTAL_FRAMES=('o' 'O' '@')
declare -ga BA_EFFECT_LAND_FRAMES=('_' '=' '━')
declare -ga BA_EFFECT_LEVEL_CLEAR_FRAMES=('+' '*' '✦' '*')

# Notification labels; caller supplies colors via the existing renderer.
declare -gA BA_NOTIFICATIONS=(
    [ring]="RING +1"
    [portal]="PORTAL ACTIVE"
    [checkpoint]="CHECKPOINT"
    [life_lost]="LIFE LOST"
    [level_clear]="LEVEL CLEAR"
    [tutorial]="TUTORIAL"
)
