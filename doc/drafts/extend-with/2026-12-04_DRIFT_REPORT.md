# Drift report: extend-with

Draft: doc/drafts/extend-with/draft.md
Built: working tree on dev2 after 732619638 (SPEC.md 7.9, parser.cr,
top_level_visitor.cr, module_rewrite.cr, formatter.cr, to_s.cr,
iyimod.cr, test/cli/extend_with.sh). Read-only check by the lead, low
effort, no reviewers spawned.

Rules 1-14, the messages, the one-line form, `where` refusal, `--fix`,
the `.rimod` round trip and `ris mod context` match the build;
test/cli/extend_with.sh runs each through the real `ris build`.
Drifts:

## 1. `serializable` templates still emit `impl` (Major)

- Draft (Macros): json:200, toml:2446 and yaml:2711 become in-body
  `include` templates.
- Code: a `derive` expands inside the type's body after
  `ris_take_included_modules` has run, so an `include` of a contract
  there is refused as a written one. The templates keep `impl`; std's
  `impl` is quiet, so no user sees a warning.
- Fix code: take a derive's `include` like a written one (lower it to
  an ImplDef after the derive's defs), then switch the templates.

## 2. Rule 1's "met" reads the target's methods, not the imports (Nit)

- Draft (Terms, Meets): a taking the site imports counts.
- Code: an answer is refused when X already has a non-abstract method
  of that name not added by an impl; one another extend added is left
  to rule 14's collision check, whose message names both sites.

## 3. Place names the module's type, not its path (Nit)

- Draft: "write it in Show's module (std/show)".
- Code: the message names the namespace, `(Fmt::Show)`.

## 4. CI-only fixtures keep `impl` (Nit)

- Draft (Migration 2): rewrite the test/cli fixtures.
- Code: unified_module, mod_context and samples_roundtrip are
  rewritten. verbs_exercise, def_signature and spec_blocks_run keep
  `impl`: their cases test iyi's impl messages or own-type impls, and
  the three already fail on the base commit (CI only, not in
  check.sh); std_steppable mutates a core impl, which stays.
