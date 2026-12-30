# Upstream to iyi

ris is iyi plus tape memory. A change that does not depend on tape belongs
in iyi: make it there first and merge it into ris, or, if it was made in
ris, take it to iyi with `git cherry-pick`; strike entries once merged.
A Ris* type goes to iyi as Iyi*; ris renames it when the merge brings it
back.

* The exercise scheduler sizes the script queue from the CPU count.
  Coordinators, par children and codegen share CPU slots; waiting parents
  yield theirs. Par counts its own steps, not unrelated servers. The
  per-proof time limits are unchanged. A completed timeout kills its
  remaining process group before returning slots. Gates:
  test/cli/exercises_test.sh and test/cli/worker_pool_test.sh.

Exceptions to the Ris* rule: `Pool(T)` and `SlicePool(T)` (with their
`Pool::Handle`, `SlicePool::Run` and `SlicePool::List`) keep the names
SPEC 6.1 and 7.1 give them. They are tape types iyi will not take, and
a rename after 0.1.0 would break callers (doc/drafts/pool-t, Q5).

## To take to iyi

* Float floor division names sign predicates before comparing them so
  its artifact retains comparison precedence. Gate: std_number artifacts.

* HTTP proxy credentials percent-decode parsed userinfo before Basic
  encoding. HTTP HEAD answers advertise GET's coding, with no body.
  Gate: test/cli/std_http_exercise.ri (gzip and zstd HEAD responses).

* Tar streaming writes use 4 MiB reads to bound per-chunk overhead.
  Gate: test/cli/std_tar_exercise.ri (an entry past 8 GiB).

* String padding counts characters independently of byte-based `size`.
  Empty-separator split shares its limited form's UTF-8 handling; reverse
  preserves ill-formed bytes; empty-search gsub inserts at each boundary.
  Gate: test/cli/std_text_exercise.sh.
  Buffered IO also keeps a final lone CR when reading a chomped line.
  Gate: test/cli/std_file_exercise.sh.
  Regex character offsets decode ill-formed bytes as String#each_char does.
  Gate: test/cli/std_regex_exercise.ri.

* A bare check in the compiler checkout runs its repository test harness,
  including source-free sample artifacts and parser/formatter roundtrips.
  Application checks keep their existing steps. Gates: test/ris/check.sh,
  test/cli/syntax_roundtrip.sh and test/cli/samples_roundtrip.sh.

* Package reach analysis parses macro bodies as ris source, so new-form
  def signatures do not hide the C declarations and runtime hooks in
  std/io. Gate: test/cli/packages_get.sh.

* the def signature, `def f(x: T) -> R | E` (ris SPEC 7.7): no tape
  in it, but the user put ris first. Parser, `fail` with its Error-member
  check and the old form's refusal with its `--fix` edit
  (RisDefSignatureChecker). Proc literal and block parameters also use
  `name: T`, including `&: T`; the fixer migrates spaced forms.
  Gate: test/cli/def_signature.sh.
* one colon form (ris SPEC 7.7): `fun f(x: T) -> R`, lib fields and
  `record` fields `x: T`, typed locals `x: T = v`, lib globals `$x: T`,
  `enum E -> T`, and bounds `T has Trait` in `where`, `forall` and trait
  headers. No tape in it; offer the forms and the `has` bound to iyi.
  Gate: test/cli/colon_forms.sh.
* one module system (ris SPEC 7.8, doc/drafts/unified-module): `trait`
  becomes `module`, `abstract def` becomes `expect def`, `trait A has B`
  becomes `expect B` in A's body, and an own type takes a module with
  `include M` in its body; `impl M for X` stays for another module's
  type. No tape in it; offer the forms and the `--fix` rewrite to iyi.
  Gate: test/cli/unified_module.sh.
* `extend X with M` (ris SPEC 7.9, doc/drafts/extend-with) replaces
  `impl M for X`: type first, several contracts on one line, a one-line
  form, a body of answers only, and no `forall` on a generic target
  (reverses iyi SPEC II.7 decision 1). No tape in it; offer the form
  and the `--fix` rewrite to iyi. Gate: test/cli/extend_with.sh.
* std/int keeps its type-generation macro inside RisBits, with absolute
  type names. Pure spec blocks then avoid program runners and their
  filesystem imports. Gate: test/ris/check.sh, spec module int.

* Formatter macro fragments retain their enclosing def and local-variable
  scope. Regex literals beginning with `=` also retokenize `/=` as a
  delimiter. Gates: test/compiler/formatter/iyi_formatter_test.cr.

* Module clause tooling: MODULE.N ids from owning comments under src/,
  ordered trailing todo reasons, module review targets and lock ordering.
  This extends ris's spec blocks without depending on tape. Gate:
  test/cli/spec_modules.sh.

