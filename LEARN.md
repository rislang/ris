# Learning ris: read this before writing code
## 1. Get the source and read, in this order
`git clone https://github.com/rislang/ris`, then:
1. `README.md`: what ris is, and the tape example.
2. This file: the rules that differ from Ruby and Crystal.
3. `SPEC.md`: ris's specification; `doc/TAPE_API.md`: examples.
4. `samples/ris/report.ri`: tape written by hand; `samples/ris/hello.ri`
   and `shop/order.ri`: a program and a module it imports. `test/ris/*.ri`
   are small cases; `test/ris/refused/` is what the compiler rejects.
5. [iyi references](doc/reference/iyi/README.md): unchanged language and
   library rules. Check snapshot version notes; look up only what you need.
## 2. The language, in short
Text parameters take `String` and borrow it; nothing copies it to accept it.

* A file is a module: `.ri`, first line `module shop/order`. Its path is
  the import path; there is no `require`.
* `import shop/order` (names stay `order::f`), `import shop/order::{f, T}`,
  `import shop/order::*`; a URL works too: `import github.com/x/y::{Y}`.
* Command-line arguments are `Program.args -> Array(String)`, without the
  program name. With `args = Program.args`, check `args.size` before
  indexing; `args[0]` is the first argument. For example,
  `ris run app.ri -- input.txt` passes `input.txt`. `std/option_parser`
  reads flags after parse, never in an `on` block:

      flag = parser.on("-e EXT", "ending")
      found = RisOptions.new
      rest = parser.parse(Program.args, found)
      ext = found[flag]? || ".txt"
* `import std/int` gives integers `<=>`, bit counts and the rest of the
  integer tower's arithmetic and conversions. Add it before using those
  methods; the prelude carries only the small core (`ris doc std/int`).
* A signature is `def f(x: T, y: U = v) -> R`: R is the union callers
  get, errors included (`-> Int32 | ParseError`, `-> Nil | ParseError`),
  and `fail x` returns error x (SPEC 7.7). A field is `getter x: T` or
  `@x: T`. Proc and block parameters use the same colon:
  `->(age: Int32) { age >= 18 }`, `&: Int32 -> Nil`,
  `&block: Int32 -> Nil`. Every name's type takes it: `fun f(x: T) ->
  R`, lib fields `x: T`, `record P, x: T`, `x: T = v`, `$x: T`. An enum
  base is `enum E -> T`; a bound is `T has M` (`forall T has Show`,
  `where Elem has Cmp`). Spaced colons are refused;
  `ris check types --fix` rewrites them.
* One module system (SPEC 7.8): `module Duck` with `expect def quack ->
  String` lists what an includer writes, and `expect Comparable` asks
  for another module. A type takes it with `include Duck` in its own
  body, beside `def quack`. Another module's type takes it with
  `extend Int32 with Duck` in Duck's module (SPEC 7.9): one line, or a
  body holding only Duck's answers; `extend Array(T) with M` covers
  every T. `trait`, `abstract def` and `impl` are gone; `ris check
  types --fix` rewrites them and moves own-type impls.
* `pub` exports. Every `pub def` writes all parameter and return types.
* Foreign class, struct and module reopenings warn during rollout.
  Move members to their owner or a function taking the value. A local
  `@[Reopen("reason")]` suppresses that declaration's warning and appears
  in `ris unsafe`; JSON and Colorize keep their marked Object extensions.
  Hard refusal is a later rollout stage. `extend` goes in the module's module.
* Optional library operations take their value explicitly: `BigInt.new(n)`,
  `Std::Complex.cis(n)`, `sprintf(format, args)`, `NumberText.format(n)`,
  `Random.shuffle(array)`, `Std::Regex.gsub(text, pattern, replacement)`
  and `Unicode.graphemes(text)`. Import the named library APIs first.
  `StaticArray#shuffle_in_place(generator)` is an owner method and needs
  no Random dependency in the prelude.
