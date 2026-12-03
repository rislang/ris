# Draft: one module system

Status: revised after EGM review 1 (consolidated_review_report.md) and
user decisions (2026-12-03): `trait` is replaced by one `module`; a
required method is `expect def`; a type takes a module with `include`
in its own body; `impl` is kept for types of other modules only; a
module needs no kind marker.

## Terms

* R-1 (iyi SPEC Part I): a module is compiled against its
  dependencies' declarations (the `.rimod` metadata), never their
  bodies. Every check here reads one declaration and one use site.
* R-3 (iyi SPEC Part I): no open classes. A type gains behaviour only
  in its own module or in the module that defines the behaviour.
* II.7, II.8 (iyi SPEC Part II): blanket impls are refused; a trait
  is a module type plus five refusals (table below).
* 7.7 (SPEC.md): the signature form `name: T`, `-> R`; old forms are
  refused naming the new one, and `ris check --fix` rewrites them.

## Problem

ris has two mechanisms for two jobs: namespaces (file module, Crystal
`module X` with `def self.x`) and shared behaviour (Crystal `module` +
`include`, and iyi `trait` + `impl`: 25 traits, 159 impls). iyi II.8
found that a trait is a module plus refusals; the keyword only marks
which modules get them. A Ruby programmer reads `trait` as a second
kind of module. This draft keeps one `module` and iyi's compile rules,
in forms a Ruby programmer reads at sight (Sorbet's `interface!` and
RBS `interface` reached the same shape: a module, `include`, a checked
required method).

## The words

| job                              | form                              |
|----------------------------------|-----------------------------------|
| file name                        | `module std/tls` (first line)     |
| namespace                        | `module Tape` + `def self.x`      |
| shared methods and fields        | `module Storage` + `include`      |
| methods a type must write        | `expect def quack -> String`      |
| own type takes a module          | `include Duck` in its body        |
| type of another module takes one | `impl Hashable for Int16`         |
| a module asks for another        | `expect Comparable` in its body   |
| bound                            | `where T has Duck`                |

`trait` and `abstract def` are removed (`abstract class` stays: no
`new`). Every module may be included and used as a value type. A
module is a contract, which `has` bounds and `impl` gives, only when
its body has an `expect def`, `expect B` or `type Elem` and no
instance field and no `include`; any other module is a mixin or a
namespace, taken only by `include` (decision 2026-12-03, SPEC 7.8).

## Example

```ris
module std/traits

pub module Comparable
  expect def <=>(other: self) -> Int32
  def <(other: self) -> Bool
    (self <=> other) < 0
  end
end

pub module Num
  expect Comparable
  expect def self.zero -> self
  expect def add(other: self) -> self
end

impl Comparable for Int16       # Int16 is the prelude's
  def <=>(other: Int16) -> Int32 ... end
end
```

```ris
pub struct TlsError             # std/tls
  include Error
  @text: String
  def message -> String
    formatted_message
  end
end

module RisTlsConnectionState    # a mixin with fields and a demand
  include RisCertificateStore::Storage
  @ocsp_store: RisOcspStore
  expect def server_side? -> Bool
end

pub class TlsClient < TlsConnection
  include RisTlsConnectionState
  def server_side? -> Bool
    false
  end
end

def max -> Elem where Elem has Comparable
```

## Rules

1. `include M` in a type's body: the type gets M's instance methods
   and fields (as Ruby) and must answer every `expect def` of M and
   of the modules M `expect`s. Checked at that body: M's declaration and
   the type's own (R-1).
2. `include` stands only in the declaration that first declares the
   type, in its own module. `struct ::Int32` in another module still
   reopens the prelude's Int32 today (24 std files do it; review 2,
   Blocker 1), so `include` there is refused, naming `impl M for
   Int32` in M's module.
3. `impl M for X` is legal only where X is not the module's own type,
   in M's module or X's (R-3). For an own type it is refused, naming
   `include M` in X's body. M must be a contract: no fields and no
   `include`. This implies the include-chain field check and the
   third-module include check (review 2, Blocker 2); neither needs
   a separate check, since any `include` makes M a mixin.
