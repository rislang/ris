# Draft: one colon form (SPEC 7.7 extended)

Status: revised after EGM review (consolidated_review_report.md).
User decision (2026-12-03): every
`name : T` left after 7.7 takes `name: T`; `enum E : T` becomes
`enum E -> T`; `where T : Trait` becomes `where T has Trait` (decided 2026-12-03
after comparing `:`, `<`, `<:`, `impl`, `is`, `includes`).

## Problem

7.7 moved defs, fields, procs and blocks to `name: T` / `-> R`. Six
places still write `name : T`, and two write a spaced colon between
types. An agent must remember which construct takes which colon; one
form removes the question (AGENTS.md: a choice is judged by how well
the agent works with it).

The def-signatures draft left `fun` out on purpose: "C signatures stay
as they are". That kept lib bindings close to C headers. This draft
drops the exception: a lib is written in ris, read by the ris agent,
and a C header never had `x : T` either; nothing is copied verbatim.

## Forms

1. `fun` in a lib (~406 incl. 2):
   `fun f(a : Int32) : Int32` -> `fun f(a: Int32) -> Int32`
   `fun abort : NoReturn` -> `fun abort -> NoReturn`
2. top-level `fun` (counted in 1):
   `fun g(x : Int32) : Nil ... end` -> `fun g(x: Int32) -> Nil ... end`
3. lib `struct` field (~120):
   `tv_sec : Int64` -> `tv_sec: Int64`
4. `record` field (23 records):
   `record P, x : Int32` -> `record P, x: Int32`
5. typed local (8):
   `gamma : Int32? = nil` -> `gamma: Int32? = nil`
6. lib global (1):
   `$ris_tape : UInt8[4096]` -> `$ris_tape: UInt8[4096]`
7. enum base type (3):
   `enum Level : Int32` -> `enum Level -> Int32`
8. where bound (27):
   `where Elem : Comparable` -> `where Elem has Comparable`
9. forall bound (31):
   `forall U : Comparable` -> `forall U has Comparable`
10. supertrait (3):
   `trait Ord : Comparable` -> `trait Ord has Comparable`

Counts are from src/std, src/ris and samples (2026-12-03), approximate.

* 7: `->` already reads "gives a T": `Level#value` gives `Int32`. The
  colon form would read as a field (`level: Int32`).
* 8-10: one bound form everywhere a type is bounded; changing `where`
  alone would leave two spellings of a bound (review Blocker 2).
* `has` reads "Elem has what Comparable asks": no direction, unlike
  `<` (taken by inheritance, and a type is narrower as a set of types
  but wider as a set of methods). `impl` keeps one meaning: `impl T
  for X` supplies a trait, `has` demands it. `is` reads as `is_a?`,
  `includes` as `include`/`includes?`. `has` is a keyword only after
  a type parameter in `where`, `forall` and a trait header; `has?`
  stays an ordinary method name.
* Other bound spellings an agent may try (`Elem: Comparable`, `Elem
  < Comparable`, `Elem impl Comparable`, `Elem is Comparable`) are
  refused with `a bound is written \`Elem has Comparable\``.
* A `fun` alias keeps its shape: `fun v_task_delay = vTaskDelay(ticks:
  Int32)`. Variadic `...` and `lib` `union`/`type` keep theirs.

## Clause text (SPEC 7.7, replacing its last two sentences)

> ... The same form declares every name's type: a `fun`'s parameters
> and result (`fun f(x: T) -> R`, in a `lib` or with a body), a lib
> struct's or union's fields, a `record`'s fields, a typed local
> (`x: T = v`) and a lib global (`$x: T`). An enum's base type is
> written `enum E -> T`; a bound, in `where`, `forall` or a trait's
> supertraits, `T has Trait`. Refused in every file, the library's
> included, with the error naming the new form, and rewritten by
> `ris check --fix`: `x : T` and `: R` in a def, `fun`, field, record,
> local or global; `->(x : T)`, `& : T`, `&block : T`; `enum E : T`;
> `where T : U`, `forall T : U`, `trait A : B`. 7.3's syntax rule holds
> except for these forms.

## Grammar

```
fun     = "fun" name ["=" cname] ["(" params ")"] ["->" type]
field   = name ":" type                    # lib struct/union, record
local   = name ":" type ["=" expr]
global  = "$" name ["=" cname] ":" type
enum    = "enum" Name ["->" path]
where   = "where" Name "has" type {"," Name "has" type}
forall  = "forall" tparam {"," tparam}
tparam  = Name ["has" type]
trait   = "trait" Name ["has" type {"," type}]
```

* `name: T` needs the colon on the name and a space after, as in 7.7;
  `a ? b : c` and `Foo::Bar` are untouched.
* A `fun`'s `->` stands on the line of its `)` or name; on the next
  line `->(...)` is a proc literal in the body (review Major 2).
* `x: T = v` as a statement declares a local. `record` joins the field
  macros (RIS_FIELD_MACROS), so `record P, x: Int32` and
  `record(P, x: Int32)` declare fields, not named arguments.
* `forall K has Hashable, V`: each comma starts a new type parameter,
  bounded or not. Several bounds on one parameter repeat it: `forall T
  has A, T has B` (a `&` form is a later proposal). A bare parameter
  after a bound that the signature never uses is refused, naming `T
  has A, T has B` (review 2, Major 1). In `trait A has B, C` commas
  list supertraits.
* `enum E -> T` reads T with parse_path, as `:` does now; nothing else
  follows an enum name there.

## Rollout

One commit, so the roundtrip gates stay green:

1. Parser reads both forms; the checker refuses the spaced ones (the
   spacing warnings that today fire on the new form flip, and the
   global's message names `$x: T`).
2. `ris check --fix` rewrites all ten; the formatter prints the new
   forms; run it on src/std, src/ris, samples, test/.
3. Gate: a test/cli case per form, old refused and new accepted, run
   by the real `ris build`, including `record(P, x: Int32)` and a
   `fun` followed by a `->(...)` line.

Then docs: LEARN.md, SPEC examples, editors/vim, the ris-bench copy of
respond.ri if touched, and an UPSTREAM.md entry: the bound syntax and
`fun` forms are iyi's; offer them there.

## Answered questions

* `enum E -> T` collides with nothing (base is a parse_path).
* Bounds have no `+` form; commas separate type parameters.
