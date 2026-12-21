# Neon Arcade glyph catalogue — presentation only.
# Values are selected by bounce_assets_init in neon_assets.sh.
# Keep each glyph compact; renderer must still clip to terminal bounds.

# shellcheck shell=bash

bounce_assets_set_unicode_glyphs() {
    BA_GLYPH_PLAYER_RIGHT='▶'
    BA_GLYPH_PLAYER_LEFT='◀'
    BA_GLYPH_PLAYER_IDLE='◆'
    BA_GLYPH_PLAYER_JUMP='▲'
    BA_GLYPH_PLAYER_HURT='✦'

    BA_GLYPH_RING='◎'
    BA_GLYPH_RING_EMPTY='○'
    BA_GLYPH_RING_COLLECT='✧'

    BA_GLYPH_PORTAL_IN='◉'
    BA_GLYPH_PORTAL_OUT='◉'
    BA_GLYPH_PORTAL_CORE='●'

    BA_GLYPH_PLATFORM='━'
    BA_GLYPH_PLATFORM_EDGE='╋'
    BA_GLYPH_WALL='▉'
    BA_GLYPH_WALL_EDGE='┃'
    BA_GLYPH_HAZARD='▲'
    BA_GLYPH_HAZARD_ALT='◆'
    BA_GLYPH_MOVER='▰'
    BA_GLYPH_PIPE='║'
    BA_GLYPH_PIPE_CAP='╬'
    BA_GLYPH_CHECKPOINT='⚑'

    BA_GLYPH_ARROW_LEFT='←'
    BA_GLYPH_ARROW_RIGHT='→'
    BA_GLYPH_ARROW_UP='↑'
    BA_GLYPH_ARROW_DOWN='↓'
    BA_GLYPH_HEART_FULL='♥'
    BA_GLYPH_HEART_EMPTY='♡'
    BA_GLYPH_STAR='✦'
    BA_GLYPH_SPARK='✧'
    BA_GLYPH_SEPARATOR='│'
    BA_GLYPH_BULLET='•'
}

bounce_assets_set_ascii_glyphs() {
    BA_GLYPH_PLAYER_RIGHT='>'
    BA_GLYPH_PLAYER_LEFT='<'
    BA_GLYPH_PLAYER_IDLE='@'
    BA_GLYPH_PLAYER_JUMP='^'
    BA_GLYPH_PLAYER_HURT='*'

    BA_GLYPH_RING='O'
    BA_GLYPH_RING_EMPTY='o'
    BA_GLYPH_RING_COLLECT='*'

    BA_GLYPH_PORTAL_IN='@'
    BA_GLYPH_PORTAL_OUT='@'
    BA_GLYPH_PORTAL_CORE='O'

    BA_GLYPH_PLATFORM='='
    BA_GLYPH_PLATFORM_EDGE='+'
    BA_GLYPH_WALL='#'
    BA_GLYPH_WALL_EDGE='|'
    BA_GLYPH_HAZARD='^'
    BA_GLYPH_HAZARD_ALT='!'
    BA_GLYPH_MOVER='='
    BA_GLYPH_PIPE='|'
    BA_GLYPH_PIPE_CAP='+'
    BA_GLYPH_CHECKPOINT='F'

    BA_GLYPH_ARROW_LEFT='<'
    BA_GLYPH_ARROW_RIGHT='>'
    BA_GLYPH_ARROW_UP='^'
    BA_GLYPH_ARROW_DOWN='v'
    BA_GLYPH_HEART_FULL='*'
    BA_GLYPH_HEART_EMPTY='.'
    BA_GLYPH_STAR='*'
    BA_GLYPH_SPARK='+'
    BA_GLYPH_SEPARATOR='|'
    BA_GLYPH_BULLET='*'
}