* Unused checks retain callers from both the plain program and spec
  blocks, using `build --spec` setup for the latter. Files without spec
  blocks keep the plain analysis. Generated spec program runners are
  marked and excluded from findings. Gate: test/cli/check_verb.py.

* std/sse: reconnect restores the ID buffer from the last dispatched
  event ID. An unended event's ID must not survive into the next stream.
  Gate: test/ris/sse_reconnect_id.ri.

* tls_probe: read the Windows TEB slot only on Windows x86_64, rather
  than every x86_64 target. Other platforms have no Windows TEB slot.

* Refuse UInt8 == Char instead of silently answering false. Suggest a
  byte literal or each_char. Gate: refused/byte_char_equal.ri.

* `iyi doc MODULE` skips `protected` defs, as the prelude listing does
  (`IyiMod.surface_type`): a caller cannot call them. Gate: check.sh's
  option_parser doc.

* Explain a bare `out` in an argument as FFI syntax and suggest `output`
  for a local name; point at `out`, not the following token. Gate:
  compiler parser tests for iyi and ris source.

* Tuple#< compares members lexicographically, then equal-prefix lengths,
  so Array#sort_by accepts tuple keys. Gate: trial/tuple_order.ri.

* IO#read_line finds its newline 8 bytes a step (`newline_from`); ris's gate
  is test/ris/read_line_words.ri. iyi's loop goes byte by byte.

* String#hash: iyi's byte-wise FNV-32 now takes 8 bytes a step, reads only
  the String's own bytes and spreads into the low bits Hash masks (ris's
  gates: test/ris/string_hash.ri, test/ris/src/ris/string_hash_page.ri).

* std/tls: the Error implementation of TlsError.message recursed into
  itself, shadowing its formatter. Call the named formatter instead;
  check both a plain error and one carrying an alert.

* ris removed iyi's Crystal program compatibility mode, shard binding
  commands and tree migration command, including their options, samples,
  fixtures, tests and documentation. There is no transition path. Resolve
  future iyi merge conflicts by deleting these features. Artifact format
  v60 drops the old library selector byte and refuses older artifacts.
  The default installer ships ris and its prelude, without the Crystal
  command, installed manual pages or shell completions. Prelude overrides
  belong only to the developer Crystal surface; ris and iyi reject them.

* std/acme: optional task-owned HTTPClient for the directory and all
  signed exchanges. It lets independent sessions select TLS trust roots
  without changing HTTP.tls_config for other tasks. The caller closes
  the supplied transport; the protocol and default API stay unchanged.

* std/signal: syscall scratch buffers use fixed stack storage. Signal
  lists use ris's tape Array; keep iyi's heap Array variant in iyi.

* std/socket: optional SO_REUSEPORT on Linux and Darwin, with explicit
  refusal elsewhere; value-returning listen_result closes failed setup
  descriptors and lets servers distinguish setup failure from a panic.
  Task-owned socket state and copied HTTP configuration stay in ris.

* std/socket and std/tls for std/http's idle yield (SPEC 5.6), none of it
  tape: `IyiSocket.watcher`, `watch`, `readable_now?` and `await_either` (a wait
  on two descriptors through an epoll or kqueue of the task's), `release_fd`
  and `adopt`, and `TlsConnection#pending?`.

* macOS arm64: the connect race on kqueue, a kevent change on the stack (no
  storage per wait), UDP's SO_SNDBUF for datagrams over 9 KiB, `pthread_self`
  in thread's bindings. HTTP's one-listener limit there is ris's prefork.

* `IyiTask#wait(ms : Int32)` observes completion without consuming the
  result or cancelling the task. Each reader has its own timer; answers
  are Nil for Done, TimedOut or Cancelled. `value` still reads the result.

* Migration bang rewrites: narrow the optional definition-name capture
  before checking or removing its bang suffix in the compiler test build.

* Channel: waking a receiver does not release a buffered slot, so the
  ring never grows; a full send parks and a receive refills its slot.

* std/int: popcount and the zero counts through LLVM's bit intrinsics,
  carried by `RisBits` (bf760fcb3), which goes to iyi as `IyiBits`.

* std/math: use StaticArray for all fixed numeric constant tables,
  preserving their literal bits without startup heap allocations.

* Let Mutex subclasses acquire and release their lock in synchronous
  methods, without materializing a callback over borrowed arguments.
* Log.with_context yields directly to its synchronous block instead of
  materializing a proc; retain context restoration on every exit.

* Stack-allocate capture environments used only by defer callbacks;
  retain escaping storage when ordinary closures share the captures.
* Panic source-line diagnostics use a stack buffer so formatting cannot
  allocate before defer cleanup runs.
* HTTP 100-continue: store pending state in BodyReader and write through
  its held connection, replacing the retained transport-capturing proc.
  Preserve the first wait, at-most-once send and existing failure mapping.
* std/json: parse whole documents with an explicit container and pending
  key stack, avoiding task stack overflow at 256 levels in plain builds.
  Use an Array in iyi; ris keeps the stack on the caller's tape.

* Cleanup reads current receivers; recursive panic and task caps are fatal.
  Fault dispositions use stack storage; signal flags survive a full pipe.
* CLI env tests: clear inherited `RIS_CACHE_DIR` when checking the Crystal
  fallback, and check that iyi's variable wins when both are set.
* Refuse integer `/` directly in interpolation or before `to_s`, naming
  `//` and `a.to_f / b`. Tape interpolation stays in ris.
* Concurrent builds of one entry share mutable object-cache paths: one can
  replace or remove another's objects before artifact assembly (std/http
  lost its TLS client unit in parallel gates; separate `RIS_CACHE_DIR`s
  pass). Make cache publication safe across builds in iyi.
