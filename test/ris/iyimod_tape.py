#!/usr/bin/env python3
"""Compare source and artifact builds of a tape-bearing module."""
import os
from pathlib import Path
import subprocess
import tempfile

RIS = Path(os.environ.get("RIS", "./bin/ris")).resolve()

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
