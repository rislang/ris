# EGM Review Report (round 2)

**Target:** `doc/drafts/colon-forms/draft.md` (revised)
**Code:** `src/compiler/iyi/syntax/parser.cr` (p:N),
`src/compiler/iyi/syntax/lexer.cr`

## Reviewer Status

| Reviewer | Status |
| --- | --- |
| `codebase-details` | completed |
| `design` | completed |

Verdict: nearly ready. 0 Blockers, 2 Majors, 11 Minors.

## Previous findings

- Fixed: B1, B2, M1, M2, M4, M5, Minor 2, Minor 8.
- Partly fixed: M3 (the `global` rule still lacks `$x = real_name: T`),
  Minor 3 (counts), Minor 7 (no owner for external copies),
  Minor 9 (stated, but not tested).
- Not fixed: Minor 1 (`fun` grammar), Minor 4 (`union`),
  Minor 5 (tests), Minor 6 (`getter`/`property`).

## The `has` keyword: no collision

- The lexer emits `has` as `IDENT "has"`, the way it emits `forall`
  and `where` (p:3917, p:6187, p:6194).
- scan_ident (lexer.cr:1339) reads `has?` as one IDENT, so it never
  equals `"has"`.
- The parser reads `has` only right after a CONST in `forall` or
  `where` (p:3924, p:6324, p:6534) and after a trait header
  (p:3802). No expression, call or named argument (`has:`) can start
  in those places.
- `next_token_skip_space` does not skip newlines, so a body line that
  starts with `has` is not consumed.
- Implementation: test `@token.type.ident? && @token.value == "has"`
  where the parser tests `op_colon?` today (p:3808, p:3929, p:6326,
  p:6536).

## Blockers

None.

## Majors

### M1. Several bounds on one parameter, and commas mean two things

- **Where:** draft:88-89, 99-100, 124.
- **Problem:** `tparam = Name ["has" type]` allows only one trait. In
  a trait header, commas list several supertraits. In `forall`,
  `forall T has A, B` reads as T bounded by A plus a new bare
  parameter B. An agent that copies the header form gets no error,
  only a silent extra parameter.
- **Fix:** choose how to write several bounds. Either repeat the
  parameter (`T has A, T has B`) or allow `T has A & B` everywhere,
  the header included. Refuse an unused bare parameter after a
  bound, and make the message name the chosen form.

### M2. The `where` grammar is wrong

- **Where:** draft:87-88.
- **Problem:** `bounds`/`tparam` makes the bound optional in `where`.
  The parser requires one there (p:6326 `check :OP_COLON`) and allows
  a bare name only in `forall`.
- **Fix:** write the two rules apart:
  - `where = "where" Name "has" generic {"," Name "has" generic}`
  - `forall = "forall" tparam {"," tparam}`

## Minors

1. **`has` rule wording (draft:56-58):** in a trait header `has`
   follows the trait's name or its `(T)`. In `where` it may follow an
   associated type. Neither is a type parameter. Fix: "after the
   bounded name in `forall`/`where`, and after a trait's name and
   type parameters".
2. **The `trait` rule (draft:89) lacks type parameters**
   (`trait Ord(T) has Cmp(T)`, p:3798). Bounds are parsed with
   `parse_generic` (p:6561). Fix:
   `trait = "trait" Name ["(" Name {"," Name} ")"]
   ["has" generic {"," generic}]`. Use `generic` in `tparam` too.
3. **Refused spellings (draft:61):** `Elem :Comparable` lexes as a
   SYMBOL. Fix: refuse a CONST followed by a SYMBOL too, and test it.
   Build the message from the user's own names
   (`` a bound is written `K has Hashable` ``), not fixed text.
4. **Stale `:` messages:** p:6304 still suggests `forall X : Y`. More
   comments teach `:` at p:3804-3806, p:3926, p:6522 and p:6554.
   Fix: add the rewrite to rollout step 1.
5. **No tests for `has` (draft:113-115):** add `forall K has
   Hashable, V`, `trait A(T) has B(T), C`, a `has?` method, a local
   named `has` and the named argument `has: 1`.
6. **Tests in general (draft:111-115):** name the file
   (`test/cli/colon_forms.sh`). Require `--fix` to be idempotent and
   cover an old form inside `{% %}`. Also check that `getter x: T`,
   `property x: T`, `a ? b : c`, `:sym` and `f(x: 1)` stay unchanged.
7. **The `global` rule (draft:85):** add `["=" cname]`.
8. **The `fun` rule (draft:82):** add a string cname (p:8774), unnamed
   lib params (p:8817) and `...` allowed only last (p:8790).
9. **`union` (draft:63 against :69):** one line says lib `union` keeps
   its shape, the other rewrites its fields. Fix: pick one and say it
   once.
10. **Counts and ownership:** explain "incl. 2", give the grep, count
    test/ too, and name who updates the ris-bench copy. Draft:72-73
    is garbled: write "Refused in every file, std included".
11. **Vim and the "has-a" reading (draft:52, 117):** highlight `has`
    only where it is a bound. Add one sentence on why "has" was taken
    even though OO writing uses it for "has-a".
