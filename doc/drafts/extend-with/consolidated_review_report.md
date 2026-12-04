# EGM review 1: extend-with draft (2026-12-04)

Reviewers: design, codebase details, zoom-out. Lead decisions on the
draft's Open items: `serializable` macros are called in the type's
body and emit `include` plus answers (no exemption); in `with A, B`
each module meets the place rule on its own.

## Blockers

1. Open-class hole (rule 1, L74-78): `extend X with A` may answer an
   `expect def` X already answers (in X's owner, or of a module B X
   took). Refuse an answer for any expectation X already meets, and
   answers to B unless B is on the same line: "X already answers `m`
   at file:line; drop it here". Same for a default colliding with a
   method X has, or two listed modules' defaults.
2. Prelude move blocked: traits.ri:21-23 imports std/int, std/float,
   std/tuple (Hashable/Num answers live there, II.8 note at 5-13);
   indexable.ri:42 imports std/random; steppable.ri:7 std/iterator.
   Take the prelude move out of this draft: it belongs to no-reopen
   stage 3 with a prelude size and dependency audit (zoom-out Major 2).
3. Bounded conformance lost: the parser takes `impl Show for Box(T)
   forall T has Show` (parser.cr:4091-4109). Give the form, e.g.
   `extend Box(T) with Show where T has Show`, and its --fix rewrite.

## Major

4. Dropping `forall` reverses II.7 decision 1 (binder required): say
   what happens when a type named T is in scope (refuse; message names
   renaming the parameter).
5. Migration churn: do not rewrite the 29 core impls to `extend` and
   then to `include`; step 2 rewrites only what stays `extend`.
6. Macro count: with the macro decision only json:4179 stays `extend`;
   json:200, toml:2446, yaml:2711 become `include` in the type's first
   declaration; a macro in a later fragment is refused naming it.
7. Parameterised contracts: `impl Into(String) for User`
   (parser.cr:4019, 4037-4051) -> `extend User with Into(String)`.
8. Splat targets: traits.ri:269 `::Tuple(*T) forall T`.
9. Set ownership: enumerable.ri:822 calls Set the prelude's, std/set.ri
   has the algebra; settle it.
10. Missing messages: "expects nothing", duplicate (rule 9), order
    (rule 10), bare `extend M` (point to `include` or `extend X with
    M`), generic shadowing; module target needs a safe form
    (`where T has N`, or each concrete type).
11. test/cli count: 26 `impl X for` lines in 7 .sh files, some are
    expected messages; recount.
12. Float64 example drops `include Num` and its answers.

## Minor

13. One-line form without `end` is new grammar (parser.cr:4123).
14. `include` already lowers to ImplDef (top_level_visitor.cr:387-405);
    the multi-module refusal (parser.cr:4060-4074) must go.
15. `with` reserved? `Colorize.with` exists; say it is contextual.
16. Update no-reopen's `impl` hints and Ruby table.
17. State the IV.4 cycle argument; rule 9's first site comes from
    `.rimod` records. Show one full answer in the "after" examples.
18. Macro counts: 4 and 6 integer types, 30 impls (traits.ri:86-91,
    188-195). Messages are full sentences ("cannot write ... here").

# EGM review 2 (2026-12-04)

Review-1 items answered; not ready: new holes.

## Blockers

1. Rules 3 and 4 contradict: rule 4 refuses an extend of the site's
   own type, so rule 3's "X's owner" branch and mixed lines are dead.
   Drop X's owner from rule 3 (only M's module); a mixed line is
   "split it"; restate IV.4: the extend makes the edge M's module ->
   X's owner in the existing direction.
2. "Already met" is not local: P has `extend X with B`, Q has
   `extend X with A`, A and B both expect `m`; neither sees the other.
   IV.4 proves one (M, X) pair unique, not that two contracts sharing
   a method name on one type cannot clash. Check what `impl` does today
   for the same case (two traits, one method name, sibling modules)
   and either keep that behaviour, stated, or add a rule (e.g. a call
   names the contract when two answer `m`); restrict "already meets"
   to what the site's imports see. Same for defaults.

## Major

3. Bounded conformance: iyi SPEC 1749 records conditional impls "Not
   built". Check whether the compiler builds them today; if not, mark
   `where` on extend parse-only and refused with a message, else state
   where `Box(Int32)`'s Show is checked, the refusal, and duplicates.
4. Rule 10 cross-module lookup: only imported first sites exist under
   IV.4; an include-vs-extend clash is caught from X's owner's record.

## Minor

5. Rule 8 shadowing depends on imports: say an upstream type T can
   break a downstream build.
6. Rules 1 and 11 share one example: B taken elsewhere, then `extend
   X with A`.

# EGM review 3 (2026-12-04)

All review-2 items answered; no Blocker, no Major. Ready for
implementation. Minors, fixed with the implementation:
1. L227-228, rule 5: "one extend per concrete type" points a generic
   target to specialisation (rule 7 refuses it); say a bounded generic
   extend cannot be written yet; keep the advice for non-generic types.
2. Rule 11's message: "does not take here", not "yet".
3. L193-194 reflow leftover.
