# Draft: `extend X with M` replaces `impl M for X`

Status: revised after EGM review 2 (2026-12-04); every item of both
reviews in consolidated_review_report.md is answered below. Design
draft only; no SPEC or code change. Needs a drift report after it lands.
Companions: doc/drafts/unified-module/draft.md (SPEC 7.8) and
doc/drafts/no-reopen/draft.md (one owner per type). Moving the core
contracts into the prelude is no-reopen stage 3's, not this draft's.

## Terms

* Contract: SPEC 7.8's module whose body has an `expect def`, `expect
  B` or `type Elem` and no instance field and no `include`.
* Mixin: a module with a field or an `include`; taken only by
  `include` in a type's own body.
* Owner: no-reopen's compilation module that declares a type. The
  prelude is one owner.
* Foreign type: a type whose owner is not the current module.
* R-1, R-3 (iyi SPEC Part I): compile against declarations only; no
  open classes. A type gains behaviour only in its own module or in
  the module that defines the behaviour.
* II.7 (iyi SPEC Part II): blanket impls and specialisation refused;
  decision 1 there requires a `forall` binder on a generic impl.
* IV.4 (iyi SPEC Part IV): the module import graph is acyclic.
* Answer: a method or `type Elem = T` that meets a contract's
  `expect def` or associated type.
* Meets: X meets `m` of M at a site when X's owner's body, or a
  taking (include or extend) the site's imports see, already holds a
  method answering `m`, including a default of a module X has taken.
  A taking the site cannot see is not "met" there; a clash with it is
  the program check of rule 14.

## Problem

SPEC 7.8 gives a type a module two ways: `include M` in its own body,
and `impl M for X` for another module's type. The second reads as a
second kind of module system, a word from Rust a Ruby programmer does
not know, and its body accepts any def: helper methods, constants and
storage can hide in it, which is the open-class hole no-reopen closes
for `struct ::X`. Its header needs `forall T` for a generic target and
a second word, `for`, that the rest of the language never uses there.

Today's census (src, before no-reopen stage 3):

* 33 `impl` header lines in 7 std files: traits 22, steppable 3,
  indexable 2, enumerable 2, json 2, toml 1, yaml 1.
* 9 of them are macro templates. traits.ri's 6 (lines 86-91 and
  188-195) expand over 4 and 6 integer types, 30 impls in all;
  json:200, toml:2446 and yaml:2711 sit in `serializable` macros;
  json:4179 is a plain impl.
* 24 are plain: 7 generic with `forall T` (Array, Set, Tuple,
  NamedTuple; traits.ri:269 is the splat `::Tuple(*T) forall T`),
  3 empty (`Steppable`), 0 specialisations.
* Outside src: 3 in samples/ris/kemal/router.ri; in test/cli, 37
  lines in 7 scripts (verbs_exercise 18, unified_module 11,
  mod_context 3, std_steppable_exercise 2, def_signature,
  samples_roundtrip and spec_blocks_run 1 each). About 10 of them are
  not fixture code but expected messages, comments or a surface grep
  (mod_context.sh:495 greps `impl Shape for Box` in `ris surface`
  output); those texts change with the messages below.
* `forall` is also a def bound (349 lines in src); it stays there.

## The form

```ris
extend Int32 with Steppable                 # nothing to write: one line

extend Float64 with Comparable, Hashable    # several, one body
  def <=>(other: self) -> Int32
    self < other ? -1 : (self == other ? 0 : 1)
  end

  def hash_key -> Int32
    hash
  end
end

extend Array(T) with Enumerable             # every T; no `forall`
  type Elem = T
end

extend User with Into(String)               # parameterised contract
  def into -> String
    name
  end
end

extend Tuple(*T) with Show                  # splat target
  def show -> String
    "tuple of #{size}"
  end
