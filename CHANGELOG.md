# Changelog

The spec is the software: every change to SPEC.md gets an entry here in
the same commit, newest first, under the release it goes into: a heading
`### DATE · N.M@VERSION` naming each clause version it records, then what
changed and why. An agent never edits the spec without one. Entries
before 2026-10-31 name the spec by its old name, TAPE_SPEC.md; entries
before 2026-11-11 were in SPEC_CHANGELOG.md.

## 0.3.0-alpha.2 (2026-12-31)

Fixed: a program with parallel tasks stalled when other work shared its
cores. The scheduler's lock gave its turn to a thread off its core; a
second of board traffic could take a minute. 0.2.0 has the bug too.

## 0.3.0-alpha.1 (2026-12-30)

An alpha: ris changes, ships, is tested, and changes again (RELEASES.md).

Breaking syntax: one module system (SPEC 7.8). `trait` is `module`,
`abstract def` is `expect def`, and an own type takes a module with
`include M` in its body; another module's type takes it with
`extend X with M` (SPEC 7.9); `ris check --fix` rewrites a project.
Also one colon form (SPEC 7.7): `fun f(x: T) -> R`, `enum E -> T`, and
bounds `T has M`.

### 2026-12-04 · 7.9@b964d990

* Changed 7.9: `impl M for X` is refused, naming `extend X with M`, or
  `include M` for the module's own type; `ris check --fix` still
  rewrites it. A derive's `include M` stands as if written in the
  type's body, so the serializable macros emit `include`. std's 29
  core impls are `extend` lines.
* Draft: `doc/drafts/extend-with/` (drift report, item 1).
* Why: user decision 2026-12-04, `impl` is no longer used anywhere;
  a warning left two forms for an agent to choose between.

### 2026-12-04 · 7.8@af80e648 · 7.9@f0a49a06

* Added 7.9: `extend X with M1, M2` replaces `impl M for X` for another
  module's type. Type first, several contracts on one line, a one-line
  form with no body; the body holds only answers to the listed
  contracts, so helpers, constants and storage cannot hide in it. A
  generic target binds its own parameters: `extend Array(T) with M`,
  no `forall`. This reverses iyi SPEC II.7 decision 1 (binder
  required): a parameter naming a visible type is refused, never
  silently specialised, so the binder is not needed. `where T has N`
  parses and is refused until bounds are built. Ruby's `extend M` is
  refused; `impl` warns and `ris check --fix` rewrites it; std's core
  impls stay until no-reopen stage 3.
* Changed 7.8: refers to 7.9 where it named `impl`.
* Draft: `doc/drafts/extend-with/` (three EGM reviews).
* Why: `impl` read as a second module system with a Rust word, and its
  body took any def, the open-class hole no-reopen closes.

### 2026-12-03 · 7.8@b174f887

* Changed 7.8: states the rule the compiler keeps: a module is a
  contract (taken by `has` and `impl`) only when it has an `expect
  def`, `expect B` or `type Elem` and no instance field and no
  `include`; any other module is taken only by `include`. The refusals
  name the rule and the safe form, including a mixin writing `expect
  B`; no error says "trait" now.
* Draft: `doc/drafts/unified-module/` (drift 1 closed by this rule).
* Why: the user's decision (2026-12-03): keep the split, but say it.

### 2026-12-03 · 7.7@b7cb1364 · 7.8@cef8c586

* Added 7.8: one module system. A module asks a method of its includers
  with `expect def`, and another module with `expect B` in its body
  (was `trait A has B`). A type takes a module with `include M` in the
  declaration that first declares it and answers every expected method
  there; a generic type's `include` holds for all its parameters, and
  `type Elem = T` in its body answers an associated type. `impl M for
  X` stays only for another module's type, in M's module; `where T has
  M` stays. Refused naming the new form: `trait`, `abstract def`, an
  own-type impl, `include` in a `struct ::X` reopening of another
  module's type, `extend M`, a missing expected method ("X includes M
  but has no `m`: M expects `def m -> R`") and a module taken before
  one it expects. `ris check --fix` rewrites the old forms and moves an
  own-type impl's comments and methods to the end of the type's first
  declaration. Every .ri file in the repo moved.
* Changed 7.7: a bound stands in `where` and `forall`; the trait
  header's `has` moved to 7.8's `expect B`.
* Draft: `doc/drafts/unified-module/`. EGM review 1 dropped a module
  kind inferred from its body and the import refusal that broke std,
  and asked for rules on generics, defaults and abstract classes.
  Review 2 (two Blockers) limited `include` to the type's first
  declaration (`struct ::X` reopens a type from anywhere) and refused
  `impl` of a module that includes a third module's module; it asked
  for the `.rimod` fields, `expect B`'s order and source, and the
  whole-program checks named as R-1 exceptions.
* Why: the user's decision (2026-12-03): one `module` a Ruby
  programmer reads at sight, with iyi's compile rules kept.

### 2026-12-03 · 7.7@4da6c7f6

* Changed: every name's type takes the colon form `name: T`: a `fun`'s
  parameters and result (`fun f(x: T) -> R`, in a lib or with a body),
  lib struct and union fields, `record` fields (`record P, x: T` and
  `record(P, x: T)`), typed locals (`x: T = v`) and lib globals
  (`$x: T`). An enum's base type is `enum E -> T`; a bound in `where`,
  `forall` or a trait header is `T has Trait` (`has` is a keyword only
  there; `has?` stays a method name). The old spaced forms are refused
  naming the new form, and `ris check --fix` rewrites them; `T < U`,
  `T impl U`, `T is U` and `T :U` in a bound are refused naming
  `T has U`. A `fun`'s `->` stands on its own line; `->(...)` on the
  next is a proc literal. Every .ri file in the repo moved.
  Draft: `doc/drafts/colon-forms/`. The EGM review split the `where`
  and `forall` grammar, made one bound form cover `forall` and trait
  headers too, added the `has` keyword rule and asked for a bare type
  parameter after a bound that the signature never uses to be refused.
  Why: the user's decision (2026-12-03): one colon form, so an agent
  never asks which construct takes which colon.

## 0.2.0 (2026-12-03)

