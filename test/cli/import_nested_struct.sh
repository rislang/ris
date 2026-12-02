#!/usr/bin/env bash
# A program with no module line imports a package whose module `pkg` holds
# `pub struct Pkg` with `pub struct Buf` inside, and calls its macro.
#
#     bash test/cli/import_nested_struct.sh
#
# Found with the slim package: its typed defs met "undefined constant
# Slim::Slim::TapeBuffer", as if the package's types were never defined.

set -u

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
RIS="${RIS:-$REPO/bin/ris}"
case "$RIS" in /*) ;; */*) RIS="$PWD/$RIS" ;; esac
mkdir -p "$REPO/test/cli/.work"
WORK="$(mktemp -d "$REPO/test/cli/.work/XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/lib" "$WORK/app" "$WORK/cache"
export RIS_PATH="$WORK/lib:$REPO/src"
export RIS_CACHE_DIR="$WORK/cache"

cat >"$WORK/lib/pkg.ri" <<'EOF'
module pkg

import pkg/helper::{Helper}

pub struct Pkg
  @[OnTape]
  pub struct Buf
    @writer: String::Builder

    def initialize(capacity: Int32 = 64)
      @writer = String::Builder.new(capacity)
    end

    def write(text: String) -> Nil
      @writer.append(text)
    end

    def finish -> String
      @writer.finish
    end
  end

  def self.write(buffer: Buf, text: String) -> Nil
    buffer.write(Helper.shout(text))
  end

  def self.make -> Buf
    Buf.new
  end

  macro render(text)
    %buf = ::Pkg::Pkg.make
    ::Pkg::Pkg.write(%buf, {{text}})
    %buf.finish
  end
end
EOF
mkdir -p "$WORK/lib/pkg"
cat >"$WORK/lib/pkg/helper.ri" <<'EOF'
module pkg/helper

pub struct Helper
  def self.shout(text: String) -> String
    text + "!"
  end
end
EOF
cat >"$WORK/app/main.ri" <<'EOF'
import pkg::{Pkg}

puts Pkg.render("hi")
EOF

if ! out=$(cd "$WORK/app" && "$RIS" run main.ri 2>&1); then
  echo "  FAIL import nested struct: $out" | head -20
  exit 1
fi
if [ "$(printf '%s\n' "$out" | tail -1)" != "hi!" ]; then
  echo "  FAIL import nested struct: printed $out"
  exit 1
fi
echo "  ok   import nested struct"
