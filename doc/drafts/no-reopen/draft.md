# Draft: a type has one owner

Status: revised after EGM review 2, 2026-12-03. Draft only; no
implementation or SPEC change. The revised proposal needs review before
implementation or a SPEC change.
Companion: doc/drafts/unified-module/draft.md, especially rule 2.

## Terms

* Owner: the compilation module that declares a type, recorded in its
  export metadata. The prelude is one owner even though its source is
  split among src/ris/*.ri files. A file is not necessarily an owner.
* Reopening: a later class or struct declaration resolving to an existing
  type. Leading `::` selects a root name; it grants no ownership.
* Foreign type: a type whose owner differs from the current module.
* R-1 and R-3: the normative baseline for this proposal is Part I of
  doc/archive/iyi/SPEC.md: dependency export metadata only, and no open
  classes. doc/reference/iyi/source/SPEC.md is a reference snapshot
  (v0.19.1, copied 2026-10-25), not a second normative source. ris SPEC
  7.8 supplies the stricter placement rule for contract implementations.
* Contract: SPEC 7.8's module with requirements and no fields or include.
  Only a contract may be implemented for a foreign type, in its own
  module. A namespace function needs no such contract.

## Problem

SPEC 7.8 rule 2 puts `include` in the declaration that first declares a
type, in its own module. It refuses an include in `struct ::X` abroad.
That leaves the larger hole: a foreign reopening can add ordinary defs,
operators, constructors, constants and even storage without an include.
`std/json` gives Object `__json_write`; importing `std/colorize` includes
ObjectExtensions into Object. Every receiver silently gains behaviour.

The class/struct census has 41 root-qualified sites in 24 std files,
not 24 types. It excludes the four module sites inventoried below.
Macro templates count once, before expansion.
Some sites complete compiler-created types rather than reopen a type
whose first declaration is visible in source. The ownership rule must
cover those too: the first library to mention `::Float32` cannot claim it.

This breaks R-3 and defeats the purpose of 7.8 rule 2. A dependency's
published type must not acquire members because a consumer imports a
second library. Import order must not select replacements for methods.
An impl is a checked contract, not a spelling for arbitrary extensions.

## Rules

1. A class, struct or module declaration may add members only to the
   resolved declaration owned by its compilation module. Foreign
   declarations are refused in their entirety, even an
   empty body, a repeated signature or a body containing only constants.
   Check the resolved type identity and owner, not the spelling `::`.
   Aliases, qualified paths, macros and nested declarations obey this
   check after name resolution. A new local type uses a local name.
2. The owner may keep its implementation in several source fragments.
   This is not permission for a dependency to reopen it. Under 7.8,
   `include` still belongs in the first declaration. Core operations
   migrated below join that declaration or an owner-controlled fragment;
   storage and includes are consolidated into the first declaration.
3. Compiler-created numeric and tuple types have a designated prelude
   owner in metadata. No std module may take ownership by being loaded
   first. Newly library-owned types are declared under their module and
   imported explicitly; a compatibility alias does not transfer ownership.
4. Independent behaviour follows SPEC 7.8's contract and impl rules.
   This proposal adds no extension-method mechanism or lookup override.
5. A library-specific operation that would make the owner import its
   consumer becomes a free def or namespace function in that library.
   Pass the receiver as an argument. Keep private storage private.
6. No exemption for std and no global switch. SPEC 7.8 governs includes
   and impls, including existing legal std/traits and std/enumerable impls.

The owner check reads resolved declarations and the current module's
identity. It requires no dependency bodies (R-1). The prelude's owner
must survive artifact loading; a root path alone is insufficient proof.

### Refusal message

Use one template with resolved names and source locations:

"Cannot reopen {name} here; it belongs to {owner}. Move the declaration
into an owner fragment, or write a function in {current_module} taking
{name} as an argument. {contract_hint}"

The optional hint suggests `impl M for X` in M's module only when M meets
SPEC 7.8. Never suggest an impl for storage, a fieldful mixin, an include
or a module without requirements. An alias diagnostic names its target;
a foreign include or storage declaration uses the same refusal template.

## Migration inventory

Paths are relative to src/std; lines identify the reviewed snapshot.
Owner means an explicitly registered prelude source fragment, not a
prelude import of a std consumer. Prefer build membership and relocation
of core sections over rewriting methods. Moving a mixed file wholesale
would accidentally make its optional dependencies prelude dependencies.
The build manifest fixes ownership independently of import order and
records it in artifacts. Storage and includes still join the first
declaration. IyiBig is prelude-owned: src/ris/float.ri declares its body.

| Site | Destination | Reason when it cannot move unchanged |
|---|---|---|
| atomic:47,53 | Owner | |
| bit_array:13 | Module-owned pub BitArray | Whole storage declaration |
| bool:17 | Owner | |
| enum:34 | Owner | |
| file:488,2127 | Owner fragments | Defer File helper split |
| float:78,155,218,351 | Owner fragments | |
| float:517 | std/number function | Library RoundingMode |
| format:253 IyiBig | Owner fragment | Private limbs stay private |
| int:136,301,383,532,601 | Owner fragments | Move parsing helpers too |
| io:38 | Owner fragment | Defer Io helper split |
| named_tuple:9 | Owner fragment | Optional conversions stay functions |
| number:19 | Owner plus std/number function | round uses RoundingMode |
| number:74 | std/number function | Library RoundingMode |
| reference_storage:13 | Owner | Preserve private construction access |
| set:31 | Owner fragment | |
| static_array:13 | Owner; to_slice in std/slice | Slice is library-owned |
| symbol:7 | Owner fragment | |
| tuple:9,137 | Owner fragments | No homogeneous Indexable Elem |
| big:4040,4078,4116 | Big constructors and named functions | Optional Big |
| colorize:481 | Colorize.colorize | Optional styling; see API below |
| complex:285 | Complex functions | Optional Complex and trigonometry |
| format:1089 | Format.sprintf | Optional format parser |
| json:4165 | JSON member dispatch below | Union hook must be replaced |
| number_format:56,100 | NumberText functions | Presentation policy |
| random:571,623 | Random functions | Library source of randomness |
| regex:2316 | Regex functions or pattern methods | Library Regex types |
| unicode:4163 | Unicode functions | Optional segmentation tables |

These are 28 core-group sites in 16 files and 13 library-group sites in
9 files, with format shared: 41 sites in 24 files. "Core group" includes
BitArray and function-only float:517 and number:74. The earlier three
mixed sites were file:488, io:38 and number:19, not three mixed defs.
With File/Io helper refactors deferred, only number:19 has an immediate
owner/function split at that level. Individual optional conversions
still split as indicated in the table.

File and Io convenience helpers remain with their current owner methods
for this migration; move their required support into owner fragments,
including PipeReader/PipeWriter support if required. Do not import
std/file or std/io back into the prelude. If a dependency cannot move,
keep that site at warning stage until separately reviewed; do not turn
on refusal with an unresolved cycle. Namespace helper refactors are
later work, not a prerequisite API redesign in this proposal.

### Module declarations omitted from the class/struct census

* format:51, `module ::IyiFloatText`, reopens the prelude module at
  src/ris/float.ri:558 and is refused abroad. Keep formatted text in
  std/format under a local helper name; expose only required core digit
  operations from the owner, or relocate shared arithmetic there.
* env:386, `module ::ENV`, is intended as a root alias adapter. An alias
  cannot confer ownership: remove the adapter and use imported
  Std::Env::ENV. If resolution finds a distinct prelude ENV, it is still
  foreign and refused; neither interpretation permits the adapter.
* format:293 `::IyiFormat` and levenshtein:10 `::Levenshtein` introduce
  new root modules rather than reopen prelude modules. They are not
  foreign reopenings, but Rule 1 requires new library declarations to
  use local names. Declare them locally and import explicitly; retain
  an alias only if it resolves to that same library-owned identity.

### Colorize API and callers

For value: T, each overload returns Colorize::Object(T):

* `Colorize.colorize(value: T)`
* `Colorize.colorize(value: T, fore: Symbol)`
* `Colorize.colorize(value: T, fore: Colorize::Color)`
* `Colorize.colorize(value: T, fore: UInt8)` for a palette index
* `Colorize.colorize(value: T, r: UInt8, g: UInt8, b: UInt8)` for RGB

Construct the wrapper once, then apply its existing fore operation.
Keep current defaults and enablement behavior. Update executable ris
callers in Colorize.with (colorize.ri:131), test/cli/std_colorize_exercise.ri
and test/ris/std_small_tape.ri, plus examples in colorize.ri's comments.
The compiler's src/compiler/iyi/program.cr also calls `.colorize`, but
uses Crystal's library; it is outside this ris API migration.

### JSON member dispatch

json.ri:3810-3830 explicitly tests whether T is a union. Its union branch
calls the inherited hook; the non-union branches select enum handling or
`to_json`. At 4155-4175 the hook calls write_value with self narrowed to
the held member. Calling write_value again on the unchanged union would
recurse or fail. Removing only the hook is therefore not a replacement.

Propose a compiler operation, provisionally `dispatch_member(value)`,
whose block parameter receives the value typed as the held member, not
a type identity. Instantiate the block separately for each member. Lower
it to the existing union tag dispatch, with one typed branch per member;
JSON calls write_value on the narrowed block argument. Each branch uses
normal overload selection, including enum, collection and ToJSON paths.
There is no type-name expansion, name lookup in JSON's lexical scope,
Object method, new public member or implicit serialization fallback.
An unsupported member produces the same diagnostic as that member alone.

This is proposed syntax, not an available API. Its typing contract must
carry member identities and callable signatures through export metadata,
including inaccessible names, without granting source-level access to
private declarations or reading dependency bodies (R-1). Calls use the
normal exported generic calling convention; do not obtain specialization
by inspecting a dependency's source. Private caller types keep their
identity at the call boundary. If the existing artifact format lacks the
required metadata, add it as part of this mechanism before removing the
hook. R-3 holds because this operation adds no members to foreign types.

The expression's result type is the normal union of the separately typed
block results; a NoReturn branch contributes no returning value. Evaluate
the input once and execute only the held member's branch. A nilable union
includes a Nil branch and invokes the block with nil; it does not skip it.
Flatten nested unions and deduplicate member identities before typing.
For non-union T, instantiate and execute the block once with T. These are
proposed semantics, not behavior supplied by the existing block machinery.

### Existing facilities and compiler feasibility

There is no universal prelude `tap` or `then` method to use as this
receiver-generic entry point. `case`/`is_a?` branches require member names;
JSON cannot name every private or unimported caller type. Macro
`T.union_types` splices go through source name lookup, rather than carry
opaque resolved identities across the R-1 metadata boundary. None of
these supplies the proposed operation under the ownership and R-1 rules.

Union method dispatch already narrows self per member. In
`src/compiler/iyi/semantic/call.cr:243`, `lookup_matches_in(UnionType)`
recurses into each member. At :793-800, `instantiate` keeps one call-site
block and iterates the matches; :830-838 selects each match's instantiated
self/owner, and :917-922 sets the method visitor's scope to that self.
At runtime, `src/compiler/iyi/codegen/call.cr:452-490` tests type IDs,
selects a target and sets the receiver type to that target's owner.
Narrowing the method receiver is already implemented, not new work.

That path does NOT instantiate the block once per member as it stands.
`src/compiler/iyi/semantic/main_visitor.cr:1207-1230` takes `call.block`,
adds each yield to its shared binder and visits that block only once.
`src/compiler/iyi/semantic/bindings.cr:904-915` gathers all those yields
and merges their argument types. Thus an owner method yielding narrowed
self can still give its one block a union parameter. The separate method
instances do not imply separate block instances. Capturing a callback is
not evidence of a solution either: `semantic/call.cr:1595-1602` reuses
`block.fun_literal` (same compiler path prefix as above).

Feasibility remains open: option 2 needs separate block AST/type state per
member and a defined merge of captures, assignments, results and control
flow. Reusing the existing receiver dispatch alone is insufficient. A
prototype must prove that two member-specific overloads inside the block
are selected independently, rather than seeing the merged union, and
that source-free artifact calls preserve this behavior. This inspection
establishes the limitation, not that such a compiler change is impossible.

### Open question

Which minimal member-dispatch facility should replace the JSON hook?

1. A resolved-type macro branch facility: enumerate union members as
   opaque compiler type references, then emit narrowed branches calling
   write_value. Cost: extend macro/type-reference and artifact handling;
   avoid the failed name interpolation described at json.ri:4161-4169.
2. A compiler `dispatch_member` block as above. Reuse receiver tag
   dispatch, but add independent block typing per member and metadata
   support. That typing is required new work, not an existing facility.
3. An owner-side generic dispatch hook in the prelude taking a callback.
   It already gets narrowed self through ordinary union method dispatch;
   no new receiver narrowing is needed. Its decisive risk is the shared
   block typed for all members, which can see their union. It also adds a
   permanent universal method and callback/artifact obligations. Merely
   writing `yield self` does not solve independent block instantiation.

Keep 2 as the preferred direction, conditional on the prototype above.
It states the missing typing operation directly without adding a
universal prelude method. Option 1 remains possible if opaque references
can cross artifacts; that is unproven. Option 3 can be reconsidered if a
callback design proves independent typing within R-1. No JSON-specific
intrinsic or prelude dependency on std/json is proposed. The choice is
reopened on feasibility, not settled by existing union dispatch; JSON
migration stays gated on a reviewed, proven replacement.

## Staged rollout and verification

1. Add owner identities and declaration checks in warning-only mode,
   including modules and source-free artifacts. Freeze owner fragment
   build membership. Existing code remains buildable while inventoried.
2. Migrate library sites and their callers together as explicit API
   breaks. Prove JSON member dispatch before removing its Object hook.
   Remove Colorize's include after its function API and callers work.
3. Register/relocate core owner fragments and consolidate storage and
   includes. Resolve module adapters and all warnings, then enable hard
   refusal. Each stage may span multiple commits; no single-commit move.

Tests for implementation must cover aliases, macros, nested paths,
constants, empty bodies, storage, module reopenings and artifacts without
source. In particular, prove Colorize::Object resolves to its nested
wrapper, never root ::Object, and test alias-to-root rejection separately.
Positive cases cover owner fragments, explicit functions and legal impls.
JSON tests cover both active arms of Int32 | String, enum and collection
members, ToJSON, private caller types, imported types not imported by
JSON, unsupported members and source-free artifact roundtrips. Compare
each supported member's output to serialization outside a union.

Run full ris check and artifact gates at each rollout stage. A future
SPEC change needs reviewed draft, CHANGELOG and UPSTREAM.md entry (this
is an iyi R-3 fix). This revision changes only the draft; no runtime or
tape lifetime rule changes and no benchmark step is requested.

## For a Ruby programmer

Ruby permits `class ::String` anywhere. ris lets the owner define String
and lets another library accept a String. Importing that library does
not patch String for the rest of the program.

| Ruby habit | ris form |
|---|---|
| Reopen Integer for a core operation | Change its owning declaration |
| Reopen String for JSON | Explicit JSON API; union dispatch needs work |
| Include coloring into Object | `Colorize.colorize(value, :red)` |
| Add a real foreign-type contract | `impl M for X` in M's module |
| Give your own type a mixin | `include M` in its first declaration |

A leading `::` still means the root namespace. It never means permission
to change someone else's type.
