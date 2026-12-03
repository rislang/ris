# EGM consolidated review: colon-forms draft

Target: `doc/drafts/colon-forms/draft.md` (SPEC 7.7 extension).
Date: 2026-12-03.

| Reviewer           | Status    |
|--------------------|-----------|
| `codebase-details` | completed |
| `design`           | completed |

Verdict: not ready. 2 Blockers, 5 Majors, 9 Minors.
Line refs `p:N` are to src/compiler/iyi/syntax/parser.cr.

## Blockers

### B1. `record P, x: Int32` parses as a named argument

Lenses: codebase-details. Draft rows 4, Grammar (lines 66-70).
`name: T` becomes a type declaration only when `@ris_field_call` is
set (p:7682). That flag is set (p:7158) for names in
`RIS_FIELD_MACROS` (p:2692-2694): getter/property/setter only, not
`record`. So `x: Int32` falls to p:7690 and becomes named argument
`x` = `Int32`. The claim "never parses as a named argument" is false.

Fix: add `record` to `RIS_FIELD_MACROS`; decide and cover
`record(P, x: Int32)` (parenthesized path); restrict the Grammar
sentence to a statement at line start; add a test/cli case.

### B2. Bound forms left out: `forall T : U`, `trait A : B`

Lenses: both. Draft lines 9-10, table 22-34.
p:3804-3806 says `:` reads "bounded by" in `forall T : Show` and
`where Elem : Cmp`; supertraits at p:6555, forall at p:6536; the error
at p:6304 recommends `forall X : Y`. About 36 forall lines live in
src/std/enumerable.ri alone. Changing only `where` leaves bounds in
two spellings, the very question the draft removes.

Fix: add rows `forall T impl U` and `trait A impl B, C` (or justify
each exception); update p:6304; add both to the refused list;
recount and replace "all eight" (line 76).

## Majors

### M1. Bound grammar: comma is ambiguous; answer the open questions

Lenses: both. Lines 63, 83-88.
Today each `where` bound is one `CONST : parse_generic`, bounds
separated by `,`; no `+` form (p:6316-6336, p:6561). `impl` is a
keyword (lexer.cr:836, token.cr:29), so `Elem impl Comparable` is
unambiguous. But supertraits use `,` for a trait list, and `forall K
: Hashable, V` (enumerable.ri:429) mixes bounded and bare names.
Enum: no collision; base type is read by `parse_path` (p:9087), lib
enums share `parse_enum_def` (p:8706), macro bodies are raw text.

Fix: remove both open questions with these answers; give explicit
grammar: `bound = Name "impl" Type` with `,` between bounds for
`where`; `forall` allows bare names; supertraits `trait A impl B {","
B}`; enum `["->" Path]`.

### M2. Top-level `fun ... ->` clashes with a proc on the next line

Lens: codebase-details. Rows 1-2.
After `)` the parser skips statement ends (p:8833); with no parens it
skips newlines (p:8766). A body `fun g(x: Int32)` followed by a line
`->(y: Int32) { ... }` would read as a result type.

Fix: require `->` on the same line as `)` or the name, as def does
(p:6149); add a test.

### M3. Spacing warnings fire on the new form; messages suggest old

Lens: codebase-details. Rollout step 1.
Locals warn "space required before colon" (p:7297), also
`check_type_declaration` (p:2609) and constants (p:2683); only fields
(p:2660) are exempt. The lib global error (p:8734) suggests
`$x = X : T`. Forms 3, 5, 6 already parse (p:8801, p:9055, p:8722);
the work is refusing the old spacing.

Fix: rollout step 1 flips these checks to refuse the spaced form
(lexer position check like p:7682) and rewrites every message; add
`$x = real_name: T` (p:8723-8729) to the `global` rule.

### M4. Clause text drops 7.7's refusals and misnames the forms

Lens: design. Lines 43-53.
Replacing 7.7's last two sentences removes the refusal of
`->(x : T)`, `& : T`, `&block : T` (SPEC 366-369). Enum bases and
bounds are not "declarations", so "except for these declarations"
is wrong.

Fix: keep 7.7's list and extend it exhaustively (`x : T`, `: R`,
`->(x : T)`, `& : T`, `&block : T`, `enum E : T`, `where T : U`,
`forall T : U`, `trait A : B`); end with "7.3's syntax rule holds
except for the forms 7.7 names".

### M5. Upstream and rollout ordering unstated

Lens: design. Lines 72-81.
Bound syntax is iyi's (iyi SPEC II.6, p:6279, p:6310); none of this
needs tape, so AGENTS.md/UPSTREAM.md require iyi first or an
UPSTREAM.md entry. `--fix` must parse the old form it rewrites, and
the formatter must change in the same commit or roundtrip gates fail.

Fix: add an Upstream section and UPSTREAM.md entry (like 21-26).
Spell out the one commit: parser accepts both and records old ones;
checker refuses with new form named; `--fix` rewrites; formatter
prints only new forms; tree migrated; gates added.

## Minors

1. Grammar `fun` incomplete: cname may be a string (p:8774), lib
   params may be unnamed (p:8817), `...` only last (p:8790). Write
   the full rule with `param = [name ":"] type`.
2. Grammar `enum` says `type`; parser reads a Path. Write `Path`.
3. Counts: row 2 empty, "incl. 2" unexplained, forall missing (52
   bound lines in src). Recount per form incl. samples/ and test/;
   give the grep.
4. Line 41 says lib `union` keeps its shape, line 47 rewrites union
   fields. State exactly what stays (`type X = Y`).
5. Tests: name the file (test/cli/colon_forms.sh); require `--fix`
   idempotent; include an old form inside a macro body/`{% %}`.
6. Name the DSL cases (`getter x: T`, `property`) next to the
   named-argument claim and test them.
7. Line 79: list external copies (ris-bench respond.ri, doc/) and
   who migrates them.
8. Line 37: `->` elsewhere means "returns"; acknowledge the overload
   in one sentence.
9. Confirmed untouched: `a ? b : c`, `Foo::Bar`, `:sym`, named args
   in ordinary calls. Say so with the test that proves it.
