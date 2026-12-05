# The gate checks library behavior once in an optimised executable.
# Standalone exercises retain their plain/release comparison. Each helper
# owns one fixed source and only varies --release between its two calls.
RIS_SHARED_PROGRAM_FLAG=${RIS_SHARE_EXERCISE:+--release}

exercise_reuse() {
  [ -n "${RIS_SHARE_EXERCISE:-}" ] || return 1
  [ -f "$WORK/.shared-program" ] || return 1
  cp "$WORK/.shared-program" "$WORK/$1" || return 1
  cp "$WORK/.shared-program.out" "$WORK/$1.out" || return 1
  if [ -f "$WORK/.shared-program.err" ]; then
    cp "$WORK/.shared-program.err" "$WORK/$1.err" || return 1
  fi
}

exercise_remember() {
  [ -n "${RIS_SHARE_EXERCISE:-}" ] || return 0
  cp "$WORK/$1" "$WORK/.shared-program" || return 1
  cp "$WORK/$1.out" "$WORK/.shared-program.out" || return 1
  if [ -f "$WORK/$1.err" ]; then
    cp "$WORK/$1.err" "$WORK/.shared-program.err" || return 1
  fi
}