end
```

`extend` names the type first, as a reader looks for it: "extend Int32
with Steppable". The type parameters written in the target are bound
by it; no `forall` is needed or allowed.

A bound (`extend Box(T) with Show where T has Show`) is parse-only.
Today's compiler parses `impl Show for Box(T) forall T has Show` and
refuses it: "trait bounds on impl type parameters (`forall T has
...`) are not implemented yet" (top_level_visitor.cr:1276; probe:
`bin/ris build` on that impl, 2026-12-04). iyi SPEC 1749 records
conditional impls as not built. The extend form keeps that: `where T
has M` parses (several joined with commas) and is refused with the
message below, so `--fix` can rewrite an old header without losing
the bound. Where `Box(Int32)`'s Show would be checked, and how a
bounded extend counts for rule 10, is left to the draft that builds
bounds.

`extend`'s new header and the bodyless line (rule 2) are new grammar:
today's impl always needs `end` (parser.cr:4123). `with` and `where`
are contextual: they are keywords only in an extend header, so
`Colorize.with` and any method or variable named `with` keep working.

## Rules

1. `extend X with M1, M2, ...` gives the foreign type X each listed
   contract. Its body holds only answers: a def that answers an
   `expect def` of a listed module or of a module one of them expects,
   and `type Elem = T` (or `type M::Elem = T`) for a listed module.
   Default methods of M reach X as through `include`.
   No answer may cover what X already meets (Terms): a def for an
   `expect def` X meets, in its owner's body or through a module B X
   took at a site this one imports, is refused, naming that site.
   Answers to an `expect B` module are allowed only when B is listed
   on the same line: with B taken elsewhere, `extend X with A` holds
   only A's answers (rule 11 is the same case). A
   default of a listed M that collides with a method X has, or two
   listed modules' defaults of one name, are refused the same way.
   An extend thus only fills holes; it never replaces behaviour.
2. With no answer to write the declaration is one line with no body
   and no `end`. A body with nothing in it is refused, naming the
   one-line form.
3. Place (R-3): the declaration stands in the module of every listed
   M. X's owner never holds an extend of X: rule 4 sends it to
   `include`. A line listing modules of several compilation modules
   is refused: split it, one line per module.
4. Own type refused: X owned by the current module takes M with
   `include M` in its first declaration (SPEC 7.8 rule 2).
5. Target must be a type: `extend N with M`, N a module, is a blanket
   impl (II.7) and is refused. The safe form is one extend per
   concrete type (a bound, `where T has N`, is not built yet; see The
   form).
6. M must be a contract: a mixin (field or `include`) or a module
   expecting nothing is refused, as `impl` is today.
7. Generic: `extend Array(T) with M` covers every T; the target's
   parameters must all be fresh names. A splat parameter is written
   as declared (`Tuple(*T)`, `Proc(*T, R)`). `extend Array(Int32)
   with M`, or a target mixing a concrete argument and a parameter, is
   specialisation and refused (II.7).
8. Fresh means unbound: a target argument that names a type in scope
   is concrete, so rule 7 refuses it. If a type named T is visible,
   `extend Array(T) with M` is refused with a message that names
   renaming the parameter. This replaces II.7 decision 1 (binder
   required): the binder told a parameter from a type, so that adding
   a type T could not silently turn a generic impl into a specialised
   one. Here that case is a refusal, never a change of meaning, so the
   binder is not needed. The CHANGELOG entry records the reversal.
   The refusal depends on imports: an upstream module that adds a pub
   type T can break a downstream build that wrote `Array(T)`. The
   message names the rename, so the fix is one word.
9. Each answer is checked as an `include` answer is: every parameter
   and the result written (SPEC 7.8, R-1). A missing answer is the
   same "X ... has no `m`" message, naming `extend`.
10. One taking per pair: X taking M twice is refused, naming the
    first site. Under rule 3 every extend of X with M stands in M's
    module, so two extends of one pair meet in one module. An include
    of M is in X's owner, which the site imports (it names X); its
    `.rimod` record lists the include, so the check needs no source.
    Only imported first sites exist; no other can hold the pair.
11. `expect B` ordering: a contract A expecting B is taken after B;
    `extend X with B, A` meets it on one line.
12. `impl` and the `for` connective leave the language. `for` stays
    only in macro `{% for %}`. Bare `extend M` (Ruby's) is refused,
    naming `include M` or `extend X with M`.
13. `struct ::X` and every other foreign reopening stay banned
    (no-reopen); `extend` is the only way to touch another module's
    type, and it adds answers, never helpers or storage.
14. Two contracts, one name: sibling modules P (`extend X with B`)
    and Q (`extend X with A`), A and B both asking `m`, do not see
    each other, so neither site refuses. The program build does, as
    it does for impl today: the second answer (or default) of
    `X#m` is refused, naming the first site, with "rename one
    contract's method, or take one of them on a type wrapping X"
    (iyi SPEC II.6; top_level_visitor.cr:2095). Probe, 2026-12-04:
    lib/a and lib/b each `impl` a contract asking `m` for Int32;
    each builds alone, and `bin/ris build` of a main importing both
    refuses at lib/b.ri:8 with that message. The same holds when A's
    `m` is a default. This draft keeps that behaviour.

Rules 1-13 are local: X's declaration, each M's declaration and the
extend site with what it imports (R-1). Rule 14 is the one program
check, unchanged from today. The `.rimod` records each extend as it records an
impl today.

