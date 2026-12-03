# EGM review 1: no-reopen draft (2026-12-03)

Reviewers: design, codebase details, zoom-out.

## Blockers

1. JSON: `JSON.write_value` calls `__json_write` only for a union
   (json.ri:3818-3826); the hook exists so a union value dispatches on
   the member it holds (issue #135; json.ri:4161-4169). Replacing it
   with `JSON.write_value(v, b)` recurses or fails. The draft needs a
   real member dispatch (compiler intrinsic, owner-side hook in the
   prelude, or similar) before "every site has a replacement" holds.
2. Migration is not one commit (41+ sites, caller breaks). Stage it:
   (1) owner check, warn only; (2) library sites (API break);
   (3) core sites, then the refusal on.

## Major

3. Module reopenings are missed: format.ri:51 `module ::IyiFloatText`
   reopens the prelude's (src/ris/float.ri:558). Widen Rule 1 to
   modules, or say why they are exempt.
4. Simpler path for core sites: make std/int, std/float etc. owner
   fragments of the prelude (build membership), so most moves are a
   file relocation, not code edits.
5. Colorize: list callers of `.colorize`; spell out all five
   overloads of the function form (RGB vs palette UInt8).
6. Rule 1 aliases: add a test that `Colorize::Object` resolves to the
   nested type, not `::Object`.
7. Too much detail: one table (site, destination, reason only when it
   cannot move); method lists go to commit messages.
8. "Compatibility break" understates JSON; the Ruby table must not
   suggest a drop-in.

## Minor

9. Classify `module ::ENV` (env.ri:386), new root modules
   `::IyiFormat`, `::Levenshtein`: allowed or not; fix the "41
   root-qualified" wording.
10. One refusal template, not per-file wording.
11. File/Io helper splits are refactors: defer them.
12. Rules 4 and 6 restate SPEC 7.8: refer to it.
13. Name one normative R-3 source; clarify the "three mixed sites"
    count; confirm IyiBig's owner is the prelude.

# EGM review 2 (2026-12-03)

All 13 review-1 items answered; no regressions.

## Major

1. Per-member dispatch with narrowed `self` already exists for any
   method call on a union (json.ri:4156-4158). What is missing is a
   receiver-generic method every member has, not foreign-added.
   Option 3's "plus the same member narrowing" is wrong: rewrite the
   option comparison on that basis.
2. Say why existing facilities fail: no universal prelude method
   (`tap`, `then`); `case`/`is_a?` needs member names; macro
   `T.union_types` splices go through name lookup (R-1). Option 3's
   decisive risk: one block typed for all members may see the union.

## Minor

3. `dispatch_member`: result type, nilable and nested unions, non-union
   `T`.
4. The block parameter is the value typed as the member; the block is
   instantiated once per member.

Recommendation: keep option 2; add a feasibility note citing the
compiler path for union method dispatch and whether it can type a
block once per member.

# EGM review 3: stage 1 decision (2026-12-03)

Reviewer: hobune. Stages 5-9 ran uninterrupted. The staged rollout is
reviewed against the implementation-readiness standard; the remainder
is reviewed against the feature-specification standard. This review
honours the explicit decision to keep the two marked Object extensions.
It does not reopen that decision or gate stage 1 on dispatch_member.

## Stage 5: initial strategic review

The ownership check belongs at resolved declarations, with one prelude
owner and local exceptions. The warning-first rollout separates finding
foreign declarations from breaking existing programs. Reusing the
class/module declaration visitors and the parsed-source unsafe scanner
keeps this within existing compiler boundaries.

Inventive catalyst: No false compromise detected. Keeping the two
reasoned exceptions is an explicit product decision, not an unexplored
technical limitation requiring a new dispatch mechanism in stage 1.

## Stage 6: comprehension

### What this proposes

A type belongs to its compilation module. Another module eventually
cannot reopen it without a local Reopen reason; the first stage only
warns, validates reasons and lists exceptions. JSON and Colorize keep
their Object methods, and union member dispatch is separate later work.

### How the existing system works, per this document

Existing foreign declarations can add methods or storage despite the
stricter placement rules for includes. The prelude owns core types,
including compiler-created types. JSON relies on its inherited Object
hook to dispatch a union to its held member; removing that hook alone
does not preserve the current API.

Nit: the final Ruby table still presents the deferred JSON and Colorize
alternatives as the ris forms. Label those rows as later alternatives,
or show the decided reasoned marks, to match the status and decision.

## Stage 7: design, structure, style and codebase details

No architectural Blocker for stage 1. The source inspection confirms
that ClassDef and ModuleDef resolve existing identities and remove
aliases before traversing their bodies. Reopen is proposed behaviour,
not an existing scanner feature: unsafe_marks currently lists Ffi,
TapeUnsafe, PointerUnsafe and TaskClosureUnsafe annotations.

Major 1: the detailed rollout lacks an exact change boundary. Add a
stage 1 Create/Modify list for compiler code, annotation declaration,
JSON/Colorize marks, unsafe help and tests, with exact paths. Identify
the artifact reader/writer if metadata changes now; otherwise explicitly
defer those files and the source-free gate to stage 3. This is required
by the implementation-readiness standard, rather than a request for
all migration details before stage 1.

Major 2: the owner identity representation and stage 1 fallback remain
design choices. Specify how the visitor determines the current module,
how compiler-created types receive the prelude owner, and how source
without a module header is classified. Distinguish an authoritative
owner from provisional location-based inference and state behaviour
for loaded artifacts lacking metadata. Program already tracks unit
files and import reach; reuse those facts without treating namespaces
or first locations as sufficient artifact ownership evidence. Macro
locations also distinguish writer and author; say which owns a newly
declared type and which module is reopening an existing type.

Major 3: specify the stage 1 annotation and warning contract. State
whether invalid arity, a named argument, a nonliteral/blank reason or
an annotation on a def/new local declaration is an error. State whether
a valid mark suppresses the warning at that declaration only, and how
warnings are emitted/deduplicated for macro expansions and imported
declarations. Add concrete tests for each chosen outcome and assert
that an unmarked foreign declaration remains buildable with a warning.
The existing scanner reads syntax without type checking, so its listing
of malformed annotations must be distinguished from compiler validation.

Nit: distinguish present-stage checks from later JSON equivalence and
artifact tests in the common test paragraph. The preserved API needs
regression coverage; a new per-member dispatch test matrix belongs to
the later proposal that changes that mechanism.

## Stage 8: intermediate strategic review

The three Majors are bounded readiness gaps. They do not require a
new extension API, broad library migration or an early hard refusal.
Answer them in the draft before implementation. Keeping the warning
stage and postponing optional API redesign remains the simplest path.

## Stage 9: implementation readiness and disposition

Disposition: no Blockers; three Majors must be answered before coding.
The authorized stage 1 scope is clear, but its detailed execution
contract is incomplete. Later migration stages remain feature-level
scope and need their own executable boundaries before implementation.

Read verification: read the complete draft, prior consolidated report,
AGENTS.md and CONTRIBUTING.md; all eight requested persona files; and
the zoom-out, feature-specification and implementation-readiness
standards. Read the relevant declaration, type metadata, module/import
identity and unsafe-scanner sections in top_level_visitor.cr, types.cr,
program.cr and command/unsafe.cr. No compiler behaviour was probed or
claimed as tested, and no code or SPEC was changed by this review.

## Stage 1 readiness resolution

The draft now contains a stage 1 execution contract answering Majors
1-3: exact file boundary, identity map and metadata policy, resolved
visitor checks, annotation validation, warning/suppression semantics,
unsafe listing and concrete CLI assertions. It also labels deferred
dispatch tests and corrects the Ruby table. The same stages 5-9 were
rechecked against those additions: no remaining stage 1 Blockers or
Majors. Source-free identity is an explicit test requirement, not a
claim of already verified behaviour. The implementation must report a
metadata gap rather than silently suppressing those warnings.