4. An `expect def` is answered by a method of the type, its
   superclass or an included module, with every parameter and the
   result written (no inference: R-1 needs no body). Default methods
   of M reach the type through `include` or `impl` alike.
5. `expect B` in module A's body (user decision 2026-12-03, replacing
   a header `module A has B`): whoever takes A must take B as well,
   by its own `include B` or an `impl B` legal under rule 3, written before A in
   the same body or module (iyi's dependency order); A gives nothing
   of B (iyi "a requirement, not an inclusion").
6. A generic type includes for all its parameters: `class Box(T)`
   with `include Show` is iyi's `impl Show for Box(T) forall T`.
   Specialisation (`Show` only for `Box(Int32)`) stays refused, as
   II.7 refuses it today.
7. Associated types: `type Elem = T` in the body answers every
   included module asking `Elem`. Two modules asking one name with
   different answers: write it qualified, `type Iterator::Elem = T`.
   iyi's later comparison pass at the type stays as it is today.
8. `abstract class`: an `expect def` there is answered by each
   concrete subclass, as `abstract def` is today.

Where checks run: rules 1-3 and 5 are local (a declaration and one
site). Today's AbstractDefChecker is a whole-program pass, and so is
iyi's later pass for generic and associated-type contracts; this
draft keeps both as they are and names them as the existing R-1
exceptions, to be made local in a later proposal. Rule 4 is stricter
than today (a written signature is required); `--fix` cannot add one,
so each such def is listed by the check.

## iyi II.8 refusals, kept or changed

* `include M` (iyi refused it for a trait): allowed. Rule 2 puts it
  only in the type's own body, which is the place R-3 allows.
* `extend M`: refused. No uses; a class-level mixin has no R-3 place.
* `import m::M::*`, `import m::M::{x}`: refused when M has instance
  defs; its methods resolve from the receiver (iyi II.3).
* `impl M for X`, M with fields: refused (rule 3).
* `impl M for N`, N a module: refused, a blanket impl (II.7) or an
  include by another road.

`import m::{M}` (selecting the module itself) stays legal, as in iyi.
II.8's `impl SomeModule for X` refusal stays for a module that is
not a contract: if it expects nothing and has no fields or `include`,
give it an `expect def`; with fields or an `include`, only `include`
in a type's own body works.

Messages, each naming the safe form:

* `trait X` -> "a trait is written `module X`"
* `abstract def` -> "a required method is written `expect def`"
* `impl M for Own` -> "write `include M` in Own's body"
* missing method -> "Mallard includes Duck but has no `quack`: Duck
  expects `def quack -> String`"

## For a Ruby programmer

| Ruby                          | ris                                  |
|-------------------------------|--------------------------------------|
| `module Foo; def self.x`      | same                                 |
| `include Storage` (mixin)     | same                                 |
| `include Comparable` + `<=>`  | same; `expect def <=>` is checked    |
| duck typing at run time       | `where T has Comparable` at compile  |
| reopen `class Integer`        | `impl M for Int32` in M's module     |

## Migration (one commit, roundtrip gates green)

* `trait X` -> `module X`, `trait A has B` -> `module A` + `expect B`
  (17 lines in src).
* `abstract def` -> `expect def` (36 in src).
* own-type `impl M for X` -> `include M` + the block's defs moved into
  X's body, by `ris check --fix` (of 132 impl lines in src); foreign-type impls
  stay (29 for builtins and others).
* Compiler: TraitDef parses as a module; TraitType becomes the
  module type with rules 1-8, including definition typing's witness
  synthesis (definition_typing.cr), which today keys on TraitType.
  `.rimod` records per module: `expect def`s, default methods,
  instance fields, the include chain, `has` list, associated types.
  SPEC: a chapter 7 clause; CHANGELOG; UPSTREAM.md
  offers the form to iyi; LEARN.md; editors/vim (`expect`).
* Gate: test/cli case per rule and per refusal, run by `ris build`.

## Decided

* `--fix` moves an own-type impl's defs, with their comments, to the
  end of the type's first declaration, in the block's order.