No cycle (IV.4): by rule 3 an extend site is M's module, and it names
X, so it imports X's owner. The extend uses that edge, M's module ->
X's owner, in its existing direction and adds none. The graph stays
acyclic, and X's declaration does not depend on the site.

## Macros

Lead decision: a `serializable` macro is called in the type's own body
and emits `include M` plus the answers there; rule 4 has no exemption.
json:200, toml:2446 and yaml:2711 become such `include` templates; of
the four non-traits impls only json:4179 stays an `extend`. A
`serializable` call in a later fragment of the type (not its first
declaration) is refused, naming the first declaration (no-reopen
rule 2). No src caller exists today, so only the macros change.

traits.ri's 6 integer templates stay as they are until no-reopen
stage 3 turns them into `include` in the integer types' owners.

## Messages

Each is a full sentence and names the safe form:

* `impl M for X`: "`impl` is gone; write `extend X with M`."
  (`ris check --fix` rewrites it; `forall T has N` becomes `where T
  has N`.)
* helper in body: "`extend Int32 with Steppable` may only answer
  Steppable, and `def foo` answers nothing; write `def foo(x: Int32)`
  in this module, taking Int32 as an argument."
* constant, field, `include`, macro def in body: the same sentence,
  naming the item.
* bound (The form): "Bounds on an extend's parameters (`where T has
  Show`) are not built yet; write one extend per concrete type."
* split (rule 3): "Show and Hashable live in different modules; write
  one `extend` line in each."
* one name (rule 14): "Int32#m answers A at lib/a.ri:8 and B again
  here; rename one contract's method, or take one on a type wrapping
  Int32."
* already met (rule 1): "Int32 already answers `<=>` at
  src/prelude.ri:120; drop it here."
* answer to an unlisted B: "`hash_key` answers Hashable, which this
  line does not list; write `extend X with Hashable, M`."
* default clash: "Show's default `label` and Int32's own `label` clash;
  answer it in Int32's owner or drop Show here."
* empty body: "There is nothing to answer; write `extend Int32 with
  Steppable` on one line."
* own type: "Point is this module's type; write `include Show` in
  Point's body."
* specialisation: "`extend Array(Int32) with M` specialises Array;
  write `extend Array(T) with M` for every T."
* shadowed parameter (rule 8): "T names a type here, so `Array(T)`
  specialises; rename the parameter, e.g. `extend Array(U) with M`."
* module target: "Enumerable is a module, not a type, so this is a
  blanket impl (II.7); write one extend per type."
* mixin: "Storage has fields or an `include`; only `include Storage`
  in a type's own body takes it."
* expects nothing: "Tagging expects nothing, so it is no contract;
  write `include Tagging` in the type's body."
* duplicate (rule 10): "Int32 already takes Show at std/show.ri:40;
  drop this one."
* order (rule 11): "Ord expects Comparable, which Int32 does not take
  yet; write `extend Int32 with Comparable, Ord`."
* bare `extend M`: "Ruby's `extend M` is not ris; write `include M` in
  the type's body or `extend X with M`."
* place: "`extend Int32 with Show` cannot stand here; write it in
  Show's module (std/show)."
* `forall` in header: "A target's parameters are bound by it; write
  `extend Array(T) with M`."

## Before and after

src/std/traits.ri:125-150, before:

```ris
impl Comparable for Float64
  def <=>(other: self) -> Int32
    self < other ? -1 : (self == other ? 0 : 1)
  end
end

impl Num for Float64
  def self.one -> self
    1.0
  end

  def add(other: self) -> self
    self + other
  end

  def mul(other: self) -> self
    self * other
  end
end

impl Hashable for Float64
  def hash_key -> Int32
    hash
  end
end
```

After, in traits.ri (Comparable, Num and Hashable all live there, so
rule 3 holds for one line):

```ris
extend Float64 with Comparable, Num, Hashable
  def <=>(other: self) -> Int32
    self < other ? -1 : (self == other ? 0 : 1)
  end

  def self.one -> self
    1.0
  end

  def add(other: self) -> self
    self + other
  end

  def mul(other: self) -> self
    self * other
  end

  def hash_key -> Int32
    hash
  end
end
```

This is the shape for a library. The core impls themselves are not
rewritten to it (see Migration): they wait for no-reopen stage 3,
which turns them straight into `include` in Float64's owner.

src/std/steppable.ri:178, before:

```ris
impl Steppable for Int32
end
```

After: `extend Int32 with Steppable`, one line.

src/std/json.ri:4179, before:

```ris
impl WritesJSON for String::Builder
  def json(indent: String | Int32 | Nil = nil, ascii_only: Bool = false,
           &: Std::Json::Writer -> Nil) -> Nil
    Std::Json::JSON.write(self, indent, ascii_only) { |j| yield j }
  end
