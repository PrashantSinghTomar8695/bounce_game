# Entry point for the Bounce Game Neon terminal asset pack.
# Safe to source more than once. Bash 4+ required.

if [[ -n "${BA_ASSETS_LOADED:-}" ]]; then
    return 0
fi
BA_ASSETS_LOADED=1

_BA_ASSET_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=assets/neon_palette.sh
source "$_BA_ASSET_DIR/neon_palette.sh"
# shellcheck source=assets/neon_glyphs.sh
source "$_BA_ASSET_DIR/neon_glyphs.sh"
# shellcheck source=assets/neon_effects.sh
source "$_BA_ASSET_DIR/neon_effects.sh"

bounce_assets_init() {
    local requested="${BOUNCE_GLYPH_MODE:-auto}"
    local locale="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"

    case "$requested" in
        ascii)
            bounce_assets_set_ascii_glyphs
            BA_GLYPH_MODE=ascii
            ;;
        unicode)
            case "$locale" in
                *UTF-8*|*utf8*|*UTF8*)
                    bounce_assets_set_unicode_glyphs
                    BA_GLYPH_MODE=unicode
                    ;;
                *)
                    bounce_assets_set_ascii_glyphs
                    BA_GLYPH_MODE=ascii
                    ;;
            esac
            ;;
        auto|*)
            if [[ "$locale" == *UTF-8* || "$locale" == *utf8* || "$locale" == *UTF8* ]] &&
               [[ "${TERM:-}" != "dumb" ]]; then
                bounce_assets_set_unicode_glyphs
                BA_GLYPH_MODE=unicode
            else
                bounce_assets_set_ascii_glyphs
                BA_GLYPH_MODE=ascii
            fi
            ;;
    esac

    # Presentation defaults. Integrator must map semantic roles to cached colors.
    BA_COLOR_MODE="${BA_COLOR_MODE:-auto}"
}
