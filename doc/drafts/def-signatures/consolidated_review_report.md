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
