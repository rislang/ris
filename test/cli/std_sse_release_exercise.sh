#!/usr/bin/env bash
# `std/sse`'s exercise with optimisation on, beside std_sse_exercise.sh
# (the plain build, the peers and the proofs): each its own 60 s.
#
#     bash test/cli/std_sse_release_exercise.sh
set -u

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
RIS="${RIS:-$REPO/bin/ris}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/ris-sse.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
PSEP=':'
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN* | Windows_NT)
    PSEP=';'
    REPO="$(cygpath -m "$REPO")"
    WORK="$(cygpath -m "$WORK")"
    ;;
esac
export RIS_PATH="$REPO/src${PSEP}$REPO/samples/ris"

echo "== the std/sse exercise with optimisation on (--release)"
if ! "$RIS" build --release -o "$WORK/sse" \
     "$REPO/test/cli/std_sse_exercise.ri" >"$WORK/build.log" 2>&1; then
  echo "the release build failed"
  tail -12 "$WORK/build.log"
  exit 1
fi
"$WORK/sse" >"$WORK/out" 2>&1
code=$?
sed 's/^/  /' "$WORK/out"
if [ "$code" -ne 0 ] || ! grep -q "ALL CHECKS PASSED" "$WORK/out"; then
  echo "the release program exited $code without passing every check"
  exit 1
fi
echo "the std/sse exercise holds with optimisation on"