end
```

After: the same body under `extend String::Builder with WritesJSON`.
WritesJSON is json's, String::Builder the prelude's: rule 3 holds in
json's module.

## Set

enumerable.ri:822 takes Enumerable for the prelude's `Set`; std/set.ri
adds the set algebra to the same type. For this draft that is settled
by rule 3: Set's owner is the prelude, and `extend Set(T) with
Enumerable` stands in Enumerable's module, as the impl does today.
std/set.ri's algebra is helpers on a foreign type, which no-reopen
already bans; it becomes functions or moves to Set's owner there, not
here.

## Migration

1. Parser accepts `extend X with M, ... [where T has N, ...]` beside
   `impl`, including the bodyless line; `where` is refused as today's
   `forall T has` is. ImplDef gains the module list
   and the bound; `include` already lowers to ImplDef
   (top_level_visitor.cr:387-405), so the multi-module refusal at
   parser.cr:4060-4074 goes. Checks 1-14 run on both spellings.
   `ris check --fix` rewrites `impl M for X [forall T [has N]]` to the
   new form, one line when the body is empty. Warn on `impl`.
2. Rewrite only what stays `extend`: json:4179, samples' 3 and the
   test/cli fixtures; turn the three `serializable` templates into
   in-body `include`. The 29 core impls (traits 22, steppable 3,
   indexable 2, enumerable 2) keep `impl` with the warning, so they
   are rewritten once, not twice.
3. no-reopen stage 3 (its own draft, with a prelude size and
   dependency audit: traits.ri:21-23 imports std/int, std/float,
   std/tuple; indexable.ri:42 std/random; steppable.ri:7
   std/iterator) decides where the core contracts live and turns the
   29 into `include` or `extend`. Then `impl` is refused.
4. SPEC 7.8 text, CHANGELOG entry naming this draft folder and the
   II.7 decision 1 reversal, UPSTREAM.md (offer the form to iyi),
   LEARN.md, editors/vim (`extend ... with ... where` in a
   declaration), no-reopen's draft (its `impl` hints and Ruby table
   say `extend X with M`). Gate: a test/cli case per rule and per
   message, through `ris build`, including a source-free `.rimod`
   round trip and `ris surface` printing `extend Box with Shape`.

## Survey

| language | retroactive conformance                          |
|----------|--------------------------------------------------|
| Swift    | `extension Int: Show { ... }`, type first        |
| Carbon   | `impl i32 as Show { ... }`, type first           |
| Koja     | `impl P for T`, plus `extend T` for inherent fns |
|          | (doc/reference/koja/LANGUAGE.md:910)             |
| Scala    | `with` joins traits: `class A extends B with C`  |
| Rust     | `impl Show for i32`, contract first              |
| Mojo/Roc | none: a type conforms only where it is declared  |
| Goose    | no traits                                        |

ris takes Swift's and Carbon's order (type first), Scala's `with` for
a list, Swift's `where` for a bound, and unlike Koja's `extend` admits
only contract answers, never inherent helpers (no-reopen rule 5: a
helper is a function).

## For a Ruby programmer

ris `extend X with M` is not Ruby's `extend M`. Ruby's `extend M` adds
M's methods to one object's singleton class; ris refuses it, as SPEC
7.8 does today. ris's `extend Int32 with Comparable` says, in another
module, that Int32 keeps Comparable's contract, and holds only the
methods that contract asks for and Int32 lacks.

| Ruby                               | ris                              |
|------------------------------------|----------------------------------|
| `class Integer; include Foo; end`  | `extend Int32 with Foo` in Foo's |
|                                    | module                           |
| `include Comparable` in own class  | same                             |
| reopen Integer for a helper        | a function taking Int32          |
| reopen to override a method        | refused (rule 1)                 |
| `obj.extend(M)`                    | refused; no per-object mixin     |

## Open

* A qualified `type M::Elem` in an extend of several modules that ask
  the same name: kept from SPEC 7.8 rule 7; no current src use.
* Message line numbers above (prelude.ri:120, show.ri:40) are
  illustrative; the gate pins the real texts.
* Bounded extends (`where`) parse but are refused until a draft
  builds conditional conformance (iyi SPEC 1749); it settles where
  `Box(Int32)`'s Show is checked and how duplicates count.
* Rule 14 stays a program check, as today: a library pair that
  clashes is found only by a program importing both.
