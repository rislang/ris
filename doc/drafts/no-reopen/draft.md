# Draft: a type has one owner

Status: user decision recorded 2026-12-03. Stage 1 is authorized:
warning-only owner checks and reasoned `@[Reopen("reason")]` marks.
No SPEC change yet. JSON's and Colorize's Object extensions stay marked;
`dispatch_member` is deferred to a separate, later proposal.
Companion: doc/drafts/unified-module/draft.md, especially rule 2.

## Terms

* Owner: the compilation module that declares a type, recorded in its
  export metadata. The prelude is one owner even though its source is
  split among src/ris/*.ri files. A file is not necessarily an owner.
* Reopening: a later class, struct or module declaration resolving to an
  existing type. Leading `::` selects a root name; it grants no ownership.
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
6. A local `@[Reopen("reason")]` mark permits a foreign reopening. It
   requires one nonblank reason string and is listed by `ris unsafe`.
   JSON's and Colorize's `class ::Object` extensions stay under this mark.
   All other unmarked foreign reopenings remain subject to refusal.
   No exemption for std and no global switch. SPEC 7.8 governs includes
   and impls, including existing legal std/traits and std/enumerable impls.

The owner check reads resolved declarations and the current module's
identity. It requires no dependency bodies (R-1). The prelude's owner
must survive artifact loading; a root path alone is insufficient proof.

### Refusal message

Use one template with resolved names and source locations:

"Cannot reopen {name} here; it belongs to {owner}. Move the declaration
into an owner fragment, or write a function in {current_module} taking
{name} as an argument. {contract_hint}"

The optional hint suggests `extend X with M` in M's module only when M meets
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
| colorize:481 | Keep marked Object extension | User decision 2026-12-03 |
| complex:285 | Complex functions | Optional Complex and trigonometry |
| format:1089 | Format.sprintf | Optional format parser |
| json:4165 | Keep marked Object extension | User decision 2026-12-03 |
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

### Colorize API and callers (deferred alternative)

The Object extension stays. A later API proposal could replace it.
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

### JSON member dispatch (later proposal)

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

### Decided: Object extensions stay

User decision, 2026-12-03: keep JSON's and Colorize's `class ::Object`
extensions. Each declaration carries `@[Reopen("reason")]`, with its
library-specific reason visible in `ris unsafe`. The refusal continues
to apply to all other unmarked foreign reopenings.

`dispatch_member` and the alternatives above are later proposal material.
They are not prerequisites for this rollout. No JSON or Colorize API or
caller migration is part of this decision.

## Staged rollout and verification

1. Add owner identities and declaration checks in warning-only mode,
   including modules. Accept and validate reasoned Reopen marks, list
   them in `ris unsafe`, and mark JSON and Colorize. Existing code stays
   buildable while inventoried. Do not enable refusal or change SPEC.
   Source-free artifact ownership and fixed owner-fragment build
   membership must be verified before the hard-refusal stage.
2. Migrate library sites and their callers together as explicit API
   breaks, except the decided marked JSON and Colorize extensions.
   Their existing APIs stay; member dispatch is a separate later proposal.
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
is an iyi R-3 fix). Stage 1 changes no SPEC or tape lifetime rule;
no benchmark step is requested.

### Stage 1 execution contract

Modify these existing files; create only the named CLI test:

* src/compiler/iyi/semantic/top_level_visitor.cr
* src/compiler/iyi/types.cr, only if the identity map needs type support
* src/compiler/iyi/program.cr
* src/compiler/iyi/command/unsafe.cr and the two compiler entry help texts
* src/std/json.ri and src/std/colorize.ri
* test/ris/check.sh
* UPSTREAM.md
* Create test/cli/reopen_owner.sh, with fixtures generated in its temp dir

Program keeps an identity-keyed Type-to-owner map. Owners are compilation
module identities, never a type's spelling. Use the existing module/file
mapping, including artifact declaration metadata, to map a source location
to its compilation module. Files without a module header are their own
compilation units; prelude files share the designated prelude identity.
Record a new type's current unit at its first semantic declaration.
For an existing type missing from the map, use its original declaration
metadata; compiler-created types without declarations belong to prelude.
Normalize artifact module identities through the existing loaded-module
mapping, rather than comparing absolute paths from different machines.
Source-free declarations must receive the same warnings as source ones.
Do not silently treat an artifact's replay file as its owning module.
Fixed fragment membership and its persisted artifact representation stay
stage 3 work; stage 1 does not authorize ownership reassignment.

In ClassDef and ModuleDef visitors, compare the current unit with the
resolved Type after remove_alias and before visiting the declaration body.
Compiler-generated module-header wrappers are unit declarations, not
foreign reopenings. For macro output use the expansion writer's current
compilation unit, consistently with original_filename; macro author
reachability does not confer ownership. A resolved alias uses its target.
Preserve the resolved prefix rather than creating a shadow namespace.
Bypass the early iyi_check_not_reopening refusal only for these two AST
kinds so the post-resolution warning can run; retain other declarations'
existing checks. Test the formerly refused qualified-path case explicitly.

Register Reopen as a builtin annotation in Program. On each declaration,
require exactly one nonblank StringLiteral argument and no named args.
Invalid marks are errors even during warning-only rollout. Permit the
mark only on class, struct or module declarations; a local declaration
may carry it but receives no exemption beyond that declaration. A valid
mark suppresses only that declaration's foreign-owner warning, never
checks on nested declarations. It cannot bypass SPEC 7.8 include checks.
Emit a warning using the refusal template for each unmarked foreign
declaration, once per source/expansion declaration in a compilation.
Warnings retain successful exit status and do not remove declaration
contents. There is no flag that enables hard refusal in stage 1.

List Reopen and its literal reason in unsafe_marks and unsafe help using
the existing parsed-source scanner. Like other marks, a malformed mark
can appear in that syntax listing; compiler validation is authoritative.
Mark only JSON's and Colorize's root Object declarations with distinct
library reasons; preserve their APIs and callers.

The new CLI gate runs through the existing build command and is called
from test/ris/check.sh. Assert successful compilation plus warnings for
foreign classes, structs, modules, aliases, qualified and nested paths,
empty bodies, constants and storage, including macro-generated forms.
Assert no warning for owner declarations or a marked declaration, and
that a mark does not suppress an unmarked nested foreign declaration.
Check invalid arity, named args, nonliteral and blank reasons, invalid
def placement, unsafe listing and the two library reasons. Check that
Colorize::Object resolves to its wrapper and an alias to root Object
warns. Exercise source-free artifact declarations with source removed;
owner identity must survive that available metadata path. A metadata
gap is a reported stage 1 failure, not a reason to suppress warnings.
Keep existing JSON union serialization and Colorize tests green.
The dispatch_member-specific matrix belongs to its later proposal.
Run the new gate, relevant compiler tests and full ris check before
reporting stage 1 complete; hard refusal and migrations remain later.

## For a Ruby programmer

Ruby permits `class ::String` anywhere. The proposed ris rule puts String
members with their owner, with local reasoned marks for exceptions.
Stage 1 only warns: an unmarked imported library can still patch String
until the later hard-refusal stage. JSON and Colorize stay marked.

| Ruby habit | ris form |
|---|---|
| Reopen Integer for a core operation | Change its owning declaration |
| Reopen Object for JSON | Local `@[Reopen("JSON union dispatch")]` |
| Include coloring into Object | Local `@[Reopen("Colorize API")]` |
| Add a real foreign-type contract | `extend X with M` in M's module |
| Give your own type a mixin | `include M` in its first declaration |

A leading `::` still means the root namespace. It never means permission
to change someone else's type.
