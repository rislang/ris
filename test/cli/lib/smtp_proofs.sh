# SMTP mutation runner shared by the core and peer exercises.
prove_broken() {
  proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0 # proof_jobs.sh
  if [ -z "$PY" ]; then
    echo "  no python3 on this machine, so the $1 proof is unmeasured"
    return
  fi
  rm -rf "$WORK/patched"
  mkdir -p "$WORK/patched/std"
  if ! { OLD="$3" NEW="$4" "$PY" - "$REPO/src/std/smtp.ri" "$WORK/patched/std/smtp.ri" <<'PY'
import os, sys
src = open(sys.argv[1], encoding="utf-8").read()
if src.count(os.environ["OLD"]) != 1:
    raise SystemExit("patch site missing or not one")
open(sys.argv[2], "w", encoding="utf-8").write(src.replace(os.environ["OLD"], os.environ["NEW"], 1))
PY
  }; then
    echo "  the $1 patch did not apply"
    status=1
    return
  fi
  "$PY" "$REPO/test/cli/lib/smtp_proof.py" \
    "$REPO/test/cli/std_smtp_exercise.ri" "$2" "$WORK/proof.ri" "${5:-}" || {
    status=1
    return
  }
  if [ -n "${5:-}" ]; then
    if ! RIS_PATH="$WORK/patched${PSEP}$REPO/src${PSEP}$REPO/samples/ris" "$RIS" build -o "$WORK/smtp-broken" "$WORK/proof.ri" >"$WORK/mut.log" 2>&1; then
      echo "  the $1 copy did not compile"
      status=1
      return
    fi
    session "$WORK/smtp-broken" "$5" "$WORK/certs/roots.pem" >"$WORK/mut.out" 2>&1
  else
    if ! RIS_PATH="$WORK/patched${PSEP}$REPO/src${PSEP}$REPO/samples/ris" \
        "$RIS" build -o "$WORK/smtp-broken" "$WORK/proof.ri" \
        >"$WORK/mut.log" 2>&1; then
      echo "  the $1 copy did not compile"
      tail -6 "$WORK/mut.log"
      status=1
      return
    fi
    timeout 60 "$WORK/smtp-broken" >"$WORK/mut.out" 2>&1
  fi
  if [ $? -eq 0 ]; then
    echo "  the check PASSED on $1"
    status=1
  elif grep -qF -e "$2" "$WORK/mut.out"; then
    echo "  $1 is caught"
  else
    echo "  $1 failed, but not where it should have:"
    tail -2 "$WORK/mut.out" | sed 's/^/    /'
    status=1
  fi
}
