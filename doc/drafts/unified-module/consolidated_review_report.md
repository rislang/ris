# Consolidated EGM review: unified module (second round)

Target: `doc/drafts/unified-module/draft.md`

| Reviewer | Status |
| --- | --- |
| `egm-codebase-details` (read the compiler, iyi SPEC, std) | completed |
| `egm-design` (design, scope, readiness) | completed |

Verdict: not ready. 2 Blockers, 6 Majors, 7 Minors.

## Previous report: fixed or not

- B1 kind inferred from body: fixed (no kinds).
- B2 import refusal broke std: fixed (draft 136-142).
- B3 generics: mostly fixed by rule 6; specialisation wording
  contradicts II.7 (Major 3); `where` on `include` not covered.
- B4 defaults and answers: fixed (rule 4); class-method gap is Minor 2.
- M1 associated types: partial. Later comparison pass not named as
  an R-1 exception (Major 5); `Elem` example undeclared (Minor 5).
- M2 abstract classes: partial. Rule 8 added; not said whether
  `expect def` in a non-abstract class is refused, whether private
  requirements are exported, whether `has`/`where` accept a class.
- M3 two forms: fixed (rules 2-3), but rule 2's premise is false
  (Blocker 1).
- M4 answer source: fixed; no "write the return type" message.
- M5 `extend`: fixed.
- M6 terms: mostly fixed; no SPEC link, refusals not a table, only 4
  of 9 refusals have a message (Minor 6).
- Old Minors 1, 3, 6 (counts, `Num` shortened, "a chapter 7 clause"
  without numbers): not fixed.

## Blockers

### 1. `struct ::X` reopening breaks rule 2's R-3 claim

- Draft 105-108, 133-134 say a foreign type cannot be reopened, so
  `include` only stands in the type's own body. True only for the
  unqualified path. `lookup_type_def_scope`
  (top_level_visitor.cr:3027-3031) sends a single global name to
  `program`; `iyi_check_not_reopening` (3062) runs only for
  multi-segment paths (3038-3041); comments at 1292-1293, 1928.
- std does it widely: big.ri:4040/4078/4116, format.ri:1089,
  float.ri:78/351/517, bool.ri:17, colorize.ri:481 `class ::Object`,
  complex.ri:285, file.ri:488, int.ri:136.
- So `struct ::Int32; include Hashable; end` in any module is the
  hole II.8 row 1 (SPEC:1811) refuses.
- Fix: refuse `include M` in any declaration whose type was first
  declared in another module (test "this file declared X", the
  `locations` check at 3080-3081), naming `impl M for X` in M's
  module. Drop "checked 2026-12-03 ... by construction". Or refuse
  foreign `::X` reopening outright and list the std migration.

### 2. A module that includes a module reopens R-3 through `impl`

- Draft 47-50, 83-87, rules 3 and 5. Module N includes M (no
  fields); `impl N for Int32` in N's module gives Int32 M's methods
  and `is_a?(M)` from a module that is neither M's nor Int32's. Same
  as SPEC:1815 (`impl Greet for SomeModule`) and SPEC:1654-1658.
- Rule 3's field test is not transitive: RisTlsConnectionState
  includes `RisCertificateStore::Storage` with fields
  (x509.ri:128-132); SystemRoots::Storage (system_roots.ri:94-95).
- Fix: add a rule for module-includes-module (includer gets the
  chain); refuse `impl N for X` when N includes any module, message
  points to `has`; fields count through the chain; test/cli cases.

## Majors

### 1. `.rimod` too thin for R-1

- Draft 169-171 records only `expect def`s and `has` lists. Rules 1,
  3, 4 need from metadata: instance fields (own and included),
  default signatures, include chain, superclass signatures,
  associated type names. Adding one `@x` upstream silently breaks
  every downstream impl.
- Fix: list every module field `.rimod` holds; name the error a
  downstream impl sees when a field is added upstream.

### 2. Rule 5 leaves order and source of `has` open

- Draft 116-118. Must `include Comparable` precede `include Num`
  (iyi needs dependency order, SPEC:1662)? May `has B` be met by an
  `impl B` from another module (the Int16 case)?
- Fix: "B is taken earlier in the same body, or by an impl in a
  module X's module imports"; message "Num has Comparable: include
  Comparable before Num".

