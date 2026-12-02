# EGM review: def signatures (SPEC 7.7)

Reviewers: design, zoom-out, implementation readiness (low effort),
2026-12-02, on the first draft. Answers refer to the revised draft.

## Blockers

1. Upstream placement missing (zoom-out). A change with no tape belongs
   in iyi first (AGENTS.md). Answer: the user put ris first; UPSTREAM.md
   lists it for iyi.
2. `->` already means a proc type (readiness). Answer: Grammar section;
   after `->` a type reads as anywhere, so `-> A -> B` returns a proc;
   parameter kinds listed.

## Majors

3. An Error member before `!` (`-> Int32 | ParseError`) defeats the
   goal (all three). Answer: refused in the new form, "move X after
   `!`"; aliases expanded, type variables not checked.
4. Two spellings with no end date (zoom-out, design). Answer: std/ and
   src/ris/ port in their own TODO step, then the old form is refused.
5. Conflict with SPEC 7.3's "syntax stays as written" (zoom-out).
   Answer: 7.7 says 7.3 holds except for signatures.
6. `fail` rules underspecified; maybe not needed (readiness, zoom-out).
   Answer: kept by user decision; block, bare, `fail(x)`, a method
   named `fail` and nested defs are settled in rule 4.
7. Uncovered def forms (readiness, design). Answer: covered list
   (no parens, `self.`, operators, abstract, macro-written); `fun` and
   macros out.
8. `--fix` with aliases and generics (readiness, design). Answer: a
   mixed alias or a type variable stays before `!`, and a def whose
   errors cannot be placed gets a warning without an edit.
9. Rule 6 cited "today's rule" (readiness, design). Answer: iyi R-2,
   the message names `x: Type` and `-> Type`.
10. Clause text missing (design). Answer: added.

## Minors

11. Proof route (all): chapter 7 compiler rules are proven by tagged
    test/ris/ files as 7.3 and 7.6 are; kept, with test/cli for `--fix`.
12. Implementation detail in the draft (zoom-out): trimmed.
13. Verb name (readiness): `ris check --fix` (types step), since
    `ris fix` was removed in 0.1.0.
14. Macro-expanded defs (design): no edit.

## Proc and block parameters: uninterrupted EGM review, 2026-12-03

Scope: only the final proc and block parameter addendum in draft.md.
Earlier sections are historical. The compact colon decision was fixed.
Feature range: first paragraph. Detailed range: final paragraph.

Stages 5, 6, 7, 8 and 9 ran sequentially in fresh reviewer contexts.
All requested personas and standards were read. Context was SPEC.md 7.7
and CONTRIBUTING.md, omitted for comprehension. No outside links read.
Stage reports remain in /tmp/hobune_proc_stage5.md through stage9.md.

### Consolidated actions

No blockers found.

1. Major R1: Define whitespace precisely: spaces, tabs and newlines
   before a parameter colon, including whitespace between `&` and `:`.
   State exact rewrite outputs and formatter preservation expectations.
   The existing literal-space guard and horizontal-only colon span
   must not silently exclude other whitespace.
2. Major R2: Name the exact parser, formatter, rewriter and test files
   to modify, and the implementation/check order. Specify assertions
   for multiple signatures, nested definitions, spec blocks, accepted
   and old formatter inputs, and unchanged strings/comments/text.
   Explicitly cover nested definitions: the current Def visitor stops
   traversal. Name the final check and expected outcome.
3. Nit C1: Define the Crystal bootstrap exception by file extension or
   directory so a fresh reader can identify its boundary.

### Traceability

| Raw finding | Consolidated action |
| --- | --- |
| Stage 5 zoom-out: none | None |
| Stage 5 catalyst: No false compromise detected | None |
| Stage 6 bootstrap scope | C1 |
| Stage 7 design, structural and style: none | None |
| Stage 8 zoom-out: none | None |
| Stage 9 whitespace contract | R1 |
| Stage 9 actionable scope and verification | R2 |

### Resolution

R1 answered: the addendum now defines spaces, tabs and line breaks as
old whitespace, including between `&` and `:`, with exact rewrite
spacing. Proc literals inside def bodies are explicitly covered.
Nested defs remain refused by the existing grammar; the review's
suggestion to descend into nested defs is declined after a parser probe
reported "can't define def inside def". The Def visitor need not change
for invalid syntax.

R2 answered: exact Modify paths now identify parser, rewriter,
formatter and CLI tests. The addendum requires refusal replacement
assertions, executing fixed files, preservation checks and failing
regressions before fixes. Build, focused CLI and full checks are named.

C1 answered: bootstrap means `.cr` files under src/ and test/.

No production code or SPEC was changed by this review. No unresolved
review finding blocks implementation.
