# Drift report: colon-forms

Draft: doc/drafts/colon-forms/draft.md
Built: commit 89cbd4d56 (SPEC.md 7.7, parser.cr, signature_rewrite.cr,
formatter.cr, test/cli/colon_forms.sh). Read-only check, low effort,
written with the unified-module build; no reviewers spawned.

Forms 1-9 match the build: test/cli/colon_forms.sh builds each new
form with the real `ris build`, refuses each old one naming the new
form, and checks that `ris check types --fix` rewrites them, a `{% if
%}` branch included. Drifts:

## 1. Form 10 is gone (Superseded)

- Rule: form 10, `trait Ord : Comparable` -> `trait Ord has Comparable`,
  and the grammar's `trait` line.
- Code: SPEC 7.8 (doc/drafts/unified-module) removed `trait`; a module
  asks for another with `expect B` in its body. `trait A : B` is now
  refused as a trait, naming `module A` with `expect B`.
- Fix draft: none; 7.7's text no longer names a trait header.

## 2. Counts are approximate (Nit)

- Rule: the per-form counts.
- Code: the rewrite moved every .ri file; the counts were not kept.
- Fix draft: none needed.