### 3. Rule 6 contradicts II.7 on specialisation

- Draft 121-122 implies `impl Show for Box(Int32)` is legal. II.7
  point 4 (SPEC:1726, 1729) and top_level_visitor.cr:1093 refuse it.
- Fix: "No specialisation: `include` binds every parameter; an impl
  for `Box(Int32)` alone is refused (II.7 rule 4)." Say what `where`
  on a generic `include` does.

### 4. Merging TraitType into module type: definition typing unplanned

- definition_typing.cr:151-157 skips TraitType bodies (caller-typed)
  but probes every NonGenericModuleType; `witness_for` (265-269)
  builds a witness per trait from its requirements. Draft 48 says
  every module may be a value type.
- Fix: in the Compiler bullet say instance defs are caller-typed,
  `def self.x` probed; a module with fields is witnessed with them
  or refused as a value type.

### 5. Rules 1, 7, 8 claim a local check that is a whole-program pass

- AbstractDefChecker.run (abstract_def_checker.cr:31-58) walks
  `raw_including_types`/subclasses after declaration and reports at
  the subtype (83-88). Only `impl` is checked locally
  (`check_impl_requirements`, top_level_visitor.cr:1331), and it
  skips generic and associated-type traits (1357-1361, SPEC:1834).
- Rule 4's "every parameter written" tightens today's rule, where
  an unrestricted parameter answers (abstract_def_checker.cr:22-24,
  330).
- Fix: state rule 1 needs a new per-body check modelled on
  `check_impl_requirements`; name the generic/associated-type pass
  as an R-1 exception or plan its replacement; say rule 4 tightens.

### 6. Migration not executable; plain-module impl change unstated

- Draft 162-173: counts don't add up (src has 17 `trait`, 36
  `abstract def`, 132 `impl` vs 25/42/159/29); macro-made impls,
  impls in another file, conditional impls not covered; open
  question at 177 undecided.
- Draft 47-48 allows `impl M for X` for any module, dropping II.8
  row SPEC:1813 silently; `impl Tape for Int32` on a namespace
  module only makes `is_a?` true.
- Fix: a script plus per-file inventory (moves / stays / manual,
  with reason); decide moved defs append at body end under
  `# from impl M`; refuse impl/include of a module with no instance
  defs ("Tape is a namespace") or list the change with its reason.

## Minors

1. Rule 3 wording (109-111): say "written only in M's module, X
   from another"; add that the import DAG rules out include+impl
   collisions, so no global check is needed.
2. `expect def self.zero` (65): `include` carries instance methods
   only; the includer writes class-level answers
   (top_level_visitor.cr:1334-1338). Add the sentence.
3. `Num` (64-67) drops `self.one`, `mul` (traits.ri:69, 72): add `...`.
4. Counts (25, 164-168): state scope and counting method.
5. `def max -> Elem where Elem has Comparable` (96): `Elem`
   undeclared; show `Iterator` with `type Elem` (iterator.ri:80-83)
   or use `T`.
6. Messages (144-150): add ones for `extend`, import refusals, impl
   with fields, impl for namespace module, `expect def` in a
   non-abstract class, inferred return type; make it a table.
7. Line 171 "a chapter 7 clause": name clause numbers and SPEC
   371-375; list the test/cli cases by name (incl. Blockers 1-2,
   Major 2); cite the test behind the 105-108 claim.

Checked accurate: TlsError / RisTlsConnectionState / TlsClient
example (tls.ri:455-502, 1064-1066, 1353, 2390, 2419-2420);
`import m::{M}` (SPEC:1817-1819, top_level_visitor.cr:384-388);
Steppable legal under rule 3; `extend` refusal (SPEC:1811).


## Follow-up: contract refusal corrections (2026-12-03)

Fresh-context EGM design review read the draft, SPEC 7.8 and the
parser and semantic checks. No blockers in the narrow corrections:
state contract eligibility before rule 3's implied include-chain and
third-module restrictions; distinguish empty-module and mixin remedies;
record the parser's mixin `expect B` refusal, including "yet".

The review suggested retaining redundant checks defensively. Resolution:
remove the helper instead: non-contracts are refused before it runs, and
contracts cannot carry fields or includes. CLI probes retain field and
third-module coverage and add the empty and include-only remedies.