Breaking syntax: every signature takes the form `name: T` (SPEC 7.7).
A def is `def f(x: T, y: U = v) -> R`, errors are members of R and
`fail x` returns one; fields are `getter x: T`; proc literals and blocks
are `->(x: T)`, `&: T -> R`, `&block: T -> R`. The old forms are
refused; `ris check --fix` rewrites a project. Samples and syntax
roundtrips now gate CI.

### 2026-12-03 · 7.7@903def0b

* Changed: a proc literal's and a block's parameters take the def form
  `name: T`: `->(age: Int32) { ... }`, `&: Int32 -> Nil`,
  `&block: Int32 -> Nil`. The spaced forms are refused with the new form
  in the error, and `ris check types --fix` rewrites them. The formatter
  keeps `&: T` as written. Ris sources and probes moved to the new form.
  Draft: `doc/drafts/def-signatures/`, proc/block parameter addendum.
  EGM review clarified whitespace and the Crystal bootstrap exception;
  regressions cover tabs, line breaks and formatting before migration.
  Why: the user's decision (2026-12-02): one parameter form everywhere,
  so an agent writes `name: T` without asking where it stands.

### 2026-12-02 · 7.7@357b3709

* Changed: the old def signature `def f(x : T) : R` is refused in every
  file, std/ and src/ris/ included; the error names the new form and
  carries the edit, which `ris check types --fix` makes (every one of a
  file at once; `--rewrite-only` stops there). Fields are written
  `getter x: T`, `property x: T`, `@x: T`; `--fix` rewrites the old
  field form too. std/, src/ris/, samples/, test/ and the docs moved to
  the new form; std's private `fail` methods became `bail`.
  Why: the user's decision (2026-12-02): ris has no users, so there is
  no transition period. Draft addendum: doc/drafts/def-signatures/.

### 2026-12-02 · 7.7@b7864842

* New: koja's def signature spelling (SPEC 7.7): `def f(x: T, y: U = v)
  -> R`. R is the plain union callers get, errors as members that
  implement `Error` (`-> Int32 | ParseError`); callers keep `x!`, `.or`,
  `.or_panic` and `case ... in` (iyi III.1). `fail x` returns x, which
  must be one of R's Error members. The old form `def f(x : T) : R`
  still parses; `ris check` warns and `ris check --fix` rewrites it to
  `x: T` / `-> R`. std/ and src/ris/ keep the old form until their own
  port (TODO.md).
  Why: the user's decisions (2026-12-02). The spelling is koja's and
  what agents write elsewhere. koja's `! E` part was dropped: it adds
  nothing the compiler does not know, the union is what callers see,
  and the library rewrite becomes mechanical. Draft and EGM review:
  doc/drafts/def-signatures/. The review named the end of the old form
  (the std port), set `-> A -> B` as a proc return, and listed the form
  in UPSTREAM.md for iyi. Decided: no `Result` or `try`; `fail` is a
  keyword only inside a `-> R` def; the old form warns only in `ris
  check`, so `ris run` of an old file stays quiet.

## 0.1.1 (2026-11-18)

The Linux tarballs build on Debian 12, so the prebuilt binary runs on
glibc 2.36 and newer: Raspberry Pi OS Bookworm gets it too (0.1.0 needed
2.39). README's Install is numbered steps a person can follow by hand.

## 0.1.0 (2026-11-18)

The first version of ris, a prototype: a Ruby-like language whose data
lives on tape memory, with no GC. Built on iyi 0.19.1, a fork of Crystal
1.22.0-dev; internals keep iyi's names so iyi merges.

* Tape memory from Goose: bump-allocated, freed at once. Every def, loop
  round and block frees its own temporaries; main and each fiber have an
  implicit tape. There is no heap: heap allocation traps.
* The compiler refuses values outliving their scope; `copy_to(owner)`
  copies what must be retained (SPEC 1.1, 1.5, 1.9).
* Safety exceptions are marks with reasons in the code (`@[Ffi]`,
  `@[PointerUnsafe("…")]`, `@[TapeUnsafe]`); `ris unsafe` lists them.
* std on the caller's tape: HTTP server and head parser, JSON, time and
  HTTP dates, FileServer; Slim templates via github.com/domify/slim.
* One HTTP server entry, `Server.answer`: a handler's `call(req :
  Incoming, res : Outgoing)` over TLS, HTTP/2, compression, streamed
  bodies and upgrades; `Server.serve` and `Request` are gone.
* Messages between tasks through RisBoard and Atomic, replacing Channel,
  select and Mutex.
* iyi's tooling for agents: modules, imports by URL, fast modular
  rebuilds, `check`, `lsp`, `mcp`; `ris init` starts a project.
* `ris check`: one verb says whether the work is done. Parts format,
  deps, types, unused, test; `ris check PART` runs one. `--fix` (`-f`)
  fixes format and deps first; `ris check types --fix` applies the
  compiler's suggested edits. `ris init` writes an AGENTS.md that says
  so; MCP has `check` and `test`.
* Breaking: `ris ok`, `ris vet`, `ris fmt`, `ris fix`, `ris mod tidy`,
  `ris tool format` and `ris tool unreachable` are removed; `ris check`
  replaces them. `ris check FILE` now runs every part for
  FILE (`ris check types FILE` is the old meaning); `-f json` is
  refused: `--json` gives steps, the types step carries `diagnostics`.
  Step names are format, deps, types, unused, test (were fmt, tidy,
  check, vet, test). MCP's `ok` and `fix` tools are gone.
* `ris spec` links SPEC.md's numbered clauses to the tests naming them
  (`# spec: N.M@VERSION`); `ris spec ack` takes a reviewed clause's
  new version, `ris spec todo` lists open promises. `ris check spec`
  fails on stale or unknown tags and untested clauses (SPEC 6.7-6.9).
  `todo "reason"` ends a test with exit 77: `ris test` counts it as
  todo. `ris init` writes SPEC.md, CHANGELOG.md and a todo test.
* Breaking: Crystal's `ris spec` (spec runner) is gone.
* `ris test -j N` and `ris check -j N` use the machine's cores (default
  `RIS_JOBS`, else the CPU count); types, unused and test run at once.
  Output keeps file and part order.
