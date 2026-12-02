# Draft: def signatures (SPEC 7.7)

Status: revised after EGM review (consolidated_review_report.md), then
by user decision. Decision 1 (2026-12-02): adopt koja's def signature
spelling ([koja LANGUAGE.md](../../reference/koja/LANGUAGE.md),
"Default Parameters", "Error Handling": `fail`). Decision 2 (same day):
drop koja's `! E` part; errors are members of the union after `->`.

## Problem

ris writes a signature as Crystal does: `def f(x : T) : R`. koja, which
ris already cites, writes `def f(x: T) -> R`, closer to what an agent
writes in other languages. ris takes the spelling only: koja's `Result`
wrapper and `try` are not adopted; errors stay union members.

## Why no `! E` (decision 2)

The first draft spelled the error part apart, `-> T ! E`. The user
dropped it:

* `!` adds no information the compiler lacks: it knows which members
  implement `Error`, so the split was a second statement to keep in
  step, with two refusals to police it.
* The union after `->` is exactly what callers get and match on
  (`case ... in`, `x!`, `.or`); one spelling for both sides.
* The library rewrite becomes mechanical: `x : T` -> `x: T`, `: R` ->
  `-> R`, no member to classify, no def left for a hand edit.

## Clause text (SPEC 7.7)

> 7.7 A def signature is `def f(x: T, y: U = v) -> R`. R is the whole
> union a caller gets; its errors are members that implement `Error`
> (`-> Int32 | ParseError`, `-> Nil | ParseError`), used by iyi III.1 as
> before. `fail x` in a def whose R has an `Error` member returns x,
> whose type must be one of those members. The old form `x : T` / `: R`
> parses, warns in `ris check`, and `ris check --fix` rewrites it to
> `x: T` / `-> R`. 7.3's syntax rule holds except for signatures.

## Grammar

```
def    = "def" [recv "."] name ["(" params ")"] [ret] ...
param  = [ext] name [":" type] ["=" expr]     # also *, **, &
ret    = "->" type
```

* `name: T` and `name : T` both parse; `name: T` is canonical. Splat,
  double splat, block (`&blk: T -> U`) and external names keep their
  shapes with the new colon.
* After `->` a type is read as everywhere else: `A -> B` there is a
  proc type, so `-> Int32 -> String` returns a proc; write a proc
  return as `-> (Int32 -> String)` for clarity. The type ends at
  newline, `forall` or `where`.
* A `!` after the return type, or in its place, is a syntax error
  naming `-> T | E`.
* Covered: every `def` with or without parentheses (`def f -> T`,
  `def self.f`), operator defs, `abstract def`, defs a macro writes.
  Not covered: `fun` in a `lib` (C signatures stay as they are),
  macros (no types).

## Meaning and checks

1. `-> R` is the return type, a plain union. No new type: `x!`, `.or`,
   `.or_panic`, `case ... in` work unchanged.
2. `fail expr` in a `-> R` def is `return expr`. R must have at least
   one `Error` member (aliases expanded), else "`fail` needs an Error
   member"; expr's type must be one of them, else the refusal names the
   members and offers `-> R | X` or `return`. Inside a block it returns
   from the def, as `return` does. Bare `fail` is refused ("fail needs
   a value"). In a `-> R` def the name `fail` is the keyword; a method
   of that name is called as `self.fail(x)`. Elsewhere `fail` is an
   ordinary name. A nested def has its own rule.
3. `pub def` keeps iyi R-2: every parameter and the return type are
   written, errors included.

## Old form

`def f(x : T) : R` keeps parsing. For a def written in a user file
(std/ and src/ris/ are excluded) the compiler warns in `ris check` and
carries the whole rewritten signature as its edit, so `ris check --fix`
(types step) rewrites it: each `x : T` becomes `x: T` and `: R` becomes
`-> R`, the union kept as written. Defs from macro expansions get no
edit.

End date: std/ and src/ris/ move to the new form in their own port step
(TODO.md). After that port the old form is refused. Until then both
forms parse; the samples, LEARN.md and README.md use only the new one.

## Upstream

The change needs no tape, so AGENTS.md wants it in iyi first. The user
decided ris goes first; UPSTREAM.md lists it for iyi.

## Proof

Chapter 7 compiler rules are proven by test/ris/ files tagged
`# spec: 7.7@V` (as 7.3 and 7.6 are): a run case, refused cases (fail
of a type not among the Error members, fail with no Error member, the
`! E` form, a `pub def` without a parameter type) and a warned case;
test/cli/def_signature.sh runs `ris run` on a new-form file and
`ris check --fix` on an old-form one.

## Alternatives

* Keep `: T | E`: no change; the spelling stays Crystal's.
* `-> T ! E` (decision 1): dropped by decision 2, see above.
* koja's `Result` wrapper and `try`: a second error mechanism beside
  iyi III.1; refused.
* `fail` as a global keyword: breaks code using `fail` as a name.
* Drop `fail` (review: `return err` already type-checks): kept by user
  decision; it narrows the check to the Error members, which `return`
  does not.

## Addendum 2026-12-02: the old form is refused

The user decided (2026-12-02) to move everything to the new form at
once: ris has no users, so there is no transition period. The old form
`def f(x : T) : R` is an error in every file, the library's included;
the error names the new form and carries the edit, so `ris check --fix`
still rewrites it (needed when an iyi merge brings old-form code).
`ris check types --fix` rewrites every old signature of a file in one
pass ahead of its compile loop (`SignatureRewrite`); `--rewrite-only`
makes only that rewrite. Fields take the same colon: `getter x: T`,
`property x: T`, `@x: T`; `--fix` rewrites them and the formatter keeps
either as written; the old field form is not refused. Private methods
named `fail` in std/ became `bail`, since `fail` is a keyword in a `->`
def. std/, src/ris/, samples/, test/ and the docs moved in one change.

## Addendum 2026-12-02: proc and block parameters

The user's decision extends the same colon to proc literal and block
parameters: `->(age: Int32) { age >= 18 }`, `&: Int32 -> Nil`, and
`&block: Int32 -> Nil`. This supersedes any earlier block spelling in
this draft. The spaced forms are refused in every ris file, including
the library; each error names the replacement. Crystal bootstrap files
(`.cr` under src/ and test/) keep Crystal's syntax.

`ris check types --fix` rewrites all three forms, including proc
literals inside def bodies and spec sections. It preserves the type,
body and unrelated text. The formatter keeps the colon spacing as
written; it must preserve `&: T` and must not silently migrate old code.
Parser and CLI tests cover acceptance, refusal, formatting and rewriting.

Spaces, tabs and line breaks before the colon are old syntax, including
between `&` and `:`. The rewrite removes that whitespace and puts one
space after the colon. Proc literals inside def bodies are covered;
nested defs remain refused.

Modify the existing parser, formatter and rewrite paths:

* `src/compiler/iyi/syntax/parser.cr`: identify old parameter colons.
* `src/compiler/iyi/tools/signature_rewrite.cr`: migrate all whitespace
  forms, including the proc parameters recorded inside def bodies.
* `src/compiler/iyi/tools/formatter.cr`: preserve old syntax for migration.
* `test/cli/def_signature.sh`: assert replacement text in each refusal,
  run each fixed file, and compare formatting without migration.

Run `make ris`, the signature CLI test, then `./bin/ris check`.
The regression tests must fail before the corresponding fixes.
