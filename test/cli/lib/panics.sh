# Collect refusal cases into one build; run each in a fresh process.
# Set PANIC_IMPORTS, then panic_case LABEL NAME PATTERN STATEMENTS.
# Patterns use grep's basic regular expressions (as the HTTP checks do).
panic_case() {
  if [ ! -f "$WORK/panics.ri" ]; then
    printf 'module main\n%s\n' "$PANIC_IMPORTS" > "$WORK/panics.ri"
    : > "$WORK/panics.tsv"
  fi
  printf 'def panic_%s -> Nil\n%s\nputs "ANSWERED"\nend\n' \
    "$2" "$4" >> "$WORK/panics.ri"
  printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$WORK/panics.tsv"
}
panic_check() {
  printf 'case Program.args[0]\n' >> "$WORK/panics.ri"
  while IFS=$'\t' read -r label name phrase; do
    printf 'when "%s"\n  panic_%s\n' "$name" "$name"
  done < "$WORK/panics.tsv" >> "$WORK/panics.ri"
  printf 'end\n' >> "$WORK/panics.ri"
  if ! "$RIS" build -o "$WORK/panics" "$WORK/panics.ri" \
      > "$WORK/panics.build" 2>&1; then
    tail -12 "$WORK/panics.build"
    status=1
    return
  fi
  while IFS=$'\t' read -r label name phrase; do
    "$WORK/panics" "$name" > "$WORK/panic.out" 2>&1
    local code=$?
    if [ "$code" -eq 0 ] || ! grep -q -- "$phrase" "$WORK/panic.out"; then
      echo "  $label: expected panic '$phrase' (exit $code)"
      tail -3 "$WORK/panic.out"
      status=1
    else
      echo "  $label: caught"
    fi
  done < "$WORK/panics.tsv"
}
