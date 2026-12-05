# Seeds a private compiler cache from the shared one, for a step that
# builds a patched copy of the exercise beside other steps:
#
#   seed_cache <dir> [program.ri]
#
# Copies the shared cache's top-level files (link templates, probes) and
# the directory of the one program (default: the running script's .ri),
# so the copy rebuilds only what its patch changed. The whole shared
# cache is never copied: check.sh's holds hundreds of programs.
# Source it before the script changes RIS_CACHE_DIR.
seed_cache_base="${RIS_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/ris}"
seed_cache() {
  local dir="$1" program="${2:-}" entry
  if [ -z "$program" ]; then
    if [ -n "${seed_cache_program:-}" ]; then
      program="$seed_cache_program"
    else
      program="${0##*/}"
      program="${program%.sh}.ri"
    fi
  fi
  mkdir -p "$dir" || return 1
  [ -d "$seed_cache_base" ] || return 0
  for entry in "$seed_cache_base"/*; do
    [ -e "$entry" ] || continue
    # Another build's scratch (*.tmp) may vanish while it is copied.
    [[ "$entry" == *.tmp ]] && continue
    if [ -f "$entry" ] || [[ "$entry" == *"-$program" ]]; then
      cp -R "$entry" "$dir/" 2>/dev/null || [ ! -e "$entry" ] || return 1
    fi
  done
}