* `String#byte_at(i)`: a bounds-checked byte read, beside `[]`.
* v0.18.0 integration: explicit std imports in new modules and exercises,
  required by ris's per-file extension checks (`std/int`, `std/text`,
  `std/indexable` and others reported by the compiler), including the
  AEAD and CSV gates' generated oracles. HTTP's import audit includes
  those pure modules and sorts independently of locale.
* Dependency audits: LLVM 23's local `_PROCEDURE_LINKAGE_TABLE_` marker
  is not a dynamic import; allow it in the Linux toolchain floor.
* Exercise proofs: bypass a hosts result without injecting an unimported
  extension; lower Linux x86-64's Adler cost bound to separate LLVM 23
  batched and per-byte reductions (1.3-1.8 vs 3.7-6.1 byte sums here).
* std/debug: the broken unwind-row proof may lose beta or alpha on
  LLVM 23; require either caller frame to be missing.
* `50745b97c` Optimize a single unit from its bitcode in an isolated
  context: LLVM 23 miscompiles the module optimized in place.
* `0d5fc458b` + `f7f7d3d9f` Warn on LLVM 21 and 22 (IndVarSimplify
  miscompile), recommend 23; `LLVM.md` (rename its ris wording).
* `7d3a1517f` std/time: the clock through the vDSO on x86_64 Linux.
* `1d4f7ed68` Say which manifest a build read when an import is not found.
* std/socket: `IyiSocket#write(first, second)`, two buffers in one
  `sendmsg`/`writev`. Written apart, a response's head and body wait on
  the client's delayed ACK (Nagle), 40 ms each (web, 2026-10-17). Take iyi's
  heap `String` overload; the tape one stays in ris.
* `IyiScheduler.current`: the running fiber inline, the first touch out of
  line. Two calls a `tape` made it 0.7% of respond (2026-10-18).
* `IyiScheduler.register`: a fiber list per thread, no runtime lock per
  spawn and end; a parallel task waits on a locked `@@pending` list until
  its worker moves it to its own (`started`). Per thread alone broke on
  0.19.1's steals: parallel_exercise crashed in a join, every second run.
* std/json: a string with an escape no longer makes a substring per
  non-ASCII run (`StringBuffer#append(Pointer, Int32)`), and the writer's
  escapes are `JSON.each_escaped_byte`. The lexer's span mode, the tape `Writer`
  and `Document` stay in ris.
* `IyiFloatText.write(bits, buffer)` / `format_into`: a float's text into
  a buffer, `to_s` on top. Keep bounded copies as fixed stores so LLVM 23
  does not introduce libc `memcpy` on Darwin after the extraction.
  `String::Builder#append_float` stays in ris.
* Both are iyi's branch `json-float-from-ris` (`c02af8fac`), not merged.
* `Pointer#unaligned_value`(`=`): an `align 1` access; `memcpy` copies
  words at any address on x86_64 and aarch64, its tail as one last word.
* Heap census, allocation stats and the `gc_none` trap; tape glue stays here.
## To make in iyi first
* Collections: `Array#includes?`/`index` and `Hash#fetch(key, default)`
  accept comparable lookup values without restricting them to stored types.
* std: `String#rchop`, `String#lchop(String)`; missing when a blog was
  written on web (2026-10-17).
* `String#[]` indexes bytes while `size` counts characters: at least say
  so in the docs and in a hint; a decision for iyi.
* `-Dgc_none` by default (`017ec91d3`): building `compiler_test --release`
  passed 59GB, `Killed`. ris keeps bdw-gc; `gc_none=1` opts out.
