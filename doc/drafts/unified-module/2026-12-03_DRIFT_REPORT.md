# Drift report: unified-module

Draft: doc/drafts/unified-module/draft.md
Built: working tree on dev1 after 85546d9f8 (SPEC.md 7.8, parser.cr,
top_level_visitor.cr, module_rewrite.cr, formatter.cr, to_s.cr,
iyimod.cr, test/cli/unified_module.sh). Read-only check, low effort,
no reviewers spawned.

Rules 1-8, the refusals and the `--fix` rewrite match the build;
test/cli/unified_module.sh runs each through the real `ris build`.
Drifts:

## 1. A module's kind is still told by its body (Major)

- Rule: "Every module may be included, bounded, used as a value type
  and implemented; nothing is inferred from its body".
- Code: a module with an `expect def`, `expect B` or `type Elem` and
  no field or `include` is compiled as iyi's trait (parser.cr,
  `ris_expecting_module?`); any other module is a mixin or namespace.
  `impl` and `has` take only the first kind; empty modules are refused
  naming `expect def`, and mixins naming `include`. A mixin with fields
  keeps `expect def` as
  an abstract class does (RisTlsConnectionState), and `expect B` in it
  is refused. Steppable, a trait with no requirement, gained `expect
  def +`, `-` and `<=>`.
- Fix code: one module type carrying fields through `impl` checks;
  until then the draft should state the split.
- Resolved (decision 2026-12-03): the split stays and is a rule in
  SPEC 7.8 and the draft; its refusals name the safe form and no
  longer say "trait".

## 2. Rule 3's third-module check is reached by the mixin refusal (Nit)

- Rule: `impl N for X` refused when N includes a third module's module.
- Code: a module with an `include` is a mixin (drift 1), so `impl` is
  refused before the third-module test runs; the message names
  `include`, not the third module.
- Resolved (follow-up 2026-12-03): rule 3 states these checks are
  implied by contract eligibility. Removed the unreachable helper; CLI
  cases still cover fields and third-module includes.

## 3. `.rimod` keeps iyi's trait record (Nit)

- Rule: `.rimod` records expect defs, defaults, fields, the include
  chain, `has` list and associated types per module.
- Code: the trait record is written in the new form (`module`, `expect
  B`, `expect def`); fields and the include chain are recorded only
  for mixins, as before.
- Resolved by the decision in drift 1: the split stays; fields and
  includes belong only to mixin records.

## 4. `include` blank line and position (Nit)

- Rule: Decided: moved defs go to the end of the first declaration.
- Code: so they do; `--fix` writes a blank line after `include M`, the
  formatter's own rule, so a fixed file is already formatted.

## Follow-up verification (2026-12-03)

SPEC 7.8 now lists the parser's mixin `expect B` refusal and its safe
form. The draft distinguishes empty modules from modules with fields or
includes. The semantic `impl` refusal matches that split. No new drift
found in these corrections; CLI coverage checks both remedies.
