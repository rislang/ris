# ris

ris is iyi plus Goose's tape memory. These rules are for every agent.

## Agent first

* Keep authorized work moving until its agreed stopping point. A status
  question, clarification or related setup task does not stop the main
  task: answer briefly, then resume it in the same turn.
* When managing another agent, collect its result, review and verify it,
  commit when authorized, then assign the agreed next TODO. Do not leave
  completed agent work waiting merely because a status reply was sent.
* Report whether work is running, blocked or complete. Do not imply that
  work continues after ending a turn unless an agent or process is
  actually running. Stop early only on a real blocker or the user's order.
* ris is made for the agent that writes a user's program: a choice is
  judged first by how well that agent works with it, so the code it writes
  is fast and safe without extra effort.
* A rule lives in the compiler, not in prose: an agent follows errors, so
  each refusal names the safe form that replaces the code.
* A safety exception is a mark with a reason in the code (`@[Ffi]`,
  `@[PointerUnsafe("…")]`), never a global switch; `ris unsafe` lists them.

## Tape first

* Move code onto tape wherever it pays: the compiler's runtime, `src/std/`
  (iyi's files included) and ris's own modules. Merging with iyi does not
  hold a change back; a conflict is resolved when iyi is merged.
* It pays where much short-lived data is made and dropped together: a
  request, a parse, a render, a response. What a caller retains is copied
  to a longer-lived owner with `copy_to` (e.g. `Program.tape`); no heap.
* Goose has proven tape fast; the goal is tape everywhere. At the end of
  each Now step (TODO.md), time the ports with ris-bench's goose-evals.sh:
  one line per port in the commit body. A timing never fails a gate;
  nothing is timed per change.
* Time budget (user decision 2026-12-04): the quick gate (`ris check`
  and every test) finishes in under 5 minutes on every commit; the
  full gate (plus slow integration tests) in under 15, before a merge
  to main (10 until 2026-12-05; back to 10 once the tape check is
  cached across builds). Both budgets are checked by the gate itself.
  Each test has a 60 s limit, no exceptions; a slow test is a bug to
  fix (shared build cache, fake clock, no real waits), never a longer
  limit.
  The quick gate is test/ris/check.sh (it runs test/cli/exercises.sh);
  the full gate is test/ris/full.sh, which adds test/full/*.sh: only a
  test that needs real network or real waits goes there.
  Each mutation proof is a job of its own with its own 60 s
  (test/cli/lib/proof_jobs.sh); a proof helper starts with
  `proof_defer "${FUNCNAME[0]}" "$@" 2>/dev/null && return 0`.
* Pass/fail checks live in test/cli/ (scripts with the programs and
  fixtures they use); measurements live in test/speed/. A timing there
  never fails a check unless SPEC promises the number.
* The rules: [SPEC.md](SPEC.md), ris's specification. Other languages
  are in [ris-bench](https://github.com/rislang/ris-bench), which keeps a
  copy of `samples/ris/respond.ri`: change both in one go.
* A SPEC clause is proven by a `spec N.M` block at the end of the
  module that keeps it; after reviewing the proofs run `ris spec ack
  N.M`, which writes .spec.lock. A clause not kept yet has a block holding
  `todo "reason"`, or a SPEC.md todo marker when no module keeps it.
  `ris check spec` fails on unreviewed clauses, stale labels (`ris check
  --fix` writes them) and clauses with no proof.
  Old `# spec: N.M@VERSION` tags under test/ still count; a runtime
  clause (chapter 6) is proven that way, by test/ris/ files check.sh runs.
  A std clause
  sits as a `# json.3` comment above its block in its module.
* A rule lives in one clause; other clauses refer to it by number.

## A library works on the caller's tape

It returns tape data on the caller's tape; the owning scope frees it all:

* Take input as a `String` and borrow it; never copy text to accept it.
* Write into the caller's `String::Builder`, or return a `String` or an
  `@[OnTape]` struct viewing the input bytes rather than copying them.
* Temporaries go on the caller's tape: a nested `tape` block shares it at
  no cost. Every def, loop round and block frees its own temporaries when
  it ends (SPEC 1.1); there is no `local_tape`.
* The caller decides what outlives its tape: `copy_to(owner)` on a `String`,
  `Array`, `@[OnTape]` struct or class. There is no heap.
  Writing into the caller's `String::Builder` beats building, then copying.
* A def's result follows SPEC 1.5 and 1.9: end the def with the call, grow a
  local in place, or append to a parameter. A copy is always written.
* No raw pointers in an API: pass `String`, `String::Builder`, `Array` or an
  `@[OnTape]` struct. Outside `std/` the compiler refuses a `String`'s
  `to_unsafe` and `String.new(pointer, size)`; a caller reads with `[]`,
  `[start, count]`, `each_byte`. Only the FFI or socket call takes a pointer.
  In an `@[Ffi]` module `text.to_unsafe` may only be a `lib` fun's argument.
* In `std/` a def handing a pointer to the OS is a small `@[TapeUnsafe]`
  with a reason. `src/ris/` is exempt.

Example: `HeadParser.parse_head(bytes: String, from: Int32, complete: Bool,
fields: Array(Field)) -> ParsedHead | Nil | HeadError` (SPEC 7.7): its
answer and the caller's *fields* view *bytes*. A web server keeps a request's bytes,
temporaries and response on one tape.

## Fast on the tape

* Nothing frees before its def, round or block ends: refill an `Array`
  field with `clear`, never a new one per call (the compiler refuses it).
* Size growing values from the input up front: each reserves its own
  address space, so growth never moves it. `RIS_TAPE_STATS=1` reports
  side transfers and growth moves: both should read 0.

## Upstream, documents, LLVM

* A change that does not need tape belongs in iyi: make it there first, or
  list it in [UPSTREAM.md](UPSTREAM.md).
* A type iyi does not have is Ris*, tape or not, so a reader sees what
  is new; it becomes Iyi* only when iyi takes it and ris merges it back.
  An iyi name whose meaning ris changes is renamed; one ris drops is
  removed, not kept beside its replacement (Channel, select and Mutex
  gave way to RisBoard and Atomic). The rest keep their Iyi* names for
  merges.
* A ris file ends in `.ri` (SPEC 6.10): a file from iyi is renamed to
  `.ri` when it is merged; src/iyi/ maps to src/ris/, `IYI_X` to `RIS_X`.
* Keep inherited documents in doc/archive/iyi/ and doc/archive/crystal/;
  iyi's draft spec is doc/archive/iyi/SPEC.md, cited as "iyi SPEC".
  SPEC.md is ris's specification; ris's own docs include CONTRIBUTING.md.
* Except for todo marker lines, change SPEC.md only with a dated entry
  and its reason in [CHANGELOG.md](CHANGELOG.md), in the same commit.
* EGM is required: every SPEC change or design proposal gets an EGM
  review of its draft before SPEC.md or code changes, and a drift report
  after ([CONTRIBUTING.md](CONTRIBUTING.md), Design checks). Keep only
  consolidated_review_report.md next to the draft; the stage reports
  are not committed. The CHANGELOG entry names the draft folder.
* Cite doc/reference/iyi/ for unchanged iyi rules, doc/reference/goose/
  for Goose designs, doc/reference/koja/ for messages between tasks.
  Record only ris differences; check snapshot versions.
* Build with LLVM 23 or newer: 21 and 22 miscompile ([LLVM.md](LLVM.md)).

## Length and commits

* Every dokument line is at most 80 characters: documents, commit
  messages, help text.
* No `Co-Authored-By` or other AI attribution lines in commits: most work
  is done with agents, so the line is noise. A clear subject, a short body.
