#!/usr/bin/env python3
"""Compare source and artifact builds of a tape-bearing module."""
import os
from pathlib import Path
import subprocess
import tempfile

RIS = Path(os.environ.get("RIS", "./bin/ris")).resolve()

# Each `with` block below builds in its own directory and needs nothing
# the others make, so they run four at a time: one after another they
# took 28 s alone and past the 60 s limit in a loaded gate.
CASES = r"""
with tempfile.TemporaryDirectory(prefix="ris-iyimod-tape-") as directory:
    work = Path(directory)
    (work / "app").mkdir()
    library = work / "app/record.ri"
    library.write_text('''module app/record
@[OnTape]
pub struct Record
  getter text: String
  def initialize(@text: String)
  end
end
''')
    main = work / "main.ri"
    main.write_text('''module main
import app/record
tape do
  text = String::Builder.new
  text << "artifact tape"
  record = App::Record::Record.new(text.finish)
  puts record.text
  text.clear
end
''')

    def build(option, executable):
        subprocess.run([str(RIS), "build", option, "mods", "-o", executable,
                        str(main)], cwd=work, check=True)

    build("--emit-rimod", "source")
    source = subprocess.check_output([str(work / "source")], text=True)
    library.unlink()
    build("--use-rimod", "artifact")
    artifact = subprocess.check_output([str(work / "artifact")], text=True)
    assert source == artifact == "artifact tape\n", (source, artifact)
    print("runs     iyimod_tape (source and artifact match)")

    # The imported constructor must also keep the input borrow live.
    main.write_text(main.read_text().replace(
        "  puts record.text\n  text.clear",
        "  text.clear\n  puts record.text"))
    refused = subprocess.run(
        [str(RIS), "build", "--use-rimod", "mods", "-o", "bad", str(main)],
        cwd=work, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    assert refused.returncode != 0, refused.stdout
    assert "cannot shrink tape storage with a live view" in refused.stdout, \
        refused.stdout
    print("refused  iyimod_tape (constructor keeps the input borrow live)")

# A library may keep an input view in another caller-owned argument.
with tempfile.TemporaryDirectory(prefix="ris-iyimod-store-") as directory:
    work = Path(directory)
    (work / "app").mkdir()
    (work / "app/store.ri").write_text('''module app/store
pub def keep(text: String, values: Array(String)) -> Nil
  values << text
  nil
end
''')
    main = work / "main.ri"
    main.write_text('''module main
import app/store
text = String::Builder.new
text << "kept"
values = [] of String
App::Store.keep(text.finish, values)
puts values[0]
text.clear
''')
    for option in ("--emit-rimod", "--use-rimod"):
        subprocess.run([str(RIS), "build", option, "mods", "-o", "app-bin",
                        str(main)], cwd=work, check=True)
        assert subprocess.check_output([str(work / "app-bin")], text=True) == "kept\n"
    main.write_text(main.read_text().replace(
        "puts values[0]\ntext.clear", "text.clear\nputs values[0]"))
    refused = subprocess.run(
        [str(RIS), "build", "--use-rimod", "mods", "-o", "bad", str(main)],
        cwd=work, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    assert refused.returncode != 0, refused.stdout
    assert "cannot shrink tape storage with a live view" in refused.stdout, \
        refused.stdout
    print("runs     iyimod_tape (argument stores preserve borrowed views)")

    main.write_text('''module main
import app/store
values = [] of String
tape do
  text = String::Builder.new
  text << "short lived"
  App::Store.keep(text.finish, values)
end
puts values[0]
''')
    for option in ("--emit-rimod", "--use-rimod"):
        refused = subprocess.run(
            [str(RIS), "build", option, "mods", "-o", "bad", str(main)],
            cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert refused.returncode != 0, refused.stdout
        assert "cannot store" in refused.stdout, refused.stdout
    print("refused  iyimod_tape (argument stores respect the owner scope)")

# Two artifact-only refusals the source build never made: a receiver that
# keeps its own data in its fields (std/xml's TapeParser#parse?) read as
# storing itself, and a travelled generic body took the contract joined
# over every instantiation, so pick(String) counted as allocating.
with tempfile.TemporaryDirectory(prefix="ris-iyimod-facts-") as directory:
    work = Path(directory)
    (work / "app").mkdir()
    (work / "app/pick.ri").write_text('''module app/pick
pub def pick(text: String, type: T.class) -> T forall T
  {% if T == ::String %}
    text[0, 1]
  {% else %}
    T.new
  {% end %}
end
''')
    main = work / "main.ri"
    main.write_text('''module main
import app/pick
import std/xml::{TapeParser}

def refused(source: String) -> Nil
  parser = TapeParser.new(source)
  doc = parser.parse?
  puts doc.nil?
end

words = Array(String).new
made = App::Pick.pick("abc", Array(Int32))
3.times { |i| words << App::Pick.pick("xyz", String) }
puts words.size + made.size
refused("<a")
''')
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", "--no-codegen", option, "mods", "-o", "out",
             str(main)], cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
    print("runs     iyimod_tape (receiver and generic facts from artifacts)")

# A def whose body travelled (std/dir's mkdir, a flag? macro) and has a
# default argument: its expansion lost the travelled mark, so the FFI flow
# check ran on a body whose lib callees are opaque here and refused it.
with tempfile.TemporaryDirectory(prefix="ris-iyimod-default-") as directory:
    work = Path(directory)
    main = work / "main.ri"
    main.write_text(f'''module main
import std/dir::{{Dir}}
Dir.mkdir("{work}/made")
puts "made"
''')
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", "--no-codegen", option, "mods", "-o", "out",
             str(main)], cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
    print("runs     iyimod_tape (travelled body with a default argument)")

# An imported constructor storing a parameter and then fresh text: the
# first store made the new value alias the parameter, so the second read
# as fresh text stored into the parameter (std/dns's DnsError).
with tempfile.TemporaryDirectory(prefix="ris-iyimod-fields-") as directory:
    work = Path(directory)
    (work / "app").mkdir()
    (work / "app/err.ri").write_text('''module app/err
@[OnTape]
pub struct Err
  getter name: String
  getter detail: String
  def initialize(@name: String, @detail: String)
  end
end
''')
    main = work / "main.ri"
    main.write_text('''module main
import app/err
def make(host: String) -> App::Err::Err
  text = ""
  text << "bad " << host
  App::Err::Err.new(host, text)
end
puts make("x").detail
''')
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", "--no-codegen", option, "mods", "-o", "out",
             str(main)], cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
    print("runs     iyimod_tape (constructor stores a parameter, then text)")

# An imported reader answering a view of its builder field: the contract
# said only "the receiver", so the answer read as text the call made in
# the loop round and could not outlive it (std/socket's DnsLookup#keep).
with tempfile.TemporaryDirectory(prefix="ris-iyimod-result-") as directory:
    work = Path(directory)
    (work / "app").mkdir()
    (work / "app/keep.ri").write_text('''module app/keep
pub class Keeper
  def initialize
    @text = String::Builder.new(64)
  end

  def keep(text: String) -> String
    from = @text.bytesize
    @text << text
    @text.finish[from, text.bytesize]
  end
end
''')
    main = work / "main.ri"
    main.write_text('''module main
import app/keep
at = App::Keep::Keeper.new
kept = ""
i = 0
while i < 3
  word = ""
  word << "w" << i.to_s
  kept = at.keep(word)
  i = i + 1
end
puts kept
''')
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", option, "mods", "-o", "app-bin",
             str(main)], cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
        assert subprocess.check_output([str(work / "app-bin")], text=True) == "w2\n"
    print("runs     iyimod_tape (a result views the receiver's field)")

# An imported def that grows a field, then stores views of it into an
# argument: the contract's store ran before its growth, so the stored
# view read as born before the growth (std/socket's ask_upstream).
with tempfile.TemporaryDirectory(prefix="ris-iyimod-order-") as directory:
    work = Path(directory)
    (work / "app").mkdir()
    (work / "app/fill.ri").write_text('''module app/fill
pub class Keeper
  def initialize
    @text = String::Builder.new(64)
  end

  def keep(text: String) -> String
    from = @text.bytesize
    @text << text
    @text.finish[from, text.bytesize]
  end
end

pub def fill(at: Keeper, answers: Array(String)) -> Nil
  answers.clear
  answers << at.keep("x")
  nil
end
''')
    main = work / "main.ri"
    main.write_text('''module main
import app/fill
def gather(at: App::Fill::Keeper, answers: Array(String)) -> Nil
  heard = [] of String
  round = 0
  while round < 2
    round = round + 1
    App::Fill.fill(at, heard)
    answers.clear
    each = 0
    while each < heard.size
      answers << heard[each]
      each = each + 1
    end
  end
  nil
end
at = App::Fill::Keeper.new
sink = [] of String
gather(at, sink)
puts sink.size
''')
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", "--no-codegen", option, "mods", "-o", "out",
             str(main)], cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
    print("runs     iyimod_tape (a contract stores after its growth)")

# A travelled body the consumer types dead past a call on an `expect def`
# nothing includes there still stores what its contract says: the caller's
# local Array then holds views of the keeper, not of itself (std/socket's
# ask_upstreams reading `heard` after ask_upstream's upstream.exchange).
with tempfile.TemporaryDirectory(prefix="ris-iyimod-expect-") as directory:
    work = Path(directory)
    (work / "app").mkdir()
    (work / "app/fill.ri").write_text('''module app/fill
@[OnTape]
pub struct Reply
  getter text: String
  def initialize(@text: String)
  end
end

pub class Keeper
  def initialize
    @text = String::Builder.new(64)
  end

  def keep(text: String) -> String
    from = @text.bytesize
    @text << text
    @text.finish[from, text.bytesize]
  end
end

pub module Up
  expect def exchange(at: Keeper, replies: Array(String)) -> Bool
end

pub class Asker
  def initialize
    @ups = [] of Up
  end

  def gather(at: Keeper, answers: Array(Reply | Nil)) -> Nil
    heard = [] of Reply | Nil
    index = 0
    while index < @ups.size
      ask(@ups[index], at, heard)
      index = index + 1
    end
    answers.clear
    each = 0
    while each < heard.size
      one = heard[each]
      each = each + 1
      answers << one
    end
    nil
  end

  private def ask(up: Up, at: Keeper, answers: Array(Reply | Nil)) -> Nil
    replies = [] of String
    return nil if up.exchange(at, replies)
    answers.clear
    answers << Reply.new(at.keep("x"))
    nil
  end
end
''')
    main = work / "main.ri"
    main.write_text('''module main
import app/fill
at = App::Fill::Keeper.new
sink = [] of App::Fill::Reply | Nil
asker = App::Fill::Asker.new
asker.gather(at, sink)
puts sink.size
''')
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", "--no-codegen", option, "mods", "-o", "out",
             str(main)], cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
    print("runs     iyimod_tape (a travelled body keeps its contract's stores)")

# Text an imported def answers from a builder argument views the bytes
# written into it, though its contract names no path (std/uri's
# resolved_path): storing it into a struct is no store of fresh text.
with tempfile.TemporaryDirectory(prefix="ris-iyimod-builder-") as directory:
    work = Path(directory)
    (work / "app").mkdir()
    (work / "app/res.ri").write_text('''module app/res
@[OnTape]
pub struct Ref
  property path: String
  property scheme: String?
  def initialize(@path: String, @scheme: String?)
  end

  def resolve(ref: Ref | String, texts: String::Builder) -> Ref
    r = ref.is_a?(Ref) ? ref : Ref.new(ref, nil)
    t = r
    if r.scheme
      t.path = Res.resolved(r.path, texts)
      return t
    end
    t.scheme = @scheme
    t.path = Res.resolved(r.path, texts)
    t
  end
end

module Res
  def self.resolved(path: String, texts: String::Builder) -> String
    at = texts.bytesize
    parts = Array(String).new(4)
    parts << path
    parts.each { |part| texts << part }
    texts.finish[at, texts.bytesize - at]
  end
end
''')
    main = work / "main.ri"
    main.write_text('''module main
import app/res
texts = String::Builder.new(64)
base = App::Res::Ref.new("a/b", "http")
puts base.resolve("c", texts).path
''')
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", "--no-codegen", option, "mods", "-o", "out",
             str(main)], cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
    print("runs     iyimod_tape (text answered from a builder argument)")

# A def written `-> Nil` whose body never returns was named `...:NoReturn`
# by the producer; the consumer asked for `...:Nil` and was refused (std/io's
# Sized#write, std/process's ProcessChild.become).
with tempfile.TemporaryDirectory(prefix="ris-iyimod-noreturn-") as directory:
    work = Path(directory)
    (work / "app").mkdir()
    (work / "app/stop.ri").write_text('''module app/stop
pub class Stop
  def halt(code: Int32) -> Nil
    raise "halted #{code}"
  end
  def text(code: Int32) -> String
    raise "no text #{code}"
  end
end
''')
    main = work / "main.ri"
    main.write_text('''module main
import app/stop
stop = App::Stop::Stop.new
stop.halt(3) if Program.args.size > 5
puts stop.text(4) if Program.args.size > 5
puts "kept"
''')
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", option, "mods", "-o", "out", str(main)],
            cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
        out = subprocess.check_output([str(work / "out")], text=True)
        assert out == "kept\n", out
    print("runs     iyimod_tape (a NoReturn body behind a Nil header)")

# A constant set from an artifact's def: its initializer runs on the
# program tape, so the made object is program storage, and an artifact's
# @[TapeUnsafe] header has no body to check (std/udp's
# `LANDER = UdpSocket.bind(...)` was refused from the artifact only).
with tempfile.TemporaryDirectory(prefix="ris-iyimod-const-") as directory:
    work = Path(directory)
    main = work / "main.ri"
    main.write_text('''module main
import std/udp::{UdpSocket}
S = UdpSocket.bind("127.0.0.1", 0)
puts S.local_port > 0
puts S.receive_from?.nil? if Program.args.size > 5
S.close
''')
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", option, "mods", "-o", "out", str(main)],
            cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
        out = subprocess.check_output([str(work / "out")], text=True)
        assert out == "true\n", out
    print("runs     iyimod_tape (a constant made by an artifact's def)")

# A reader's entry holds its cleared `@pax`: from the artifact the
# entry's slot kept the view born before the next call's clear and the
# loop's second next_entry was refused (std/tar's TarReader).
with tempfile.TemporaryDirectory(prefix="ris-iyimod-refill-") as directory:
    work = Path(directory)
    main = work / "main.ri"
    main.write_text('''module main
import std/tar::{TarReader, TarError}
import std/io::{Memory}
def listed(data: String) -> Array(String)
  out = [] of String
  source = Memory.new(data)
  r = TarReader.new(source)
  while true
    e = r.next_entry
    raise "refused: #{e.message}" if e.is_a?(TarError)
    break unless e
    body = e.read_all
    raise "refused: #{body.message}" if body.is_a?(TarError)
    out << e.name.copy_to(Program.tape)
  end
  out
end
puts listed("\\0" * 1024).size
''')
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", option, "mods", "-o", "out", str(main)],
            cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
        out = subprocess.check_output([str(work / "out")], text=True)
        assert out == "0\n", out
    print("runs     iyimod_tape (a reader's entry refilled past a clear)")

# A field read back after an opaque call that shrank its owner: the
# callee refilled it (std/yaml's parse_all setting `@error`), so it holds
# no view from before the call's clear of `@buffer`.
with tempfile.TemporaryDirectory(prefix="ris-iyimod-readback-") as directory:
    work = Path(directory)
    main = work / "main.ri"
    main.write_text('''module main
import std/yaml::{TapeParser}
def first_read(parser: TapeParser) -> Int32
  docs = parser.parse_all
  raise "refused with #{parser.error.inspect}" if docs.nil?
  docs.size
end
p = TapeParser.new("a: 1\\n")
puts first_read(p)
''')
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", option, "mods", "-o", "out", str(main)],
            cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
        out = subprocess.check_output([str(work / "out")], text=True)
        assert out == "1\n", out
    print("runs     iyimod_tape (a field read back past an opaque clear)")

# A value answer (a `String?` header, a Hash) holds only the fields its
# contract names: merged as the whole receiver, an exchange's answer kept
# views of fields a later call grew (std/http's client from artifacts).
with tempfile.TemporaryDirectory(prefix="ris-iyimod-answer-") as directory:
    work = Path(directory)
    main = work / "main.ri"
    main.write_text('''module main
import std/http::{HTTP}
if Program.args.size > 5
  puts HTTP.get("http://127.0.0.1:9/").or_panic.body
end
puts "built"
''')
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", "--no-codegen", option, "mods", "-o", "out",
             str(main)], cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
    print("runs     iyimod_tape (a value answer holds its named fields)")

# A client's answer read after its close: kept connections were keyed by
# views of `@idle_keys`, so from the artifact the answer held one and the
# close was refused (std/acme's management_client).
with tempfile.TemporaryDirectory(prefix="ris-iyimod-idle-") as directory:
    work = Path(directory)
    main = work / "main.ri"
    main.write_text('''module main
import std/http::{HTTPClient, Response}
def fetch(url: String) -> Nil
  c = HTTPClient.new
  root = c.get(url)
  c.close
  puts root.as(Response).body if root.is_a?(Response)
end
fetch("http://127.0.0.1:9/") if Program.args.size > 5
puts "built"
''')
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", "--no-codegen", option, "mods", "-o", "out",
             str(main)], cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
    print("runs     iyimod_tape (an answer read past its client's close)")

# An object keeps what a contract stores into it as a view: as roots, a
# Part aliased its Multipart and that the caller's text, and next_part's
# store into the Part was refused; what next_part stored in the Part the
# round before is refilled, not live past its clear (std/http's parts).
with tempfile.TemporaryDirectory(prefix="ris-iyimod-parts-") as directory:
    work = Path(directory)
    main = work / "main.ri"
    main.write_text('''module main
import std/http::{Multipart, Part, BodyReader}
def count(data: String) -> Int32
  parts = Multipart.new(BodyReader.text(String::Builder.new(64), data), "b")
  slot = Part.new(parts)
  n = 0
  while true
    part = parts.next_part(slot)
    break if part.nil?
    if part.is_a?(Part)
      body = part.read_all
      n += 1 if body.is_a?(String)
    else
      n += part.message.bytesize
      break
    end
  end
  n
end
puts count("--b\\r\\nContent-Disposition: form-data; name=\\"a\\"\\r\\n\\r\\nx\\r\\n--b--\\r\\n")
''')
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", option, "mods", "-o", "out", str(main)],
            cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
        out = subprocess.check_output([str(work / "out")], text=True)
        assert out == "1\n", out
    print("runs     iyimod_tape (a Part refilled by an opaque next_part)")

# A module's travelled body guesses no field: std/tls's
# RisTlsConnectionState assigns `@alpn_protocol_size`, and the guess put
# it first in TlsClient's layout, 8 bytes off the offsets the module's
# object code reads: every HTTPS request from artifacts crashed.
with tempfile.TemporaryDirectory(prefix="ris-iyimod-layout-") as directory:
    work = Path(directory)
    main = work / "main.ri"
    main.write_text('''module main
import std/tls::{TlsClient, TlsConfig}
import std/socket::{IyiSocket}
def made -> Nil
  socket = IyiSocket.new(-1)
  config = TlsConfig.new
  tls = TlsClient.new(socket, "", config)
  tls.configure(socket, "a", config, nil)
end
made
puts "#{instance_sizeof(TlsClient)} #{offsetof(TlsClient, @writer)}"
''')
    outs = []
    for option in ("--emit-rimod", "--use-rimod"):
        built = subprocess.run(
            [str(RIS), "build", option, "mods", "-o", "out", str(main)],
            cwd=work, text=True, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT)
        assert built.returncode == 0, (option, built.stdout[-800:])
        ran = subprocess.run([str(work / "out")], text=True,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        assert ran.returncode == 0, (option, ran.returncode, ran.stdout)
        outs.append(ran.stdout)
    assert outs[0] == outs[1], outs
    print("runs     iyimod_tape (an included module's fields keep their layout)")
"""


def run_case(start, text):
    # Padded so a traceback names this file's own line.
    exec(compile("\n" * start + text, __file__, "exec"), dict(globals()))


if __name__ == "__main__":
    import multiprocessing
    from concurrent.futures import ProcessPoolExecutor
    # CASES starts on the line after its opening quotes.
    offset = open(__file__).read().split("CASES = r", 1)[0].count("\n")
    lines = CASES.split("\n")
    blocks, start = [], None
    for i, line in enumerate(lines):
        if line.startswith("with tempfile.TemporaryDirectory("):
            if start is not None:
                blocks.append((offset + start, "\n".join(lines[start:i])))
            start = i
    blocks.append((offset + start, "\n".join(lines[start:])))
    with ProcessPoolExecutor(4, mp_context=multiprocessing.get_context("fork")) as pool:
        for job in [pool.submit(run_case, at, text) for at, text in blocks]:
            job.result()
