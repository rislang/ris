# ris: `ris check --fix`'s rewrite of the old module forms (SPEC 7.8).
#
#     trait A has B                 ->  module A
#                                         expect B
#     abstract def m -> R           ->  expect def m -> R
#     struct X ... end              ->  struct X ...
#     impl M for X                        include M
#       def m ... end                     def m ... end
#     end                               end
#
# An `impl` for a type this file first declares is moved into that
# declaration: its comments, `include M` and its methods go to the end
# of the type's first declaration, in the impl's order. The old forms are
# refused, naming this edit; a file holds dozens, so `fix` makes them all
# before its compile loop, as it does the signatures (`SignatureRewrite`).
# An impl it cannot move (a `forall` whose names are not the type's, or a
# bound) is left for the refusal to name.
require "../syntax/parser"

module Iyi
  module ModuleRewrite
    # *text* with the old module forms rewritten, and how many edits; nil
    # when there is none or the file does not parse.
    def self.rewrite(text : String, filename : String) : {String, Int32}?
      return nil unless text.includes?("trait") || text.includes?("abstract") || text.includes?("impl")
      count = 0
      if words = rewrite_words(text, filename)
        text, count = words
      end
      if moved = move_impls(text, filename)
        text = moved[0]
        count += moved[1]
      end
      if extended = impls_to_extend(text, filename)
        text = extended[0]
        count += extended[1]
      end
      count > 0 ? {text, count} : nil
    rescue ex : CodeError
      STDERR.puts "ris_module_rewrite: #{filename}: #{ex.message}" if ENV["RIS_REWRITE_DEBUG"]?
      nil
    end

    private def self.parser(text : String, filename : String) : Parser
      parser = Parser.new(text)
      parser.filename = filename
      parser.iyi_source_only = true
      parser.ris_keep_spec = true
      parser.ris_collect_old_params = true
      parser
    end

    # `trait` -> `module`, `has B` -> `expect B`, `abstract def` -> `expect def`.
    private def self.rewrite_words(text : String, filename : String) : {String, Int32}?
      parser = parser(text, filename)
      parser.parse
      edits = parser.ris_old_module_edits
      return nil if edits.empty?
      chars = text.chars
      starts = SignatureRewrite.line_starts(chars)
      spans = edits.map do |(line, column, last_line, last_column, written)|
        from = starts[line - 1] + column - 1
        to = starts[last_line - 1] + last_column
        {from, to, written}
      end
      spans.uniq!(&.[0])
      spans.sort_by!(&.[0])
      {apply(chars, spans), spans.size}
    end

    private def self.apply(chars : Array(Char), spans : Array({Int32, Int32, String})) : String
      String.build do |io|
        at = 0
        spans.each do |(from, to, written)|
          next if from < at
          chars[at...from].each { |char| io << char }
          io << written
          at = to
        end
        chars[at..].each { |char| io << char } if at < chars.size
      end
    end

    # A type's first declaration in the file: its node and its type vars.
    record Declared, node : ClassDef

    private class Finder < Visitor
      getter declared = {} of String => Declared
      getter impls = [] of {ImplDef, Array(String)}
      @prefix = [] of String

      def visit(node : ASTNode) : Bool
        true
      end

      def visit(node : ModuleDef) : Bool
        if node.iyi_unit?
          node.body.accept self
        else
          @prefix.push node.name.to_s
          node.body.accept self
          @prefix.pop
        end
        false
      end

      def visit(node : ClassDef) : Bool
        unless node.name.global?
          full = (@prefix + [node.name.to_s]).join("::")
          @declared[full] ||= Declared.new(node)
        end
        @prefix.push node.name.to_s
        node.body.accept self
        @prefix.pop
        false
      end

      def visit(node : ImplDef) : Bool
        @impls << {node, @prefix.dup} unless node.ris_extend?
        false
      end

      def visit(node : Def | Macro | TraitDef | EnumDef | LibDef) : Bool
        false
      end
    end

    private def self.move_impls(text : String, filename : String) : {String, Int32}?
      return nil unless text.includes?("impl")
      nodes = parser(text, filename).parse
      finder = Finder.new
      nodes.accept finder
      return nil if finder.impls.empty?
      lines = text.lines(chomp: false)
      removed = Set(Int32).new
      inserts = {} of Int32 => Array(String)
      moved = 0
      finder.impls.each do |(impl, prefix)|
        next if impl.type_var_bounds
        target = impl.target
        name = target.is_a?(Generic) ? target.name : target
        next unless name.is_a?(Path) && !name.global?
        declared = nil
        (prefix.size).downto(0) do |depth|
          key = (prefix[0, depth] + [name.to_s]).join("::")
          break if (declared = finder.declared[key]?)
        end
        next unless declared
        decl = declared.node
        # The impl's `forall` names have to be the type's own.
        if target.is_a?(Generic)
          args = target.type_vars.map { |arg| (arg.is_a?(Splat) ? arg.exp : arg).to_s }
          next unless decl.type_vars == args && impl.type_vars.try(&.sort) == args.sort
        else
          next if impl.type_vars || decl.type_vars
        end
        next unless (impl_from = impl.location) && (impl_to = impl.end_location)
        next unless (decl_to = decl.end_location) && (decl_from = decl.location)
        next if decl_from.line_number <= impl_from.line_number <= decl_to.line_number
        first = impl_from.line_number - 1
        last = impl_to.line_number - 1
        header_last = Math.max(first, impl.target.end_location.try(&.line_number).try(&.- 1) || first)
        # The comment lines right above the impl travel with it.
        comment_from = first
        while comment_from > 0 && lines[comment_from - 1].lstrip.starts_with?('#') && !removed.includes?(comment_from - 1)
          comment_from -= 1
        end
        impl_indent = indent_of(lines[first])
        decl_line = lines[decl_from.line_number - 1]
        type_indent = indent_of(decl_line) + "  "
        body = lines[header_last + 1...last]
        while body.first?.try(&.blank?)
          body.shift
        end
        while body.last?.try(&.blank?)
          body.pop
        end
        comments = lines[comment_from...first]
        trait = impl.trait.to_s
        trait += "(#{impl.trait_args.not_nil!.join(", ")})" if impl.trait_args
        block = String.build do |io|
          comments.each { |line| io << reindent(line, impl_indent, type_indent) }
          io << type_indent << "include " << trait << '\n'
          io << '\n' unless body.empty?
          body.each { |line| io << reindent(line, impl_indent + "  ", type_indent) }
        end
        (inserts[decl_to.line_number - 1] ||= [] of String) << block
        (comment_from..last).each { |i| removed << i }
        # One blank line around the removed block is enough.
        if (last + 1) < lines.size && lines[last + 1].blank? && (comment_from == 0 || lines[comment_from - 1].blank?)
          removed << last + 1
        end
        moved += 1
      end
      return nil if moved == 0
      result = String.build do |io|
        lines.each_with_index do |line, i|
          if blocks = inserts[i]?
            previous = lines[i - 1]?
            blocks.each_with_index do |block, j|
              io << '\n' unless j == 0 && previous && (previous.blank? || header?(previous))
              io << block
            end
          end
          io << line unless removed.includes?(i)
        end
      end
      {result, moved}
    end

    # `impl M for X [forall T [has N]]` -> `extend X with M [where T has
    # N]`, one line with no `end` when the body is empty (SPEC 7.8). std's
    # core impls wait for no-reopen stage 3 and are left alone.
    private def self.impls_to_extend(text : String, filename : String) : {String, Int32}?
      return nil unless text.includes?("impl")
      return nil if ::Path[filename].to_posix.to_s.includes?("/src/std/")
      finder = Finder.new
      parser(text, filename).parse.accept finder
      return nil if finder.impls.empty?
      lines = text.lines(chomp: false)
      replaced = {} of Int32 => String
      removed = Set(Int32).new
      finder.impls.each do |(impl, _)|
        next if impl.ris_extend?
        next unless (from = impl.location) && (to = impl.end_location)
        first = from.line_number - 1
        line = lines[first]
        next unless line[from.column_number - 1, 5]? == "impl "
        trait = impl.trait.to_s
        trait += "(#{impl.trait_args.not_nil!.join(", ")})" if impl.trait_args
        header = "extend #{impl.target} with #{trait}"
        if bounds = impl.type_var_bounds
          header += " where " + bounds.map { |name, bound| "#{name} has #{bound}" }.join(", ")
        end
        prefix = line[0, from.column_number - 1]
        # The header is one line; a longer one is left for the warning.
        next unless impl.target.end_location.try(&.line_number) == from.line_number
        if impl.body.is_a?(Nop) && to.line_number - 1 > first &&
           (first + 1...to.line_number - 1).all? { |i| lines[i].blank? }
          replaced[first] = "#{prefix}#{header}\n"
          (first + 1..to.line_number - 1).each { |i| removed << i }
        else
          replaced[first] = "#{prefix}#{header}\n"
        end
      end
      return nil if replaced.empty?
      result = String.build do |io|
        lines.each_with_index do |line, i|
          next if removed.includes?(i)
          io << (replaced[i]? || line)
        end
      end
      {result, replaced.size}
    end

    private def self.header?(line : String) : Bool
      stripped = line.lstrip
      stripped.starts_with?("struct ") || stripped.starts_with?("class ") ||
        stripped.starts_with?("pub ") || stripped.starts_with?("abstract ") ||
        stripped.starts_with?("private ")
    end

    private def self.indent_of(line : String) : String
      line[0, line.size - line.lstrip.size]
    end

    # *line* written at *to* instead of *from*; a blank line stays blank,
    # and a line indented less than *from* (a heredoc) stays as it is.
    private def self.reindent(line : String, from : String, to : String) : String
      return "\n" if line.blank?
      return line unless line.starts_with?(from)
      to + line[from.size..]
    end
  end
end