* `ris ok` shows each step's wall time and the total (`ok in 22.7s`);
  `--json` carries them as `seconds`.
* Runs on Linux x86_64 and aarch64, and macOS arm64 (built from source).
  Build with LLVM 23 or newer (LLVM.md).
* `ris --version` prints the ris, iyi and Crystal versions.

### 2026-11-15 · 5.6@10d17e95

* New: an HTTP serving task waiting for a next request's head, with
  nothing of it buffered and every earlier request answered, ends that
  connection when its listener holds a new one that has sent data, and
  serves the new one. It ends it as the server ends any: GOAWAY over
  HTTP/2, close_notify over TLS, a lingering close. A request crossing
  that close is not served (RFC 9112 §9.3); any other connection is
  never ended so.
  Why: Linux gives a new connection to a SO_REUSEPORT listener by a hash
  blind to whether its task is busy; one that met a task holding an idle
  keep-alive connection waited until that ended, and a TLS client's
  handshake timed out first. Logged on minitest: in a failing run of
  test/cli/std_http_stop.ri the new connection sat in the queue of the
  one listener (of 64) whose task held the idle TLS connection. About 40
  of 400 stressed runs failed so. On macOS (N = 1) every second client
  waited. Draft and EGM review: doc/drafts/http-idle-yield/. The review
  made "between requests" an explicit flag (`Conn#awaiting_head`), not
  membership of `IdleConns`, and added the last look before the close
  so a bare connect never ends a connection. Decided: the task waits up
  to 100 ms for the new connection's first byte; no TCP_DEFER_ACCEPT (a
  peer it holds back gets no close at stop); no minimum idle time before
  a yield.

### 2026-11-15 · 6.1@a1b985de

* New: `Pool(T)`, typed single slots: `alloc` reuses the last freed slot,
  a freed slot stays a valid T, and a stale index reads the typed
  replacement. `Pool::Handle(T)` (8 bytes, flat) carries its slot's
  generation, odd while live and even while free; using a stale handle
  or freeing a free slot panics. Pool has no `push`, `<<` or `realloc`:
  each is refused, naming `alloc` or SlicePool. 6.1 was the last todo
  clause before 0.1.0. A `Pool` or `SlicePool` whose element holds a
  class is now refused at its `new` (6.5 was claimed, not built).
  Draft and review: doc/drafts/pool-t.

### 2026-11-15 · 6.8@4c97b775

* `ris check spec` fails on an entry from today on naming a draft
  folder with no drift report: the EGM drift step was skipped once and
  only a question found it. Draft: doc/drafts/spec-required (R6).

### 2026-11-15 · 6.8@023f849f

* Breaking: `ris check spec` fails on a project with no spec (it was
  skipped) and on a public def no spec block in its own file proves.
  An agent follows errors, not prose: both gaps let it write code with
  no clause. `@[NoSpec("reason")]` exempts a def, or a module's defs as
  `ris spec ack --nospec MODULE` records them in .spec.lock. ris's
  test/ and doc/drafts/ are .ris-fixtures trees. Draft and review:
  doc/drafts/spec-required.
* rispacks and other projects: run `ris check spec` and add blocks,
  `todo` blocks or NoSpec marks before taking this ris.

### 2026-11-14 · 5.1@b5c69786

* New: a local task may borrow one value of its spawner's scope that is
  set before its `group do |g|` block: nothing else in the block names it
  after the spawn, nor a second task, and it is the spawner's again once
  the group joins. A parallel task or thread borrows nothing. Resources
  (IyiSocket, UdpSocket, pipe ends) are still handed off, not lent;
  UdpSocket joins that list.
  Why: std_tls_exercise ran a TLS server in a task over its caller's
  TlsServerConfig, and std_http_https_records a DNS task over its def's
  table and UdpSocket; the group joins before either ends, but only
  Strings and handed-off resources could cross. Draft and EGM review:
  doc/drafts/joined-task-borrow/. The review added: a value set inside
  the group is not lent (it may end first), a second task's capture is
  refused as a use, and a task storing its own tape data into the loan is
  refused by the scope checker (probe tests under test/ris/refused/).

### 2026-11-13 · 6.7@436841dc 6.10@9b9f5766

