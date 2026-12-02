# ris: `ris check --fix`'s rewrite of the old def signature (SPEC 7.7).
#
#     def f(x : T, y : U = v) : R   ->  def f(x: T, y: U = v) -> R
#     def f : R                     ->  def f -> R
#     def f(& : T)                  ->  def f(&: T)
#     ->(x : T) { }                 ->  ->(x: T) { }
#
# The old form is refused; the refusal carries this same edit, one def at a
# time. A file written before the change holds hundreds, so `fix` makes
# them all at once ahead of its compile loop, the way it rewrites `using`.
# The parser finds each def (never one in a string, comment or macro body)
# and records the old signature's span (`RisOldSignature`); the edits only
# touch the colons in it, so a union return type stays as written.
require "../syntax/parser"

module Iyi
  module SignatureRewrite
    # Character offsets into a source's characters: {from, to, written},
    # `to` exclusive.
    alias Span = {Int32, Int32, String}

    # *text* with every old-form signature rewritten, and how many; nil when
    # there is none, or the file does not parse (the compile after says why).
    def self.rewrite(text : String, filename : String) : {String, Int32}?
      return nil unless text.includes?(':')
      parser = Parser.new(text)
      parser.filename = filename
      parser.iyi_source_only = true
      # The spec section too: its `private def` helpers and blocks follow
      # the first `spec`, and a build drops them before this sees the tree.
      parser.ris_keep_spec = true
      parser.ris_collect_old_params = true
      nodes = parser.parse
      olds = [] of RisOldSignature
      collector = Collector.new(olds)
      nodes.accept(collector)
      procs = parser.ris_old_proc_params
      return nil if olds.empty? && collector.fields.empty? && procs.empty?

      chars = text.chars
      starts = line_starts(chars)
      starts[0] = 1 if text.starts_with?('﻿')
      spans = olds.flat_map { |old| edits(chars, starts, old) }
      collector.fields.each do |(name, type)|
        from = offset(starts, name)
        at = offset(starts, type)
        next unless 0 <= from < at <= chars.size
        if (colon = colon_span(chars, from, at)) && chars[colon[0]] != ':'
          spans << {colon[0], at, ": "}
        end
      end
      # `->(x : T)`: the parser recorded each spaced parameter's type.
      procs.each do |type|
        next unless (location = type.location) && location.filename == filename
        at = offset(starts, location)
        next unless 0 < at <= chars.size
        if colon = colon_span(chars, 0, at)
          spans << {colon[0], at, ": "}
        end
      end
      return nil if spans.empty?
      spans.sort_by!(&.[0])
      rewritten = String.build do |io|
        at = 0
        spans.each do |(from, to, written)|
          next if from < at
          chars[at...from].each { |char| io << char }
          io << written
          at = to
        end
        chars[at..].each { |char| io << char }
      end
      {rewritten, spans.size}
    rescue CodeError
      nil
    end

    # Every def the parser read, in a type, a module or at the top level,
    # and every field declared `@x : T` or `getter x : T`: {name, type}.
    class Collector < Visitor
      getter fields = [] of {Location, Location}

      def initialize(@olds : Array(RisOldSignature))
      end

      def visit(node : Def) : Bool
        if old = node.ris_old_signature
          @olds << old
        end
        false
      end

      def visit(node : TypeDeclaration) : Bool
        field(node) if node.var.is_a?(InstanceVar | ClassVar)
        false
      end

      def visit(node : Call) : Bool
        if node.obj.nil? && Parser::RIS_FIELD_MACROS.includes?(node.name)
          node.args.each { |arg| field(arg) if arg.is_a?(TypeDeclaration) }
          return false
        end
        true
      end

      private def field(node : TypeDeclaration) : Nil
        name = node.var.location
        type = node.declared_type.location
        @fields << {name, type} if name && type && name.filename == type.filename
      end

      def visit(node : ASTNode) : Bool
        true
      end
    end

    def self.line_starts(chars : Array(Char)) : Array(Int32)
      starts = [0]
      chars.each_with_index { |char, i| starts << i + 1 if char == '\n' }
      starts
    end

    def self.offset(starts : Array(Int32), location : Location) : Int32
      line = starts[location.line_number - 1]? || starts.last
      line + location.column_number - 1
    end

    # The signature's span in *chars*, nil when its locations do not fit.
    def self.span(chars : Array(Char), starts : Array(Int32), old : RisOldSignature) : {Int32, Int32}?
      from = offset(starts, old.start)
      to = offset(starts, old.stop) + 1
      0 <= from < to <= chars.size ? {from, to} : nil
    end

    # The edits that turn *old* into the new form: each ` : ` before a
    # parameter's restriction becomes `: `, the one before the return type
    # ` -> `.
    def self.edits(chars : Array(Char), starts : Array(Int32), old : RisOldSignature) : Array(Span)
      edits = [] of Span
      return edits unless range = span(chars, starts, old)
      from, to = range
      filename = old.start.filename
      old.restrictions.each do |restriction|
        next unless location = restriction.location
        next unless location.filename == filename
        at = offset(starts, location)
        next unless from < at < to
        if colon = colon_span(chars, from, at)
          edits << {colon[0], at, ": "}
        end
      end
      if (return_type = old.return_type) && (location = return_type.location) && location.filename == filename
        at = offset(starts, location)
        if from <= at < to && (colon = colon_span(chars, from, at))
          # `def f : R`: the span starts at the colon, after the name's
          # space, which the arrow then keeps.
          edits << {colon[0], at, colon[0] == from ? "-> " : " -> "}
        end
      end
      edits
    end

    # The span of ` : ` before the restriction at *at*: from the first space
    # before the colon to *at*. Nil when no colon stands there.
    def self.colon_span(chars : Array(Char), from : Int32, at : Int32) : {Int32, Int32}?
      i = at - 1
      while i > from && chars[i].in?(' ', '\t', '\r', '\n')
        i -= 1
      end
      return nil unless chars[i]? == ':'
      j = i
      while j > from && chars[j - 1].in?(' ', '\t', '\r', '\n')
        j -= 1
      end
      {j, at}
    end
  end
end
