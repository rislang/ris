# Drift report: def-signatures

2026-12-02. The implementation against draft.md (after decision 2, no
`! E`), and the docs CONTRIBUTING.md names against the new SPEC 7.7
text. Written by hand: the EGM drift skill was not run by the worker.

## Code against the draft

* Grammar: as drafted. `name: T` and `name : T` parse; `-> T` after the
  `)` or the name, read with `parse_bare_proc_type`. A `!` after the
  return type or in its place raises "write `-> T | E`, not `-> T ! E`"
  (`Parser#ris_bang_error`).
* `fail`: a keyword in any def with `-> R` (the parser cannot tell
  which members are errors); the Error-member check is semantic
  (`MainVisitor#ris_check_fail`): no Error member in R, or a value not
  among them, is refused, naming the members. Bare `fail` is a syntax
  error.
* Old form: `RisDefSignatureChecker` warns only under `ris check types`,
  skips std/ and src/ris/ by expanded path, and its edit rewrites
  `x : T` -> `x: T` and `: R` -> `-> R`, the union as written. The
  draft's earlier "move errors by hand" case is gone with `!`.
* Formatter: keeps `-> R` as written, `name: T` as written, and `& : T`
  for a nameless block arg.

## Not as drafted, or left open

* `fail` is a keyword in every `-> R` def, not only one whose R has an
  Error member: a method named `fail` there is called as `self.fail`.
  The draft says "in a `-> R` def", so this matches; noted because the
  set of defs is wider than under `! E`.

## Proof

test/ris/def_signature.ri (run), test/ris/refused/def_fail_unlisted.ri,
def_fail_no_error.ri, def_bang_form.ri, def_pub_untyped.ri, and
test/cli/def_signature.sh (run, format, warning, `--fix`, std quiet).

## Documents

* SPEC.md 7.7: the drafted text, word for word.
* LEARN.md, AGENTS.md: examples use `-> T | E`.
* UPSTREAM.md, TODO.md: entries name `-> R | E`.
* samples/ris/workers.ri: its two `! E` defs rewritten as unions.