* New: a ris file ends in `.ri` (6.10). The compiler refuses a `.iyi`
  file in any case at every boundary (a verb's path, the project walk,
  check's walk, doc, an import only it satisfies), an `.iyimod`
  artifact and its switches (`--emit-rimod`, `--use-rimod` now), and
  `iyi.mod` and `iyi.sum`. `IYI_X` variables a user sets are `RIS_X`;
  a set `IYI_X` prints "IYI_X is not read: set RIS_X". 6.7 loses
  ".ri or .iyi" and "ris.mod or iyi.mod".
  Why: one language, one extension; 326 tracked files ended in `.iyi`
  (src/iyi/ is src/ris/, samples/iyi/ joined samples/ris/). Draft and
  EGM review: doc/drafts/ri-extension/. The review made the rule cover
  what a user meets (printed text says ris; `Iyi*` types and `__iyi_*`
  symbols stay), added `.rimod` and its switches, a notice rather than
  a refusal for `IYI_X`, a boundary table for the refusal, the
  installed layout (share/ris, lib/ris, bin/ris-daemon) and one landing.

### 2026-11-13 · 6.7@10750e35 6.8@82707d6b 8.2@ddd1640f

* New: a std module's promises are clauses in its own file, a
  `# json.3 text` comment above its `spec json.3` block (8.2). Module
  clauses join `ris spec`, `ris check spec` and .spec.lock (6.7, 6.8);
  a block may end in several `todo` lines and their reasons are listed.
  Module clause versions need no CHANGELOG entry. No std clause has
  moved yet.
  Why: src/std/SPEC.md held 967 clauses no tool read, apart from their
  proofs. Draft and EGM review: doc/drafts/std-spec/. The review made
  discovery general under src/, defined module collisions and orphan
  comments, kept every todo reason, made number reuse a review rule
  helped by ack's `removed:` line, and set the per-module order.

### 2026-11-11 · 8.1@5897720c

* New: std modules follow the standard named by their header; spec 8.1
  requires a leading `# standard: ...` comment.
* Why: format and RFC tests need a clause before moving beside std code.
  Reviewed design: doc/drafts/spec-port/ (3.1); the review settled the
  header syntax, clause number and landing with pilot proofs and ack.

### 2026-11-11 · 6.7@73ca726d, 6.8@4a174319, 6.9@1e0b6a98

* Was: spec.lock at the root, which `sp<tab>` completed before SPEC.md.
* Now: .spec.lock, hidden as a machine file is; a left-over spec.lock
  fails `ris check spec` with the rename. The user's decision; no draft.

### 2026-11-11 · 6.8@917c90e4, 6.9@b232a9c4

* Was: SPEC changes went to SPEC_CHANGELOG.md, beside a CHANGELOG.md.
* Now: the spec is the software, so its changes are the changelog:
  CHANGELOG.md, `### DATE` entries under a release's `## 0.2.0`. 6.8
  reads it and fails on a left-over SPEC_CHANGELOG.md; 6.9 `ris init`
  writes CHANGELOG.md. The user's decision; no draft.

### 2026-11-11 · 6.9@9d41266e

* Was: `ris init` wrote test/NAME_test.ri, a `# spec: 1.1@HASH` tag
  and a todo with no `module` header, so a first `import` in it failed.
* Now: 6.9 `ris init` writes spec.lock reviewing clause 1.1 and a spec
  block at the end of NAME.ri that runs it; no test/.
* Why: a new project shows the form its proofs take, and its first
  `ris check` runs a real check. Design and EGM review:
  doc/drafts/spec-blocks/ (spec-blocks.md 5.11, step 7).

### 2026-11-11 · 6.7@0845721d, 6.8@9832e912

* Was: `ris spec` read only tags under test/, so a `spec N.M` block in
  src/ proved nothing; a tag carried its clause's version, so every
  test file was rewritten when a clause changed.
* Now: 6.7 a spec block in any module under the root is a proof;
  spec.lock holds each reviewed clause's version, written by `ris spec
  ack` (`--from-tags` moves a project over). 6.8 `ris check spec` fails
  on an unreviewed or orphan lock entry and on a stale block label,
  which `ris check --fix` writes.
* Why: proofs live beside the code they prove (spec blocks); one lock
  file records the review. Design and EGM review:
  doc/drafts/spec-blocks/ (spec-blocks.md 5.9-5.15, step 6).

### 2026-11-10 · 6.7@dfe294f2, 6.8@e818aa3e, 6.9@889c99fe

* Was: no tool read the clause numbers tests cite in prose, so a clause
  could have no test, a test could cite a missing clause, and a changed
  clause kept its old tests counting. Crystal's `ris spec` verb ran
  Crystal specs no ris program has.
* Now: 6.7 `ris spec` links clauses to tests by a versioned tag; 6.8
  `ris check spec` fails on stale, dangling, unrecorded and untested
  clauses; 6.9 `todo "reason"` is a test's third outcome (exit 77) and
  `ris init` writes a spec. From now on a heading names the versions an
  entry records (`## DATE · N.M@VERSION`), which `ris check spec` reads.
* Why: green should mean "what was promised is done", not "nothing
  broke" (blog-demo failed on its first run with `ris check` green).
  Design and EGM review: doc/drafts/spec-cli/ (spec-cli.md,
  consolidated_review_report.md, decisions.md).

### 2026-11-10 · baseline: every clause's version before `ris spec`

* Now: no clause changes. `ris check spec` asks every clause's current
  version to be recorded in an entry (SPEC 6.8); this entry records the
  text each clause had when the check arrived:
  1.1@fdc7907b, 1.2@08914ecc, 1.3@04f780a4, 1.4@6085c194, 1.5@9935f4c7,
  1.6@ab909135, 1.7@1e464b38, 1.8@2ae483dc, 1.9@3f448e8c, 2.1@fb4782c0,
  2.2@67a6a6f1, 2.3@91ca936c, 3.1@7e5647c9, 3.2@9533bb9c, 3.3@a4f6b9c5,
  3.4@0e0ecf49, 3.5@4513f7df, 3.6@47d91b08, 3.7@64779b1c, 4.1@06dec80c,
  4.2@4385229b, 4.3@85d5df52, 5.1@610b0d22, 5.2@25c4e885, 5.3@35cd0356,
  5.4@49240f11, 5.6@b5b47fbd, 6.1@6ab8268c, 6.2@f3b9d15b, 6.3@4ddcbf0b,
  6.4@5ba1ad49, 6.5@3293e333, 6.6@ca5f6a2f, 7.1@e54681fa, 7.2@d367aea4,
  7.3@1ce159dc, 7.4@1c850287, 7.5@c5126ebb, 7.6@ae052fb8.
* Why: the reasons for these texts are in the older entries below, which
  predate versions. Design: doc/drafts/spec-cli/.

### 2026-11-04: macOS arm64 is a target; its HTTP serves one connection

* Was: 7.1 allowed Linux x86_64 and aarch64 only.
* Now: 7.1 adds macOS arm64. On macOS HTTP's N is 1, the default, and a
  larger N is refused. No tape rule changes. macOS x86_64 stays refused.
* Why: the owner asked for macOS on main. A trial on Apple Silicon passed
  check.sh. EGM review (zoom out, comprehension, critic) ran on the existing
  code, doc/drafts/macos/macos.md, not before it as the rule asks. It added the
  HTTP limit: macOS gives a SO_REUSEPORT port's connections to one listener,
  so with N tasks one held connection would stall new ones while N-1 idled,
  which breaks "N limits connections". It also made CI read check.sh's status,
  kept Linux's backtrace regex strict, ran socket_race and system on macOS
  and moved the target refusal to the prelude's top with a gate.
* Open: pages returned to the OS are unmeasured on macOS; TODO.md lists it.
* Drift report: MESSAGES' "the kernel distributes" is Linux's; lines rewrapped.

### 2026-11-02: the header drops the heap sentence

* Was: the opening paragraph said "A heap path (to_heap) needs a
  migration mark; suggest copy_to." Supersedes the to_heap half of the
  older "to_heap is a migration path" entry.
* Now: the sentence is gone and nothing replaces it. No rule changes and
  no number moves; copy_to stays in the rules that name it (7.6 among them).
* Why: to_heap is no heap path: it copies on the current tape (tape.iyi),
  so the sentence is false and contradicts 7.1. EGM review (zoom out,
  comprehension, critic) found no rule relying on the mark and no check
  enforcing @[TapeToHeap]: only `ris heap` labels it. The review added
  alternatives, non-goals and risks to the draft and moved the surviving
  work to TODO.md: removing to_heap and the mark, and errors still naming
  `.to_heap`. It suspected to_heap's checker exemption of dangling; probes
  found no corruption across a def or loop round and a store out of a tape
  block is refused, which is not proof, so TODO.md keeps it open.

### 2026-11-02: 3.5 allows passed-on growing storage; 3.7 cycle stores

* Was: 3.5 banned any "growing local or parameter" live at a call into
  a cycle. Since 1.4 makes every Array a handle, that read as a ban on
  growing a passed owner's field, the "pass scratch" 3.5 recommends.
  Nothing said what a cycle may store: the compiler refused a literal
  stored into self's Array under mutual recursion, not direct.
* Now: 3.5 bans only storage the calling def owns; growing storage comes
  from a passed-on parameter, and a back edge passing other growing
  storage is refused at the call (Goose's pool rule). New 3.7: a cycle
  stores a value only where every root is outside the cycle (literal,
  program data, passed-on parameter, captured outer local); otherwise
  refused at the store. Direct and mutual recursion are checked alike.
* Why: jq's parser (mutual recursion) was refused at a store of a
  literal; Goose §7.8 allows it. Depth checks (3.2) cannot tell two
  activations of one def apart, so stores need the cycle rule. Not
  adopted: Goose's second-tier roots and per-activation checking (its
  future work); a `recursive` annotation (ris finds cycles itself).
  EGM review (zoom out, comprehension, critic) asked to split the rule,
  define the terms and give refused examples; the draft was revised.

### 2026-11-01: 2.1 an owner is a class with growing fields

* Was: 2.1 made an owner an @[Owner] struct with one named binding: no
  copy, alias, field, array element, union or stored borrow; a def's
  argument was its only borrow. 2.3 refused any owner copy.
* Now: an owner is a class with a growing field. It is built only at a
  named declaration (or by copy_to) and ends with that scope; every other
  use is a reference, as for any class: `b = a`, fields, Array elements,
  nilables. 3.2 bounds every reference, 3.3 checks shrinks through every
  alias. Owner classes are final. copy_to deep-copies an owner (2.3).
  The header cites root_structs.md; Goose §1.3 moves to 2.2.
* Why: compared with Goose's root struct, the struct owner had two gaps:
  `b = a` was refused (Goose binds a non-fixed value by reference) and a
  context struct could not hold an owner (Goose's `parser:
  ParserState&`). ris has no `&`; a class is Crystal's reference, which
  a Ruby programmer and an agent already know, and SPEC 1.3 already
  checks class references like views. Alternatives were weighed: `&` (a
  block in Crystal), @[Borrow] (fields only), Borrow(T) (a new type and
  a wrapper per use). EGM review agreed on the class (B1: an owner is
  never built in an Array, so 2.2 holds; B3: scope ends it). Probe
  tests showed the shrink check misses owner fields today, struct or
  class alike (test/ris/refused/owner_shrink_*.ri; TODO).

### 2026-10-31: 3.5 names a result under construction, not a pending one

* Was: 3.5 refused a pending result live at a call into a cycle.
* Now: it refuses a result under construction outside its caller's
  destination; a call that is a return's whole value is allowed.
* Why: 1.5 and 1.9 removed the pending (staged) result; Goose §7.8
  likewise allows a call whose result is the return's whole value,
  built in the caller's destination.

### 2026-10-31: TAPE_SPEC.md is ris's SPEC.md

* Was: TAPE_SPEC.md held the tape rules beside iyi's SPEC.md, which
  stayed at the root as the language reference.
* Now: TAPE_SPEC.md is SPEC.md, ris's specification; rule numbers are
  unchanged and are cited as SPEC 1.5. iyi's draft is archived in
  doc/archive/iyi/SPEC.md and cited in code as "iyi SPEC III.4".
* Why: the tape rules became the rules every ris program follows (every
  scope frees, results built in the caller's destination); they are the
  language's specification, not a side document to iyi's.

### 2026-10-31: every scope frees; refusal replaces silent keeping

* Was: a def's, loop's or block's scratch was freed only when a
  heuristic proved nothing escaped; otherwise it stayed until the
  enclosing scope ended. A def's result was staged and copied back
  twice. local_tape gave a block separate scratch.
* Now: every scope frees its scratch when it ends (1.1). What would
  keep scratch past its end is a compile error naming the safe form
  (3.2, 3.6). A result is built in the caller's destination or moved
  down once (1.5); an implicit result copy is refused (1.9).
  local_tape is removed: every scope has its own scratch.
* Why: an unproved scope kept its scratch silently. One million rounds
  of a loop reading a.first kept 2.1 GB; turning one def's mark off
  turned its caller loop's freeing off and ran out of address space.
  A wrapper def around File.read copied a 21 MB result twice. Goose
  frees every scope and refuses what it cannot place (§1.3, §7.8); an
  agent follows an error, not a silent leak.

### 2026-10-31: 5.1 procs a task calls and calls that keep a hand-off

* Changed: 5.1 says the procs a task calls change no class variable or
  constant, as its methods do: a proc made in what the task reaches, and
  for `p.call` every proc of p's type the program makes, is walked. A
  value handed to a task may not be passed before the spawn to a call
  that may keep it (`Holder.new(server)`); a call that only reads it
  (`port_of(server)`) stays legal.
* Why: the walk followed defs, not procs: a proc from a method, or one
  kept in a class variable of handlers, could write shared state from a
  task. A kept argument was a second name the alias check missed.

### 2026-10-30: 5.1 reached state and handed-off aliases

* Changed: 5.1 says a handed-off value has no second local name, and
  that a task's block and the program methods it calls change no class
  variable or constant; a local task may still set a scalar class
  variable. The compiler refuses both, naming RisBoard, the task's
  `value` or an `Atomic`.
* Why: only the block's own captures were checked: a task growing a
  constant's Array through a helper, or `other = server` before handing
  `server` to a task, compiled. A scalar store by a local task is not a
  race (one thread) and std's group lifecycle gate relies on one.

### 2026-10-29: Mutex is gone

* Changed: 5.2 says ris has no Mutex beside Channel and select.
  `import std/mutex` is a compile error naming an `Atomic` for a count
  and an owner task fed RisBoard messages for shared state; std/log's
  context table and AsyncBackend queue use an `Atomic` word instead.
* Why: the user's decision. A lock shares mutable state between tasks,
  which tape ownership (5.1) rules out; RisBoard and Atomic cover it.

### 2026-10-29: Tre is RisTree

* Changed: 1.2, 1.4, 1.7, 5.6, 7.2 name the tree type RisTree; its
  layout and rules are unchanged.
* Why: AGENTS.md names a type iyi does not have Ris*. Moving it to std
  over Array was tried and refused: an Array field is a pool run that
  may move as it grows (7.5), and the JSON parser reads a tree while it
  grows; the tree's own reservation never moves, so it stays a core type.

### 2026-10-29: a builder that only appends is refused

* Changed: 7.3. In a program, a String::Builder local or String.build
  argument used only with `<<`, `finish` and `to_s` is a compile error
  naming `text = ""`; one passed to a call or used for bytes stays.
* Why: the user's decision. One way to build text; a String local grows
  in place, so the builder adds a type and two steps for nothing.

### 2026-10-29: an appended String grows in its own reservation

* Changed: 7.3. A String local or field that gets `<<` owns a growing
  reservation from its first append (one copy of the start text);
  before, `<<` extended in place only at the tape's cursor and otherwise
  copied all of the text, so a field or a busy local grew in O(n^2).
* Why: the user's decision. `s = ""` and `<<` replace String::Builder
  in ordinary code (TODO "Text"); that is only sound if it never copies.

### 2026-10-28: String, Array, Hash and Tre are the tape types; section 7

* Changed: section 7 replaces "Program targets and allocation". The tape
  types are named String, Array, Hash and Tre; there is no heap type and
  no fallback allocator. Ruby's syntax stays: the compiler places memory.
  String's `<<` rebinds, nested containers hold pool runs behind handles,
  long-lived containers own a SlicePool so delete frees, and other stores
  that would outlive their tape are compile errors naming copy_to.
  1.6 and 5.4 are rewrapped after the rename.
* Why: the user's decision. Goose has no heap at any layer (§1.2), and a
  Ruby programmer should write Ruby without learning a second set of
  types; implicit copies happen only where they are bounded and freed.

### 2026-10-28: programs always run without a collector

* Changed: removed --no-gc; every program traps heap allocation and uses
  no collector. Supported program targets are Linux x86_64 and aarch64.
* Why: tape memory is the only program memory model, with no GC escape.
  The compiler executable keeps its independent collector choice.

### 2026-10-28: a local task takes a handed-off value

* Changed: 5.1 lets a local task capture a non-Share value its spawner
  hands off: spawned once directly in the group block, never read or
  assigned by the spawner after the spawn. IyiTask handles are Share.
* Why: the compiler now enforces 5.1 for local tasks, not only parallel
  ones. A server hands an accepted socket to its handler task and a pipe
  end goes to the task that uses it; both are moves, not shared borrows.
  Completion broadcast (5.2) needs task handles that other tasks wait on.

### 2026-10-27: board messages are Copyable, packed as one image

* Changed: 5.6 names the message property Copyable (Goose's flat): a
  finite, self-contained packed form, inferred by the compiler at post,
  take, poll and limit. A post packs counts, fields, union tags and live
  elements of Str, Ary and Tre into one owned image, sized before
  publication with the source unchanged; take unpacks fresh containers.
  Self-containing types and user link fields are refused; only Tre's own
  stop boundaries cross, open -1 kept. Empty values count under the
  limit; per-message bounds are published and exceeding one is 4.2.
  Packing is not the to_bytes image. 5.2 notes there is no cross-type
  order, but a task's completed posts precede its later calls.
* Why: a review found that "flat" meant two things in ris (Goose's
  property and @[Tape::Flat] raw bytes), that "copied whole" left nested
  Str pointers and cycles open, and that limit skipped the type check.
  Copyable follows Ruby's -able names and Ractor's "copy" for messages.

### 2026-10-27: board messages are flat; Ary and Tre allowed

* Changed: 5.6 calls board payloads flat, as Goose does, and admits
  Ary(T) and Tre(T) of flat T beside Str: each is copied whole in and
  out, and Tre links stay inside the copy. The compiler checks flatness
  at post and take; no marker type or annotation.
* Why: refusing Ary was never decided; the inbox rule had allowed what
  copy_to accepts. Goose queues take flat variable-size arrays, and
  copy_to already copies Ary and Tre (1.7). Goose's ban on index types
  does not apply: a Tre's links point only into itself.

### 2026-10-27: reviewed board contract and task-local resources

* Changed: 5.1/5.3 require Share captures or independent checked copies
  for every task, including local tasks and reached state. std managers
  keep per-task copies or serve copied messages from one owning task.
  1.4 includes checked boundary copies; 4.1 retains copyable results
  and copies them to each reader's tape.
  5.2 fixes canonical specialized keys, union wrappers, cancellation
  signatures, Nil outcomes, linearized limits and publication FIFO.
  Mail and limits survive tasks/groups; quits are accepted Job variants.
  5.6 fixes cancellation/data/timeout priority, recursive generated copies,
  claims/rollback and GC/no-GC storage. Resources never cross tasks:
  HTTP uses N own-listener SO_REUSEPORT tasks; pipe and socket races use
  one-task OS IO on the poller. No resource move, owns: or task.take.
* Why: the review found ambiguous outcomes and queue identities, unsafe
  reuse of single-owner inbox mechanics and std ports needing resource
  transfer. The chosen resource model instead keeps every resource with
  its opener. These rules settle the layout and port prerequisites before
  implementation. This entry supersedes the earlier RisBoard entry where
  they differ; doc/MESSAGES.md and TODO.md follow these choices.

### 2026-10-27: RisBoard, Goose's typed queues, replaces the inbox design

* Changed: 5.2 is RisBoard: one process-wide queue per message type,
  owned by no task; post never waits and answers false when full,
  take waits, take(T, ms) and poll answer {T?, Bool}, limit sets a
  count limit. 5.6 names where ris differs from Goose: fibers in
  groups, cancellable take, Str copied in and out, nil on a miss,
  resources stay in their task. 1.4 names board messages as copies;
  1.5 drops the actor destination note.
* Removed: 5.5 (RisActor), and from 5.2 and 5.6 RisInbox, RisWorker,
  RisSemaphore, RisEvent, request/reply, byte budgets, owns:,
  task.take and the ordered group drain. 5.5's number stays unused.
* Why: the inbox design grew owners, handles, close order, replies and
  resource moves, each to answer who owns a message. Goose answers it
  with one queue per type and copied values, so none of that is
  needed. Copying Goose instead of inventing keeps the model small.
  This entry supersedes every earlier 2026-10-27 entry on messages.

### 2026-10-27: 5.2 points to doc/MESSAGES.md

* Changed: 5.2 names doc/MESSAGES.md, not TODO.md, for the mechanisms.
* Why: the design moved out of a 190-line TODO item, so TODO keeps one
  item per step as its rules ask.

### 2026-10-27: message budgets, result take and drain registration

* Changed: 5.2 and 5.6 settle the five round 1 choices: aligned deep-copy
  accounting and inbox defaults, requester-side reply_bytes, checked
  one-shot resource result take, bounded FIFO semaphores, plain outcome
  unions with colliding data refused, and dynamic registration in drain.
  Oversized reply yields Full without copying or closing the reply slot;
  a smaller reply may retry while the requester keeps waiting. Physical
  exhaustion remains 4.2. Group end gives order, not termination.
* Changed: TODO replaces these open choices with sizing/copy plans,
  result-slot ownership/cleanup, atomic sealing and implementation gates.
* Why: agents need one safe form for each case and runtime storage needs
  fixed accounting and lifecycle rules. Alias-safe result publication is
  required before a take; wakeups cannot consume cancelled permits. Drain
  may append work but must seal against racing registrations. This entry
  supersedes earlier claims that reply never yields Full, result take and
  byte accounting are open, or drain registration is still undecided.

### 2026-10-27: reviewed message contract and runtime group shutdown

* Changed: 5.2 gives normal group shutdown to the runtime: wait for plain
  tasks, close inboxes in creation order and await each worker/actor's
  drain, join, discard and retire. Early exit cancels and wakes before
  joining. Owner death discards sooner; graceful close retains mail.
* Changed: 5.2, 5.5 and 5.6 define transport identity, creating-task thread
  affinity, worker-local state and scratch reset, transactional receive,
  pinning, slot generations and GC root clearing. Send ignores cancel;
  waits order Cancelled, data, Closed and TimedOut. Capacity starts at 1;
  request supplies rendezvous. Events latch and broadcast; semaphores
  count permits; omitted deadlines wait forever, 0 polls, negatives fail.
* Changed: 5.6 makes accepted requests survive caller timeout/cancel,
  resolves Request arms uniquely and defines live duplicates vs expired
  reply tokens. owns: moves resources into new tasks, workers or actors;
  later creator use is refused. Task.value never moves a resource;
  checked one-shot result take remains open. 4.1 qualifies result copies.
  Byte sizing and remaining mechanism choices are explicit TODO work.
* Why: the contract review found contradictions that would invalidate
  pool layouts and std ports. Joining alone proves no exclusive resource
  ownership, clearing on close loses mail, and cancelling only after join
  cannot end a waiting worker. This entry supersedes conflicting claims
  in earlier 2026-10-27 entries, including owner/group end, release on
  close, send cancellation, joined-result moves and settled outcomes.

### 2026-10-27: 5.6 message outcomes

* Added: 5.6 settles the open points: error order, slot generations,
  monotonic waits (0 polls, negative is 4.2), Full by count or a byte
  budget, request results and R from the Request variant, Expired and
  double replies, self-request refused, actor start from a state type
  and init block, resources moving only as a joined task's result,
  handles across threads, GC roots for pool slots.
* Why: implementers and agents need one answer per case. A cancel
  must lose no message; a stale handle must never reach a reused slot;
  a byte budget keeps Full a recoverable answer and leaves 4.2 for real
  exhaustion; a joined child cannot use what it returned, so its result
  is a checked move.

### 2026-10-27: RisActor, the main tool for messages

* Added: 5.5 RisActor, a RisWorker whose receive loop the compiler
  writes: state built in place in the worker, one message per scratch
  reset, in-place mutation, no waits in a handler, a panic ends it.
  1.5 says a checked destination write (copy_to, a destination writer)
  may reach an outer owner from local scratch; a scratch handle may not.
* Why: one message, one scratch tape matches ris's one tape per request
  and is Goose-shaped (a state owner beside short-lived data stacks).
  A handler is easier for an agent to write right than a receive loop.
  Returning state would copy it per message; in place it does not.

### 2026-10-27: RisWorker, no select, group end and limits

* Changed: 5.2 gives `g.new_worker` a RisWorker (a task owning an
  inbox), says main makes inboxes in its own group, drops select,
  wakes semaphore and event waiters with Cancelled at the group's end,
  keeps Cancelled out of send and asks one published byte limit for
  queued messages.
* Why: new_worker returns what its name says. One receiver and tagged
  messages cover several sources without select, as in Erlang, and
  spare the compiler's select lowering. A send never waits, so it has
  nothing to cancel. 4.2 asks published limits.

### 2026-10-27: group methods named new_*

* Changed: 5.2's `g.inbox` is `g.new_inbox` and `g.spawn_inbox` is
  `g.new_worker`, a task owning an inbox.
* Why: a noun method without arguments reads as a getter (`g.event`
  as the group's one event), and spawn says only that something
  starts. new_* names the object you get, as Ruby's Thread.new does.
  ris drops spawn for g.new_task when Channel goes (TODO.md).

### 2026-10-27: RisQue becomes RisInbox, made by its group

* Changed: 5.2 names the queue RisInbox(T). `g.inbox` makes one owned
  by the calling task, `g.spawn_inbox` one owned by the new child; the
  inbox ends with its group g.
* Why: an inbox has one receiver, which "queue" (Ruby's Queue has
  many) does not say. Making it only through a group gives every inbox
  an end, as g.spawn does for tasks (iyi III.4.1).

### 2026-10-27: owned message queues replace Channel

* Changed: 5.2 replaces iyi's Channel with RisQue(T). The making task
  owns a queue and alone receives; others hold a Share send handle.
  Send copies per message and never waits; receive copies to the
  owner's tape. Any holder closes and the owner drains, as with
  Channel; the owner's end discards. RisSemaphore and RisEvent take
  over Channel's other jobs: connection limits, back-pressure and done
  signals. 1.4 names queue messages beside copy_to as the copies.
* Why: a waiting send, rendezvous, send in select and many receivers
  each hold a message no single tape owns. ris chooses one receiver
  per queue and copies at both ends, so a message outlives the
  sender's tape. This diverges from iyi; Goose and Koja inform it.
  Ris* names ris runtime objects and leaves Que, Queue, Semaphore and
  Event to programs; Tape* names values on a tape, which a queue is
  not. Names may change once the model works.

### 2026-10-26: 5.2 no longer cites TODO 7

* Changed: 5.2's tape messages "come with TODO 7" now say they are open
  work in TODO.md.
* Why: TODO.md dropped its numbered steps; the item is now named there.

### 2026-10-26: the cassette metaphor

* Added: the opening lines name the tape as a half-joking cassette
  metaphor, to keep in mind only while recording (allocating).
* Why: the name invites the picture; it should help, not mislead.

### 2026-10-26: numbered sections and rules

* Added: sections are numbered 1-6, rules N.M; numbers never change.
* Why: code, errors and commits can cite one rule (TAPE_SPEC 2.3).

### 2026-10-26: growth reserves address space

* Added: each growing value's stable space is an address-space
  reservation committed on use, on every platform (Goose §1.2, §10.4).
* Removed: growth moves from RIS_TAPE_STATS; growth no longer moves.
* Why: the first growth moved viewed values off the tape. Goose keeps
  views valid across growth by reserving, not by refusing views.

### 2026-10-25: classes stay, on the tape

* Was: structs, unions and pools replace heap classes; copy_to refuses
  classes. Now: class instances are tape values allocated by new on the
  active tape, rooted like views, never moved, not Share; finalize is
  refused; copy_to copies them deep, splitting all sharing, and refuses
  self-reaching class types.
* Why: dropping classes would break iyi and Crystal code and the agent's
  habits for little gain; the heap, not the class, is what tape removes.
  An identity map was weighed with Codex and rejected: a class-only map
  still splits shared Ary handles, cannot rebase interior views, and
  Goose clones no graphs (§3.9, §4.1-4.3). One rule, split all sharing,
  is predictable; cycles are refused. Partial copies are discarded on
  the destination too, and copying runs no user code. The copy rules
  are one bullet with the build-on-destination rule.

### 2026-10-25: aliasing, sharing, messages, exit, byte images

* Added: Ary, Tre and builders are handles; assignment and arguments
  alias, only copy_to copies; Str is read-only. The spec is the target
  contract, gaps are in TODO.md. Byte images are checked field by field
  and never published in part. Runs with self-relative links never move.
* Changed: sharing is iyi's Share, "frozen" is gone; channels carry only
  Share values until TODO 7. exit runs the calling task's defers, as
  iyi III.1.4; only fatal errors skip cleanup.
* Why: a Codex review found assignment, writability, queued message
  ownership and byte validation unstated, and ris's exit differed from
  iyi without a tape reason. The code already aliases (Ary and builders
  hold one state pointer); Share already defines read-only data.

### 2026-10-25: reuse iyi's rules instead of restating them

* Changed: errors, panics and defer cite iyi III.1-III.1.4; the fatal
  message is iyi's panic print; signals are std/signal's; init order is
  iyi III.5; data races are iyi's Share (III.4.4); messages use iyi's
  Channel, select, ChannelClosed and Cancelled (III.4). ris states only
  what tape adds: region release, copies to the receiver, full queues.
* Changed: "a fiber may outlive its spawner" is replaced by iyi's group
  rule (III.4.1): a task never outlives its group; long work runs in a
  longer group, such as main's. "main's return ends all fibers" is gone
  with it, since main's group joins its tasks.
* Why: iyi already builds these; two specs saying the same thing drift
  apart, and the fiber rule contradicted iyi. ris reuses iyi where it
  fits and designs only what tape needs.

### 2026-10-25: copy_to matches the code

* Was: copy_to deeply copies, keeps aliases and rebases internal links.
  Now: build on the destination where an API can (writers, in-place
  append), else copy_to copies Str bytes and Ary/Tre/@[OnTape] fields
  deep; no aliases kept; pointers, classes, self-relative links refused.
* Why: the old text promised more than src/iyi/tape.iyi does (no identity
  map, no link rebasing). Goose builds at the destination and copies only
  explicitly (§4.1-4.3); self-relative links cannot be copied (§3.9).
  Refusing classes and self-relative links is open work in TODO.md.

### 2026-10-25: failure and exit rules, spec replaces tape docs

* Added: raise unwinding with ensure LIFO and region release; panic data
  copied to the receiver; exhaustion checked before mutation with an
  allocation-free fatal message; exit, fatal errors and signal handlers;
  recursion per Goose §7.8; pending result regions outside callee
  rollback (§10.3); refusal of runtime-sized growing collections;
  closures, bounded queues, thread-locals and FFI callbacks; tooling.
* Changed: Goose citations are informative; to_heap is a migration path
  and copy_to the suggested repair; root structs labelled as planned.
* Why: a review with Codex against Goose and iyi found the spec silent on
  what happens when execution fails or stops, and on where closures,
  queues and task records live without a heap. Without those rules a
  no-GC runtime cannot be built correctly.

### 2026-10-26: the tape named as Goose's data stack

* Changed: the Goose citation line says the tape is Goose's data stack.
* Why: Goose calls it a data stack; without the mapping a reader cannot
  find the tape in Goose's text.
