#!/usr/bin/env bash
# Every mutation-proof helper starts with proof_defer (AGENTS.md, Time
# budget): a helper named prove* in test/cli/*.sh has
#
#   proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0
#
# as its first command, so exercises.sh runs it as a job of its own with
# its own 60 s. One that only hands its call to a deferring helper says
# so on its first line: `# no proof_defer: <reason>`.
# A copy of a script with the line taken out proves the check fails.
#
#     bash test/cli/proof_defer_exercise.sh
set -u

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
mkdir -p "$REPO/test/cli/.work"
WORK="$(mktemp -d "$REPO/test/cli/.work/XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
status=0

# lacking <file>...: one "file:line: name" per helper without the line.
lacking() {
  awk '
    FNR == 1 { want = "" }
    want != "" {
      if ($0 ~ /^[ \t]*(#.*)?$/) next
      if ($0 !~ /^[ \t]*proof_defer "\$\{FUNCNAME\[0\]\}" "\$@"/)
        print FILENAME ":" at ": " want
      want = ""
    }
    /^[ \t]*prove[a-z_0-9]*\(\)[ \t]*\{/ {
      if ($0 ~ /# no proof_defer: [^ ]/) next
      name = $0; sub(/^[ \t]*/, "", name); sub(/\(.*/, "", name)
      want = name; at = FNR
      # A one-line body: what follows the brace is its first command.
      rest = $0; sub(/^[^{]*\{[ \t]*/, "", rest)
      if (rest != "" && rest !~ /^#/) {
        if (rest !~ /^proof_defer "\$\{FUNCNAME\[0\]\}" "\$@"/)
          print FILENAME ":" at ": " want
        want = ""
      }
    }
  ' "$@"
}

echo "== every prove* helper starts with proof_defer"
cd "$REPO" || exit 1
found=$(lacking test/cli/*.sh)
if [ -n "$found" ]; then
  echo "$found" | sed 's/^/  missing: /'
  echo "  start each with proof_defer \"\${FUNCNAME[0]}\" \"\$@\" 2>/dev/null && return 0"
  status=1
else
  echo "  $(grep -lE '^[[:space:]]*prove[a-z_0-9]*\(\)' test/cli/*.sh | wc -l | tr -d ' ') scripts hold"
fi

echo "== the check fails on a helper without it"
sed '/^prove_broken() {$/{n;d;}' test/cli/std_system_exercise.sh >"$WORK/broken.sh"
if cmp -s "$WORK/broken.sh" test/cli/std_system_exercise.sh; then
  echo "  the copy changed nothing, so it proves nothing"; status=1
elif lacking "$WORK/broken.sh" | grep -q ': prove_broken$'; then
  echo "  a prove_broken without proof_defer is caught"
else
  echo "  the check PASSED a helper without proof_defer"; status=1
fi

[ "$status" -eq 0 ] && echo "every proof helper defers"
exit "$status"
