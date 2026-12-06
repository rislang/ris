#!/usr/bin/env bash
# CI checks out one commit, so `git diff main` fails and exercises.sh
# would run every mutation proof (RIS_PROOFS=changed). Fetch the commit
# before the pushed range (a PR's base) and name it RIS_PROOFS_BASE; the
# proofs shard runs them all. No base (a new branch): every proof.
set -u
base="${PROOF_BASE:-}"
case "$base" in ""|0000000000000000000000000000000000000000) exit 0 ;; esac
if git fetch --no-tags --depth=1 origin "$base" 2>/dev/null; then
  echo "RIS_PROOFS_BASE=$base" >> "$GITHUB_ENV"
  echo "proofs against $base"
else
  echo "proof base $base not fetched; running every proof"
fi
