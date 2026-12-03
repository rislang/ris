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