* `editors/vim`: named arguments and keys (`user_id: x`, `{id: 1}`) as
  Ruby's symbols, `iyiNamedArgument`, with its tests.
* std/aead `seal_at`/`open_at` and std/tls records opened and sealed in
  place (`TlsRecordCipher#seal_at`, `#open_at`): no tape, nothing per record.
* CI is ris's own: `.github/workflows/ris.yml` builds from a clean checkout
  and runs ris's gates on Linux; `ris-macos.yml` on macOS arm64. iyi's
  `iyi.yml` is not kept: when merging iyi, drop its workflow changes.
* Fixed lookup tables in time, cookies, DNS, MIME, system roots,
  compression, HPACK, JSON and TLS use static storage; `StaticArray#find`
  reads it without an Array copy.
* JSON lexer and token state are values. Span mode needs neither a string
  buffer nor a short-string cache, and no longer pools heap lexers.
* Socket accept and local-port queries use stack address buffers.
* TLS extension bytes are assembled into one sized array; fixed markers
  can be read directly from static storage.
* Time locations are immutable values; UTC stores its zone inline and
  needs no Location object or List backing arrays. A value identity keeps
  `local?` distinct from structural equality.
* Loggers allocate child tables only when used; context tables start
  empty. IOBackend writes the default format without a formatter object.
* Task launch validates ended state atomically with adoption; completed
  tasks stay live through tape cleanup before waking the group joiner.

* Hash missing-key diagnostics say `no such key` and inspect the key,
  matching the collection exercise's inherited contract. Take this
  wording fix upstream to iyi; tape brace formatting stays in ris.

## Stays in ris

* Tape: std/http `parse_head` and `ParsedHead`, the tape list in
  `RisRegion`, `AGENTS.md`'s tape rules.
* std/option_parser without blocks: `on` answers a `RisFlag`,
  `parse(args, found)` fills a `RisOptions`, `record_errors` replaces
  `invalid_option` and `missing_option`; commands are gone.
* Makefile `BOOTSTRAP`: a built ris compiler has String as a struct and
  cannot build the compiler, so compiler rules skip `.build/crystal`
  (test/cli/stale_bootstrap.sh).

* Generic macro reflection: preserve access to private types already bound
  as generic arguments when interpolation emits their canonical names.
  Keep unrelated private declarations behind the import/export wall.

## First-store collection inference

* Local empty arrays and hashes infer fixed types from their first store.
  The normalizer checks source order; deferred semantic type slots keep
  block parameters in scope. This is a ris language change to take to iyi.
* `Hash.new(default)` infers its key from the first index and answers a
  Hash(K, V) that carries its default (src/ris/hash_tape.ri).
  The inherited `src/ris/` files and `.ri` literal parsing stay unchanged.

## Suggested edits across lines

* `fix` splices the compiler's character span across source lines, so a
  suggested edit can replace an entire block while preserving later code.
  The text migration refusals stay in ris.

Spec port (doc/drafts/spec-port/): standards-header validation and lazy
spec process/tmp imports belong upstream in iyi. Pure library proofs
must not acquire a dependency cycle through unused filesystem helpers.

Spec builds keep computed constant declarations and trait declarations.
Macro lookup in nested types also searches enclosing namespaces, so an
entry module can derive with its own exported macros just as an imported
module can. These fixes belong upstream in iyi.

Spec builds recognize complete declarations around nested macro branches,
including platform branches inside classes. SPEC.md todo markers track
clauses no module keeps without changing their text hashes. Both changes
belong upstream in iyi (doc/drafts/spec-port/, phases 3-4).

128-bit text parsing and RFC 3986 resolution example coverage belong in
iyi as well (src/std/int.ri and src/std/uri.ri). Builder formatting and
resolution keep their output on the caller's tape in ris.

IDNA and Punycode caller-builder overloads and RFC 3492 section 7.1
proofs belong in iyi too (src/std/idna.ri). Inputs remain borrowed and
writer results stay on the caller's tape in ris.

* std/log_text: give exported generic `LogField.text` an explicit type
  parameter so standalone interface compilation can carry its signature.

Foreign reopening owner warnings and reasoned Reopen marks belong in iyi
as well (doc/drafts/no-reopen/). Stage 1 retains declaration bodies while
reporting their resolved owners; JSON and Colorize keep marked extensions.

Stage 2 moves optional library extensions to constructors and explicit
functions in big, complex, format, number_format, random, regex and
unicode. StaticArray's in-place shuffle lives with its prelude owner and
takes a generator without importing std/random. Std's quiet owner-warning
exemption now lists only the core source/type pairs left for stage 3.