* No pointers: `s[i]`, `s.byte_at(i)`, `s[a, n]`; a C module is `@[Ffi]`, a
  def `@[PointerUnsafe("why")]`; `forbid ffi, pointer_unsafe` in ris.mod.
* Errors are union members, no exceptions to catch:

```crystal
@[OnTape]
pub struct ParseError
  getter message: String
  def initialize(@message: String)
  end
  include Error
end

pub def parse_age(text: String) -> Int32 | ParseError
  age = text.to_i?
  fail ParseError.new("not a number: #{text}") unless age
  age
end

def greet(text: String) -> String | ParseError
  "age #{parse_age(text)!}" # `!` returns an error
end

puts greet("41").or_panic             # => age 41
case r = greet("x")
in String     then puts r
in ParseError then puts it.message    # `it` is the narrowed value
end
```

* Memory: main and every spawned fiber have an implicit owning tape.
  Literals are static `String` views; interpolation builds a `String` there.
  A `String` reads as in Ruby (`[a..]`, `split`, `index`, `to_i`) and is
  read-only; `s << x` on a local or field grows it in place. `Array(T)`,
  `Hash`, `RisTree(T)`, `@[OnTape]` structs and classes hold the rest, all on
  the tape: no heap, no GC. `copy_to(owner)` copies what must outlive its
  scope (`Program.tape`); `File.copy_to(Program.tape, path)` reads a kept
  file there without a second copy. A nested `tape` shares it. Every def,
  loop round and block frees its temporaries when it ends; keeping one past
  its end is
  a compile error naming the safe form (SPEC 1.1, 3.6).
* A def's result is built in its caller's scope: end the def with the call,
  grow a local and return it, or append to a parameter (SPEC 1.5, 1.9).
* A class with a growing field (`Array`, `RisTree`, a builder) is an owner:
  build it only as `x = T.new` at a named declaration, then pass and alias
  it freely; a def never returns its own local one (SPEC 2.1).

Byte pools: `read_bytes_at(UInt32, at)`, `write_bytes_at(at, v)`, append
`write_bytes(v)`; no byte loops. Lines: `read_line_tape` on the tape. Integer
`/` in text is refused (a Float): `a // b`, or `a.to_f / b` for a Float.
Lexers: `String::Scanner` (`current_byte`, `advance`, `scan`, `skip`) holds text
and offset; `ris check` warns of an `@pos += 1` that indexes tape text.
## 3. Then install, and work in the loop

Needs Crystal and LLVM 23. In the clone: `make ris`, then
`./bin/ris run samples/ris/hello.ri`. To install, follow README.md.

* `ris init example.com/me/app` writes `ris.mod`, `app.ri` and an
  `AGENTS.md`; `ris get github.com/x/y` adds a requirement.
* After every edit: `ris check types FILE` (errors; `--json` gives
  them as data with suggested edits), `ris check types --fix FILE`
  (applies those edits), `ris test --affected FILE` (runs the
  `*_test.ri` a change reaches; exit 0 passes). A test is a program:
  `import app::*`, then `exit 1 unless parse_age("7") == 7`.
* Before you say done: `ris check`. It runs the parts format, deps
  (ris.mod and ris.sum), types, unused and test: format and deps first,
  then the rest at once. The first failure shows its output and a
  `next:` line naming the command that fixes it; exit 0 only when all
  pass. `ris check --fix` fixes formatting and dependencies first.
  `ris check PART` runs one part; `--json` gives the verdict as data;
  `--affected FILE` narrows types and test; `-j N` runs tests at once
  (default `RIS_JOBS`, else the CPU count). Each part line shows its
  wall time and a last line the total (`ok in 22.7s`).
* `ris doc MODULE` prints a module's exported surface: read that, not its
  body. `ris mcp` serves check, fix, context, test and ok as MCP
  tools.
* `ris help` and `ris COMMAND --help` say the rest.
