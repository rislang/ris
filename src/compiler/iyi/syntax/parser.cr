require "set"
require "./ast"
require "./lexer"
require "./transformer"

module Iyi
  class Parser < Lexer
    enum ParseMode
      Normal
      Lib
      LibStructOrUnion
      Enum
    end

    record Unclosed, name : String, location : Location

    property visibility : Visibility?

    # iyi: whether the source being parsed writes `extend self` for itself
    # where it wants one, so the module header must not supply it. Set when
    # parsing a `.rimod`'s declarations, which carry the fact. See the header
    # handling below.
    property? iyi_module_extends_written = false
    property def_nest : Int32
    # The formatter parses a macro body inside a def with `def_nest` set, so
    # `spec = 1` is a local there; but a constant in that body is fine, as
    # it is in the def's own parse, where the body is macro text.
    property? macro_body_in_def = false
    property fun_nest : Int32
    property type_nest : Int32
    getter? wants_doc : Bool
    @block_arg_name : String?

    def self.parse(str, string_pool : StringPool? = nil, var_scopes = [Set(String).new]) : ASTNode
      new(str, string_pool, var_scopes).parse
    end

    def initialize(str, string_pool : StringPool? = nil, @var_scopes = [Set(String).new], warnings : WarningCollection? = nil)
      super(str, string_pool, warnings)
      @unclosed_stack = [] of Unclosed
      @calls_super = false
      @calls_initialize = false
      @calls_previous_def = false
      @uses_block_arg = false
      @is_macro_def = false
      @assigns_special_var = false
      @def_nest = 0
      @fun_nest = 0
      @type_nest = 0
      @is_constant_assignment = false

      # Keeps track of current call args starting locations,
      # so if we parse a type declaration exactly at those points we
      # know we don't need to declare those as local variables in those scopes.
      @call_args_start_locations = [] of Location
      @temp_arg_count = 0
      @in_macro_expression = false
      @stop_on_yield = 0
      @inside_c_struct = false
      # iyi: true while parsing the immediate body of a trait or an impl, which
      # is the only place `type Elem` declares an associated type rather than
      # calling a method named `type`.
      @inside_trait_or_impl = false
      # ris: true while parsing the immediate body of a `module X`, the only
      # place `expect B` asks for another module (SPEC 7.8).
      @ris_in_module_body = false
      # iyi: depth of `defer` bodies being parsed, which is where `!` is
      # refused (iyi SPEC III.1.4, Appendix B #7).
      @inside_defer = 0
      @wants_doc = false
      @doc_enabled = false
      @no_type_declaration = 0
      @consuming_heredocs = false
      @inside_interpolation = false

      # This flags tells the parser where it has to consider a "do"
      # as belonging to the current parsed call. For example when writing
      #
      # ```
      # foo bar do
      # end
      # ```
      #
      # this flag will be set to false for `foo`, and when parsing
      # `foo`'s arguments it will be set to true. When `bar` is parsed
      # the `do` won't be considered as part of `bar`, and eventually
      # be considered as part of `foo`.
      #
      # If `foo` is written with parentheses, for example:
      #
      # ```
      # foo(bar do
      # end)
      # ```
      #
      # then this flag is set to `true` when parsing `foo`'s arguments.
      @stop_on_do = false
      @assigned_vars = [] of String
      @iyi_nesting = 0
      # ris: SPEC 7.7. The restrictions written `name : T` in the def being
      # parsed, and the `-> R` of the def whose body is being parsed (for
      # `fail`).
      @ris_old_restrictions = [] of ASTNode
      @ris_fail_type = nil.as(ASTNode?)
      # ris: the arguments of a field macro (`getter`, `property`, ...) are
      # being read, where `x: T` declares a field (SPEC 7.7).
      @ris_field_call = false
    end

    # iyi: how deep the parser reads, so that a deep source is refused with a
    # sentence rather than ending the process. The parser descends
    # recursively, and every later pass walks the tree recursively, on the
    # stack the compiler was given; `iyi check` died with "Stack overflow"
    # on 288 unclosed `f(x: ` calls, 500 unclosed `(`, 687 closed calls,
    # 1,000 closed `(`, 906 nested `if`s, and on a chain of 3,750 `+` or
    # `.abs`, and the language server died with it.
    #
    # Two measures, each set by its own overflow. `NESTING_LIMIT` counts
    # the parser's descent - a `(`, a call's argument, a block's statement,
    # an `elsif`, a unary operator, an assigned value, the atom at the
    # bottom: one level each. It sits at under half the unclosed calls,
    # because an error raised that deep unwinds through every level's
    # `ensure`, and on Windows each one raises again on top of the stack
    # (500 unclosed `(` overflowed where 1,000 closed ones read).
    # `DEPTH_LIMIT` is the depth of the tree that results, which a chain
    # grows without the parser descending at all - `a + b + c` is
    # `(a + b) + c` - and sits at under a third of the 3,750 links the
    # passes after the parser overflowed on; `&&`, `elsif`, `case` and
    # unary chains went further. The deepest real code measured, every file
    # of src/, test/cli/, samples/, test/ and the other library's src/, was 23
    # levels of descent (src/std/yaml.ri) and a tree 39 deep.
    NESTING_LIMIT =  128
    DEPTH_LIMIT   = 1000

    # One level of the parser's descent, refused past `NESTING_LIMIT`. Not
    # restored by an `ensure`: a parse that raises is not resumed, and an
    # `ensure` here would be one more re-raise per level on the way out.
    private def iyi_nest(&)
      if (@iyi_nesting += 1) > NESTING_LIMIT
        raise "nesting deeper than #{NESTING_LIMIT} levels: the compiler reads no deeper. Name an inner part with a local variable or a method of its own", @token
      end
      value = yield
      @iyi_nesting -= 1
      value
    end

    # The tree's depth, refused past `DEPTH_LIMIT` (see `NESTING_LIMIT`).
    # One walk of what was read, since a chain's depth is in no single
    # loop that built it: twenty `(` around chains of 60 is 1,200 deep.
    private def iyi_check_depth(node : ASTNode) : ASTNode
      check = DepthCheck.new(DEPTH_LIMIT)
      node.accept check
      if location = check.too_deep
        raise "an expression nested deeper than #{DEPTH_LIMIT} levels: the compiler reads no deeper. A chain of operators or calls nests one level per link; name a part of it with a local variable",
          location.line_number, location.column_number, location.filename || @filename
      end
      node
    end

    # Stops descending at the first node past the limit and keeps the
    # location nearest it.
    private class DepthCheck < Visitor
      getter too_deep : Location? = nil
      @depth = 0
      @location : Location? = nil

      def initialize(@limit : Int32)
      end

      def visit_any(node)
        return false if @too_deep
        @location = node.location || @location
        if @depth == @limit
          @too_deep = @location || Location.new(nil, 1, 1)
          return false
        end
        @depth += 1
        true
      end

      def visit(node : ASTNode)
        true
      end

      def end_visit_any(node)
        @depth -= 1
      end
    end

    def wants_doc=(@wants_doc : Bool)
      @doc_enabled = wants_doc
    end

    # iyi: the tree of what the source says and nothing it implies - the
    # formatter's, which walks the tokens beside the nodes and has no token
    # for the scope an `import x::{a}` makes beside it.
    property iyi_source_only = false

    # iyi: read `using`, the keyword `import x::{a}` replaced, as the node
    # it was, rather than refusing it: `iyi fix` rewrites a file written
    # before the change (`Iyi::UsingRewrite`), and has to read it to.
    property iyi_reads_using = false

    # ris: record a proc literal parameter written `name : T` (SPEC 7.7)
    # in `ris_old_proc_params` rather than refusing it: `ris check --fix`
    # reads the file to rewrite it (`Iyi::SignatureRewrite`).
    property ris_collect_old_params = false
    getter ris_old_proc_params = [] of ASTNode
    # ris: the other old colons (SPEC 7.7): where the type after the colon
    # starts, and what replaces the colon and the space around it (`: `,
    # ` -> `, ` has `).
    getter ris_old_colons = [] of {Location, String}
    # ris: the old module forms (SPEC 7.8), `trait` and `abstract def`:
    # {line, first column, last line, last column, replacement}, columns
    # 1-based and the last one inclusive.
    getter ris_old_module_edits = [] of {Int32, Int32, Int32, Int32, String}

    # ris: whether an old form here is refused or collected: only in a
    # `.ri` file, not a `.rimod` (the compiler wrote it) nor a macro's text.
    private def ris_old_form_file? : Bool
      iyi? && (file = @filename).is_a?(String) && !file.ends_with?(".rimod")
    end

    # ris: `abstract def` (SPEC 7.8); *location* is the word's.
    private def ris_old_abstract(location : Location) : Nil
      return unless ris_old_form_file?
      if @ris_collect_old_params
        @ris_old_module_edits << {location.line_number, location.column_number,
                                  location.line_number, location.column_number + 7, "expect"}
      else
        raise "a required method is written `expect def` (SPEC 7.8); " \
              "`ris check --fix` makes the edit", location
      end
    end

    # ris: `trait X has B` (SPEC 7.8): *location* is the word's, *has* the
    # space before `has` when a requirement follows.
    private def ris_old_trait(location : Location, name : String, has : Location?, supertraits : Array(ASTNode)?) : Nil
      return unless ris_old_form_file?
      expects = supertraits.try(&.map { |supertrait| "expect #{ris_written(supertrait)}" }) || [] of String
      unless @ris_collect_old_params
        body = expects.empty? ? "" : ", with `#{expects.join("`, `")}` in its body"
        raise "a trait is written `module #{name}`#{body} (SPEC 7.8); " \
              "`ris check --fix` makes the edit", location
      end
      @ris_old_module_edits << {location.line_number, location.column_number,
                                location.line_number, location.column_number + 4, "module"}
      return unless has && supertraits && (last = supertraits.last.end_location)
      line = @reader.string.each_line.skip(location.line_number - 1).first? || ""
      indent = line[0, line.size - line.lstrip.size]
      lines = expects.map { |expect| "\n#{indent}  #{expect}" }.join
      @ris_old_module_edits << {has.line_number, has.column_number, last.line_number, last.column_number, lines}
    end

    # ris: after the word `expect` (SPEC 7.8): `:def` for `expect def`,
    # `:module` for `expect B` in a module's body; nil for a call or a
    # variable named `expect`.
    private def ris_expect_follows? : Symbol?
      peek_ahead do
        next_token
        next nil unless @token.type.space?
        next_token_skip_space
        if @token.keyword?(:def)
          :def
        elsif (@token.type.const? || @token.type.op_colon_colon?) && @def_nest == 0 && @type_nest > 0
          :module
        end
      end
    end

    private def parse_ris_expect(kind : Symbol) : ASTNode
      location = @token.location
      doc = @token.doc
      next_token_skip_space
      if kind == :def
        return check_not_inside_def("can't use expect") { parse_def is_abstract: true, doc: doc }
      end
      unless @ris_in_module_body
        raise "`expect #{@token.value}` asks for a module in a module's body; " \
              "a type takes a module with `include #{@token.value}` (SPEC 7.8)", location
      end
      name = parse_iyi_bound
      node = RisExpect.new(name).at(location)
      node.end_location = name.end_location
      node
    end

    # ris: an old spaced colon in a `.ri` file (SPEC 7.7): collected for
    # `ris check --fix`, else refused with *message*, which names the new
    # form. A macro expansion is not refused: its text is the macro's.
    private def ris_old_colon(type : ASTNode, written : String, message : String, location : Location?) : Nil
      # Nor a `.rimod`'s declarations: the compiler wrote them.
      return unless iyi? && (file = @filename).is_a?(String) && !file.ends_with?(".rimod")
      if @ris_collect_old_params
        if at = type.location
          @ris_old_colons << {at, written}
        end
      else
        raise "#{message} (SPEC 7.7); `ris check --fix` makes the edit", location || type.location.not_nil!
      end
    end

    # ris: a bound is `T has Trait` (SPEC 7.7). At the token after the
    # bounded *name*: true when a bound follows, the word or old colon read
    # (an old colon is reported by `ris_old_bound` once the bound is read);
    # the other spellings an agent may try are refused, naming the form.
    private def ris_bound_follows?(name : String) : Symbol?
      if @token.type.ident? && @token.value == "has"
        next_token_skip_space_or_newline
        :has
      elsif @token.type.op_colon?
        next_token_skip_space_or_newline
        :colon
      elsif iyi? && @token.type.symbol? && @token.value.to_s[0]?.try(&.ascii_uppercase?)
        raise "a bound is written `#{name} has #{@token.value}` (SPEC 7.7)", @token
      elsif iyi? && (@token.type.op_lt? || (@token.type.ident? && @token.value.to_s.in?("impl", "is")))
        location = @token.location
        next_token_skip_space_or_newline
        bound = parse_iyi_bound
        raise "a bound is written `#{name} has #{bound}` (SPEC 7.7)", location
      end
    end

    # ris: *node* as written, for a message naming the new form: `UInt8**`,
    # not `::Pointer(::Pointer(UInt8))`.
    private def ris_written(node : ASTNode) : String
      from, to = node.location, node.end_location
      return node.to_s unless from && to && from.line_number == to.line_number
      line = @reader.string.each_line.skip(from.line_number - 1).first?
      line.try(&.[from.column_number - 1, to.column_number - from.column_number + 1]?) || node.to_s
    end

    private def ris_old_bound(kind : Symbol?, name : String, bound : ASTNode, location : Location?) : Nil
      return unless kind == :colon
      ris_old_colon(bound, " has ", "old bound: write `#{name} has #{ris_written(bound)}`", location)
    end

    # iyi: the package this file is a module of, when it is one: its modules
    # live under the package's name (`Mod::ModFile.package_name`), so two
    # packages' `util`s are `Pa::Util` and `Pb::Util` and not one type. A
    # module whose path already begins with the name - `iyi_web/dsl` in
    # `iyi-web` - is where it was. Set for a package's files in a consumer's
    # build and in the package's own alike, so a module has one name
    # wherever it is compiled (`Program#iyi_root_package`).
    property iyi_package_name : String? = nil

    # iyi: the namespace a module of *package* whose in-package path is
    # *segments* lives in, as path segments. The one rule: the header's
    # parse, an import's `::*` and `Program#iyi_module_type` all ask here,
    # so the package's own build and a consumer's cannot name a module two
    # ways.
    def self.iyi_package_segments(package : String?, segments : Array(String)) : Array(String)
      package && segments.first? != package ? [package] + segments : segments
    end

    # Where the import being read ends; see `parse_import_path_segment`.
    @iyi_import_end : Location? = nil

    # Every module header read, wherever it stood; see `apply_module_header`.
    @iyi_module_headers : Array(ModuleHeader)? = nil

    def parse
      next_token_skip_statement_end

      nodes = parse_expressions.tap { iyi_check_eof }
      return nodes if @ris_raw_top
      ris_check_spec_imports(nodes) if @iyi && @filename.is_a?(String)
      nodes = ris_spec_section(nodes) if @ris_spec_blocks
      apply_module_header(iyi_check_depth(nodes))
    end

    # ris: keep a file's spec section in the tree (the formatter, and the
    # test build of step 3). Off, the section is dropped here, before name
    # resolution: `ris build`, `run` and `doc` see no block, no helper and
    # no test-only import (doc/drafts/spec-blocks, 5.6).
    property ris_keep_spec = false
    # ris: `parse` answers the file's top level as written: no header
    # applied, no spec section checked (`ris test` asks if it is a program
    # file, 5.5).
    property ris_raw_top = false

    @ris_exprs_depth = 0
    @ris_spec_blocks : Array(SpecBlock)? = nil

    # A statement of the file's own top level in a `.ri` / `.ri` file.
    private def ris_top_level? : Bool
      @iyi && @filename.is_a?(String) && @ris_exprs_depth == 1 &&
        @def_nest == 0 && @type_nest == 0 && @fun_nest == 0
    end

    private def ris_rest_of_line : String
      text = string
      from = current_pos
      stop = text.byte_index(10, from) || text.bytesize
      text.byte_slice(from, stop - from).rchop('\r')
    end

    private def parse_ris_statement : ASTNode
      if ris_top_level? && @token.type.ident?
        if @token.value == "spec"
          return parse_ris_spec_block
        elsif @token.value == "test" && ris_rest_of_line.matches?(/\A[ \t]+"/)
          # iyi's `test "x" do` is gone (doc/drafts/spec-blocks, D9).
          raise "a check names a SPEC clause: write `spec N.M`; add the " \
                "clause to SPEC.md first if none fits", @token
        elsif @token.keyword?(:def) &&
              ris_rest_of_line.matches?(/\A[ \t]+spec(?=[\s(:;]|\z)/)
          raise "`spec` starts a spec block; name the def otherwise", @token
        end
      end
      parse_multi_assign
    end

    # `spec N.M  # label` NEWLINE statements `end` (5.1).
    private def parse_ris_spec_block : ASTNode
      location = @token.location
      source_start = current_pos - "spec".bytesize
      rest = ris_rest_of_line
      match = rest.match(/\A[ \t]+(\d+(?:\.\d+)+|[a-z_][a-z0-9_]*(?:\/[a-z_][a-z0-9_]*)*\.[1-9][0-9]*)[ \t]*(?:#[ \t]*(.*?))?[ \t]*\z/)
      unless match
        raise ris_spec_shape_error(rest), @token
      end
      clause = match[1]
      label = match[2]?.presence
      self.current_pos = current_pos + rest.bytesize
      next_token
      skip_statement_end
      body = parse_expressions
      check_ident :end
      end_location = token_end_location
      source_end = current_pos
      next_token_skip_space

      blocks = (@ris_spec_blocks ||= [] of SpecBlock)
      ordinal = blocks.count(&.clause.==(clause))
      block = SpecBlock.new(clause, body, label, ordinal, source_start,
        source_end)
      block.at(location)
      block.end_location = end_location
      blocks << block
      block
    end

    private def ris_spec_shape_error(rest : String) : String
      if rest.matches?(/\A[ \t]+"/)
        "a spec block names a SPEC.md clause: `spec 1.2`; the clause text " \
        "is its name"
      elsif rest.matches?(/\A[ \t]+\d+(?:\.\d+)+[ \t]+do\b/)
        "a spec block takes no `do`: write `spec 1.2` alone on its line, " \
        "then its lines, then `end`"
      elsif rest.matches?(/\A[ \t]*(#.*)?\z/)
        "`spec` starts a spec block and needs a SPEC.md clause: `spec 1.2`"
      else
        "`spec` at the start of a top-level line starts a spec block: " \
        "`spec 1.2`, then its lines, then `end`; only a comment may follow " \
        "the clause number. Name anything else otherwise"
      end
    end

    # The spec section (5.4): from the first block to the end of the file
    # only spec blocks, `import` lines and `private def` helpers. Dropped
    # unless `ris_keep_spec`.
    private def ris_spec_section(nodes : ASTNode) : ASTNode
      list =
        case nodes
        when Expressions then nodes.keyword.none? ? nodes.expressions : [nodes] of ASTNode
        else                  [nodes] of ASTNode
        end
      first = list.index(&.is_a?(SpecBlock))
      unless first
        return nodes
      end
      opener = list[first]
      where = "#{ris_short_file(opener.location)}:#{opener.location.try(&.line_number)}"
      above = Set(String).new
      list[0...first].each do |node|
        node = node.exp if node.is_a?(VisibilityModifier)
        above << node.name if node.is_a?(Def)
      end
      list[first..].each do |node|
        next if node.is_a?(SpecBlock) || node.is_a?(ImportDecl)
        if node.is_a?(VisibilityModifier) && node.modifier.private? &&
           (helper = node.exp).is_a?(Def)
          if above.includes?(helper.name)
            raise "the helper `#{helper.name}` would replace the code under " \
                  "proof; rename it", node.location || opener.location.not_nil!
          end
          next
        end
        raise "#{ris_describe(node)} comes after the spec block at #{where}; " \
              "move it above the first `spec`: proofs go at the end of the " \
              "file", node.location || opener.location.not_nil!
      end
      ris_check_todo(list, first)
      return ris_lower_spec(list, first) if @ris_spec_main
      return nodes if @ris_keep_spec
      Expressions.from(list[0...first])
    end

    # ris: `build --spec` (step 3): lower the spec section into a test
    # program (5.2, 5.3, 5.8). Set by the compiler for the entry file only.
    property ris_spec_main = false
    # The clause numbers of ROOT's spec; nil when ROOT has none.
    property ris_spec_clauses : Set(String)? = nil
    # The spec file to name in a refusal: ROOT/SPEC.md.
    property ris_spec_file = "SPEC.md"

    private RIS_SPEC_COMPARISONS = {"==", "!=", "<", "<=", ">", ">="}

    private def ris_block_statements(block : SpecBlock) : Array(ASTNode)
      case body = block.body
      when Nop         then [] of ASTNode
      when Expressions then body.expressions
      else                  [body] of ASTNode
      end
    end

    private def ris_todo_call?(node : ASTNode) : Bool
      node.is_a?(Call) && node.obj.nil? && node.name == "todo"
    end

    # `todo "reason"` only as a block's last top-level line (5.3).
    private def ris_check_todo(list : Array(ASTNode), first : Int32) : Nil
      finder = RisTodoFinder.new
      list.each do |node|
        if node.is_a?(SpecBlock)
          statements = ris_block_statements(node)
          statements.each_with_index do |statement, index|
            if ris_todo_call?(statement)
              if later = statements[(index + 1)..].find { |node| !ris_todo_call?(node) }
                raise "nothing runs after `todo`; move it to the end of the " \
                      "block", later.location || statement.location.not_nil!
              end
              statement.as(Call).args.each(&.accept(finder))
            else
              statement.accept(finder)
            end
          end
        else
          node.accept(finder)
        end
        if found = finder.found
          raise "`todo` marks an unproved clause; put it in a `spec N.M` " \
                "block", found.location || node.location.not_nil!
        end
      end
    end

    private class RisTodoFinder < Visitor
      getter found : Call? = nil

      def visit(node : Call)
        if node.obj.nil? && node.name == "todo"
          @found ||= node
        end
        true
      end

      def visit(node : SpecBlock)
        false
      end

      def visit(node : ASTNode)
        true
      end
    end

    private def ris_spec_text(node : ASTNode) : String
      start = node.location.try(&.line_number) || 1
      stop = node.end_location.try(&.line_number) || start
      lines = (@ris_source_lines ||= string.lines)
      (start..stop).map { |number| lines[number - 1]?.try(&.strip) || "" }
        .join(" ")
    end

    @ris_source_lines : Array(String)? = nil

    private def ris_spec_runtime(name : String, args : Array(ASTNode),
                                 at : ASTNode) : ASTNode
      Call.new(Path.global(["RisSpecRun"]).at(at), name, args).at(at)
    end

    # ris: a `*/spec` module is a package's test vocabulary (5.16): it is
    # imported only in a spec section, below the first block.
    private def ris_check_spec_imports(nodes : ASTNode) : Nil
      list = nodes.is_a?(Expressions) ? nodes.expressions : [nodes] of ASTNode
      list.each do |node|
        break if node.is_a?(SpecBlock)
        return if node.is_a?(ModuleHeader) && node.path.last? == "spec"
        if node.is_a?(ImportDecl) && node.path.size >= 2 && node.path.last == "spec"
          written = node.path.join('/')
          raise "#{written} is test vocabulary; import it after the first " \
                "`spec` block", node.location.not_nil!
        end
      end
    end

    # ris: a program file (5.5) is one with a top-level statement other
    # than a declaration before its spec section.
    def self.ris_program_file?(list : Array(ASTNode)) : Bool
      list.each do |node|
        break if node.is_a?(SpecBlock)
        return true unless ris_declaration?(node)
      end
      false
    end

    # What a program file's test build keeps (5.5).
    def self.ris_declaration?(node : ASTNode) : Bool
      node = node.exp if node.is_a?(VisibilityModifier)
      case node
      when ModuleHeader, ImportDecl, UsingDecl, Require, Def, Macro,
           ClassDef, ModuleDef, EnumDef, LibDef, Alias, AnnotationDef,
           Annotation, CStructOrUnionDef, FunDef, TypeDef, TraitDef, ImplDef, Nop, SpecBlock
        true
      when MacroLiteral, MacroIf
        ris_macro_declarations?(node)
      when Expressions
        if node.expressions.any? { |child| child.is_a?(MacroLiteral) }
          ris_macro_declarations?(node)
        else
          node.expressions.all? { |child| ris_declaration?(child) }
        end
      when Assign
        node.target.is_a?(Path)
      else
        false
      end
    end

    # Parse complete alternatives, not fragments on either side of a
    # nested macro branch (which may sit inside a class or module).
    private def self.ris_macro_declarations?(node : ASTNode) : Bool
      sources = ris_macro_sources(node)
      return false unless sources
      # The branches are the text of the file the macro sits in, so they
      # read by its dialect.
      file = node.location.try(&.filename)
      sources.all? do |source|
        begin
          branch = Parser.new(source)
          branch.filename = file
          ris_declaration?(branch.parse)
        rescue SyntaxException
          false
        end
      end
    end

    private def self.ris_macro_sources(node : ASTNode) : Array(String)?
      case node
      when Nop
        [""]
      when MacroLiteral
        [node.value]
      when MacroIf
        left = ris_macro_sources(node.then)
        right = ris_macro_sources(node.else)
        left && right ? left + right : nil
      when Expressions
        sources = [""]
        node.expressions.each do |child|
          parts = ris_macro_sources(child)
          return nil unless parts
          sources = sources.flat_map { |prefix| parts.map { |part| prefix + part } }
        end
        sources
      else
        nil
      end
    end

    def self.ris_literal?(node : ASTNode) : Bool
      case node
      when NumberLiteral, StringLiteral, CharLiteral, BoolLiteral,
           NilLiteral, SymbolLiteral, RegexLiteral
        true
      else
        false
      end
    end

    # The program's name: the last segment of `module a/blog`, else the
    # file's base name (5.7).
    private def ris_program_name(list : Array(ASTNode)) : String
      if header = list.find(&.is_a?(ModuleHeader))
        return header.as(ModuleHeader).path.last
      end
      file = @filename
      file.is_a?(String) ? File.basename(file).sub(/\.(ri|iyi)\z/i, "") : "program"
    end

    # Drops a program file's top-level code; a kept declaration using a
    # name only that code sets is refused (5.5).
    private def ris_program_declarations(list : Array(ASTNode), file : String,
                                         program : String) : Array(ASTNode)
      kept = [] of ASTNode
      vars = Set(String).new
      consts = Set(String).new
      list.each do |node|
        if Parser.ris_declaration?(node)
          kept << node
          next
        end
        case node
        when Assign
          case target = node.target
          when Var  then vars << target.name
          when Path then consts << target.names.last if target.names.size == 1
          end
        when MultiAssign
          node.targets.each { |target| vars << target.name if target.is_a?(Var) }
        end
      end
      unless vars.empty? && consts.empty?
        kept.each do |node|
          finder = RisDroppedFinder.new(vars, consts)
          node.accept(finder)
          if found = finder.found
            raise "`#{found[0]}` is set by #{File.basename(file)}'s top-level " \
                  "code, which spec blocks do not run; reach it through " \
                  "`#{program}` or move it into a def", found[1]
          end
        end
      end
      kept
    end

    private class RisDroppedFinder < Visitor
      getter found : {String, Location}? = nil

      def initialize(@vars : Set(String), @consts : Set(String))
      end

      def visit(node : Path)
        if @found.nil? && node.names.size == 1 && @consts.includes?(node.names[0]) &&
           (location = node.location)
          @found = {node.names[0], location}
        end
        true
      end

      def visit(node : Call)
        if @found.nil? && node.obj.nil? && node.args.empty? && !node.block &&
           @vars.includes?(node.name) && (location = node.location)
          @found = {node.name, location}
        end
        true
      end

      def visit(node : Var)
        if @found.nil? && @vars.includes?(node.name) && (location = node.location)
          @found = {node.name, location}
        end
        true
      end

      def visit(node : ASTNode)
        true
      end
    end

    # A local, parameter or helper with a name the spec section owns:
    # `tmp`, and in a program file the module's name (5.7).
    private class RisNameFinder < Visitor
      getter found : {String, Location}? = nil

      def initialize(@names : Array(String))
      end

      private def hit(name : String, node : ASTNode) : Nil
        if @found.nil? && @names.includes?(name) && (location = node.location)
          @found = {name, location}
        end
      end

      def visit(node : Assign)
        target = node.target
        hit(target.name, node) if target.is_a?(Var)
        true
      end

      def visit(node : OpAssign)
        target = node.target
        hit(target.name, node) if target.is_a?(Var)
        true
      end

      def visit(node : MultiAssign)
        node.targets.each { |target| hit(target.name, target) if target.is_a?(Var) }
        true
      end

      def visit(node : TypeDeclaration)
        var = node.var
        hit(var.name, node) if var.is_a?(Var)
        true
      end

      def visit(node : Def)
        hit(node.name, node)
        node.args.each { |arg| hit(arg.name, arg) }
        true
      end

      def visit(node : Block)
        node.args.each { |arg| hit(arg.name, arg) }
        true
      end

      def visit(node : ASTNode)
        true
      end
    end

    # In a block of a program file the module's name runs the program:
    # `demo(...)` gets the block's `tmp` first; `demo.start(...)` and `demo`
    # alone as a call's argument are the program itself (5.7).
    # In every block `tmp` is the block's local, though the parser read it
    # as a call: nothing assigned it in the source.
    private class RisProgramRewriter < Transformer
      def initialize(@name : String?)
      end

      private def mine?(node : ASTNode) : Bool
        node.is_a?(Call) && !@name.nil? && node.obj.nil? && node.name == @name &&
          node.block.nil? && node.block_arg.nil?
      end

      private def tmp?(node : Call) : Bool
        node.obj.nil? && node.name == "tmp" && node.args.empty? &&
          node.named_args.nil? && node.block.nil? && node.block_arg.nil?
      end

      private def bare?(node : ASTNode) : Bool
        mine?(node) && node.as(Call).args.empty? && node.as(Call).named_args.nil?
      end

      private def program(at : ASTNode) : ASTNode
        Call.new(Path.new(["RisProgram"]).at(at), "new",
          [StringLiteral.new(@name.not_nil!).at(at), Var.new("tmp").at(at)] of ASTNode).at(at)
      end

      def transform(node : Call)
        return Var.new("tmp").at(node) if tmp?(node)
        if mine?(node)
          node.args = node.args.map { |arg| arg.transform(self).as(ASTNode) }
          node.named_args.try &.each { |named| named.value = named.value.transform(self) }
          node.args.unshift(Var.new("tmp").at(node))
          return node
        end
        if (receiver = node.obj) && bare?(receiver) && node.name == "start"
          node.obj = program(receiver)
          node.args = node.args.map { |arg| arg.transform(self).as(ASTNode) }
          node.named_args.try &.each { |named| named.value = named.value.transform(self) }
          # Made in the block's scope, stopped at its end (5.7).
          return Call.new(Var.new("tmp").at(node), "started", [node] of ASTNode).at(node)
        elsif receiver = node.obj
          node.obj = receiver.transform(self)
        end
        operator = !(node.name[0].ascii_letter? || node.name[0] == '_')
        node.args = node.args.map do |arg|
          (!operator && bare?(arg) ? program(arg) : arg.transform(self)).as(ASTNode)
        end
        node.named_args.try &.each do |named|
          named.value = bare?(named.value) ? program(named.value) : named.value.transform(self)
        end
        node.block = node.block.try &.transform(self).as(Block)
        node
      end
    end

    # Pure library proofs must not acquire ris_spec's filesystem imports:
    # path -> ris_spec -> dir -> path is otherwise a synthetic cycle.
    private class RisSpecCoreFinder < Visitor
      getter needed = false

      def visit(node : Call)
        @needed = true if node.obj.nil? && node.name.in?("tmp", "free_port")
        true
      end

      def visit(node : Path)
        @needed = true if node.names.any? do |name|
                            name.in?("RisTmp", "RisRun", "RisProcess", "RisProgram")
                          end
        true
      end

      def visit(node : ASTNode)
        true
      end
    end

    private def ris_lower_spec(list : Array(ASTNode), first : Int32) : ASTNode
      file = (name = @filename).is_a?(String) ? Iyi.relative_filename(name) : "?"
      program = Parser.ris_program_file?(list) ? ris_program_name(list) : nil
      kept = program ? ris_program_declarations(list[0...first], file, program) : list[0...first].dup
      owned = program ? ["tmp", program] : ["tmp"]
      finder = RisNameFinder.new(owned)
      list[first..].each do |node|
        node.accept(finder)
        if found = finder.found
          if found[0] == "tmp"
            raise "`tmp` is the block's temporary directory in a spec block; " \
                  "rename the local", found[1]
          end
          raise "`#{found[0]}` runs the program in a spec block; rename the " \
                "local", found[1]
        end
      end
      core_finder = RisSpecCoreFinder.new
      list[first..].each(&.accept(core_finder))
      needs_core = !program.nil? || core_finder.needed
      if needs_core
        # The core of every block, test-only: after the header (5.7).
        core = Parser.new("import std/ris_spec::{RisTmp, RisRun, RisProcess, RisProgram, free_port}\n")
        core.filename = @filename
        at = list[first]
        imported = core.parse
        imported = imported.is_a?(Expressions) ? imported.expressions : [imported] of ASTNode
        imported.each(&.location=(at.location))
        header = kept.index(&.is_a?(ModuleHeader))
        kept.insert_all(header ? header + 1 : 0, imported)
      end
      if program
        runner_text = "private def #{program}(tmp: RisTmp, *args, stdin: String = \"\", " \
                      "env: Hash(String, String) = {} of String => String) -> RisRun\n" \
                      "  RisProgram.new(#{program.inspect}, tmp).run(args, stdin, env)\nend\n"
        runner_parser = Parser.new(runner_text)
        runner_parser.filename = @filename
        runner = runner_parser.parse
        runner_def = runner.is_a?(VisibilityModifier) ? runner.exp : runner
        runner_def.as(Def).ris_spec_runner = true
        kept << runner
      end
      rewriter = RisProgramRewriter.new(program)
      main = [] of ASTNode
      temp = 0
      list[first..].each do |node|
        unless node.is_a?(SpecBlock)
          kept << node
          next
        end
        block = node
        where = "spec #{block.clause} at #{file}:#{block.location.try(&.line_number)}"
        ris_check_clause(block)
        index = main.size
        # `tmp`, removed with the block's processes when it ends (5.7).
        body = [] of ASTNode
        if needs_core
          body << Assign.new(Var.new("tmp").at(block),
            Call.new(Path.new(["RisTmp"]).at(block), "new").at(block)).at(block)
          body << Defer.new(Call.new(Var.new("tmp").at(block), "close").at(block)).at(block)
        end
        typed = [] of ASTNode
        typed_lines = [] of Int32
        asserts = 0
        has_todo = false
        ris_block_statements(block).each do |statement|
          statement = statement.transform(rewriter)
          line = statement.location.try(&.line_number) || 0
          text = StringLiteral.new(ris_spec_text(statement))
          site = [text, StringLiteral.new(file), NumberLiteral.new(line.to_s)] of ASTNode
          case statement
          when Assign, OpAssign, MultiAssign, TypeDeclaration
            body << statement
          when Call
            if ris_todo_call?(statement)
              has_todo = true
              body << ris_spec_runtime("todo", statement.args, statement)
            elsif (left = statement.obj) && statement.args.size == 1 &&
                  !statement.block && !statement.named_args &&
                  RIS_SPEC_COMPARISONS.includes?(statement.name)
              typed << TypeOf.new([statement.clone] of ASTNode).at(statement)
              typed_lines << line
              asserts += 1
              temp += 1
              l = "__ris_l#{temp}"
              r = "__ris_r#{temp}"
              body << Assign.new(Var.new(l).at(left), left).at(left)
              right = statement.args[0]
              body << Assign.new(Var.new(r).at(right), right).at(right)
              compared = Call.new(Var.new(l).at(statement), statement.name,
                [Var.new(r).at(statement)] of ASTNode).at(statement)
              body << ris_spec_runtime("compare",
                [compared, Var.new(l).at(statement), Var.new(r).at(statement)] of ASTNode + site,
                statement)
            elsif (left = statement.obj) && statement.args.size == 1 &&
                  !statement.block && statement.name == "=~"
              asserts += 1
              body << ris_spec_runtime("match",
                [left, statement.args[0]] of ASTNode + site, statement)
            else
              typed << TypeOf.new([statement.clone] of ASTNode).at(statement)
              typed_lines << line
              body << ris_spec_runtime("line",
                [statement] of ASTNode + site + [BoolLiteral.new(true)] of ASTNode,
                statement)
            end
          else
            typed << TypeOf.new([statement.clone] of ASTNode).at(statement)
            typed_lines << line
            body << ris_spec_runtime("line",
              [statement] of ASTNode + site + [BoolLiteral.new(false)] of ASTNode,
              statement)
          end
        end
        if typed.empty? && asserts == 0 && !has_todo
          raise "#{where} checks nothing; add a line that is a Bool", block.location.not_nil!
        end
        unless typed.empty?
          check = "__ris_spec_check_#{index}"
          kept << ris_spec_check_def(check, where, typed_lines,
            asserts == 0 && !has_todo)
          tuple = Generic.new(Path.global(["Tuple"]).at(block), typed).at(block)
          call = Call.new(nil, check, [tuple] of ASTNode).at(block)
          if has_todo
            body.insert(body.size - 1, call)
          else
            body << call
          end
        end
        runner = "__ris_spec_block_#{index}"
        definition = Def.new(runner, [] of Arg, Expressions.from(body)).at(block)
        kept << VisibilityModifier.new(Visibility::Private, definition).at(block)
        start = [StringLiteral.new(block.clause), NumberLiteral.new(block.ordinal.to_s),
                 StringLiteral.new(file),
                 NumberLiteral.new((block.location.try(&.line_number) || 0).to_s)] of ASTNode
        run = Call.new(Path.global(["RisSpecRun"]).at(block), "block", start,
          Block.new(body: Call.new(nil, runner).at(block)).at(block)).at(block)
        main << run
      end
      main << ris_spec_runtime("finish", [] of ASTNode, list[first])
      Expressions.from(kept + main)
    end

    # A refusal needs the types, so it is a macro in a generic def the
    # block calls with a Tuple of its candidate lines' types (5.2).
    private def ris_spec_check_def(name : String, where : String,
                                   lines : Array(Int32), needs_bool : Bool) : ASTNode
      text = String.build do |io|
        io << "private def " << name << "(t: T.class) forall T\n"
        lines.each_with_index do |line, index|
          io << "  {% if T.type_vars[" << index << "].union? && T.type_vars[" << index
          io << "].union_types.includes?(Bool) %}{% raise \"" << where << ": line " << line
          io << " may be nil; write `x == true`\" %}{% end %}\n"
        end
        if needs_bool
          io << "  {% unless T.type_vars.includes?(Bool) %}{% raise \"" << where
          io << " checks nothing; add a line that is a Bool\" %}{% end %}\n"
        end
        io << "end\n"
      end
      parser = Parser.new(text)
      parser.filename = @filename
      parser.parse
    end

    private def ris_check_clause(block : SpecBlock) : Nil
      clauses = @ris_spec_clauses
      if clauses.nil?
        raise "no clause #{block.clause}: there is no spec at this project's " \
              "root; create #{@ris_spec_file} with clause #{block.clause} first",
          block.location.not_nil!
      end
      unless clauses.includes?(block.clause)
        raise "no clause #{block.clause} in #{@ris_spec_file}; add it there " \
              "first, or name the clause this proves", block.location.not_nil!
      end
    end

    private def ris_short_file(location : Location?) : String
      file = location.try(&.filename)
      file.is_a?(String) ? File.basename(file) : "this file"
    end

    private def ris_describe(node : ASTNode) : String
      prefix = ""
      if node.is_a?(VisibilityModifier)
        prefix = "#{node.modifier.to_s.downcase} "
        node = node.exp
      end
      case node
      when Def       then "`#{prefix}def #{node.name}`"
      when ClassDef  then "`#{prefix}#{node.struct? ? "struct" : "class"} #{node.name}`"
      when ModuleDef then "`#{prefix}module #{node.name}`"
      when EnumDef   then "`#{prefix}enum #{node.name}`"
      else
        text = node.to_s.lines.first? || ""
        text = "#{text[0, 40]}…" if text.size > 40
        "`#{prefix}#{text}`"
      end
    end

    # iyi: what is left once every top-level expression is read is a
    # keyword nothing opened. "expecting token 'EOF', not 'end'" named the
    # token the parser wanted, not the one the person had one too many of.
    private def iyi_check_eof : Nil
      return if @token.type.eof?
      if @token.type.ident?
        case @token.value
        when Keyword::END
          if lookalike = @iyi_def_lookalike
            raise "unexpected 'end': nothing is open for it to close - `#{lookalike[0]}` at line #{lookalike[1].try(&.line_number)} is a call here, not a keyword, and a function is `def name(args) -> Type`", @token
          end
          raise "unexpected 'end': nothing is open for it to close", @token
        when Keyword::ELSE, Keyword::ELSIF
          raise "unexpected '#{@token}': no `if` is open for it", @token
        when Keyword::WHEN, Keyword::IN
          # iyi: `in` with no `case` open is usually not a `case` at all.
          # `for i in 0..3` is the loop every other language writes, and
          # the answer it drew named a construct nobody had typed.
          if match = @iyi_match_lookalike
            raise "unexpected '#{@token}': #{iyi_no_match(match)}", @token
          end
          if (lookalike = @iyi_for_lookalike) && @token.value == Keyword::IN
            raise "unexpected 'in': `for` at line #{lookalike[1].try(&.line_number)} is a call here, " \
                  "not a keyword - a range iterates with `(0..3).each do |i| ... end` and a " \
                  "collection with `xs.each do |x| ... end`", @token
          end
          raise "unexpected '#{@token}': no `case` is open for it", @token
        else
          # Not a keyword with a construct to belong to.
        end
      end
      check :EOF
    end

    # iyi: `module app/greeter` scopes everything after it in the file.
    #
    # Desugared here rather than in semantic analysis, because a header
    # applies to the rest of the file while `current_type` is managed with
    # nested blocks — the two do not line up. Rewriting
    #
    #     module app/greeter
    #     <rest>
    #
    # into `ModuleDef(App::Greeter, <rest>)` means the whole semantic phase
    # needs no changes at all.
    #
    # NOTE: path segments are capitalised to form the namespace, because
    # Crystal type names must be constants. `app/greeter` is reachable as
    # `App::Greeter`. That mismatch between how a module is declared and how
    # it is named is a wart the spec still has to settle.
    private def apply_module_header(nodes : ASTNode) : ASTNode
      expressions =
        case nodes
        # iyi: a `begin ... end` around the whole file is one expression of
        # it, not its list: a header inside one was taken for the file's, and
        # the `begin` went missing from the tree.
        when Expressions then nodes.keyword.none? ? nodes.expressions : [nodes] of ASTNode
        else                  [nodes] of ASTNode
        end

      # ris: `@[Ffi]` above the header marks the module an FFI boundary.
      # It is the header's, not a node of the file, so nothing else takes it.
      if (mark = expressions[0]?).is_a?(Annotation) && mark.path.names == ["Ffi"] &&
         (marked = expressions[1]?).is_a?(ModuleHeader)
        marked.ffi = mark
        expressions = expressions[1..]
        nodes = Expressions.from(expressions)
      end

      # ris: `@[NoSpec("reason")]` as the file's first statement marks the
      # module for `ris check spec` (SPEC 6.8); no node of the file takes it.
      # A def directly under it takes it; a blank line between makes it
      # the module's.
      if (mark = expressions[0]?).is_a?(Annotation) && mark.path.names == ["NoSpec"] &&
         (!(after = expressions[1]?).is_a?(Def | Annotation | VisibilityModifier) ||
         ((at = after.location) && (ends = mark.end_location) && at.line_number > ends.line_number + 1))
        # Above a header the header keeps it; in a headerless file (the
        # compiler's runtime) only the formatter's parse keeps the node.
        expressions[1]?.as?(ModuleHeader).try(&.nospec=(mark))
        unless @ris_keep_spec && !expressions[1]?.is_a?(ModuleHeader)
          expressions = expressions[1..]
          nodes = expressions.empty? ? Nop.new : Expressions.from(expressions)
        end
      end

      # iyi: one file, one module (R-1, IV.6). A second header was accepted and
      # quietly wrong: the file emitted a single artifact under the first
      # module's name carrying *both* modules' exports, so the second module's
      # functions were exported by the first and the second had no artifact at
      # all. A module's path is its file's path, and a file has one path.
      expressions.each_with_index do |node, index|
        next if index == 0 || !node.is_a?(ModuleHeader)
        location = node.location
        first = expressions.first
        # A header after an `import` or a declaration is the file's only
        # header in the wrong place, and was told the file "already declares
        # `no module`" and that `app/main` belongs in `app/main.ri` — said
        # to `app/main.ri`.
        unless first.is_a?(ModuleHeader)
          raise "the `module` header comes first in a file: `module #{node.path.join('/')}` " \
                "goes above every `import` and declaration, with only comments " \
                "before it (iyi SPEC R-1, IV.6)",
            location.try(&.line_number) || 1, location.try(&.column_number) || 1
        end
        raise "a file declares one module, and this one already declares " \
              "`#{first.path.join('/')}`. " \
              "A module is a compilation unit and its path is its file's path " \
              "(iyi SPEC R-1, IV.6), so `#{node.path.join('/')}` belongs in " \
              "`#{node.path.join('/')}.ri`",
          location.try(&.line_number) || 1, location.try(&.column_number) || 1
      end

      # iyi: and the header is the file's first statement, not something a body
      # holds. `module bar` inside a `class`, an `if` or a `begin` parsed as a
      # header and was then dropped without a word - the `def`s under it went
      # to the class, and `fmt` raised on the one inside a `begin`.
      @iyi_module_headers.try &.each do |nested|
        next if expressions.any?(&.same?(nested))
        location = nested.location
        written = nested.path.join('/')
        raise "`module #{written}` is a module header, and a header is the first statement " \
              "of its file, outside every `begin`, `if`, `class` and `def` (iyi SPEC R-1). " \
              "A module inside a type is named by a constant: `module #{nested.path.map(&.camelcase).join("::")}`",
          location.try(&.line_number) || 1, location.try(&.column_number) || 1
      end

      scoped = iyi_scope_imported_names(expressions)
      unless scoped.same?(expressions)
        expressions = scoped
        nodes = Expressions.from(expressions)
      end

      header = expressions.first?
      return nodes unless header.is_a?(ModuleHeader)

      rest = expressions[1..]

      # `import` stays at FILE level, outside the namespace. An imported file
      # carries its own `module` header, and processing it while scoped inside
      # this module would nest the two — `app/main` importing `app/greeter`
      # would create `App::Main::App::Greeter`.
      #
      # The scope an `import x::{a}` makes deliberately stays INSIDE, because
      # it affects name resolution within this module and should not leak to
      # whoever imports it: the import goes out, its `UsingDecl` goes to the
      # top of the module's body.
      # A `require` comes out with them, and for a plainer reason than
      # `import`'s: a require is file level in Crystal, and leaving it inside
      # the module this header desugars to loaded the required file *into* the
      # module. `require "json"` under `module web` made json's `class String`
      # mean `Web::String`, and the error was about a type nobody wrote.
      directives = [] of ASTNode
      scopes = [] of ASTNode
      while (first = rest.first?) && (first.is_a?(ImportDecl) || first.is_a?(Require) || first.is_a?(UsingDecl))
        node = rest.shift
        node.is_a?(UsingDecl) ? scopes << node : directives << node
      end

      segments = Parser.iyi_package_segments(@iyi_package_name, header.path)
      path = Path.new(segments.map(&.camelcase))
      path.at(header)

      # `extend self` so a module-level `pub def` is callable on the module
      # (`App::Greeter.polite`) rather than being an instance method of it.
      # In iyi a module is a compilation unit, not a mixin, so its functions
      # belong to the module itself.
      #
      # Except where the source writes its own, which a `.rimod`'s declarations
      # do. Those may be of a module of the *other* language, where a module is
      # a mixin: `module Random` has `abstract def next_u` for its includers to
      # answer, and extending it anyway put it into its own metaclass, which
      # answers nothing — `abstract def Random#next_u() must be implemented by
      # Random:Module`, on a program whose only line was `import random`. Plain
      # Crystal refuses `extend self` beside an `abstract def` for the same
      # reason. A module of iyi's own carries the fact the same way and writes
      # the line; see `Artifact#module_extends_self`.
      body =
        if iyi_module_extends_written?
          scopes + rest
        else
          [Extend.new(Self.new).at(header)] of ASTNode + scopes + rest
        end

      module_def = ModuleDef.new(path, Expressions.from(body))
      module_def.iyi_unit = true
      module_def.at(header)
      # The module is the rest of the file, and it ends where the file's last
      # expression does. It ended at the header's own line, and a tool that
      # asks whether the cursor is inside a node before looking into it -
      # `definition` in an editor, `tool implementations` - never looked into
      # the module: a call in a `module main` file's top-level code went
      # nowhere, where the same call inside a `def`, or in a file with no
      # header, found its target.
      module_def.end_location = rest.reverse_each.compact_map(&.end_location).first? || header.end_location

      Expressions.from([header] of ASTNode + directives + [module_def] of ASTNode)
    end

    # iyi: `import x::{a, b}` and `import x::*` load the module and bring
    # names into scope; the second half is a `UsingDecl`, made here and put
    # beside the import, in the file's top level and in the bodies of the
    # types it declares - wherever an import can stand. The import is what
    # the source says; the scope is what it implies, so a tree for the
    # source alone (`iyi_source_only`) has none.
    private def iyi_scope_imported_names(expressions : Array(ASTNode)) : Array(ASTNode)
      return expressions if @iyi_source_only
      expressions.each do |node|
        node = node.exp if node.is_a?(VisibilityModifier)
        next unless node.is_a?(ClassDef) || node.is_a?(ModuleDef)
        body = node.body
        list = body.is_a?(Expressions) ? body.expressions : [body] of ASTNode
        scoped = iyi_scope_imported_names(list)
        node.body = Expressions.from(scoped) unless scoped.same?(list)
      end
      return expressions unless expressions.any? { |node| node.is_a?(ImportDecl) && node.scopes? }

      result = [] of ASTNode
      expressions.each do |node|
        result << node
        next unless node.is_a?(ImportDecl) && node.scopes?
        scope = UsingDecl.new(node.path.dup, node.glob? ? nil : node.names.dup, node.name_locations.dup)
        scope.at(node)
        scope.end_location = node.end_location
        result << scope
      end
      result
    end

    def parse(mode : ParseMode)
      case mode
      when .normal?
        parse
      when .lib?
        iyi_check_depth parse_lib_body
      when .lib_struct_or_union?
        iyi_check_depth parse_c_struct_or_union_body
      else
        iyi_check_depth parse_enum_body
      end
    end

    def parse_expressions
      preserve_stop_on_do { parse_expressions_internal }
    end

    def parse_expressions_internal
      if end_token?
        return Nop.new
      end

      @ris_exprs_depth += 1
      begin
        exp = parse_ris_statement

        slash_is_regex!
        skip_statement_end

        if end_token?
          return exp
        end

        exps = [] of ASTNode
        exps.push exp

        loop do
          exps << parse_ris_statement
          skip_statement_end
          break if end_token?
        end

        Expressions.from(exps)
      ensure
        @ris_exprs_depth -= 1
      end
    end

    def parse_multi_assign
      location = @token.location

      if @token.type.op_star?
        lhs_splat = {index: 0, location: @token.location}
        next_token_skip_space
      end

      last = parse_expression
      skip_space

      last_is_target = multi_assign_target?(last) || multi_assign_middle?(last)

      case @token.type
      when .op_comma?
        unless last_is_target
          unexpected_token if lhs_splat
          raise "Multiple assignment is not allowed for constants" if last.is_a?(Path)
          unexpected_token
        end
      when .newline?, .op_semicolon?
        unexpected_token if lhs_splat && !multi_assign_middle?(last)
        return last unless lhs_splat
      else
        if end_token?
          unexpected_token if lhs_splat && !multi_assign_middle?(last)
          return last unless lhs_splat
        else
          unexpected_token
        end
      end

      exps = [] of ASTNode
      exps << last

      i = 0
      assign_index = -1

      while @token.type.op_comma?
        if assign_index == -1 && multi_assign_middle?(last)
          assign_index = i
        end

        i += 1

        next_token_skip_space_or_newline
        if @token.type.op_star?
          if assign_index == -1
            raise "splat assignment already specified" if lhs_splat
            lhs_splat = {index: i, location: @token.location}
          else
            unexpected_token
          end
          next_token_skip_space
        end

        last = parse_op_assign(allow_ops: false)
        if assign_index == -1 && !multi_assign_target?(last) && !multi_assign_middle?(last)
          unexpected_token
        end

        exps << last
        skip_space
      end

      if assign_index == -1 && multi_assign_middle?(last)
        assign_index = i
      end

      if assign_index == -1
        unexpected_token
      end

      targets = exps[0...assign_index].map { |exp| multi_assign_left_hand(exp) }

      assign = exps[assign_index]
      values = [] of ASTNode

      case assign
      when Assign
        targets << multi_assign_left_hand(assign.target)
        values << assign.value
      when Call
        assign.name = assign.name.byte_slice(0, assign.name.bytesize - 1)
        targets << assign
        values << assign.args.pop
      else
        raise "BUG: multi_assign index expression can only be Assign or Call"
      end

      if lhs_splat
        lhs_splat_location = lhs_splat[:location]
        lhs_splat_index = lhs_splat[:index]
        targets[lhs_splat_index] = Splat.new(targets[lhs_splat_index]).at(lhs_splat_location)
      end

      values.concat exps[assign_index + 1..-1]
      if values.size != 1
        if lhs_splat
          raise "Multiple assignment count mismatch", location if targets.size - 1 > values.size
        else
          raise "Multiple assignment count mismatch", location if targets.size != values.size
        end
      end

      multi = MultiAssign.new(targets, values).at(location)
      parse_expression_suffix multi, location
    end

    def multi_assign_target?(exp)
      case exp
      when Underscore, Var, InstanceVar, ClassVar, Global
        true
      when Call
        !exp.has_parentheses? && !exp.block && (!exp.has_any_args? || exp.name == "[]")
      else
        false
      end
    end

    def multi_assign_middle?(exp)
      case exp
      when Assign
        true
      when Call
        Lexer.setter?(exp.name) || exp.name == "[]="
      else
        false
      end
    end

    def multi_assign_left_hand(exp)
      if exp.is_a?(Path)
        raise "can't assign to constant in multiple assignment", exp.location.not_nil!
      end

      if exp.is_a?(Call)
        case obj = exp.obj
        when Nil
          if exp.args.empty?
            iyi_refuse_global_local(exp)
            exp = Var.new(exp.name).at(exp)
          end
        when Global
          if obj.name == "$~" && exp.name == "[]"
            raise "global match data cannot be assigned to", obj.location.not_nil!
          end
        end
      end

      if exp.is_a?(Var)
        if exp.name == "self"
          raise "can't change the value of self", exp.location.not_nil!
        end
        push_var exp
      end
      exp
    end

    def parse_expression
      location = @token.location
      atomic = parse_op_assign
      parse_expression_suffix atomic, location
    end

    def parse_expression_suffix(atomic, location)
      while true
        case @token.type
        when .space?
          next_token
        when .ident?
          case @token.value
          when Keyword::IF
            atomic = parse_expression_suffix(location) { |exp| If.new(exp, atomic) }
          when Keyword::UNLESS
            atomic = parse_expression_suffix(location) { |exp| Unless.new(exp, atomic) }
          when Keyword::WHILE
            raise "trailing `while` is not supported", @token
          when Keyword::UNTIL
            raise "trailing `until` is not supported", @token
          when Keyword::RESCUE
            rescue_location = @token.location
            next_token_skip_space
            rescue_body = parse_op_assign
            rescues = [Rescue.new(rescue_body).at(rescue_location).at_end(rescue_body)] of Rescue
            if atomic.is_a?(Assign)
              atomic.value = ex = ExceptionHandler.new(atomic.value, rescues)
            else
              atomic = ex = ExceptionHandler.new(atomic, rescues)
            end
            ex.at(location).at_end(rescue_body)
            ex.suffix = true
          when Keyword::ENSURE
            ensure_location = @token.location
            next_token_skip_space
            ensure_body = parse_op_assign
            if atomic.is_a?(Assign)
              atomic.value = ex = ExceptionHandler.new(atomic.value, ensure: ensure_body)
            else
              atomic = ex = ExceptionHandler.new(atomic, ensure: ensure_body)
            end
            ex.at(location).at_end(ensure_body)
            ex.ensure_location = ensure_location
            ex.suffix = true
          else
            break
          end
        when .op_rparen?, .op_comma?, .op_semicolon?, .op_percent_rcurly?, .newline?, .eof?
          break
        else
          if end_token?
            break
          else
            unexpected_token
          end
        end
      end
      atomic
    end

    def parse_expression_suffix(location, &)
      slash_is_regex!
      next_token_skip_statement_end
      exp = parse_op_assign_no_control
      (yield exp).at(location).at_end(exp)
    end

    # iyi: `::name` looks a method up at the top level, and an assignment
    # makes a local; `::name = 1` was parsed as `name = 1` with the `::`
    # dropped, and the formatter, which reads the source it was written
    # from, died on the `::` the tree no longer had.
    private def iyi_refuse_global_local(atomic : ASTNode) : Nil
      return unless atomic.is_a?(Call) && atomic.global? && atomic.obj.nil? && atomic.args.empty?
      raise "`::#{atomic.name}` is not a variable: `::` looks a method up at the top level, and a local variable is assigned without it, `#{atomic.name} = ...`", atomic.location.not_nil!
    end

    def parse_op_assign_no_control(allow_ops = true, allow_suffix = true)
      check_void_expression_keyword
      parse_op_assign(allow_ops, allow_suffix)
    end

    def parse_op_assign(allow_ops = true, allow_suffix = true)
      doc = @token.doc
      location = @token.location
      start_token = @token

      atomic = parse_question_colon

      while true
        name_location = @token.location

        case @token.type
        when .space?
          next_token
          next
        when .ident?
          unexpected_token unless allow_suffix
          break
        when .op_eq?
          slash_is_regex!
          break unless can_be_assigned?(atomic)

          if atomic.is_a?(Call) && atomic.name == "[]"
            next_token_skip_space_or_newline

            atomic.name = "[]="
            atomic.name_size = 0
            arg = iyi_nest { parse_op_assign_no_control }
            atomic.args << arg
            atomic.end_location = arg.end_location
          else
            if atomic.is_a?(Path) && ((inside_def? && !macro_body_in_def?) || inside_fun? || @is_constant_assignment)
              raise "dynamic constant assignment. Constants can only be declared at the top level or inside other types."
            end

            @is_constant_assignment = true if atomic.is_a?(Path)

            if atomic.is_a?(Var) && atomic.name == "self"
              raise "can't change the value of self", location
            end

            if atomic.is_a?(Call) && (atomic.name.ends_with?('?') || atomic.name.ends_with?('!'))
              unexpected_token token: start_token
            end

            iyi_refuse_global_local(atomic)
            atomic = Var.new(atomic.name).at(atomic) if atomic.is_a?(Call)

            next_token_skip_space_or_newline

            # Constants need a new scope for their value
            case atomic
            when Path
              needs_new_scope = true
            when InstanceVar
              needs_new_scope = @def_nest == 0
            when ClassVar
              needs_new_scope = @def_nest == 0
            when Var
              @assigns_special_var = true if atomic.special_var?
            else
              needs_new_scope = false
            end

            atomic_value = with_isolated_var_scope(needs_new_scope) do
              if @token.keyword?(:uninitialized) && (
                   atomic.is_a?(Var) || atomic.is_a?(InstanceVar) ||
                   atomic.is_a?(ClassVar) || atomic.is_a?(Global)
                 )
                push_var atomic
                next_token_skip_space
                type = parse_bare_proc_type
                atomic = UninitializedVar.new(atomic, type).at(location).at_end(type)
                return atomic
              else
                if atomic.is_a?(Var) && !var?(atomic.name)
                  @assigned_vars.push atomic.name
                  value = iyi_nest { parse_op_assign_no_control }
                  @assigned_vars.pop
                  value
                else
                  iyi_nest { parse_op_assign_no_control }
                end
              end
            end

            @is_constant_assignment = false if atomic.is_a?(Path)

            push_var atomic

            atomic = Assign.new(atomic, atomic_value).at(location)
            atomic.doc = doc
            atomic
          end
        when .assignment_operator?
          unexpected_token unless allow_ops

          break unless can_be_assigned?(atomic)

          if atomic.is_a?(Path)
            raise "can't reassign to constant"
          end

          if atomic.is_a?(Var) && atomic.name == "self"
            raise "can't change the value of self", location
          end

          iyi_refuse_global_local(atomic)
          if atomic.is_a?(Call) && atomic.name != "[]" && !var_in_scope?(atomic.name)
            raise "'#{@token.type}' before definition of '#{atomic.name}'"
          end

          push_var atomic
          method = @token.type.to_s.byte_slice(0, @token.to_s.bytesize - 1)
          next_token_skip_space_or_newline
          value = iyi_nest { parse_op_assign_no_control }
          atomic = OpAssign.new(atomic, method, value).at(location)
          atomic.name_location = name_location
        else
          break
        end
        allow_ops = true
      end

      atomic
    end

    def parse_question_colon
      cond = parse_range

      while @token.type.op_question?
        iyi_check_rust_question(cond) if iyi?
        location = @token.location

        check_void_value cond, location

        next_token_skip_space_or_newline

        @no_type_declaration += 1
        true_val = iyi_nest { parse_question_colon }

        skip_space_or_newline
        check :OP_COLON
        next_token_skip_space_or_newline

        false_val = iyi_nest { parse_question_colon }
        @no_type_declaration -= 1

        cond = If.new(cond, true_val, false_val, ternary: true).at(cond).at_end(false_val)
      end

      cond
    end

    # iyi: `x = g()?` - Rust's propagation, which is postfix `!` here
    # (iyi SPEC III.1.2). The `?` opened a ternary, and the report came where
    # the ternary failed: "can't use variable name 'x' inside assignment" on
    # the next line, or "expecting token ':', not 'puts'" two lines down. A
    # ternary's `?` is followed by its true branch; an attached `?` with
    # nothing after it on the line, or `.`, `)` or `end`, is the other
    # language's operator. The edit is the one character.
    private def iyi_check_rust_question(subject : ASTNode) : Nil
      return if iyi_space_before_bang?
      location = @token.location
      nothing_follows = peek_ahead do
        next_token_skip_space
        type = @token.type
        type.newline? || type.eof? || type.op_semicolon? || type.op_period? ||
          type.op_rparen? || type.op_rsquare? || type.op_rcurly? || @token.keyword?(:end)
      end
      return unless nothing_follows
      text = subject.to_s
      attached = text.includes?('\n') || text.size > 60 ? "`f(x)!`" : "`#{text}!`"
      refusal = SyntaxException.new("`?` starts a ternary here (`a ? b : c`); an error propagates with an attached `!`: #{attached} (iyi SPEC III.1.2)",
        location.line_number, location.column_number, @filename, 1)
      refusal.suggestion = "!"
      ::raise refusal
    end

    def parse_range
      location = @token.location

      if @token.type.op_period_period? || @token.type.op_period_period_period?
        exp = Nop.new
      else
        exp = parse_or
      end

      while true
        case @token.type
        when .op_period_period?
          exp = new_range(exp, location, false)
        when .op_period_period_period?
          exp = new_range(exp, location, true)
        else
          return exp
        end
      end
    end

    def new_range(exp, location, exclusive)
      end_location = token_end_location
      check_void_value exp, location
      next_token_skip_space
      check_void_expression_keyword
      if end_token? ||
         @token.type.op_rparen? ||
         @token.type.op_comma? ||
         @token.type.op_semicolon? ||
         @token.type.op_eq_gt? ||
         @token.type.newline?
        right = Nop.new
      else
        right = parse_or
        end_location = right.end_location
      end
      RangeLiteral.new(exp, right, exclusive).at(location).at_end(end_location)
    end

    macro parse_operator(name, next_operator, node, *operators, right_associative = false)
      def parse_{{name.id}}
        location = @token.location

        left = parse_{{next_operator.id}}
        while true
          case @token.type
          when .space?
            next_token
          when {{operators.map { |op| ".#{op.id}".id }.splat}}
            check_void_value left, location

            method = @token.type.to_s
            name_location = @token.location
            # Only `Array<Int32>`'s shape: the `<` touching the path and a
            # type name touching the `<`. `Level::Info < Level::Error` is a
            # comparison, and was refused as one.
            if iyi? && method == "<" && left.is_a?(Path) && (left_end = left.end_location) &&
               left_end.line_number == name_location.line_number &&
               left_end.column_number + 1 == name_location.column_number &&
               current_char.ascii_uppercase?
              iyi_check_angle_generic("type")
            end

            slash_is_regex!
            next_token_skip_space_or_newline
            right = {% if right_associative %} iyi_nest { parse_{{name.id}} } {% else %} parse_{{next_operator.id}} {% end %}
            iyi_mark_after_floor_div(right, name_location) if iyi? && method == "//"
            left = ({{node.id}}).at(location).at_end(right)
            left.name_location = name_location if left.is_a?(Call)
          else
            return left
          end
        end
      end
    end

    # iyi: `x = 1 // the answer` is a C-family comment, and here it is
    # integer division by the call `the(answer)`. The calls that make up the
    # right side carry the `//`'s location, so an undefined name among them
    # can say what the `//` is (`Call#iyi_after_floor_div`).
    private def iyi_mark_after_floor_div(node, at : Location) : Nil
      return unless node.is_a?(Call) && node.obj.nil?
      node.iyi_after_floor_div = at
      node.args.each { |arg| iyi_mark_after_floor_div(arg, at) }
    end

    parse_operator :or, :and, "Or.new left, right", :op_bar_bar?
    parse_operator :and, :equality, "And.new left, right", :op_amp_amp?
    parse_operator :equality, :cmp, "Call.new left, method, right", :op_lt?, :op_lt_eq?, :op_gt?, :op_gt_eq?, :op_lt_eq_gt?
    parse_operator :cmp, :logical_or, "Call.new left, method, right", :op_eq_eq?, :op_bang_eq?, :op_eq_tilde?, :op_bang_tilde?, :op_eq_eq_eq?
    parse_operator :logical_or, :logical_and, "Call.new left, method, right", :op_bar?, :op_caret?
    parse_operator :logical_and, :shift, "Call.new left, method, right", :op_amp?
    parse_operator :shift, :add_or_sub, "Call.new left, method, right", :op_lt_lt?, :op_gt_gt?

    def parse_add_or_sub
      location = @token.location

      left = parse_mul_or_div
      while true
        case @token.type
        when .space?
          next_token
        when .op_plus?, .op_minus?, .op_amp_plus?, .op_amp_minus?
          check_void_value left, location

          method = @token.type.to_s
          name_location = @token.location
          next_token_skip_space_or_newline
          right = parse_mul_or_div
          left = Call.new(left, method, right).at(location).at_end(right)
          left.name_location = name_location
        when .number?
          case char = @token.value.to_s[0]
          when '+', '-'
            method = char.to_s
            name_location = @token.location

            # Go back to the +/-, advance one char and continue from there
            self.current_pos = @token.start + 1
            next_token

            right = parse_mul_or_div
            left = Call.new(left, method, right).at(location).at_end(right)
            left.name_location = name_location
          else
            return left
          end
        else
          return left
        end
      end
    end

    parse_operator :mul_or_div, :pow, "Call.new left, method, right", :op_star?, :op_slash?, :op_slash_slash?, :op_percent?, :op_amp_star?
    parse_operator :pow, :prefix, "Call.new left, method, right", :op_star_star?, :op_amp_star_star?, right_associative: true

    def parse_prefix
      name_location = @token.location
      case token_type = @token.type
      when .unary_operator?
        location = @token.location
        iyi_check_detached_bang(nil) if token_type.op_bang?
        next_token_skip_space_or_newline
        check_void_expression_keyword
        arg = iyi_nest { parse_prefix }
        # iyi: a unary operator reaches across a newline for its operand, so
        # a stray `!` on the line before `module x` read the header as
        # `!(module x ...)` - out of the top level, past the one-module rule,
        # never typed, and codegen died on "`module x` has no type". A
        # declaration is not a value, and the sentence says so at the line.
        if iyi? && (what = iyi_declaration_word(arg))
          raise "unexpected '#{token_type}': a #{what} is a declaration, not a value to negate", location
        end
        if token_type.op_bang?
          Not.new(arg).at(location).at_end(arg)
        else
          call = Call.new(arg, token_type.to_s).at(location).at_end(arg)
          call.name_location = name_location
          call
        end
      else
        parse_atomic_with_method
      end
    end

    # iyi: what a declaration node is called in a sentence, or nil for a value.
    private def iyi_declaration_word(node : ASTNode) : String?
      case node
      when ModuleHeader then "module header"
      when ModuleDef    then "module"
      when ClassDef     then node.struct? ? "struct" : "class"
      when Def          then "def"
      when Macro        then "macro"
      when EnumDef      then "enum"
      when Alias        then "alias"
      when TraitDef     then "trait"
      when ImplDef      then node.ris_extend? ? "extend" : "impl"
      when LibDef       then "lib"
      else                   nil
      end
    end

    # IDENT CONST + - * / // % | & ^ ~ ! ** << < <= == != =~ !~ >> > >= <=> === [] []= []? [ &+ &- &* &**
    AtomicWithMethodCheck = [
      :IDENT, :CONST, :OP_PLUS, :OP_MINUS, :OP_STAR, :OP_SLASH, :OP_SLASH_SLASH, :OP_PERCENT,
      :OP_BAR, :OP_AMP, :OP_CARET, :OP_TILDE, :OP_BANG, :OP_STAR_STAR, :OP_LT_LT, :OP_LT, :OP_LT_EQ,
      :OP_EQ_EQ, :OP_BANG_EQ, :OP_EQ_TILDE, :OP_BANG_TILDE, :OP_GT_GT, :OP_GT, :OP_GT_EQ,
      :OP_LT_EQ_GT, :OP_EQ_EQ_EQ, :OP_LSQUARE_RSQUARE, :OP_LSQUARE_RSQUARE_EQ, :OP_LSQUARE_RSQUARE_QUESTION,
      :OP_LSQUARE, :OP_AMP_PLUS, :OP_AMP_MINUS, :OP_AMP_STAR, :OP_AMP_STAR_STAR,
    ] of Token::Kind

    def parse_atomic_with_method
      location = @token.location
      atomic = parse_atomic
      parse_atomic_method_suffix atomic, location
    end

    def parse_atomic_method_suffix(atomic, location)
      # iyi: whether a `!` here is attached to what precedes it. A space before
      # it makes it the unary operator it has always been, so `f !x` keeps
      # meaning `f(!x)` and only `f(x)!` propagates.
      attached = true

      while true
        case @token.type
        when .op_bang?
          # A call's argument list swallows the space after its `)`, so
          # `v = g(-1) !` came here as attached and propagated.
          attached = false if iyi? && iyi_space_before_bang?
          iyi_check_detached_bang(atomic) unless attached
          break unless attached && iyi?
          if @inside_defer > 0
            raise <<-MSG, @token
              `!` can't propagate out of a `defer`

              A `defer` runs while the scope is already being left, and may be
              carrying an error of its own. Handle the failure here — `.or_panic`
              or ignore it — see iyi SPEC III.1.4.
              MSG
          end
          check_void_value atomic, location
          atomic.iyi_banged = true if atomic.is_a?(Call)
          atomic = Propagate.new(atomic).at(location)
          next_token
          if @token.type.space?
            attached = false
            next_token
          end
          check_iyi_bang_call atomic
        when .space?
          attached = false
          next_token
        when .newline?
          # In these cases we don't want to chain a call
          case atomic
          when ClassDef, ModuleDef, EnumDef, FunDef, Def
            break
          else
            # continue chaining
          end

          # Allow '.' after newline for chaining calls
          unless lookahead(preserve_token_on_fail: true) { next_token_skip_space_or_newline; @token.type.op_period? }
            break
          end
        when .op_period?
          check_void_value atomic, location

          @wants_regex = false

          wants_def_or_macro_name do
            next_token_skip_space_or_newline
          end

          if @token.type.instance_var?
            atomic = parse_read_instance_var(atomic).at(location)
            next
          end

          iyi_check_name(AtomicWithMethodCheck, "a method name after '.'")

          if @token.value == Keyword::IS_A_QUESTION
            atomic = parse_is_a(atomic).at(location)
          elsif @token.value == Keyword::AS
            atomic = parse_as(atomic).at(location)
          elsif @token.value == Keyword::AS_QUESTION
            atomic = parse_as?(atomic).at(location)
          elsif @token.value == Keyword::RESPONDS_TO_QUESTION
            atomic = parse_responds_to(atomic).at(location)
          elsif !@in_macro_expression && @token.value == Keyword::NIL_QUESTION
            atomic = parse_nil?(atomic).at(location)
          elsif @token.type.op_bang?
            atomic = parse_negation_suffix(atomic).at(location)
            atomic = parse_atomic_method_suffix_special(atomic, location)
          elsif @token.type.op_lsquare?
            return parse_atomic_method_suffix(atomic, location)
          elsif iyi? && @token.type.ident? && @token.value.to_s.in?("or", "or_panic")
            atomic = parse_iyi_recover(atomic).at(location)
          else
            name = case @token.type
                   when .ident?, .const?
                     @token.value.to_s
                   else
                     @token.type.to_s
                   end
            name_location = @token.location
            end_location = token_end_location

            @wants_regex = false
            next_token
            if name == "merge" && @token.type.op_bang? &&
               ris_collection_syntax?
              name = "merge!"
              next_token
            end

            space_consumed = false
            if @token.type.space?
              @wants_regex = true
              next_token
              space_consumed = true
            end

            case @token.type
            when .op_eq?
              atomic = Call.new(atomic, name)
              unexpected_token unless can_be_assigned?(atomic)

              # Rewrite 'f.x = arg' as f.x=(arg)
              next_token

              if @token.type.op_lparen?
                # If we have `f.x=(exp1).a.b.c`, consider it the same as `f.x = (exp1).a.b.c`
                # and not as `(f.x = exp1).a.b.c` because a difference in space
                # should not make a difference in semantic (#4399)
                # The only exception is doing a splat, in which case this can only
                # be expanded arguments for the call.
                if current_char == '*'
                  next_token_skip_space
                  arg = parse_single_arg
                  check :OP_RPAREN
                  end_location = token_end_location
                  next_token
                else
                  arg = iyi_nest { parse_op_assign_no_control }
                  end_location = arg.end_location
                end
              else
                skip_space_or_newline
                arg = parse_single_arg
                end_location = arg.end_location
              end

              atomic.at(location).at_end(end_location)
              atomic.name = "#{name}="
              atomic.args = [arg] of ASTNode
              atomic.name_location = name_location
              next
            when .assignment_operator?
              call = Call.new(atomic, name)
              unexpected_token unless can_be_assigned?(call)

              op_name_location = @token.location
              method = @token.type.to_s.byte_slice(0, @token.type.to_s.size - 1)
              next_token_skip_space_or_newline
              value = parse_op_assign
              call.at(location)
              call.name_location = name_location
              atomic = OpAssign.new(call, method, value).at(location)
              atomic.name_location = op_name_location
              next
            else
              call_args = preserve_stop_on_do { space_consumed ? parse_call_args_space_consumed : parse_call_args }
              if call_args
                args = call_args.args
                block = call_args.block
                block_arg = call_args.block_arg
                named_args = call_args.named_args
                has_parentheses = call_args.has_parentheses
              else
                args = block = block_arg = named_args = nil
                has_parentheses = false
              end
            end

            block = parse_block(block, stop_on_do: @stop_on_do)
            atomic = Call.new atomic, name, (args || [] of ASTNode), block, block_arg, named_args
            atomic.has_parentheses = has_parentheses
            atomic.name_location = name_location
            atomic.end_location = block.try(&.end_location) || call_args.try(&.end_location) || end_location
            atomic.at(location)
            atomic
          end
        when .op_lsquare_rsquare?
          check_void_value atomic, location

          name_location = @token.location
          end_location = token_end_location
          @wants_regex = false
          next_token_skip_space
          atomic = Call.new(atomic, "[]").at(location)
          atomic.name_location = name_location
          atomic.end_location = end_location
          atomic.name_size = 0 if atomic.is_a?(Call)
          atomic
        when .op_lsquare?
          check_void_value atomic, location

          name_location = @token.location
          next_token_skip_space_or_newline

          call_args = preserve_stop_on_do do
            parse_call_args_space_consumed(
              check_plus_and_minus: false,
              allow_curly: true,
              end_token: :OP_RSQUARE,
              allow_beginless_range: true,
              control: true,
            )
          end

          skip_space_or_newline
          check :OP_RSQUARE
          end_location = token_end_location
          @wants_regex = false
          next_token

          if call_args
            args = call_args.args
            block = call_args.block
            block_arg = call_args.block_arg
            named_args = call_args.named_args
          end

          if @token.type.op_question?
            method_name = "[]?"
            end_location = token_end_location
            next_token_skip_space
          else
            method_name = "[]"
            skip_space
          end

          atomic = Call.new(atomic, method_name, (args || [] of ASTNode), block, block_arg, named_args).at(location)
          atomic.name_location = name_location
          atomic.end_location = end_location
          atomic.name_size = 0
          atomic.args_in_brackets = true
          atomic
        else
          break
        end
      end

      atomic
    end

    def parse_atomic_method_suffix_special(call, location)
      case @token.type
      when .op_period?, .op_lsquare?, .op_lsquare_rsquare?
        parse_atomic_method_suffix(call, location)
      else
        call
      end
    end

    def parse_single_arg
      if @token.type.op_star?
        location = @token.location
        next_token_skip_space
        arg = parse_op_assign_no_control
        Splat.new(arg).at(location).at_end(arg)
      else
        parse_op_assign_no_control
      end
    end

    def parse_is_a(atomic)
      next_token_skip_space

      if @token.type.op_lparen?
        next_token_skip_space_or_newline
        type = parse_bare_proc_type
        skip_space_or_newline
        check :OP_RPAREN
        end_location = token_end_location
        next_token_skip_space
      else
        type = parse_union_type
        end_location = type.end_location
      end

      IsA.new(atomic, type).at_end(end_location)
    end

    # iyi: `defer f.close` (iyi SPEC III.1.4).
    #
    # Recognised by name, so `defer` is a reserved word in an iyi program and
    # only there — a Crystal file keeps it as an ordinary identifier.
    #
    # The body may not propagate. A `defer` runs while the scope is already
    # being left, possibly carrying an error of its own, so a second error
    # leaving from here is the error-during-error problem — the ugliest corner
    # of every language that has taken it on (Appendix B #7).
    def parse_defer
      location = @token.location
      next_token_skip_space

      @inside_defer += 1
      begin
        exp = parse_op_assign
      ensure
        @inside_defer -= 1
      end

      Defer.new(exp).at(location).at_end(exp)
    end

    # iyi: `.or(default)` and `.or_panic` (iyi SPEC III.1.3).
    #
    # Recognised by name here, which is what "compiler-known" costs: `or` and
    # `or_panic` are reserved in an iyi program. Gated on `iyi?`, so a Crystal
    # file that calls a method of either name is untouched.
    def parse_iyi_recover(atomic)
      panic = @token.value.to_s == "or_panic"
      end_location = token_end_location
      next_token

      if panic
        # `.or_panic()` is allowed but pointless; there is nothing to pass.
        # An argument was "expecting token ')', not 'DELIMITER_START'", a
        # sentence about the lexer's tokens where `.or` gets one about itself.
        if @token.type.op_lparen?
          next_token_skip_space_or_newline
          unless @token.type.op_rparen?
            raise "`.or_panic` takes no argument: it panics with the error's own `message`; " \
                  "for a default use `.or(value)` (iyi SPEC III.1.3)", @token
          end
          end_location = token_end_location
          next_token
        end

        return Recover.new(atomic).at_end(end_location)
      end

      skip_space
      unless @token.type.op_lparen?
        unexpected_token "expected '(': `.or` takes the default to use when the value is an error"
      end

      next_token_skip_space_or_newline
      default = parse_op_assign
      skip_space_or_newline
      check :OP_RPAREN
      end_location = token_end_location
      next_token

      Recover.new(atomic, default).at_end(end_location)
    end

    def parse_as(atomic, klass = Cast)
      next_token_skip_space

      if @token.type.op_lparen?
        next_token_skip_space_or_newline
        type = parse_bare_proc_type
        skip_space_or_newline
        check :OP_RPAREN
        end_location = token_end_location
        next_token_skip_space
      else
        type = parse_union_type
        end_location = token_end_location
      end

      klass.new(atomic, type).at_end(end_location)
    end

    def parse_as?(atomic)
      parse_as atomic, klass: NilableCast
    end

    def parse_responds_to(atomic)
      next_token

      if @token.type.op_lparen?
        next_token_skip_space_or_newline
        name = parse_responds_to_name
        next_token_skip_space_or_newline
        check :OP_RPAREN
        end_location = token_end_location
        next_token_skip_space
      elsif @token.type.space?
        next_token
        name = parse_responds_to_name
        end_location = token_end_location
        next_token_skip_space
      else
        unexpected_token "expected space or '('"
      end

      RespondsTo.new(atomic, name).at_end(end_location)
    end

    def parse_responds_to_name
      unless @token.type.symbol?
        unexpected_token "expected symbol"
      end

      @token.value.to_s
    end

    def parse_nil?(atomic)
      end_location = token_end_location
      next_token

      if @token.type.op_lparen?
        next_token_skip_space_or_newline
        check :OP_RPAREN
        end_location = token_end_location
        next_token_skip_space
      end

      IsA.new(atomic, Path.global("Nil"), nil_check: true).at_end(end_location)
    end

    def parse_negation_suffix(atomic)
      end_location = token_end_location
      next_token

      if @token.type.op_lparen?
        next_token_skip_space_or_newline
        check :OP_RPAREN
        end_location = token_end_location
        next_token_skip_space
      end

      Not.new(atomic).at_end(end_location)
    end

    def parse_read_instance_var(atomic)
      ivar_name = @token.value.to_s
      end_location = token_end_location
      next_token_skip_space

      call = ReadInstanceVar.new(atomic, ivar_name)
      call.end_location = end_location

      call
    end

    def parse_atomic
      location = @token.location
      atomic = iyi_nest { parse_atomic_without_location }
      atomic.location ||= location
      atomic
    end

    def parse_atomic_without_location
      case @token.type
      when .op_lparen?
        parse_parenthesized_expression
      when .op_lsquare_rsquare?
        parse_empty_array_literal
      when .op_lsquare?
        parse_array_literal
      when .op_lcurly?
        parse_hash_or_tuple_literal
      when .op_lcurly_lcurly?
        parse_percent_macro_expression
      when .op_lcurly_percent?
        parse_percent_macro_control
      when .op_colon_colon?
        parse_generic_or_global_call
      when .op_minus_gt?
        parse_fun_literal
      when .op_at_lsquare?
        parse_annotation
      when .number?
        @wants_regex = false
        node_and_next_token NumberLiteral.new(@token.value.to_s, @token.number_kind)
      when .char?
        node_and_next_token CharLiteral.new(@token.value.as(Char))
      when .string?, .delimiter_start?
        parse_delimiter
      when .string_array_start?
        parse_string_array
      when .symbol_array_start?
        parse_symbol_array
      when .symbol?
        node_and_next_token SymbolLiteral.new(@token.value.to_s)
      when .global?
        # iyi: the other library's advice, "use @@class_variables instead",
        # sent a program's shared count to a class variable, which the
        # thread gate refuses once a thread names it (iyi SPEC III.4.5). It
        # was said one column past the name.
        raise "ris has no global variables: pass the value to what needs it, make one that never changes " \
              "a constant (`LIMIT = 10`), and keep a count threads share in an `Atomic(Int32)` or send values " \
              "over a `Channel` (iyi SPEC III.4.5)", @token
      when .op_dollar_tilde?, .op_dollar_question?
        location = @token.location
        var = Var.new(@token.to_s).at(location)

        if peek_ahead { next_token_skip_space; @token.type.op_eq? }
          push_var var
          node_and_next_token var
        else
          node_and_next_token Global.new(var.name).at(location)
        end
      when .global_match_data_index?
        if peek_ahead { next_token_skip_space; @token.type.op_eq? }
          raise "global match data cannot be assigned to"
        end

        value = @token.value.to_s
        if value_prefix = value.rchop? '?'
          method = "[]?"
          value = value_prefix
        else
          method = "[]"
        end
        location = @token.location
        index = value.to_i?
        raise "Index $#{value} doesn't fit in an Int32" unless index
        node_and_next_token Call.new(Global.new("$~").at(location), method, NumberLiteral.new(index))
      when .magic_line?
        node_and_next_token MagicConstant.expand_line_node(@token.location)
      when .magic_end_line?
        raise "__END_LINE__ can only be used in default parameter value", @token
      when .magic_file?
        node_and_next_token MagicConstant.expand_file_node(@token.location)
      when .magic_dir?
        node_and_next_token MagicConstant.expand_dir_node(@token.location)
      when .ident?
        # NOTE: Update `Parser#invalid_internal_name?` keyword list
        # when adding or removing keyword to handle here.
        if keyword = @token.value.as?(Keyword)
          case keyword
          when .begin?
            check_type_declaration { parse_begin }
          when Keyword::NIL
            check_type_declaration do
              @wants_regex = false
              slash_is_not_regex!
              node_and_next_token NilLiteral.new
            end
          when .true?
            check_type_declaration do
              @wants_regex = false
              slash_is_not_regex!
              node_and_next_token BoolLiteral.new(true)
            end
          when .false?
            check_type_declaration do
              @wants_regex = false
              slash_is_not_regex!
              node_and_next_token BoolLiteral.new(false)
            end
          when .yield?
            check_type_declaration { parse_yield }
          when .with?
            check_type_declaration { parse_yield_with_scope }
          when .abstract?
            check_type_declaration do
              check_not_inside_def("can't use abstract") do
                doc = @token.doc
                abstract_location = @token.location

                next_token_skip_space_or_newline
                case @token.value
                when Keyword::DEF
                  ris_old_abstract(abstract_location)
                  parse_def is_abstract: true, doc: doc
                when Keyword::CLASS
                  parse_class_def is_abstract: true, doc: doc
                when Keyword::STRUCT
                  parse_class_def is_abstract: true, is_struct: true, doc: doc
                else
                  unexpected_token
                end
              end
            end
          when .def?
            check_type_declaration do
              check_iyi_bodiless_trait_def
              check_not_inside_def("can't define def") do
                parse_def
              end
            end
          when .macro?
            check_type_declaration do
              check_not_inside_def("can't define macro") do
                parse_macro
              end
            end
          when .require?
            check_type_declaration do
              check_not_inside_def("can't require") do
                parse_require
              end
            end
          when .case?
            check_type_declaration { parse_case }
          when .select?
            check_type_declaration { parse_select }
          when .if?
            check_type_declaration { parse_if }
          when .unless?
            check_type_declaration { parse_unless }
          when .include?
            check_type_declaration do
              check_not_inside_def("can't include") do
                parse_include
              end
            end
          when .extend?
            check_type_declaration do
              check_not_inside_def("can't extend") do
                parse_extend
              end
            end
          when .class?
            check_type_declaration do
              check_not_inside_def("can't define class") do
                parse_class_def
              end
            end
          when .struct?
            check_type_declaration do
              check_not_inside_def("can't define struct") do
                parse_class_def is_struct: true
              end
            end
          when .module?
            check_type_declaration do
              check_not_inside_def("can't define module") do
                # `parse_module_def` returns a ModuleHeader instead when the
                # name is a lowercase path (iyi) rather than a CONST (Crystal).
                parse_module_def
              end
            end
          when .trait?
            check_type_declaration do
              check_not_inside_def("can't define trait") do
                parse_trait_def
              end
            end
          when .impl?
            check_type_declaration do
              check_not_inside_def("can't define impl") do
                parse_impl_def
              end
            end
          when .import?
            check_type_declaration do
              check_not_inside_def("can't import") { parse_import }
            end
          when .using?
            check_type_declaration do
              check_not_inside_def("can't import") { parse_using }
            end
          when .pub?
            check_type_declaration do
              check_not_inside_def("can't export") { parse_pub }
            end
          when .type?
            # Outside a trait or an impl this stays what it has always been: a
            # call to a method named `type`. Crystal's own `type X = Y` has its
            # own parse loop inside `lib`, and never reaches here.
            if @inside_trait_or_impl && peek_ahead { next_token_skip_space; @token.type.const? }
              check_type_declaration do
                check_not_inside_def("can't declare an associated type") do
                  parse_assoc_type
                end
              end
            else
              set_visibility parse_var_or_call
            end
          when .enum?
            check_type_declaration do
              check_not_inside_def("can't define enum") do
                parse_enum_def
              end
            end
          when .while?
            check_type_declaration { parse_while }
          when .until?
            check_type_declaration { parse_until }
          when .return?
            check_type_declaration { parse_return }
          when .next?
            check_type_declaration { parse_next }
          when .break?
            check_type_declaration { parse_break }
          when .lib?
            check_type_declaration do
              check_not_inside_def("can't define lib") do
                parse_lib
              end
            end
          when .fun?
            check_type_declaration do
              check_not_inside_def("can't define fun") do
                parse_fun_def top_level: true, require_body: true
              end
            end
          when .alias?
            check_type_declaration do
              check_not_inside_def("can't define alias") do
                parse_alias
              end
            end
          when .pointerof?
            check_type_declaration { parse_pointerof }
          when .sizeof?
            check_type_declaration { parse_sizeof }
          when .instance_sizeof?
            check_type_declaration { parse_instance_sizeof }
          when .alignof?
            check_type_declaration { parse_alignof }
          when .instance_alignof?
            check_type_declaration { parse_instance_alignof }
          when .offsetof?
            check_type_declaration { parse_offsetof }
          when .typeof?
            check_type_declaration { parse_typeof }
          when .private?
            check_type_declaration { parse_visibility_modifier Visibility::Private }
          when .protected?
            check_type_declaration { parse_visibility_modifier Visibility::Protected }
          when .asm?
            check_type_declaration { parse_asm }
          when .annotation?
            check_type_declaration do
              check_not_inside_def("can't define annotation") do
                parse_annotation_def
              end
            end
          else
            set_visibility parse_var_or_call
          end
        elsif @token.value == "expect" && (expect_kind = ris_expect_follows?)
          check_type_declaration { parse_ris_expect(expect_kind) }
        elsif iyi? && @token.value == "defer"
          parse_defer
        elsif iyi? && (fail_type = @ris_fail_type) && @token.value == "fail" && !var?("fail")
          parse_ris_fail fail_type
        else
          set_visibility parse_var_or_call
        end
      when .const?
        parse_const
      when .instance_var?
        if @in_macro_expression && @token.value == "@type"
          @is_macro_def = true
        end
        new_node_check_type_declaration InstanceVar
      when .class_var?
        new_node_check_type_declaration ClassVar
      when .underscore?
        node_and_next_token Underscore.new
      else
        unexpected_token_in_atomic
      end
    end

    def check_type_declaration(&)
      if next_comes_colon_space?
        name = @token.value.to_s
        var = Var.new(name).at(@token.location).at_end(token_end_location)
        next_token
        old = @token.type.space?
        unless old || iyi?
          warnings.add_warning_at(@token.location, "space required before colon in type declaration (run `ris check format --fix` to fix this)")
        end
        skip_space
        check :OP_COLON
        type_declaration = parse_type_declaration(var, old: old)
        set_visibility type_declaration
      else
        yield
      end
    end

    def parse_type_declaration(var, is_const = false, old = false)
      next_token_skip_space_or_newline
      var_type = parse_bare_proc_type
      # ris: `x: T` declares a field or local (SPEC 7.7); `x : T` is old.
      ris_old_colon(var_type, ": ", "old type declaration: write `#{var}: #{ris_written(var_type)}`", var.location) if old
      skip_space
      if @token.type.op_eq?
        next_token_skip_space_or_newline
        value = parse_op_assign_no_control
      elsif is_const
        raise "expected '=' for constant type declaration"
      end
      TypeDeclaration.new(var, var_type, value).at(var).at_end(value || var_type)
    end

    def next_comes_colon_space?
      return false unless @no_type_declaration == 0

      pos = current_pos
      while current_char.ascii_whitespace?
        next_char_no_column_increment
      end
      comes_colon_space = current_char == ':'
      if comes_colon_space
        next_char_no_column_increment
        comes_colon_space = current_char.ascii_whitespace?
      end
      self.current_pos = pos
      comes_colon_space
    end

    def new_node_check_type_declaration(klass)
      name = @token.value.to_s
      var = klass.new(name).at(@token.location)
      var.end_location = token_end_location
      @wants_regex = false
      next_token
      space_after_name = @token.type.space?
      skip_space

      if @no_type_declaration == 0 && @token.type.op_colon?
        # ris: `@x: T` is the field's form (SPEC 7.7).
        unless space_after_name || iyi?
          warnings.add_warning_at(@token.location, "space required before colon in type declaration (run `ris check format --fix` to fix this)")
        end
        parse_type_declaration(var, old: space_after_name)
      else
        var
      end
    end

    def parse_const(global = false, location = @token.location)
      # iyi: `Some(x)`, `Ok(x)`, `Err("bad")` - Rust's wrappers, read as a
      # generic type whose arguments are not types: "unexpected token:
      # \"xs\"", "expecting token ':', not ')'". A type argument starts with
      # a capital, and those are left to the generic.
      if iyi? && !global && current_char == '(' && !peek_next_char.ascii_uppercase? && (spelling = IYI_RUST_WRAPPERS[@token.value.to_s]?)
        raise "there is no `#{@token.value}(...)`: #{spelling}", @token
      end
      type = parse_generic global, location, expression: true
      space_after_name = @token.type.space?
      skip_space

      if @no_type_declaration == 0 && @token.type.op_colon? && type.is_a?(Path)
        unless space_after_name
          warnings.add_warning_at(@token.location, "space required before colon in type declaration (run `ris check format --fix` to fix this)")
        end
        parse_type_declaration(type, is_const: true)
      else
        parse_custom_literal type
      end
    end

    # ris: the macros whose arguments declare fields, `getter x: T` (SPEC 7.7).
    RIS_FIELD_MACROS = %w(getter getter? getter! property property? property! setter
      class_getter class_getter? class_getter! class_property class_property?
      class_property! class_setter record)

    # iyi: the Rust wrappers, and what is written in their place.
    IYI_RUST_WRAPPERS = {
      "Some" => "a value that may be nil is `T?`, and is the value itself - `Some(x)` is `x`, and `None` is `nil`",
      "Ok"   => "a value is returned as it is - `Ok(x)` is `x` - and the return type names the errors beside it, `Int32 | ParseError` (iyi SPEC III.1)",
      "Err"  => "an error is a value of a type that implements `Error`, returned as it is: `return ParseError.new(\"bad\")`, with `impl Error for ParseError` (iyi SPEC III.1)",
    }

    def parse_custom_literal(type)
      if @token.type.op_lcurly?
        tuple_or_hash = parse_hash_or_tuple_literal allow_of: false

        skip_space

        if @token.keyword?(:of)
          unexpected_token
        end

        case tuple_or_hash
        when TupleLiteral
          ary = ArrayLiteral.new(tuple_or_hash.elements, name: type).at(tuple_or_hash)
          return ary
        when HashLiteral
          tuple_or_hash.name = type
          return tuple_or_hash
        else
          raise "BUG: tuple_or_hash should be tuple or hash, not #{tuple_or_hash}"
        end
      end

      type
    end

    def check_not_inside_def(message, &)
      if @def_nest == 0 && @fun_nest == 0
        yield
      else
        suffix = @def_nest > 0 ? " inside def" : " inside fun"
        raise message + suffix, @token.line_number, @token.column_number
      end
    end

    def inside_def?
      @def_nest > 0
    end

    def inside_fun?
      @fun_nest > 0
    end

    def parse_annotation
      doc = @token.doc
      location = @token.location

      next_token_skip_space
      name = parse_path
      skip_space

      args = [] of ASTNode
      named_args = nil

      if @token.type.op_lparen?
        open("annotation") do
          next_token_skip_space_or_newline
          while !@token.type.op_rparen?
            if @token.type.ident? && current_char == ':'
              named_args = parse_named_args(@token.location, first_name: nil, allow_newline: true)
              check :OP_RPAREN
              break
            else
              args << parse_call_arg
            end

            skip_space_or_newline
            if @token.type.op_comma?
              next_token_skip_space_or_newline
            end
          end
          next_token_skip_space
        end
      end
      check :OP_RSQUARE
      end_location = token_end_location
      @wants_regex = false
      next_token_skip_space

      ann = Annotation.new(name, args, named_args).at(location).at_end(end_location)
      ann.doc = doc
      # ris: `@[NoSpec("reason")]` (SPEC 6.8) is read by `ris check spec`;
      # the compiler only refuses one with no reason.
      if name.names == ["NoSpec"]
        reason = args.first?
        unless args.size == 1 && named_args.nil? &&
               reason.is_a?(StringLiteral) && !reason.value.blank?
          raise "NoSpec needs a reason: write `@[NoSpec(\"why no proof\")]`", location
        end
      end
      ann
    end

    def parse_begin
      begin_location = @token.location
      slash_is_regex!
      next_token_skip_statement_end
      iyi_opened "begin", begin_location
      exps = parse_expressions
      node, end_location, found_handler = parse_exception_handler exps, begin_location: begin_location
      iyi_closed
      if !found_handler && (!node.is_a?(Expressions) || !node.keyword.none?)
        node = Expressions.new([node])
      end
      node.at(begin_location).at_end(end_location)
      node.keyword = :begin if node.is_a?(Expressions)
      node
    end

    def parse_exception_handler(exp, implicit = false, begin_location = nil)
      rescues = nil
      a_else = nil
      a_ensure = nil
      begin_location ||= exp.location

      if @token.keyword?(:rescue)
        rescues = [] of Rescue
        found_catch_all = false
        while true
          begin_location ||= @token.location
          location = @token.location
          a_rescue = parse_rescue
          if a_rescue.types
            if found_catch_all
              raise "specific rescue must come before catch-all rescue", location
            end
          else
            if found_catch_all
              raise "catch-all rescue can only be specified once", location
            end
            found_catch_all = true
          end
          rescues << a_rescue
          break unless @token.keyword?(:rescue)
        end
      end

      if @token.keyword?(:else)
        unless rescues
          raise "'else' is useless without 'rescue'", @token, 4
        end

        else_location = @token.location
        begin_location ||= @token.location
        next_token_skip_statement_end
        a_else = parse_expressions
        skip_statement_end
      end

      if @token.keyword?(:ensure)
        ensure_location = @token.location
        begin_location ||= @token.location
        next_token_skip_statement_end
        a_ensure = parse_expressions
        skip_statement_end
      end

      end_location = token_end_location

      check_ident :end
      slash_is_not_regex!
      @wants_regex = false
      next_token_skip_space

      if rescues || a_ensure
        ex = ExceptionHandler.new(exp, rescues, a_else, a_ensure)
        ex.at(begin_location).at_end(end_location)
        ex.implicit = true if implicit
        ex.else_location = else_location
        ex.ensure_location = ensure_location
        {ex, end_location, true}
      else
        {exp, end_location, false}
      end
    end

    SemicolonOrNewLine = [:OP_SEMICOLON, :NEWLINE] of Token::Kind
    ConstOrDoubleColon = [:CONST, :OP_COLON_COLON] of Token::Kind

    def parse_rescue
      location = @token.location
      end_location = token_end_location
      next_token_skip_space

      case @token.type
      when .ident?
        name = @token.value.to_s
        push_var_name name
        end_location = token_end_location
        next_token_skip_space

        if @token.type.op_colon?
          next_token_skip_space_or_newline
          check ConstOrDoubleColon
          types = parse_rescue_types
          end_location = types.last.end_location
        end
      when .const?, .op_colon_colon?
        types = parse_rescue_types
        end_location = types.last.end_location
      else
        # keep going
      end

      check SemicolonOrNewLine

      next_token_skip_space_or_newline

      if @token.keyword?(:end)
        body = nil
      else
        body = parse_expressions
        end_location = body.end_location
        skip_statement_end
      end

      Rescue.new(body, types, name).at(location).at_end(end_location)
    end

    def parse_rescue_types
      types = [] of ASTNode
      while true
        types << parse_generic
        skip_space
        if @token.type.op_bar?
          next_token_skip_space
        else
          skip_space
          break
        end
      end
      types
    end

    def parse_while
      parse_while_or_until While
    end

    def parse_until
      parse_while_or_until Until
    end

    def parse_while_or_until(klass)
      location = @token.location
      slash_is_regex!
      next_token_skip_space_or_newline

      cond = parse_op_assign_no_control allow_suffix: false
      iyi_check_braced_body(klass == While ? "while" : "until", cond)

      slash_is_regex!
      skip_statement_end

      iyi_opened(klass == While ? "while" : "until", location)
      body = parse_expressions
      skip_statement_end

      end_location = token_end_location
      check_ident :end
      iyi_closed
      next_token_skip_space

      klass.new(cond, body).at_end(end_location)
    end

    def call_block_arg_follows?
      @token.type.op_amp? && !current_char.ascii_whitespace?
    end

    def parse_call_block_arg(args, check_paren, named_args = nil)
      location = @token.location

      next_token_skip_space

      if @token.type.op_period?
        block_arg_name = temp_arg_name
        obj = Var.new(block_arg_name)

        @wants_regex = false
        if current_char == '%'
          next_char
          @token.type = :OP_PERCENT
          @token.column_number += 1
          skip_space
        else
          next_token_skip_space
        end

        call = parse_call_block_arg_after_dot(obj)

        block = Block.new([Var.new(block_arg_name)], call).at(location)
        end_location = call.end_location
      else
        block_arg = parse_op_assign
        end_location = block_arg.end_location
      end

      if check_paren
        skip_space_or_newline
        check :OP_RPAREN
        end_location = token_end_location
        @wants_regex = false
        next_token_skip_space
      else
        skip_space
      end

      CallArgs.new args, block, block_arg, named_args, false, end_location, has_parentheses: check_paren
    end

    def parse_call_block_arg_after_dot(obj)
      location = @token.location

      if @token.type.instance_var?
        call = parse_read_instance_var(obj).at(location)
        call = parse_atomic_method_suffix_special(call, location)
        return call
      end

      iyi_check_name(AtomicWithMethodCheck, "a method name after '.'")

      if @token.value == Keyword::IS_A_QUESTION
        call = parse_is_a(obj).at(location)
        call = parse_atomic_method_suffix_special(call, location)
      elsif @token.value == Keyword::AS
        call = parse_as(obj).at(location)
        call = parse_atomic_method_suffix_special(call, location)
      elsif @token.value == Keyword::AS_QUESTION
        call = parse_as?(obj).at(location)
        call = parse_atomic_method_suffix_special(call, location)
      elsif @token.value == Keyword::RESPONDS_TO_QUESTION
        call = parse_responds_to(obj).at(location)
        call = parse_atomic_method_suffix_special(call, location)
      elsif !@in_macro_expression && @token.value == Keyword::NIL_QUESTION
        call = parse_nil?(obj).at(location)
        call = parse_atomic_method_suffix_special(call, location)
      elsif @token.type.op_bang?
        call = parse_negation_suffix(obj).at(location)
        call = parse_atomic_method_suffix_special(call, location)
      elsif @token.type.op_lsquare?
        call = parse_atomic_method_suffix obj, location

        if @token.type.op_eq? && call.is_a?(Call) && can_be_assigned?(call)
          next_token_skip_space
          exp = parse_op_assign
          call.name = "#{call.name}="
          call.args << exp
          call.at_end(exp)
        end
      else
        # At this point we want to attach the "do" to the next call
        old_stop_on_do = @stop_on_do
        @stop_on_do = false
        call = parse_var_or_call(force_call: true).at(location)

        if call.is_a?(Call)
          call.obj = obj
        else
          raise "BUG: #{call} should be a call"
        end

        call = call.as(Call)

        if @token.type.op_eq?
          unexpected_token unless can_be_assigned?(call)

          next_token

          if @token.type.op_lparen?
            skip_space
            next_token_skip_space
            exp = parse_op_assign
            check :OP_RPAREN
            next_token_skip_space
            call.name = "#{call.name}="
            call.args = [exp] of ASTNode
            call = parse_atomic_method_suffix call, location
          else
            skip_space
            exp = parse_op_assign
            call.name = "#{call.name}="
            call.args = [exp] of ASTNode
          end

          call.at_end(exp)
        else
          call = parse_atomic_method_suffix call, location

          if @token.type.op_eq? && call.is_a?(Call) && can_be_assigned?(call)
            next_token_skip_space
            exp = parse_op_assign
            call.name = "#{call.name}="
            call.args << exp
            call.at_end(exp)
          end
        end

        @stop_on_do = old_stop_on_do
      end

      call
    end

    StatementEnd = [:OP_SEMICOLON, :NEWLINE, :SPACE] of Token::Kind

    def parse_class_def(is_abstract = false, is_struct = false, doc = nil)
      @type_nest += 1

      doc ||= @token.doc

      next_token_skip_space_or_newline
      name_location = @token.location

      name = parse_path
      found_space = @token.type.space?
      skip_space

      type_vars, splat_index = parse_type_vars

      if type_vars
        found_space = @token.type.space?
        skip_space
      end

      # iyi: `struct U : Greet` (Swift, Kotlin, C#) was "unexpected token:
      # \":\"" and `struct U implements Greet` (Java, TypeScript) "undefined
      # method 'implements' for U.class".
      if iyi? && (@token.type.op_colon? || (@token.type.ident? && @token.value == "implements"))
        location = @token.location
        next_token_skip_space
        traits = [] of String
        while @token.type.const?
          traits << parse_path.to_s
          skip_space
          break unless @token.type.op_comma?
          next_token_skip_space
        end
        includes = (traits.empty? ? ["M"] : traits).map { |each_trait| "`include #{each_trait}`" }
        raise "a type takes a module in its body, not in its header: #{includes.join(" and ")} " \
              "in #{name}'s body, beside the methods it expects (SPEC 7.8)", location
      end

      superclass = nil

      if @token.type.op_lt?
        next_token_skip_space_or_newline
        if @token.keyword?(:self)
          superclass = Self.new.at(@token.location)
          next_token
        else
          superclass = parse_generic
        end
      end

      check(StatementEnd) if superclass || !found_space
      skip_statement_end

      iyi_opened(is_struct ? "struct" : "class", name_location)
      # ris: `type Elem = T` in a type's body answers the modules it
      # includes (SPEC 7.8).
      old_in_module, old_in_trait = @ris_in_module_body, @inside_trait_or_impl
      @ris_in_module_body = false
      @inside_trait_or_impl = true
      body = push_visibility { parse_expressions }
      @ris_in_module_body, @inside_trait_or_impl = old_in_module, old_in_trait
      each_assoc_type_decl(body) do |decl, decl_location|
        unless decl.value
          raise "a type answers an associated type of a module it includes: write `type #{decl.name} = ...`", decl_location
        end
      end

      end_location = token_end_location
      check_ident :end
      iyi_closed
      next_token_skip_space

      @type_nest -= 1

      class_def = ClassDef.new name, body, superclass, type_vars, is_abstract, is_struct, splat_index
      class_def.doc = doc
      class_def.name_location = name_location
      class_def.end_location = end_location
      set_visibility class_def
      class_def
    end

    def parse_type_vars
      type_vars = nil
      splat_index = nil
      if @token.type.op_lparen?
        type_vars = [] of String

        next_token_skip_space_or_newline

        index = 0
        while !@token.type.op_rparen?
          if @token.type.op_star?
            raise "splat type parameter already specified", @token if splat_index
            splat_index = index
            next_token
          end
          type_var_name = check_const

          if type_vars.includes? type_var_name
            raise "duplicated type parameter name: #{type_var_name}", @token
          end

          type_vars.push type_var_name

          next_token_skip_space
          if @token.type.op_comma?
            next_token_skip_space_or_newline
          else
            skip_space_or_newline
            check :OP_RPAREN
          end

          index += 1
        end

        if type_vars.empty?
          raise "must specify at least one type var"
        end

        next_token
      end
      {type_vars, splat_index}
    end

    # iyi: a slash-separated lowercase path, e.g. `app/user`, `std/json`.
    # Distinguishable from Crystal's `module Foo` because that takes a CONST.
    def parse_module_path : Array(String)
      segments = [] of String
      segments << module_header_segment

      # After an identifier the lexer would treat `/` as the start of a regex
      # literal, so `app/user` lexes as `app` followed by DELIMITER_START.
      # Module paths are the one place `/` is a separator, so suppress regex
      # mode for the duration.
      #
      # `@wants_regex` alone was not enough, and the way it failed is worth
      # keeping. A token whose text *begins* with a keyword — `libs`, `defs`,
      # `endpoint`, `class1` — leaves the lexer through an early `return` that
      # skips the reset of `@slash_is_regex`, and that flag is the one the
      # slash is judged by. So `module endpoint/handler` lexed its `/` as the
      # start of a regex and did not parse, while `module app/user` did.
      # Ordinary names, and the failure was a syntax error pointing at the
      # slash.
      suppress_regex
      next_token

      while @token.type.op_slash?
        suppress_regex
        next_token
        segments << module_header_segment
        suppress_regex
        next_token
      end

      @wants_regex = true
      skip_space
      segments
    end

    # iyi: `module app/dash-name`, a file named the way TypeScript and CSS
    # projects name theirs. The `-` ended the path at `app/dash`, and the
    # report was that a header is the first statement of its file - of a
    # header on line 1 - with `module App::Dash` to write instead.
    private def module_header_segment : String
      check Token::Kind::IDENT
      segment = @token.value.to_s
      if current_char == '-' && peek_next_char.ascii_letter?
        written = String.build do |io|
          io << segment
          while current_char == '-' || current_char == '_' || current_char.ascii_alphanumeric?
            io << current_char
            next_char
          end
        end
        raise "module path segment '#{written}' has a `-`: a segment is lower-case snake_case, " \
              "`#{written.tr("-", "_")}`, and the file is named the same (iyi SPEC IV.6 #6)", @token
      end
      check_module_path_segment(segment)
    end

    # iyi: both flags, because the lexer reads one of them and the parser sets
    # the other, and a keyword-prefixed identifier skips the reset that would
    # have kept them in step.
    private def suppress_regex : Nil
      @wants_regex = false
      slash_is_not_regex!
    end

    # iyi: a module path segment is `[a-z][a-z0-9]*` with single `_` between
    # groups (iyi SPEC IV.6 #6).
    #
    # A module is declared `app/greeter` and reached `App::Greeter`, and the
    # two notations are kept in step by making the mapping between them
    # reversible rather than by unifying them. `camelcase` upper-cases the
    # first character of each underscore-separated group and drops the
    # underscores, so a name is split back into a path at every upper-case
    # letter — but only if every group starts with a letter, which is what
    # this enforces.
    #
    # Plain `snake_case` is not enough, which is the reason this is checked
    # rather than assumed: `camelcase` drops an underscore that precedes a
    # digit, so `v_1` and `v1` both give `V1`. Doubled, leading and trailing
    # underscores collide the same way.
    private def check_module_path_segment(segment : String) : String
      start_of_group = true
      valid = segment.each_char do |char|
        if start_of_group
          break false unless char.ascii_lowercase?
          start_of_group = false
        elsif char == '_'
          start_of_group = true
        elsif !(char.ascii_lowercase? || char.ascii_number?)
          break false
        end
      end

      # `start_of_group` is still set for an empty segment or a trailing `_`.
      if valid == false || start_of_group
        raise <<-MSG, @token.line_number, @token.column_number
          module path segment '#{segment}' is not lower-case snake_case

          A module declared `app/greeter` is reached as `App::Greeter`, so the \
          path and the type name have to determine each other: every segment \
          is a lower-case letter followed by letters and digits, with single \
          `_` between groups. Otherwise two paths can name one module — `v_1` \
          and `v1` would both be `V1`. See iyi SPEC IV.6 #6.
          MSG
      end

      segment
    end

    # iyi: `module app/user` — compilation-unit header (R-1).
    # Crystal's `module Foo ... end` still parses; the two are told apart by
    # whether the name is a CONST or a lowercase IDENT.
    def parse_module_header
      location = @token.location
      next_token_skip_space
      path = parse_module_path
      header = ModuleHeader.new(path)
      header.at(location)
      header.end_location = token_end_location
      header
    end

    # iyi: `import std/json`, and `import github.com/user/lib/http` (iyi SPEC
    # III.7): a package path's host-shaped segments carry `.` and `-`, which
    # IV.6 #6's grammar refuses because those segments never become a type
    # name — the in-package path does that, and it is checked where the
    # package's own files load. The relaxed spelling is import-only; a
    # module header stays under the strict grammar.
    #
    # `::{a, b}` after the path brings those names into scope as well, and
    # `::*` every name the module exports: one keyword for a module and its
    # names, where there were two (iyi SPEC R-2b). The names are taken as
    # written and matched as written, so the list may hold both method
    # names and type names - to the consumer they are just names.
    def parse_import
      location = @token.location
      next_token_skip_space
      check_import_path_shape(location)
      path = parse_import_path
      if path.last.ris_source?
        refuse_import_path "a module path has no extension", location, @iyi_import_end, path.join('/').rchop(".ri")
      end
      names = nil
      name_locations = nil
      glob = false
      if @token.type.op_colon_colon?
        next_token
        if @token.type.op_star?
          glob = true
          @iyi_import_end = token_end_location
          next_token_skip_space
        elsif @token.type.op_lcurly?
          names, name_locations = parse_import_names
        else
          raise "after `::` an import lists the names it brings into scope, " \
                "`import #{path.join('/')}::{name}`, or takes every one, `import #{path.join('/')}::*`", @token
        end
      end
      if @token.value == Keyword::AS
        raise "an import is not renamed: after `import #{path.join('/')}` its names are reached as " \
              "`#{path.map(&.camelcase).join("::")}::name`, and `import #{path.join('/')}::{name}` " \
              "brings one in unqualified (iyi SPEC R-2b)", @token
      end
      node = ImportDecl.new(path, names, name_locations, glob)
      node.at(location)
      node.end_location = @iyi_import_end
      node
    end

    # iyi: the shapes an import path is written in by other languages, each
    # refused with the iyi spelling as an edit `iyi fix` applies. Measured
    # before: `import "app/util"` was "expecting token 'IDENT', not
    # 'DELIMITER_START'", `import ./app/util` the same with '.', `import
    # App::Util` the same with 'App', `import app\util` was "unknown token:
    # 'u'", and `import app/util.ri` was told to add an `ris.mod`
    # requirement for a file beside the entry.
    private def check_import_path_shape(location : Location) : Nil
      case @token.type
      when .delimiter_start?
        literal = parse_delimiter(want_skip_space: false)
        written = literal.is_a?(StringLiteral) ? literal.value : "app/util"
        written = written.lchop("./").rchop(".ri").gsub('\\', '/')
        refuse_import_path "an import path is not quoted", location, literal.end_location, written
      when .op_period?, .op_period_period?
        while @token.type.op_period? || @token.type.op_period_period? || @token.type.op_slash?
          suppress_regex
          next_token
        end
        rest = parse_import_path.join('/') if @token.type.ident?
        refuse_import_path "an import path is read from the entry's directory and RIS_PATH, " \
                           "never from the importing file's, so it has no `./` or `../`",
          location, @iyi_import_end, rest || "app/util"
      when .const?
        names = [] of String
        while @token.type.const?
          names << @token.value.to_s
          @iyi_import_end = token_end_location
          next_token
          break unless @token.type.op_colon_colon?
          next_token
        end
        refuse_import_path "an import names the module's path, and `#{names.join("::")}` is how " \
                           "the module is named after it", location, @iyi_import_end,
          names.join('/', &.underscore)
      when .ident?
        # The rest of the path as written, read without lexing it: the lexer
        # takes `\u` for an escape and stops there.
        source = @reader.string
        stop = current_pos
        while stop < source.bytesize && ((char = source.byte_at(stop).unsafe_chr).ascii_alphanumeric? ||
              char.in?('_', '.', '-', '/', '\\'))
          stop += 1
        end
        written = "#{@token.value}#{string_range(current_pos, stop)}"
        if written.includes?('\\')
          written_end = Location.new(@filename, location.line_number, @token.column_number + written.size - 1)
          refuse_import_path "path segments are separated by `/`", location, written_end, written.gsub('\\', '/')
        end
      end
    end

    private def refuse_import_path(why : String, location : Location, written_end : Location?, path : String) : NoReturn
      now = "import #{path}"
      if written_end && written_end.line_number == location.line_number
        size = written_end.column_number - location.column_number + 1
      end
      refusal = SyntaxException.new("#{why}: `#{now}`", location.line_number, location.column_number, @filename, size)
      refusal.suggestion = now if size
      ::raise refusal
    end

    # Like `parse_module_path`, with dotted and hyphened segments admitted.
    # A `.` or `-` extends the current segment only when it is attached on
    # both sides — `github.com`, `crystal-lang` — so `a . b` stays the
    # method call it reads as. The strict segment check is applied to any
    # segment that stayed plain, so `import App/Thing` is refused exactly
    # as before.
    private def parse_import_path : Array(String)
      segments = [] of String
      segments << parse_import_path_segment

      while @token.type.op_slash?
        suppress_regex
        next_token
        segments << parse_import_path_segment
      end

      @wants_regex = true
      skip_space
      segments
    end

    private def parse_import_path_segment : String
      check Token::Kind::IDENT
      segment = String.build do |io|
        io << @token.value
        while (current_char == '.' || current_char == '-') &&
              peek_next_char.ascii_lowercase?
          io << current_char
          next_char
          next_token
          check Token::Kind::IDENT
          io << @token.value
        end
      end
      check_module_path_segment(segment) unless segment.includes?('.') || segment.includes?('-')
      suppress_regex
      # Where an import's text ends, taken before the lexer moves past the
      # line: `token_end_location` after it is the end of whatever comes
      # next - the spaces, a comment - and `iyi fix` rewrites by this span.
      @iyi_import_end = token_end_location
      next_token
      segment
    end

    # iyi: `using app/greeter` and `using app/greeter::{polite}` are what
    # `import app/greeter::*` and `import app/greeter::{polite}` were
    # spelled before one keyword did both. Refused with the line that
    # replaces it, read whole so the sentence can say it exactly - unless
    # `iyi fix` is reading the file to rewrite it (`iyi_reads_using`).
    def parse_using
      location = @token.location
      next_token_skip_space
      path = parse_import_path
      if @token.type.op_colon_colon?
        next_token
        names, name_locations = parse_import_names
      end

      unless @iyi_reads_using
        written = path.join('/')
        now = names ? "import #{written}::{#{names.join(", ")}}" : "import #{written}::*"
        message = "`using` is gone: one keyword loads a module and names what it brings into scope, " \
                  "so this line is `#{now}` (iyi SPEC R-2b). `ris check types --fix .` rewrites every `using` in a project, " \
                  "folding an `import` of the same module into it"
        # The edit, where the directive is one line: its span, replaced by the
        # line that replaces it - what `check -f json` and a quick fix apply.
        last = @iyi_import_end
        one_line = last && last.line_number == location.line_number
        size = one_line && last ? last.column_number - location.column_number + 1 : nil
        refusal = SyntaxException.new(message, location.line_number, location.column_number, @filename, size)
        refusal.suggestion = now if size
        ::raise refusal
      end

      node = UsingDecl.new(path, names, name_locations)
      node.at(location)
      node.end_location = @iyi_import_end
      node
    end

    # `{a, b}`, from the `{`.
    private def parse_import_names : {Array(String), Array(Location)}
      check Token::Kind::OP_LCURLY

      names = [] of String
      name_locations = [] of Location
      next_token_skip_space_or_newline
      loop do
        unless @token.type.ident? || @token.type.const?
          raise "expected a name to bring into scope", @token.line_number, @token.column_number
        end
        names << @token.value.to_s
        name_locations << @token.location
        next_token_skip_space_or_newline
        break unless @token.type.op_comma?
        next_token_skip_space_or_newline
      end
      check Token::Kind::OP_RCURLY
      @iyi_import_end = token_end_location

      next_token_skip_space
      {names, name_locations}
    end

    # iyi: `pub` marks a declaration as exported (R-2). Exported declarations
    # appear in the module's `.rimod` and must carry full type signatures.
    def parse_pub
      pub_location = @token.location
      # The doc comment rides the `pub` token; captured here or it is gone
      # by the time `parse_def` looks — the artifact's `Docs` (III.7) is
      # exactly the exported surface, so `pub` is the one reader that must
      # not drop it.
      doc = @token.doc
      next_token_skip_space

      # iyi: `pub LIMIT = 42`. A constant is a CONST token rather than an
      # identifier, and it is the one exported thing whose name is its
      # declaration — there is no keyword in front of it.
      if @token.type.const?
        assign = parse_expression
        unless assign.is_a?(Assign) && assign.target.is_a?(Path)
          raise "`pub` takes a constant assignment here", @token.line_number, @token.column_number
        end
        assign.exported = true
        return assign.at(pub_location)
      end

      unless @token.type.ident?
        raise "expected a declaration after `pub`", @token.line_number, @token.column_number
      end

      node =
        case @token.value
        when Keyword::TRAIT
          parse_trait_def(exported: true)
        when Keyword::MODULE
          # ris: `pub module Comparable` (SPEC 7.8): a module that expects
          # methods is a type other modules take; a namespace is not.
          mod = parse_module_def
          unless mod.is_a?(TraitDef)
            raise "`pub module` exports a module that expects methods (`expect def`); " \
                  "a namespace's own `pub def`s are what is exported", pub_location
          end
          mod.exported = true
          mod
        when "expect"
          next_token_skip_space_or_newline
          unless @token.keyword?(:def)
            raise "`pub expect` takes a def", @token.line_number, @token.column_number
          end
          a_def = parse_def is_abstract: true
          a_def.exported = true
          a_def
        when Keyword::IMPORT
          # iyi: `pub import x` — the facade form. The import is
          # re-exported: whoever imports this module reaches `x` too.
          decl = parse_import
          if decl.scopes?
            written = decl.path.join('/')
            raise "`pub import` re-exports #{written} whole, and names brought into scope are this " \
                  "module's own - they never pass to its importers (iyi SPEC R-1, R-2b). Write " \
                  "`pub import #{written}` to hand the module on, and `import #{written}::" \
                  "#{decl.glob? ? "*" : "{#{decl.names.try(&.join(", "))}}"}` beside it for the names this module uses",
              pub_location.line_number, pub_location.column_number
          end
          decl.exported = true
          decl
        when Keyword::DEF
          a_def = parse_def
          a_def.exported = true
          a_def
        when Keyword::CLASS
          cls = parse_class_def
          cls.exported = true if cls.is_a?(ClassDef)
          cls
        when Keyword::STRUCT
          cls = parse_class_def is_struct: true
          cls.exported = true if cls.is_a?(ClassDef)
          cls
        when Keyword::MACRO
          a_macro = parse_macro
          a_macro.exported = true if a_macro.is_a?(Macro)
          a_macro
        when Keyword::ENUM
          # A type like any other here. It was left out of this list while
          # nothing declared one, and what wanted it was a boundary: a bound
          # Crystal namespace hands out enum values, and an artifact can only
          # declare what `pub` admits.
          enum_def = parse_enum_def
          enum_def.exported = true if enum_def.is_a?(EnumDef)
          enum_def
        when Keyword::ALIAS
          # A name for a type is a name another module writes: `alias Errors
          # = Hash(Symbol | String, Array(String))` is half of what the
          # `validator` shard's surface says, and it travels in the artifact
          # as what it resolved to (`TypeDecl#value`).
          node_alias = parse_alias
          node_alias.exported = true if node_alias.is_a?(Alias)
          node_alias
        when Keyword::ANNOTATION
          # An annotation is applied by *consumers*: a shard declaring
          # `annotation Checker` means a class in somebody else's module to
          # write `@[Check::Checker]`, which is exactly a surface.
          annotation_def = parse_annotation_def
          annotation_def.exported = true if annotation_def.is_a?(AnnotationDef)
          annotation_def
        when Keyword::ABSTRACT
          # `pub abstract class`. Being abstract and being reachable are
          # different questions — one says the type cannot be instantiated, the
          # other says who may name it — and a boundary needs both at once: a
          # bound `abstract class ExceptionPage` is a type a consumer subclasses
          # and therefore has to be able to write. Without this the declaration
          # came back as a plain `pub class`, and the requirement inside it was
          # refused with `can't define abstract def on non-abstract class`.
          abstract_location = @token.location
          next_token_skip_space_or_newline
          case @token.value
          when Keyword::CLASS
            cls = parse_class_def is_abstract: true
            cls.exported = true if cls.is_a?(ClassDef)
            cls
          when Keyword::STRUCT
            cls = parse_class_def is_abstract: true, is_struct: true
            cls.exported = true if cls.is_a?(ClassDef)
            cls
          when Keyword::DEF
            ris_old_abstract(abstract_location)
            a_def = parse_def is_abstract: true
            a_def.exported = true
            a_def
          else
            raise "`pub abstract` takes a class, a struct or a def", @token.line_number, @token.column_number
          end
        else
          # iyi: the word, when the word is one somebody brought with them.
          # `pub const LIMIT = 10` answered "can't apply `pub` to const",
          # which reads as if `const` were a construct here that `pub`
          # happens not to take. It is not a construct at all, and the
          # sentence a bare `const LIMIT = 10` gets is the one to give.
          if @token.type.ident? && @token.value.to_s.in?("const", "val", "final", "let", "var")
            raise "there is no `#{@token}`: a constant is `LIMIT = ...`, " \
                  "uppercase is what makes it one, and `pub LIMIT = ...` " \
                  "is how a module exports it (iyi SPEC R-2)",
              @token.line_number, @token.column_number
          end
          # And the word Rust writes here, which is the language this fork
          # is closest to in spelling: `pub fn greet() -> String` answered
          # "can't apply `pub` to fn", where a bare `fn` has been met with
          # the sentence below since the verbs gate was written.
          if @token.type.ident? && @token.value.to_s.in?("fn", "func", "function")
            raise "there is no `#{@token}`: a function is " \
                  "`pub def name(arg: T) -> R` (SPEC 7.7)",
              @token.line_number, @token.column_number
          end
          raise "can't apply `pub` to #{@token}", @token.line_number, @token.column_number
        end

      node.at(pub_location)
      node.doc ||= doc
      node
    end

    # iyi: `type Elem` in a trait, `type Elem = String` in an impl (iyi SPEC II.6).
    def parse_assoc_type
      doc = @token.doc
      next_token_skip_space_or_newline

      name_location = @token.location
      name = check_const
      next_token_skip_space

      value = nil
      if @token.type.op_eq?
        next_token_skip_space_or_newline
        value = parse_bare_proc_type
        skip_space
      end

      decl = AssocTypeDecl.new(name, value)
      decl.name_location = name_location
      decl.doc = doc
      decl
    end

    # The body of a trait or an impl, parsed with `type` meaning an associated
    # type declaration.
    private def parse_trait_or_impl_body
      old = @inside_trait_or_impl
      @inside_trait_or_impl = true
      body = parse_expressions
      @inside_trait_or_impl = old
      body
    end

    # iyi: the associated types a trait declares (iyi SPEC II.6).
    #
    # Collected here rather than found while visiting, because the trait's type
    # is created before its body is visited and these are part of what it is.
    private def collect_trait_assoc_types(body) : Array(String)?
      names = nil
      each_assoc_type_decl(body) do |decl, location|
        if decl.value
          raise "a module declares `type #{decl.name}`, it does not answer it: write `type #{decl.name}`, and let each type that includes it say what it is (SPEC 7.8)", location
        end
        names ||= [] of String
        if names.includes?(decl.name)
          raise "duplicate associated type #{decl.name}", location
        end
        names << decl.name
      end
      names
    end

    # iyi: the answers an impl gives (iyi SPEC II.6).
    private def collect_impl_assoc_types(body) : Hash(String, ASTNode)?
      types = nil
      each_assoc_type_decl(body) do |decl, location|
        value = decl.value
        unless value
          raise "an impl has to answer the associated type #{decl.name}: write `type #{decl.name} = ...`", location
        end
        types ||= {} of String => ASTNode
        if types.has_key?(decl.name)
          raise "duplicate associated type #{decl.name}", location
        end
        types[decl.name] = value
      end
      types
    end

    # Only the declarations sitting directly in the body count. One nested
    # inside a type declared in that body is marked by nobody, and the semantic
    # phase rejects it there.
    private def each_assoc_type_decl(body, & : AssocTypeDecl, Location ->)
      case body
      when AssocTypeDecl
        body.in_type_body = true
        yield body, assoc_type_location(body)
      when Expressions
        body.expressions.each do |exp|
          next unless exp.is_a?(AssocTypeDecl)
          exp.in_type_body = true
          yield exp, assoc_type_location(exp)
        end
      end
    end

    private def assoc_type_location(decl : AssocTypeDecl) : Location
      decl.name_location || decl.location || @token.location
    end

    # iyi: `trait Greet ... end` (iyi SPEC R-3, II.6)
    def parse_trait_def(exported = false)
      @type_nest += 1

      location = @token.location
      doc = @token.doc

      next_token_skip_space_or_newline

      name_location = @token.location
      name = parse_path
      found_space = @token.type.space?
      skip_space

      # A trait's type parameters are names, one each: a `*` in front of one
      # was read and dropped, so `trait Num(*T)` was `trait Num(T)`, checked
      # as that, and `fmt` died on the `*` the tree did not have.
      type_vars, splat_index = parse_type_vars
      if type_vars && splat_index
        raise "a module's type parameter cannot be a splat: write `#{type_vars[splat_index]}`, not `*#{type_vars[splat_index]}`", name_location
      end
      skip_space

      # iyi: `trait Ord has Eq, Show` — the traits an implementer must
      # already implement (iyi SPEC II.6). `has` reads as "bounded by" here
      # exactly as it does in `forall T has Show` and `where Elem has Cmp`
      # (SPEC 7.7); `trait Ord : Eq` is the old form.
      supertraits = nil
      header = type_vars ? "trait #{name}(#{type_vars.join(", ")})" : "trait #{name}"
      has_location = @token.location
      has_location = Location.new(has_location.filename, has_location.line_number, has_location.column_number - 1)
      if kind = ris_bound_follows?(header)
        supertraits = [] of ASTNode
        loop do
          supertraits << (supertrait = parse_iyi_bound)
          ris_old_bound(kind, header, supertrait, name_location) if supertraits.size == 1 && !ris_old_form_file?
          skip_space
          break unless @token.type.op_comma?
          next_token_skip_space_or_newline
        end
      end

      iyi_check_angle_generic("trait") if @token.type.op_lt?
      ris_old_trait(location, type_vars ? "#{name}(#{type_vars.join(", ")})" : name.to_s, supertraits ? has_location : nil, supertraits)
      check(StatementEnd) if type_vars || supertraits || !found_space
      check_iyi_braced_body("trait")
      skip_statement_end

      body = push_visibility { parse_trait_or_impl_body }
      check_iyi_left_open(body, "trait")

      end_location = token_end_location
      check_ident :end
      next_token_skip_space

      @type_nest -= 1

      assoc_types = collect_trait_assoc_types(body)

      trait_def = TraitDef.new name, body, type_vars, exported, assoc_types, supertraits
      trait_def.doc = doc
      trait_def.name_location = name_location
      trait_def.end_location = end_location
      trait_def.at(location)
      trait_def
    end

    # iyi: `impl Greet for User ... end`, `impl Greet for Box(T) forall T`,
    # `impl Show for Box(T) forall T : Show` (iyi SPEC II.7),
    # `impl Into(String) for User` (iyi SPEC II.6)
    def parse_impl_def
      @type_nest += 1

      location = @token.location
      doc = @token.doc

      next_token_skip_space_or_newline

      name_location = @token.location

      # Parsed as a type rather than a path, so that a parameterised trait
      # reuses the same argument grammar every other type position uses —
      # `impl Into(Array(String)) for User` needs no rule of its own. It stops
      # before `for` for the same reason the target below stops before
      # `forall`: neither is a type token.
      iyi_check_angle_generic("impl") if @token.type.op_lt?
      trait_node = parse_bare_proc_type
      trait_path, trait_args =
        case trait_node
        when Path
          {trait_node, nil}
        when Generic
          name = trait_node.name
          # `Greet[0]` and `Greet*` are types, the static array and pointer
          # of `Greet`, and no trait: `impl Greet[0] for User` was refused as
          # an impl of `StaticArray(T, N)`, a name the line does not have, and
          # named arguments, `Greet(x: Int32)`, were dropped. `fmt` died on
          # both.
          unless name.is_a?(Path) && trait_node.suffix.none? && trait_node.named_args.nil?
            raise "expected a module name after `impl`: `impl M for X` (SPEC 7.8)", name_location
          end
          {name, trait_node.type_vars}
        else
          raise "expected a module name after `impl`: `impl M for X` (SPEC 7.8)", name_location
        end
      skip_space

      # iyi: `impl Greet, Loud for U` was "expecting identifier 'for', not
      # ','", and Rust's inherent `impl Point` "expecting identifier 'for',
      # not 'NEWLINE'".
      if iyi? && @token.type.op_comma?
        traits = [trait_node.to_s]
        while @token.type.op_comma?
          next_token_skip_space
          traits << parse_path.to_s
          skip_space
        end
        target_text = "Type"
        if @token.keyword?(:for)
          next_token_skip_space
          target_text = parse_union_type.to_s
        end
        raise "`impl` is gone and names one module; write `extend #{target_text} with #{traits.join(", ")}` (SPEC 7.8)", location
      end
      if iyi? && !@token.keyword?(:for) && (@token.type.newline? || @token.type.op_semicolon? || @token.type.eof?)
        raise "`impl #{trait_node}` names no module: a type's own methods are written inside its declaration, " \
              "`struct #{trait_node}` ... `end`, and `impl` is only `impl M for #{trait_node}` (SPEC 7.8)", location
      end

      check_ident :for
      next_token_skip_space_or_newline

      # A list here is two targets, which `parse_proc_type_output` names.
      @iyi_impl_trait = trait_node.to_s
      target = parse_bare_proc_type
      @iyi_impl_trait = nil
      skip_space

      type_vars = nil
      type_var_bounds = nil
      if @token.type.ident? && @token.value == "forall"
        next_token_skip_space
        type_vars = [] of String
        loop do
          check Token::Kind::CONST
          name = @token.value.to_s
          type_vars << name
          next_token_skip_space

          # `forall T has Show` — the bound is a trait, and nothing else.
          # There is no separate constraint language to learn: what you can
          # bound by is what you can implement.
          name_location = @token.location
          if kind = ris_bound_follows?(name)
            type_var_bounds ||= {} of String => ASTNode
            type_var_bounds[name] = bound = parse_iyi_bound
            ris_old_bound(kind, name, bound, name_location)
            skip_space
          end

          break unless @token.type.op_comma?
          next_token_skip_space_or_newline
        end
      end

      check_iyi_braced_body("impl")
      skip_statement_end

      body = push_visibility { parse_trait_or_impl_body }
      check_iyi_left_open(body, "impl")

      end_location = token_end_location
      check_ident :end
      next_token_skip_space

      @type_nest -= 1

      assoc_types = collect_impl_assoc_types(body)

      impl_def = ImplDef.new trait_path, target, body, type_vars, type_var_bounds, trait_args, assoc_types
      impl_def.doc = doc
      impl_def.name_location = name_location
      impl_def.end_location = end_location
      impl_def.at(location)
      impl_def
    end

    # iyi: `Array<Int32>`, `def first<T>`, `impl<T>`, `trait Into<T>` - the
    # angle brackets of Rust, TypeScript, Java, Go and C#. Each was a bare
    # token error ("unexpected token: \"<\""), and `Array<Int32>.new` was
    # read as two comparisons and reported at the `.`.
    private def iyi_check_angle_generic(where : String) : Nil
      return unless iyi?
      message =
        case where
        when "def"   then "a method's own type parameter is introduced with `forall` after its signature: `def first(xs: Array(T)) -> T forall T`"
        when "impl"  then "a generic impl names its type parameter with `forall` after the type: `impl Greet for Array(T) forall T`"
        when "trait" then "a trait's type parameters are written in parentheses: `trait Into(T)`"
        else              "type arguments are written in parentheses: `Array(Int32)`, `Hash(String, Int32)`"
        end
      raise "`<` opens no type arguments here: #{message}", @token
    end

    # iyi: `impl Greet for U {` and `trait Greet {` - the braces of the
    # languages people come from. The `{` opened a hash literal and the
    # report came at the end of the file: "expecting identifier 'end', not
    # 'EOF'".
    private def check_iyi_braced_body(what : String) : Nil
      return unless iyi? && @token.type.op_lcurly?
      raise "`{` opens no body here: the #{what} line ends before it, and the body under it runs to `end`, as every block's does", @token
    end

    # iyi: a trait or impl body that reached the end of the file, holding a
    # `def` with no body. `def greet : String` in a trait is the bodiless
    # requirement of Rust, Go and TypeScript; here it opened a body, took
    # the trait's `end` as its own, and the trait stayed open to the end of
    # the file: "expecting identifier 'end', not 'EOF'", on a line past the
    # last. The two-`def` trait was already caught (`check_iyi_bodiless_trait_def`).
    private def check_iyi_left_open(body : ASTNode, what : String) : Nil
      return unless iyi? && @token.type.eof?
      defs = body.is_a?(Expressions) ? body.expressions : [body]
      bodiless = defs.find { |exp| exp.is_a?(Def) && exp.body.is_a?(Nop) && !exp.abstract? }
      return unless bodiless.is_a?(Def)
      signature = String.build do |str|
        str << "def " << bodiless.name
        # ris: SPEC 7.7's form, `x: T` and `-> R`.
        unless bodiless.args.empty?
          str << '('
          bodiless.args.join(str, ", ") do |arg, io|
            io << arg.name
            arg.restriction.try { |r| io << ": " << r }
          end
          str << ')'
        end
        str << " -> " << bodiless.return_type if bodiless.return_type
      end
      fix = what.in?("trait", "module") ? "A method a module expects has no body and says so: `expect #{signature}` (SPEC 7.8)." : "A method in an impl has a body, and its own `end`."
      raise "`#{signature}` has no `end` of its own: it took the #{what}'s `end`, so the #{what} is still open at the end of the file. #{fix}", bodiless.location || @token.location
    end

    def parse_module_def
      location = @token.location
      doc = @token.doc

      next_token_skip_space_or_newline

      # iyi: `module app/user` — compilation-unit header, lowercase path and no
      # body. Crystal's `module Foo ... end` takes a CONST, so the token type
      # after `module` is enough to tell them apart without lookahead.
      if @token.type.ident?
        path = parse_module_path
        header = ModuleHeader.new(path)
        header.at(location)
        header.end_location = token_end_location
        (@iyi_module_headers ||= [] of ModuleHeader) << header
        return header
      end

      @type_nest += 1

      name_location = @token.location
      name = parse_path
      found_space = @token.type.space?
      skip_space

      type_vars, splat_index = parse_type_vars

      check(StatementEnd) if type_vars || !found_space
      skip_statement_end

      iyi_opened "module", name_location
      # ris: `expect B` and `type Elem` are read in a module's own body
      # (SPEC 7.8), not in a type or def inside it.
      old_in_module, old_in_trait = @ris_in_module_body, @inside_trait_or_impl
      @ris_in_module_body = @inside_trait_or_impl = true
      body = push_visibility { parse_expressions }
      @ris_in_module_body, @inside_trait_or_impl = old_in_module, old_in_trait

      check_iyi_left_open(body, "module")
      end_location = token_end_location
      # iyi: `module App::Upper` as a file's first line, the other library's
      # habit, was "expecting 'end' to close the module that began at line
      # 1, not the end of the file", and nothing said which line was meant.
      if iyi? && @token.type.eof? && @iyi_open.size == 1 && @iyi_module_headers.nil?
        raise "`module #{name}` opens a namespace that needs an `end`, and none is written; " \
              "a file's module header is its lower-case path, `module #{name.names.join('/', &.underscore)}`, " \
              "with no `end`, and `#{name}` is how importers name it (iyi SPEC R-1)", name_location
      end
      check_ident :end
      iyi_closed
      next_token_skip_space

      @type_nest -= 1

      # ris: a module that expects a method or a module, or declares an
      # associated type, is compiled as iyi's trait (SPEC 7.8): its
      # includers are checked against what it expects.
      if ris_expecting_module?(body)
        if type_vars && splat_index
          raise "a module's type parameter cannot be a splat: write `#{type_vars[splat_index]}`, not `*#{type_vars[splat_index]}`", name_location
        end
        expects = body.is_a?(Expressions) ? body.expressions.select(RisExpect) : (body.is_a?(RisExpect) ? [body] : [] of RisExpect)
        supertraits = expects.empty? ? nil : expects.map(&.name.as(ASTNode))
        trait_def = TraitDef.new name, body, type_vars, false, collect_trait_assoc_types(body), supertraits
        trait_def.ris_expects = true
        trait_def.doc = doc
        trait_def.name_location = name_location
        trait_def.end_location = end_location
        trait_def.at(location)
        return set_visibility(trait_def)
      end

      module_def = ModuleDef.new name, body, type_vars, splat_index
      module_def.doc = doc
      module_def.name_location = name_location
      module_def.end_location = end_location
      set_visibility module_def
      module_def
    end

    # ris: whether a module's *body* holds an `expect def`, an `expect B`
    # or a `type Elem` (SPEC 7.8).
    #
    # A module with instance fields or an `include` stays a mixin: its
    # includers get the fields, and an `expect def` there is checked as
    # an abstract class's is (rule 8); `expect B` is refused in it.
    private def ris_expecting_module?(body : ASTNode) : Bool
      expressions = body.is_a?(Expressions) ? body.expressions : [body]
      mixin = expressions.any? do |exp|
        case exp
        when Include         then true
        when Assign          then exp.target.is_a?(InstanceVar)
        when TypeDeclaration then exp.var.is_a?(InstanceVar)
        else                      false
        end
      end
      if mixin
        if expect = expressions.find(&.is_a?(RisExpect))
          raise "a module with fields or an `include` can't `expect #{expect.as(RisExpect).name}` yet; " \
                "its includers write `include #{expect.as(RisExpect).name}` themselves (SPEC 7.8)", expect.location.not_nil!
        end
        return false
      end
      expressions.any? do |exp|
        exp = exp.exp if exp.is_a?(VisibilityModifier)
        exp.is_a?(RisExpect) || exp.is_a?(AssocTypeDecl) || (exp.is_a?(Def) && exp.abstract?)
      end
    end

    def parse_annotation_def
      location = @token.location
      doc = @token.doc

      next_token_skip_space_or_newline

      name_location = @token.location
      name = parse_path
      check StatementEnd
      skip_statement_end

      end_location = token_end_location
      check_ident :end
      next_token_skip_space

      annotation_def = AnnotationDef.new name
      annotation_def.doc = doc
      annotation_def.name_location = name_location
      annotation_def.end_location = end_location
      annotation_def
    end

    def parse_parenthesized_expression
      location = @token.location
      slash_is_regex!
      next_token_skip_space_or_newline

      if @token.type.op_rparen?
        end_location = token_end_location
        node = Expressions.new([Nop.new] of ASTNode).at(location).at_end(end_location)
        node.keyword = :paren
        return node_and_next_token node
      end

      exps = [] of ASTNode

      # do...end in parenthesis should not stop because there's no call further
      # left to bind to:
      #
      # ```
      # (foo do
      # end)
      # ```
      @stop_on_do = false

      # iyi: on the unclosed stack, so the file ending inside it says
      # "unterminated parenthesized expression" at the `(` rather than
      # "unexpected token: EOF" at the last line. Only the end of the
      # file is read that way; `unexpected_token_in_atomic` says so.
      open("parenthesized expression", location) do
        while true
          exps << parse_expression
          case @token.type
          when .op_rparen?
            @wants_regex = false
            end_location = token_end_location
            next_token_skip_space
            break
          when .newline?, .op_semicolon?
            next_token_skip_statement_end
            if @token.type.op_rparen?
              @wants_regex = false
              end_location = token_end_location
              next_token_skip_space
              break
            end
          else
            raise "unterminated parenthesized expression", location
          end
        end
      end

      unexpected_token if @token.type.op_lparen?

      node = Expressions.new(exps).at(location).at_end(end_location)
      node.keyword = :paren
      node
    end

    def parse_fun_literal
      location = @token.location

      next_token_skip_space_or_newline

      case @token.type
      when .symbol?
        # -> :T { }
        raise "a space is mandatory between ':' and return type", @token
      when .op_lparen?, .op_lcurly?, .op_colon?
        # do nothing
      else
        return parse_fun_pointer unless @token.keyword?(:do)
      end

      params = [] of Arg
      if @token.type.op_lparen?
        next_token_skip_space_or_newline
        while !@token.type.op_rparen?
          param = parse_fun_literal_param
          if params.any? &.name.==(param.name)
            raise "duplicated proc literal parameter name: #{param.name}", param.location.not_nil!
          end

          params << param
        end
        next_token_skip_space_or_newline
      end

      case @token.type
      when .symbol?
        # ->() :T { }
        raise "a space is mandatory between ':' and return type", @token
      when .op_colon?
        next_token_skip_space_or_newline
        return_type = parse_bare_proc_type
        skip_space_or_newline
      end

      # iyi: a proc literal's body is not the `defer`'s: `!` in it returns
      # from the proc, as `return` does, and leaves no cleanup. The count was
      # read through the literal, so `defer puts((->(s : String) { parse(s)! })
      # .call("x"))` was refused as leaving the `defer`.
      inside_defer, @inside_defer = @inside_defer, 0
      literal = with_lexical_var_scope do
        push_vars params

        end_location = nil

        if @token.keyword?(:do)
          next_token_skip_statement_end
          check_not_pipe_before_proc_literal_body
          body = parse_expressions
          body, end_location, _ = parse_exception_handler body, implicit: true
        elsif @token.type.op_lcurly?
          next_token_skip_statement_end
          check_not_pipe_before_proc_literal_body
          body = preserve_stop_on_do { parse_expressions }
          end_location = token_end_location
          check :OP_RCURLY
          next_token_skip_space
        else
          unexpected_token
        end

        a_def = Def.new("->", params, body, return_type: return_type).at(location).at_end(end_location)
        a_def.ris_source = iyi?
        ProcLiteral.new(a_def).at(location).at_end(end_location)
      end
      @inside_defer = inside_defer
      literal
    end

    def check_not_pipe_before_proc_literal_body
      if @token.type.op_bar?
        location = @token.location
        next_token_skip_space

        msg = String.build do |msg|
          msg << %[unexpected token: "|", proc literals specify their parameters like this: ->(]
          if @token.type.ident?
            msg << @token.value.to_s << (iyi? ? ": Type" : " : Type")
            next_token_skip_space_or_newline
            msg << ", ..." if @token.type.op_comma?
          else
            msg << (iyi? ? "param: Type" : "param : Type")
          end
          msg << ") { ... }"
        end

        raise msg, location
      end
    end

    def parse_fun_literal_param
      name = check_ident
      location = @token.location
      end_location = token_end_location
      next_token
      spaced = @token.type.space? || @token.type.newline?
      skip_space_or_newline

      if @token.type.op_colon?
        next_token_skip_space_or_newline

        type = parse_bare_proc_type
        end_location = type.end_location
        # ris: `->(name: T)` is the parameter form (SPEC 7.7).
        if iyi? && spaced
          if @ris_collect_old_params
            @ris_old_proc_params << type
          else
            raise "old proc literal parameter: write `->(#{name}: #{type})` (SPEC 7.7); `ris check --fix` makes the edit", location
          end
        end
      end

      if @token.type.op_comma?
        next_token_skip_space_or_newline
      else
        skip_space_or_newline
        check :OP_RPAREN
      end

      Arg.new(name, restriction: type).at(location).at_end(end_location)
    end

    def parse_fun_pointer
      location = @token.location

      global = false
      if @token.type.op_colon_colon?
        next_token_skip_space_or_newline
        global = true
      end

      case @token.type
      when .ident?
        name = @token.value.to_s
        var_location = @token.location
        var_end_location = token_end_location
        global_call = global
        equals_sign, end_location = consume_def_equals_sign_skip_space
        if equals_sign
          name = "#{name}="
        elsif @token.type.op_period?
          raise "ProcPointer of local variable cannot be global", location if global
          if name != "self" && !var_in_scope?(name)
            raise "undefined variable '#{name}'", location
          end
          obj = Var.new(name).at(var_location).at_end(var_end_location)

          name = consume_def_or_macro_name
          equals_sign, end_location = consume_def_equals_sign_skip_space
          name = "#{name}=" if equals_sign
        end
      when .const?
        obj = parse_generic global: global, location: location, expression: false
        skip_space
        check :OP_PERIOD
        name = consume_def_or_macro_name
        equals_sign, end_location = consume_def_equals_sign_skip_space
        name = "#{name}=" if equals_sign
      when .instance_var?
        raise "ProcPointer of instance variable cannot be global", location if global
        obj = InstanceVar.new(@token.value.to_s).at(location).at_end(token_end_location)
        next_token_skip_space
        check :OP_PERIOD
        name = consume_def_or_macro_name
        equals_sign, end_location = consume_def_equals_sign_skip_space
        name = "#{name}=" if equals_sign
      when .class_var?
        raise "ProcPointer of class variable cannot be global", location if global
        obj = ClassVar.new(@token.value.to_s).at(location).at_end(token_end_location)
        next_token_skip_space
        check :OP_PERIOD
        name = consume_def_or_macro_name
        equals_sign, end_location = consume_def_equals_sign_skip_space
        name = "#{name}=" if equals_sign
      else
        unexpected_token
      end

      if @token.type.op_period?
        unexpected_token
      end

      if @token.type.op_lparen?
        next_token_skip_space
        types = parse_union_types(:OP_RPAREN)
        check :OP_RPAREN
        end_location = token_end_location
        next_token_skip_space
      else
        types = [] of ASTNode
      end

      ProcPointer.new(obj, name, types, !!global_call).at_end(end_location)
    end

    record Piece,
      value : String | ASTNode,
      line_number : Int32

    def parse_delimiter(want_skip_space = true)
      if @token.type.string?
        return node_and_next_token StringLiteral.new(@token.value.to_s).at(@token.location)
      end

      location = @token.location
      delimiter_state = @token.delimiter_state

      check :DELIMITER_START

      if delimiter_state.kind.heredoc?
        if @inside_interpolation
          raise "heredoc cannot be used inside interpolation", location
        end
        node = StringInterpolation.new([] of ASTNode).at(location)
        @heredocs << {delimiter_state, node}
        next_token
        return node
      end

      next_string_token(delimiter_state)
      delimiter_state = @token.delimiter_state

      pieces = [] of Piece

      delimiter_state, options, end_location = consume_delimiter pieces, delimiter_state

      if want_skip_space && delimiter_state.kind.string?
        while true
          passed_backslash_newline = @token.passed_backslash_newline
          skip_space

          if passed_backslash_newline && @token.type.delimiter_start? && @token.delimiter_state.kind.string?
            next_string_token(delimiter_state)
            delimiter_state = @token.delimiter_state
            delimiter_state, options, end_location = consume_delimiter pieces, delimiter_state
          else
            break
          end
        end
      end

      result = combine_pieces(pieces, delimiter_state).at(location).at_end(end_location)

      case delimiter_state.kind
      when .command?
        result = Call.new("`", result).at(result)
      when .regex?
        # iyi: no compile-time pattern check. It was `Regex.error?`, which is
        # pcre2, and pcre2 is off the compiler (iyi SPEC III.10, Appendix B
        # #22), so the compiler can no longer promise pcre2's semantics and
        # stops pretending to check them. A macro pattern is compiled by
        # Iyi::Rx when the macro runs and refused there by name; a `.cr`
        # program's pattern is compiled by the Regex that program links, when
        # its `$Regex` constant initialises at startup; a `.ri` program's
        # literal is refused by the literal expander, which has no runtime
        # Regex to offer.
        result = RegexLiteral.new(result, options).at(result)
      else
        # no special treatment
      end

      result
    end

    private def combine_pieces(pieces, delimiter_state)
      if pieces.any?(&.value.is_a?(ASTNode))
        pieces = combine_interpolation_pieces(pieces, delimiter_state)
        StringInterpolation.new(pieces)
      else
        string = combine_stringliteral_pieces(pieces, delimiter_state)
        StringLiteral.new(string)
      end
    end

    private def combine_interpolation_pieces(pieces, delimiter_state)
      if needs_heredoc_indent_removed?(delimiter_state)
        remove_heredoc_indent(pieces, delimiter_state.heredoc_indent)
      else
        pieces.map do |piece|
          value = piece.value
          value.is_a?(String) ? StringLiteral.new(value) : value
        end
      end
    end

    private def combine_stringliteral_pieces(pieces, delimiter_state)
      if needs_heredoc_indent_removed?(delimiter_state)
        pieces = remove_heredoc_indent(pieces, delimiter_state.heredoc_indent)
        pieces.join { |piece| piece.as(StringLiteral).value }
      else
        pieces.map(&.value).join
      end
    end

    def consume_delimiter(pieces, delimiter_state)
      options = RegexOptions::None
      end_location = nil
      while true
        case @token.type
        when .string?
          pieces << Piece.new(@token.value.to_s, @token.line_number)

          next_string_token(delimiter_state)
          delimiter_state = @token.delimiter_state
        when .delimiter_end?
          if delimiter_state.kind.regex?
            options = consume_regex_options
          end
          end_location = token_end_location
          next_token
          break
        when .eof?
          case delimiter_state.kind
          when .command?
            raise "Unterminated command"
          when .regex?
            raise "Unterminated regular expression"
          when .heredoc?
            raise "Unterminated heredoc"
          else
            raise "Unterminated string literal"
          end
        else
          next_token_skip_space_or_newline

          line_number = @token.line_number
          exp = consume_interpolation(delimiter_state)
          next_string_token delimiter_state
          pieces << Piece.new(exp, line_number)
          delimiter_state = @token.delimiter_state
        end
      end

      {delimiter_state, options, end_location}
    end

    def consume_interpolation(delimiter_state)
      old_inside_interpolation = @inside_interpolation
      @inside_interpolation = true

      exp = preserve_stop_on_do { parse_expression }

      skip_space_or_newline
      if !@token.type.op_rcurly?
        raise "Unterminated string interpolation"
      end

      @token.delimiter_state = delimiter_state
      @inside_interpolation = old_inside_interpolation

      # We cannot reduce `StringLiteral` of interpolation inside heredoc into `String`
      # because heredoc try to remove its indentation.
      if exp.is_a?(StringLiteral) && !delimiter_state.kind.heredoc?
        exp = exp.value
      end

      exp
    end

    def consume_regex_options
      options = RegexOptions::None
      while true
        case current_char
        when 'i'
          options |= RegexOptions::IGNORE_CASE
          next_char
        when 'm'
          options |= RegexOptions::MULTILINE
          next_char
        when 'x'
          options |= RegexOptions::EXTENDED
          next_char
        else
          if 'a' <= current_char.downcase <= 'z'
            raise "unknown regex option: #{current_char}"
          end
          break
        end
      end
      options
    end

    def consume_heredocs
      @consuming_heredocs = true
      @heredocs.reverse!
      while heredoc = @heredocs.pop?
        consume_heredoc(heredoc[0], heredoc[1].as(StringInterpolation))
      end
      @consuming_heredocs = false
    end

    def consume_heredoc(delimiter_state, node)
      next_string_token(delimiter_state)
      delimiter_state = @token.delimiter_state

      pieces = [] of Piece

      delimiter_state, _options, end_location = consume_delimiter pieces, delimiter_state

      result = combine_pieces(pieces, delimiter_state)
      if result.is_a?(StringInterpolation)
        node.expressions.concat(result.expressions)
      else
        node.expressions.push(result.at(node).at_end(end_location))
      end

      node.heredoc_indent = delimiter_state.heredoc_indent

      node.end_location = end_location
    end

    def needs_heredoc_indent_removed?(delimiter_state)
      delimiter_state.kind.heredoc? && delimiter_state.heredoc_indent >= 0
    end

    def remove_heredoc_indent(pieces : Array, indent)
      current_line = IO::Memory.new
      remove_indent = true
      new_pieces = [] of ASTNode | String
      previous_line_number = 0
      pieces.each_with_index do |piece, i|
        value = piece.value
        line_number = piece.line_number

        this_piece_is_in_new_line = line_number != previous_line_number
        next_piece_is_in_new_line = i == pieces.size - 1 || pieces[i + 1].line_number != line_number
        if value.is_a?(String)
          if value.in?("\n", "\r\n")
            current_line << value
            if this_piece_is_in_new_line || next_piece_is_in_new_line
              line = current_line.to_s
              line = remove_heredoc_from_line(line, indent, line_number - 1) if remove_indent
              add_heredoc_piece new_pieces, line
              current_line.clear
              remove_indent = true
            end
          elsif (slash_n = value.starts_with?('\n')) || value.starts_with?("\r\n")
            current_line << (slash_n ? '\n' : "\r\n")
            line = current_line.to_s
            line = remove_heredoc_from_line(line, indent, line_number - 1) if remove_indent
            add_heredoc_piece new_pieces, line
            current_line.clear
            remove_indent = true
            current_line << value.byte_slice(slash_n ? 1 : 2)
          else
            current_line << value
          end
        else
          if remove_indent
            line = current_line.to_s
            if (line.size < indent) || !line.each_char.first(indent).all?(&.ascii_whitespace?)
              raise "heredoc line must have an indent greater than or equal to #{indent}", line_number, 1
            else
              line = line[indent..-1]
            end
            add_heredoc_piece new_pieces, line unless line.empty?
            add_heredoc_piece new_pieces, value
            remove_indent = false
            current_line.clear
          else
            unless current_line.empty?
              line = current_line.to_s
              add_heredoc_piece new_pieces, line
              current_line.clear
            end

            add_heredoc_piece new_pieces, value
          end
        end
        previous_line_number = line_number
      end
      unless current_line.empty?
        line = current_line.to_s
        line = remove_heredoc_from_line(line, indent, pieces.last.line_number) if remove_indent
        add_heredoc_piece new_pieces, line
      end
      new_pieces.map do |piece|
        if piece.is_a?(String)
          StringLiteral.new(piece)
        else
          piece
        end
      end
    end

    private def add_heredoc_piece(pieces, piece : String)
      last = pieces.last?
      if last.is_a?(String)
        last += piece
        pieces[-1] = last
      else
        pieces << piece
      end
    end

    private def add_heredoc_piece(pieces, piece : ASTNode)
      pieces << piece
    end

    def remove_heredoc_from_line(line, indent, line_number)
      if line.each_char.first(indent).all? &.ascii_whitespace?
        if line.size - 1 < indent
          "\n"
        else
          line[indent..-1]
        end
      else
        raise "heredoc line must have an indent greater than or equal to #{indent}", line_number, 1
      end
    end

    def parse_string_without_interpolation(context, want_skip_space = true)
      parse_string_literal_without_interpolation(context, want_skip_space).value
    end

    def parse_string_literal_without_interpolation(context, want_skip_space = true)
      location = @token.location

      unless string_literal_start?
        raise "expected string literal for #{context}, not #{@token}"
      end

      string = parse_delimiter(want_skip_space)
      if string.is_a?(StringLiteral)
        string
      else
        raise "interpolation not allowed in #{context}", location
      end
    end

    def parse_string_array
      strings, end_location = parse_string_or_symbol_array_strings do |pieces|
        combine_pieces(pieces, @token.delimiter_state)
      end

      ArrayLiteral.new(strings, Path.global("String")).at_end(end_location)
    end

    def parse_symbol_array
      strings, end_location = parse_string_or_symbol_array_strings do |pieces|
        string = combine_stringliteral_pieces(pieces, @token.delimiter_state)
        SymbolLiteral.new(string)
      end

      ArrayLiteral.new(strings, Path.global("Symbol")).at_end(end_location)
    end

    def parse_string_or_symbol_array_strings(&)
      strings = [] of ASTNode

      while !@token.type.string_array_end?
        if element = parse_percent_array_element { |pieces| yield pieces }
          strings << element
        end
      end

      check :STRING_ARRAY_END

      end_location = @token.location

      next_token

      {strings, end_location}
    end

    def parse_percent_array_element(&)
      pieces = [] of Piece
      start_location = nil
      end_location = nil
      delimiter_state = @token.delimiter_state

      while true
        end_location = token_end_location
        next_string_token(delimiter_state)
        start_location ||= @token.location
        delimiter_state = @token.delimiter_state
        case @token.type
        when .string?
          pieces << Piece.new(@token.value.to_s, @token.line_number)
        when .interpolation_start?
          line_number = @token.line_number
          # parse interpolation expression
          next_token_skip_space_or_newline
          if @token.type.op_star?
            unless pieces.empty?
              raise "splat interpolation must be the only piece in a string array element", @token
            end

            splat_location = @token.location
            next_token_skip_space_or_newline

            exp = consume_interpolation(delimiter_state)

            next_string_token(delimiter_state)
            unless @token.type.space? || @token.type.string_array_end?
              raise "splat interpolation must be the only piece in a string array element", @token
            end

            if exp.is_a?(String)
              exp = StringLiteral.new(exp)
            end

            return Splat.new(exp).at(splat_location)
          else
            pieces << Piece.new(consume_interpolation(delimiter_state), line_number)
          end
        else
          break
        end
      end

      return if pieces.empty?

      (yield pieces).at(start_location).at_end(end_location)
    end

    private def ris_collection_syntax? : Bool
      return false unless @token.location.original_filename.try(&.ends_with?(".ri"))
      !TapePointerCheckerLibrary.library?(@token.location)
    end

    def parse_empty_array_literal
      line = @line_number
      column = @token.column_number

      next_token_skip_space
      if @token.keyword?(:of)
        next_token_skip_space_or_newline
        of = parse_bare_proc_type
        ArrayLiteral.new(of: of).at_end(of)
      else
        if ris_collection_syntax?
          ArrayLiteral.new
        else
          raise "for empty arrays use '[] of ElementType'", line, column
        end
      end
    end

    def parse_array_literal
      line = @line_number
      column = @token.column_number

      slash_is_regex!

      exps = [] of ASTNode
      end_location = nil

      open("array literal") do
        next_token_skip_space_or_newline
        while !@token.type.op_rsquare?
          exp_location = @token.location

          if @token.type.op_star?
            next_token_skip_space_or_newline
            exp = Splat.new(parse_op_assign_no_control).at(exp_location)
          else
            exp = parse_op_assign_no_control
          end

          exps << exp
          skip_space

          if @token.type.op_comma?
            slash_is_regex!
            next_token_skip_space_or_newline
          else
            skip_space_or_newline
            check :OP_RSQUARE
            break
          end
        end
        @wants_regex = false
        end_location = token_end_location
        next_token_skip_space
      end

      of = nil
      if @token.keyword?(:of)
        next_token_skip_space_or_newline
        of = parse_bare_proc_type
        end_location = of.end_location
      elsif exps.size == 0 && !ris_collection_syntax?
        raise "for empty arrays use '[] of ElementType'", line, column
      end

      ArrayLiteral.new(exps, of).at_end(end_location)
    end

    def parse_hash_or_tuple_literal(allow_of = true)
      location = @token.location
      line = @line_number
      column = @token.column_number

      slash_is_regex!
      next_token_skip_space_or_newline

      if @token.type.op_rcurly?
        end_location = token_end_location
        next_token_skip_space
        new_hash_literal([] of HashLiteral::Entry, line, column, end_location)
      else
        if named_tuple_start?
          unless allow_of
            raise "can't use named tuple syntax for Hash-like literal, use '=>'", @token
          end
          return parse_named_tuple(location)
        else
          if @token.type.op_star?
            first_is_splat = true
            first_splat_location = @token.location
            next_token_skip_space_or_newline
          end

          key_location = @token.location
          first_key = parse_op_assign_no_control
          first_key = Splat.new(first_key).at(first_splat_location) if first_is_splat
          case @token.type
          when .op_colon?
            unexpected_token if first_is_splat

            # Check that there's no space before the ':'
            if @token.column_number != first_key.end_location.not_nil!.column_number + 1
              raise "space not allowed between named argument name and ':'"
            end

            if first_key.is_a?(StringLiteral)
              # It's a named tuple
              unless allow_of
                raise "can't use named tuple syntax for Hash-like literal, use '=>'", @token
              end
              if first_key.value.empty?
                raise "named tuple name cannot be empty", key_location
              end
              return parse_named_tuple(location, first_key.value)
            else
              check :OP_EQ_GT
            end
          when .op_comma?
            slash_is_regex!
            next_token_skip_space_or_newline
            return parse_tuple first_key, location
          when .op_rcurly?
            return parse_tuple first_key, location
          when .newline?
            next_token_skip_space
            check :OP_RCURLY
            return parse_tuple first_key, location
          else
            unexpected_token if first_is_splat
            check :OP_EQ_GT
          end
        end
        slash_is_regex!
        next_token_skip_space_or_newline
        parse_hash_literal first_key, location, allow_of
      end
    end

    def parse_hash_literal(first_key, location, allow_of)
      line = @line_number
      column = @token.column_number
      end_location = nil

      entries = [] of HashLiteral::Entry
      entries << HashLiteral::Entry.new(first_key, parse_op_assign)

      if @token.type.newline?
        # iyi: inside the open, so a `{"a" => 1` with the next line under
        # it names the literal and its line, as the multi-entry path does.
        open("hash literal", location) do
          next_token_skip_space_or_newline
          check :OP_RCURLY
        end
        next_token_skip_space
      else
        open("hash literal", location) do
          skip_space_or_newline
          if @token.type.op_comma?
            slash_is_regex!
            next_token_skip_space_or_newline
          else
            skip_space_or_newline
            check :OP_RCURLY
          end

          while !@token.type.op_rcurly?
            key_loc = @token.location
            key = parse_op_assign_no_control
            skip_space_or_newline
            if @token.type.op_colon? && key.is_a?(StringLiteral)
              raise "can't use 'key: value' syntax in a hash literal", key_loc
            else
              check :OP_EQ_GT
            end
            slash_is_regex!
            next_token_skip_space_or_newline
            entries << HashLiteral::Entry.new(key, parse_op_assign)
            skip_space
            if @token.type.op_comma?
              slash_is_regex!
              next_token_skip_space_or_newline
            else
              skip_space_or_newline
              check :OP_RCURLY
              break
            end
          end
          end_location = token_end_location
          next_token_skip_space
        end
      end

      new_hash_literal entries, line, column, end_location, allow_of: allow_of
    end

    def named_tuple_start?
      (@token.type.ident? || @token.type.const?) && current_char == ':' && peek_next_char != ':'
    end

    def string_literal_start?
      @token.type.delimiter_start? && @token.delimiter_state.kind.string?
    end

    def parse_tuple(first_exp, location)
      exps = [] of ASTNode
      end_location = nil

      open("tuple literal", location) do
        exps << first_exp
        while !@token.type.op_rcurly?
          exp_location = @token.location

          if @token.type.op_star?
            next_token_skip_space_or_newline
            exp = Splat.new(parse_op_assign_no_control).at(exp_location)
          else
            exp = parse_op_assign_no_control
          end

          exps << exp
          skip_space

          if @token.type.op_comma?
            next_token_skip_space_or_newline
          else
            skip_space_or_newline
            check :OP_RCURLY
            break
          end
        end
        end_location = token_end_location
        next_token_skip_space
      end

      TupleLiteral.new(exps).at_end(end_location)
    end

    def new_hash_literal(entries, line, column, end_location, allow_of = true)
      of = nil

      if allow_of
        if @token.keyword?(:of)
          next_token_skip_space_or_newline
          of_key = parse_bare_proc_type
          check :OP_EQ_GT
          next_token_skip_space_or_newline
          of_value = parse_bare_proc_type
          of = HashLiteral::Entry.new(of_key, of_value)
          end_location = of_value.end_location
        end

        if entries.empty? && !of && !ris_collection_syntax?
          raise "for empty hashes use '{} of KeyType => ValueType'", line, column
        end
      end

      HashLiteral.new(entries, of).at_end(end_location)
    end

    def parse_named_tuple(location)
      parse_named_tuple(location, @token.value.to_s)
    end

    def parse_named_tuple(location, first_key)
      next_token_never_a_symbol

      slash_is_regex!
      next_token_skip_space

      first_value = parse_op_assign
      skip_space_or_newline

      entries = [] of NamedTupleLiteral::Entry
      entries << NamedTupleLiteral::Entry.new(first_key, first_value)

      if @token.type.op_comma?
        next_token_skip_space_or_newline

        while !@token.type.op_rcurly?
          key_location = @token.location
          key = @token.value.to_s
          if named_tuple_start?
            next_token_never_a_symbol
          elsif string_literal_start?
            key = parse_string_without_interpolation("named tuple name", want_skip_space: false)
          else
            raise "expected '}' or named tuple name, not #{@token}", @token
          end

          if key.empty?
            raise "named tuple name cannot be empty", key_location
          end

          if @token.type.space?
            raise "space not allowed between named argument name and ':'"
          end

          check :OP_COLON

          if entries.any? { |entry| entry.key == key }
            raise "duplicated key: #{key}", @token
          end

          slash_is_regex!
          next_token_skip_space

          value = parse_op_assign_no_control
          skip_space

          entries << NamedTupleLiteral::Entry.new(key, value)
          if @token.type.op_comma?
            next_token_skip_space_or_newline
          else
            break
          end
        end
      end

      skip_space_or_newline
      check :OP_RCURLY

      end_location = token_end_location
      next_token_skip_space

      NamedTupleLiteral.new(entries).at(location).at_end(end_location)
    end

    def parse_require
      raise "can't require inside type declarations", @token if @type_nest > 0

      next_token_skip_space
      string_literal = parse_string_literal_without_interpolation("require")

      skip_space

      Require.new(string_literal.value).at_end(string_literal)
    end

    def parse_case
      slash_is_regex!
      next_token_skip_space_or_newline
      while @token.type.op_semicolon?
        next_token_skip_space
      end

      # `in` starts a branch as `when` does: `case` / `in` / `end` read the
      # `in` as the value to match, and check answered "undefined local
      # variable or method 'in'" where the `case ... in` has no value.
      unless @token.value.in?(Keyword::WHEN, Keyword::IN, Keyword::ELSE, Keyword::END)
        cond = parse_op_assign_no_control
        skip_statement_end
      end

      # iyi: `it` names the value being matched inside every branch
      # (iyi SPEC III.1.1). It has to be declared before the bodies are parsed,
      # because that is where an identifier is decided to be a variable rather
      # than a call. A tuple subject has no single value to name, so it is left
      # out rather than given one of its elements.
      binds_it = iyi? && !cond.nil? && !cond.is_a?(TupleLiteral)
      push_var_name "it" if binds_it

      whens = [] of When
      a_else = nil
      exhaustive = nil

      # All when expressions, so we can detect duplicates
      when_exps = Set(ASTNode).new

      while true
        case @token.value
        when Keyword::WHEN, Keyword::IN
          if exhaustive.nil?
            exhaustive = @token.value == Keyword::IN
            if exhaustive && !cond
              raise "exhaustive case (case ... in) requires a case expression (case exp; in ..)"
            end
          elsif exhaustive && @token.value == Keyword::WHEN
            raise "expected 'in', not 'when'"
          elsif !exhaustive && @token.value == Keyword::IN
            raise "expected 'when', not 'in'"
          end

          location = @token.location
          {% if compare_versions(Crystal::VERSION, "1.1.0") < 0 %}
            # FIXME: Workaround for compiler bug in Crystal 1.0 and earlier (https://github.com/crystal-lang/crystal/pull/15452#issuecomment-2653266710)
            end_location = token_end_location
          {% end %}
          slash_is_regex!
          next_token_skip_space_or_newline
          when_conds = [] of ASTNode

          if cond.is_a?(TupleLiteral)
            raise "splat is not allowed inside case expression" if cond.elements.any?(Splat)

            while true
              if @token.type.op_lcurly?
                curly_location = @token.location

                next_token_skip_space_or_newline

                tuple_elements = [] of ASTNode

                while true
                  exp = parse_when_expression(cond, single: false, exhaustive: exhaustive)
                  check_valid_exhaustive_expression(exp) if exhaustive

                  tuple_elements << exp

                  skip_space
                  if @token.type.op_comma?
                    next_token_skip_space_or_newline
                  else
                    break
                  end
                end

                if tuple_elements.size != cond.elements.size
                  raise "wrong number of tuple elements (given #{tuple_elements.size}, expected #{cond.elements.size})", curly_location
                end

                tuple = TupleLiteral.new(tuple_elements).at(curly_location)
                when_conds << tuple
                add_when_exp(when_exps, tuple)

                check :OP_RCURLY
                next_token_skip_space
              else
                exp = parse_when_expression(cond, single: true, exhaustive: exhaustive)
                when_conds << exp
                add_when_exp(when_exps, exp)
                skip_space
              end

              break if when_expression_end
            end
          else
            while true
              exp = parse_when_expression(cond, single: true, exhaustive: exhaustive)
              check_valid_exhaustive_expression(exp) if exhaustive

              when_conds << exp
              add_when_exp(when_exps, exp)
              skip_space
              break if when_expression_end
            end
          end

          when_body = parse_expressions
          skip_space_or_newline
          whens << When.new(when_conds, when_body)
            .at(location)
            .at_end(when_conds.last.end_location)
        when Keyword::ELSE
          if exhaustive
            raise "exhaustive case (case ... in) doesn't allow an 'else'"
          end

          next_token_skip_statement_end
          a_else = parse_expressions
          skip_statement_end
          check_ident :end
          end_location = token_end_location
          next_token
          break
        when Keyword::END
          end_location = token_end_location
          next_token
          break
        else
          unexpected_token "expecting when, else or end"
        end
      end

      node = Case.new(cond, whens, a_else, exhaustive.nil? ? false : exhaustive).at_end(end_location)
      node.binds_it = binds_it
      node
    end

    def check_valid_exhaustive_expression(exp)
      case exp
      when NilLiteral, BoolLiteral, Path, Generic, Underscore
        return
      when Call
        if exp.obj.is_a?(ImplicitObj) && exp.name.ends_with?('?') &&
           exp.args.empty? && !exp.named_args &&
           !exp.block
          return
        end

        if (exp.obj.is_a?(Path) || exp.obj.is_a?(Generic)) && exp.name == "class" &&
           exp.args.empty? && !exp.named_args &&
           !exp.block
          return
        end
      end

      # iyi: `in 1` - a value under `in`, the Rust `match` arm and the
      # samples' `case ... in Type` carried over to values. The sentence
      # listed what `in` takes and not the construct that matches a value.
      if iyi? && exp.is_a?(NumberLiteral | StringLiteral | CharLiteral | SymbolLiteral | RangeLiteral)
        raise "`in #{exp}` matches a value, and `in` matches types: a value is matched with `when #{exp} then ...`, and `else` takes the rest (`_` is no pattern here)", exp.location.not_nil!
      end
      raise "expression of exhaustive case (case ... in) must be a constant (like `IO::Memory`), a generic (like `Array(Int32)`), a bool literal (true or false), a nil literal (nil) or a question method (like `.red?`)", exp.location.not_nil!
    end

    # Adds an expression to all when expressions and error on duplicates
    def add_when_exp(when_exps, exp)
      return unless when_exp_constant?(exp)

      if when_exps.includes?(exp)
        raise "duplicate when #{exp} in case", exp.location.not_nil!
      end

      when_exps << exp
    end

    # Only error on constant values, because calls might have side-effects:
    # a first call might return one value and not match the case
    # value, but the second same call returns something different
    # and matches it.
    def when_exp_constant?(exp)
      case exp
      when NilLiteral, BoolLiteral, CharLiteral, NumberLiteral,
           StringLiteral, SymbolLiteral, Path
        true
      when ArrayLiteral
        exp.elements.all? { |e| when_exp_constant?(e) }
      when TupleLiteral
        exp.elements.all? { |e| when_exp_constant?(e) }
      when RegexLiteral
        when_exp_constant?(exp.value)
      when RangeLiteral
        when_exp_constant?(exp.from) &&
          when_exp_constant?(exp.to)
      else
        false
      end
    end

    def when_expression_end
      slash_is_regex!
      if @token.keyword?(:then)
        next_token_skip_space_or_newline
        return true
      else
        case @token.type
        when .op_comma?
          next_token_skip_space_or_newline
        when .newline?
          skip_space_or_newline
          return true
        when .op_semicolon?
          skip_statement_end
          return true
        else
          unexpected_token "expecting ',', ';' or '\\n'"
        end
      end
      false
    end

    def parse_when_expression(cond, single, exhaustive)
      if cond && @token.type.op_period?
        location = @token.location
        next_token
        call = parse_var_or_call(force_call: true).at(location)
        case call
        when Call        then call.obj = ImplicitObj.new
        when RespondsTo  then call.obj = ImplicitObj.new
        when IsA         then call.obj = ImplicitObj.new
        when Cast        then call.obj = ImplicitObj.new
        when NilableCast then call.obj = ImplicitObj.new
        when Not         then call.exp = ImplicitObj.new
        else
          raise "BUG: expected Call, RespondsTo, IsA, Cast or NilableCast"
        end
        call
      elsif single && @token.type.underscore?
        if exhaustive
          raise "'when _' is not supported"
        else
          raise "'when _' is not supported, use 'else' block instead"
        end
      else
        parse_op_assign_no_control
      end
    end

    def parse_select
      slash_is_regex!
      next_token_skip_space
      skip_statement_end

      {% if compare_versions(Crystal::VERSION, "1.1.0") < 0 %}
        # FIXME: Workaround for compiler bug in Crystal 1.0 and earlier (https://github.com/crystal-lang/crystal/pull/15452#issuecomment-2653266710)
        end_location = token_end_location
      {% end %}
      whens = [] of When

      while true
        case @token.value
        when Keyword::WHEN
          slash_is_regex!
          next_token_skip_space_or_newline

          location = @token.location
          condition = parse_op_assign_no_control
          unless valid_select_when?(condition)
            raise "invalid select when expression: must be an assignment or call", location
          end

          skip_space
          unless when_expression_end
            unexpected_token "expecting then, ';' or newline"
          end
          skip_statement_end

          body = parse_expressions
          skip_space_or_newline

          whens << When.new(condition, body)
            .at(location)
            .at_end(condition.end_location)
        when Keyword::ELSE
          if whens.size == 0
            unexpected_token "expecting when"
          end
          slash_is_regex!
          next_token_skip_statement_end
          a_else = parse_expressions
          skip_statement_end
          check_ident :end
          end_location = token_end_location
          next_token
          break
        when Keyword::END
          if whens.empty?
            unexpected_token "expecting when, else or end"
          end
          end_location = token_end_location
          next_token
          break
        else
          unexpected_token "expecting when, else or end"
        end
      end

      Select.new(whens, a_else).at_end(end_location)
    end

    def valid_select_when?(node)
      case node
      when Assign
        node.value.is_a?(Call)
      when Call
        true
      else
        false
      end
    end

    def parse_include
      parse_include_or_extend Include
    end

    def parse_extend
      return parse_ris_extend_with if iyi? && ris_extend_with_ahead?
      node = parse_include_or_extend Extend
      if iyi? && (file = @filename).is_a?(String) && file.ends_with?(".ri")
        raise "Ruby's `extend #{node.name}` is not ris; write `include #{node.name}` in the type's body " \
              "or `extend X with #{node.name}` (SPEC 7.8)", node.name.location || @token.location
      end
      node
    end

    # ris: whether the `extend` at the token heads `extend X with M`
    # (SPEC 7.8): a type, then the contextual word `with`.
    private def ris_extend_with_ahead? : Bool
      peek_ahead do
        next_token_skip_space
        found = false
        depth = 0
        until @token.type.newline? || @token.type.eof? || @token.type.op_semicolon?
          case @token.type
          when .op_lparen?, .op_lsquare? then depth += 1
          when .op_rparen?, .op_rsquare? then depth -= 1
          end
          if depth == 0 && @token.keyword?(:with)
            found = true
            break
          end
          next_token
        end
        found
      end
    end

    # ris: `extend X with M1, M2 [where T has N, ...]`, one line with no
    # body, or a body of answers closed by `end` (SPEC 7.8). Lowered to
    # one ImplDef holding every listed module; the top-level visitor
    # splits it, one module each, and checks the body holds only answers.
    def parse_ris_extend_with
      @type_nest += 1
      location = @token.location
      doc = @token.doc
      column = location.column_number
      next_token_skip_space_or_newline
      target_location = @token.location
      target = parse_bare_proc_type
      skip_space
      next_token_skip_space_or_newline # `with`
      name_location = @token.location
      modules = [] of {Path, Array(ASTNode)?}
      loop do
        module_location = @token.location
        node = parse_generic
        case node
        when Path
          modules << {node, nil}
        when Generic
          name = node.name
          unless name.is_a?(Path) && node.suffix.none? && node.named_args.nil?
            raise "expected a module name after `with`: `extend X with M` (SPEC 7.8)", module_location
          end
          modules << {name, node.type_vars}
        else
          raise "expected a module name after `with`: `extend X with M` (SPEC 7.8)", module_location
        end
        skip_space
        break unless @token.type.op_comma?
        next_token_skip_space_or_newline
      end
      if @token.type.ident? && @token.value == "forall"
        raise "A target's parameters are bound by it; write `extend #{target} with #{modules.first[0]}` (SPEC 7.8)", @token
      end
      bounds = nil
      if @token.type.ident? && @token.value == "where"
        next_token_skip_space
        bounds = {} of String => ASTNode
        loop do
          check Token::Kind::CONST
          name = @token.value.to_s
          next_token_skip_space
          unless @token.type.ident? && @token.value == "has"
            raise "a bound is written `where #{name} has M` (SPEC 7.8)", @token
          end
          next_token_skip_space_or_newline
          bounds[name] = parse_iyi_bound
          skip_space
          break unless @token.type.op_comma?
          next_token_skip_space_or_newline
        end
      end
      check_iyi_braced_body("extend")
      header_end = token_end_location
      bodyless = @token.type.eof? || peek_ahead do
        skip_statement_end
        !@token.keyword?(:end) && (@token.type.eof? || @token.location.column_number <= column)
      end
      skip_statement_end unless bodyless
      if bodyless
        body = Nop.new
        end_location = header_end
      else
        body = push_visibility { parse_trait_or_impl_body }
        check_iyi_left_open(body, "extend")
        end_location = token_end_location
        check_ident :end
        next_token_skip_space
      end
      @type_nest -= 1
      assoc_types = collect_impl_assoc_types(body)
      first = modules.first
      impl_def = ImplDef.new first[0], target, body, nil, bounds, first[1], assoc_types
      impl_def.ris_extend = true
      impl_def.ris_bodyless = bodyless
      impl_def.ris_extend_modules = modules
      impl_def.doc = doc
      impl_def.name_location = name_location
      impl_def.end_location = end_location
      impl_def.at(location)
      impl_def
    end

    def parse_include_or_extend(klass)
      location = @token.location

      next_token_skip_space_or_newline

      if @token.keyword?(:self)
        name = Self.new.at(@token.location)
        name.end_location = token_end_location
        next_token_skip_space
      else
        name = parse_generic
        skip_space
      end

      klass.new name
    end

    def parse_to_def(a_def)
      prepare_parse_def
      @def_nest += 1

      result = parse

      a_def.calls_super = @calls_super
      a_def.calls_initialize = @calls_initialize
      a_def.calls_previous_def = @calls_previous_def
      a_def.uses_block_arg = @uses_block_arg
      a_def.assigns_special_var = @assigns_special_var

      result
    end

    def parse_def(is_abstract = false, is_macro_def = false, doc = nil)
      doc ||= @token.doc

      prepare_parse_def
      a_def = with_isolated_var_scope do
        parse_def_helper is_abstract: is_abstract
      end

      a_def.calls_super = @calls_super
      a_def.calls_initialize = @calls_initialize
      a_def.calls_previous_def = @calls_previous_def
      a_def.uses_block_arg = @uses_block_arg
      a_def.assigns_special_var = @assigns_special_var
      a_def.doc = doc
      @calls_super = false
      @calls_initialize = false
      @calls_previous_def = false
      @uses_block_arg = false
      @assigns_special_var = false
      @block_arg_name = nil
      @is_macro_def = false
      a_def
    end

    def prepare_parse_def
      @calls_super = false
      @calls_initialize = false
      @calls_previous_def = false
      @uses_block_arg = false
      @block_arg_name = nil
      @assigns_special_var = false
      @is_macro_def = false
    end

    def parse_macro
      doc = @token.doc

      # Force lexer return if possible a def or macro name
      # cases like: def `, def /, def //
      # that in regular statements states for delimiters
      # here must be treated as method names.
      name = consume_def_or_macro_name("macro")
      check_iyi_method_missing name

      with_isolated_var_scope do
        name_location = @token.location

        case @token.type
        when .const?
          raise "macro can't have a receiver"
        when .ident?
          check_valid_def_name
          equals_sign, _ = consume_def_equals_sign_skip_space
          name = "#{name}=" if equals_sign
        else
          check_valid_def_op_name
          next_token_skip_space
        end

        params = [] of Arg

        found_default_value = false
        found_splat = false
        found_double_splat = nil

        splat_index = nil
        double_splat = nil
        index = 0

        case @token.type
        when .op_lparen?
          next_token_skip_space_or_newline
          while !@token.type.op_rparen?
            extras = parse_param(params,
              extra_assigns: nil,
              parentheses: true,
              found_default_value: found_default_value,
              found_splat: found_splat,
              found_double_splat: found_double_splat,
              allow_restrictions: false)
            if !found_default_value && extras.default_value
              found_default_value = true
            end
            if !splat_index && extras.splat
              splat_index = index
              found_splat = true
            end
            if extras.double_splat
              double_splat = params.pop
              found_double_splat = double_splat
            end
            if block_param = extras.block_arg
              check :OP_RPAREN
              break
            elsif @token.type.op_comma?
              next_token_skip_space_or_newline
            else
              skip_space_or_newline
              check :OP_RPAREN
            end
            index += 1
          end

          if splat_index == params.size - 1 && params.last.name.empty?
            raise "named parameters must follow bare *", params.last.location.not_nil!
          end

          next_token
        when .ident?, .op_star?
          if @token.keyword?(:end)
            unexpected_token "expected ';' or newline"
          else
            unexpected_token "parentheses are mandatory for macro parameters"
          end
        when .op_semicolon?, .newline?
          # Skip
        when .op_period?
          raise "macro can't have a receiver"
        else
          unexpected_token
        end

        end_location = nil

        if @token.keyword?(:end)
          end_location = token_end_location
          body = Expressions.new
          next_token_skip_space
        else
          body, end_location = parse_macro_body(name_location)
        end

        node = Macro.new name, params, body, block_param, splat_index, double_splat: double_splat
        node.name_location = name_location
        node.doc = doc
        node.end_location = end_location
        set_visibility node
        node
      end
    end

    def parse_macro_body(start_location, macro_state = Token::MacroState.default)
      skip_whitespace = check_macro_skip_whitespace
      slash_is_regex!

      pieces = [] of ASTNode

      while true
        next_macro_token macro_state, skip_whitespace
        macro_state = @token.macro_state
        if macro_state.yields
          @block_arity ||= 0
        end

        skip_whitespace = false

        case @token.type
        when .macro_literal?
          pieces << MacroLiteral.new(@token.value.to_s).at(@token.location).at_end(token_end_location)
        when .macro_expression_start?
          location = @token.location
          exp = MacroExpression.new(parse_macro_expression).at(location)
          check_macro_expression_end
          skip_whitespace = check_macro_skip_whitespace
          pieces << exp.at_end(token_end_location)
        when .macro_control_start?
          macro_control = iyi_nest { parse_macro_control(start_location, macro_state) }
          if macro_control
            skip_space_or_newline
            check :OP_PERCENT_RCURLY
            pieces << macro_control
            skip_whitespace = check_macro_skip_whitespace
          else
            return new_macro_expressions(pieces), nil
          end
        when .macro_var?
          macro_var_name = @token.value.to_s
          location = @token.location
          if macro_var_name[0].uppercase? || macro_var_name[0].titlecase?
            warnings.add_warning_at @token.location, "macro fresh variables with constant names are deprecated"
          end

          if lookahead { next_token.type.op_lcurly? }
            if macro_var_name.size == 1
              warnings.add_warning_at @token.location, "single-letter macro fresh variables with indices are deprecated"
            end
            macro_var_exps = parse_macro_var_exps
          else
            macro_var_exps = nil
          end
          pieces << MacroVar.new(macro_var_name, macro_var_exps).at(location).at_end(token_end_location)
        when .macro_end?
          break
        when .eof?
          raise "unterminated macro", start_location
        else
          unexpected_token
        end
      end

      end_location = token_end_location

      next_token

      {new_macro_expressions(pieces), end_location}
    end

    private def new_macro_expressions(pieces)
      if pieces.empty?
        Expressions.new
      else
        Expressions.from(pieces)
      end
    end

    def parse_macro_var_exps
      next_token

      exps = [] of ASTNode
      while !@token.type.op_rcurly?
        exps << parse_expression_inside_macro
        skip_space
        case @token.type
        when .op_comma?
          next_token_skip_space
        when .op_rcurly?
          break
        else
          unexpected_token %(expecting "," or "}")
        end
      end
      exps
    end

    def check_macro_skip_whitespace
      if current_char == '\\' && peek_next_char.ascii_whitespace?
        next_char
        true
      else
        false
      end
    end

    def parse_percent_macro_expression
      raise "can't nest macro expressions", @token if @in_macro_expression

      slash_is_regex!
      location = @token.location
      macro_exp = parse_macro_expression
      check_macro_expression_end
      end_location = token_end_location
      next_token
      MacroExpression.new(macro_exp).at(location).at_end(end_location)
    end

    def parse_macro_expression
      next_token_skip_space_or_newline
      parse_expression_inside_macro
    end

    def check_macro_expression_end
      if @token.type.op_comma?
        raise <<-MSG
          expecting token ',', not '}'

          If you are nesting tuples or hashes you must write them like this:

              { {x, y}, {z, w} } # Note the space after the first curly brace

          because {{...}} is parsed as a macro expression.
          MSG
      end

      check :OP_RCURLY

      next_token
      check :OP_RCURLY
    end

    def parse_percent_macro_control
      raise "can't nest macro expressions", @token if @in_macro_expression

      macro_control = parse_macro_control(@token.location)
      if macro_control
        skip_space_or_newline
        check :OP_PERCENT_RCURLY
        next_token_skip_space
        macro_control
      else
        unexpected_token_in_atomic
      end
    end

    def parse_macro_control(start_location, macro_state = Token::MacroState.default)
      location = @token.location
      next_token_skip_space_or_newline

      case @token.value
      when Keyword::FOR
        next_token_skip_space

        vars = [] of Var

        while true
          var = case @token.type
                when .underscore?
                  "_"
                when .ident?
                  @token.value.to_s
                else
                  unexpected_token "expecting ident or underscore"
                end
          vars << Var.new(var).at(@token.location).at_end(token_end_location)

          next_token_skip_space
          if @token.type.op_comma?
            next_token_skip_space
          else
            break
          end
        end

        check_ident :in
        next_token_skip_space

        exp = parse_expression_inside_macro

        check :OP_PERCENT_RCURLY

        macro_state.control_nest += 1
        body, end_location = parse_macro_body(start_location, macro_state)
        macro_state.control_nest -= 1

        check_ident :end
        next_token_skip_space
        check :OP_PERCENT_RCURLY

        return MacroFor.new(vars, exp, body).at_end(token_end_location)
      when Keyword::IF
        return parse_macro_if(start_location, macro_state).at(location)
      when Keyword::UNLESS
        return parse_macro_if(start_location, macro_state, is_unless: true).at(location)
      when Keyword::BEGIN
        next_token_skip_space
        check :OP_PERCENT_RCURLY

        macro_state.control_nest += 1
        body, end_location = parse_macro_body(start_location, macro_state)
        macro_state.control_nest -= 1

        check_ident :end
        next_token_skip_space
        check :OP_PERCENT_RCURLY

        return MacroIf.new(BoolLiteral.new(true), body).at(location).at_end(token_end_location)
      when Keyword::ELSE, Keyword::ELSIF, Keyword::END
        return nil
      when Keyword::VERBATIM
        next_token_skip_space
        unless @token.keyword?(:do)
          unexpected_token(msg: "expecting 'do'")
        end
        next_token_skip_space
        check :OP_PERCENT_RCURLY

        macro_state.control_nest += 1
        body, end_location = parse_macro_body(start_location, macro_state)
        macro_state.control_nest -= 1

        check_ident :end
        next_token_skip_space
        check :OP_PERCENT_RCURLY

        return MacroVerbatim.new(body).at_end(token_end_location)
      else
        # will be parsed as a normal expression
      end

      @in_macro_expression = true
      exps = parse_expressions
      @in_macro_expression = false

      MacroExpression.new(exps, output: false).at(location).at_end(token_end_location)
    end

    def parse_macro_if(start_location, macro_state, check_end = true, is_unless = false)
      location = @token.location

      next_token_skip_space

      @in_macro_expression = true
      cond = parse_op_assign
      @in_macro_expression = false

      if !@token.type.op_percent_rcurly? && check_end
        @in_macro_expression = true
        if is_unless
          node = parse_unless_after_condition cond, location
        else
          node = parse_if_after_condition cond, location, true
        end
        skip_statement_end
        exps = parse_expressions
        @in_macro_expression = false
        check :OP_PERCENT_RCURLY

        exps = Expressions.concat!(node, exps)
        return MacroExpression.new(exps, output: false).at_end(token_end_location)
      end

      check :OP_PERCENT_RCURLY

      macro_state.control_nest += 1
      a_then, end_location = parse_macro_body(start_location, macro_state)
      macro_state.control_nest -= 1

      case @token.value
      when Keyword::ELSE
        next_token_skip_space
        check :OP_PERCENT_RCURLY

        macro_state.control_nest += 1
        a_else, end_location = parse_macro_body(start_location, macro_state)
        macro_state.control_nest -= 1

        if check_end
          check_ident :end
          next_token_skip_space
          check :OP_PERCENT_RCURLY
        end
      when Keyword::ELSIF
        unexpected_token if is_unless
        start_loc = @token.location
        a_else = parse_macro_if(start_location, macro_state, false).at(start_loc)

        if check_end
          check_ident :end
          next_token_skip_space
          check :OP_PERCENT_RCURLY
        end
      when Keyword::END
        if check_end
          next_token_skip_space
          check :OP_PERCENT_RCURLY
        end
      else
        unexpected_token
      end

      a_then, a_else = a_else, a_then if is_unless
      MacroIf.new(cond, a_then, a_else, is_unless: is_unless).at_end(token_end_location)
    end

    def parse_expression_inside_macro
      @in_macro_expression = true

      case @token.type
      when .op_star?
        next_token_skip_space
        exp = parse_expression
        exp = Splat.new(exp).at(exp)
      when .op_star_star?
        next_token_skip_space
        exp = parse_expression
        exp = DoubleSplat.new(exp).at(exp)
      else
        exp = parse_expression
      end

      skip_space_or_newline

      @in_macro_expression = false
      exp
    end

    # << < <= == === != =~ !~ >> > >= + - * / // ! ~ % & | ^ ** [] []? []= <=> &+ &- &* &**
    DefOrMacroCheck2 = [
      :OP_LT_LT, :OP_LT, :OP_LT_EQ, :OP_EQ_EQ, :OP_EQ_EQ_EQ, :OP_BANG_EQ, :OP_EQ_TILDE,
      :OP_BANG_TILDE, :OP_GT_GT, :OP_GT, :OP_GT_EQ, :OP_PLUS, :OP_MINUS, :OP_STAR, :OP_SLASH,
      :OP_SLASH_SLASH, :OP_BANG, :OP_TILDE, :OP_PERCENT, :OP_AMP, :OP_BAR, :OP_CARET, :OP_STAR_STAR,
      :OP_LSQUARE_RSQUARE, :OP_LSQUARE_RSQUARE_EQ, :OP_LSQUARE_RSQUARE_QUESTION, :OP_LT_EQ_GT,
      :OP_AMP_PLUS, :OP_AMP_MINUS, :OP_AMP_STAR, :OP_AMP_STAR_STAR,
    ] of Token::Kind

    def parse_def_helper(is_abstract = false)
      def_location = @token.location
      @doc_enabled = false
      @def_nest += 1

      # At this point we want to attach the "do" to calls inside the def,
      # not to calls that might have this def as a macro argument.
      @stop_on_do = false

      # The name is read from `def` on, in the mode that reads `` ` `` and
      # `/` as names, as `macro` reads its own: a first token taken before it
      # was skipped unread when no space came between, so `def{ f(x)`,
      # `def[ f(x)` and ``def` f`` were each `def f`.
      consume_def_or_macro_name

      receiver = nil
      @block_arity = nil
      name_location = @token.location
      receiver_location = @token.location
      end_location = token_end_location

      if @token.type.const?
        receiver = parse_path
        skip_space
        last_was_space = false
      elsif @token.type.ident?
        check_valid_def_name
        check_iyi_reserved_def_name
        name = @token.value.to_s

        equals_sign, _ = consume_def_equals_sign
        check_iyi_def_bang
        name = "#{name}=" if equals_sign
        last_was_space = @token.type.space?
        skip_space
      else
        check_valid_def_op_name
        name = @token.type.to_s

        next_token
        last_was_space = @token.type.space?
        skip_space
      end

      params = [] of Arg
      extra_assigns = [] of ASTNode

      if @token.type.op_period?
        unless receiver
          if name
            receiver = Var.new(name).at(receiver_location).at_end(end_location)
          else
            raise "shouldn't reach this line"
          end
        end

        consume_def_or_macro_name

        if @token.type.ident?
          check_valid_def_name
          check_iyi_reserved_def_name
          name = @token.value.to_s

          name_location = @token.location
          equals_sign, _ = consume_def_equals_sign
          check_iyi_def_bang
          name = "#{name}=" if equals_sign
          last_was_space = @token.type.space?
          skip_space
        else
          check DefOrMacroCheck2
          check_valid_def_op_name
          name = @token.type.to_s

          name_location = @token.location
          next_token
          last_was_space = @token.type.space?
          skip_space
        end
      else
        if receiver
          unexpected_token
        else
          raise "shouldn't reach this line" unless name
        end
        name = name.not_nil!
      end

      found_default_value = false
      found_splat = false
      found_double_splat = nil
      found_block = false

      index = 0
      splat_index = nil
      double_splat = nil
      # ris: SPEC 7.7, where an old-form signature's edit would start.
      @ris_old_restrictions = [] of ASTNode
      signature_start = @token.location
      arrow_type = nil

      case @token.type
      when .op_lparen?
        next_token_skip_space_or_newline
        while !@token.type.op_rparen?
          extras = parse_param(params,
            extra_assigns: extra_assigns,
            parentheses: true,
            found_default_value: found_default_value,
            found_splat: found_splat,
            found_double_splat: found_double_splat,
            allow_restrictions: true,
          )
          if !found_default_value && extras.default_value
            found_default_value = true
          end
          if !splat_index && extras.splat
            splat_index = index
            found_splat = true
          end
          if extras.double_splat
            double_splat = params.pop
            found_double_splat = double_splat
          end
          if block_param = extras.block_arg
            compute_block_arg_yields block_param
            check :OP_RPAREN
            found_block = true
            break
          elsif @token.type.op_comma?
            next_token_skip_space_or_newline
          else
            skip_space_or_newline
            check :OP_RPAREN
          end
          index += 1
        end

        end_location = token_end_location

        if Lexer.setter?(name)
          if params.size > 1 || found_splat || found_double_splat
            raise "setter method '#{name}' cannot have more than one parameter"
          elsif found_block
            raise "setter method '#{name}' cannot have a block"
          end
        end

        if splat_index == params.size - 1 && params.last.name.empty?
          raise "named parameters must follow bare *", params.last.location.not_nil!
        end

        next_token
        last_was_space = @token.type.space?
        skip_space
        if @token.type.symbol?
          raise "a space is mandatory between ':' and return type", @token
        end
      when .ident?, .instance_var?, .class_var?, .op_star?, .op_star_star?
        if @token.keyword?(:end)
          unexpected_token %(expected ";" or newline)
        else
          unexpected_token "parentheses are mandatory for def parameters"
        end
      when .op_semicolon?, .newline?
        # Skip
      when .op_colon?
        # Skip
      when .op_amp?
        unexpected_token "parentheses are mandatory for def parameters"
      when .symbol?
        raise "a space is mandatory between ':' and return type", @token
      when .op_minus_gt?
        # Read below, with the arrow after a `)`.
        unexpected_token unless ris_arrow_allowed?
      when .op_bang?
        ris_bang_error if iyi?
        unexpected_token
      else
        iyi_check_angle_generic("def") if @token.type.op_lt?
        if is_abstract && @token.type.eof?
          # OK
        else
          unexpected_token
        end
      end

      # ris: `-> T` (SPEC 7.7). The arrow comes after the `)` or the name;
      # T is the whole union a caller gets, errors included.
      if ris_arrow_allowed? && @token.type.op_minus_gt?
        arrow_type = iyi_return_arrow
        end_location = arrow_type.end_location
        skip_space
      end
      ris_bang_error if iyi? && @token.type.op_bang?

      if @token.type.op_colon?
        if arrow_type
          raise "write the return type once, after `->`: `def f(x: T) -> R` (SPEC 7.7)", @token
        end
        iyi_check_python_colon
        unless last_was_space
          warnings.add_warning_at @token.location, "space required before colon in return type restriction (run `ris check format --fix` to fix this)"
        end
        next_token_skip_space
        return_type = parse_bare_proc_type
        end_location = return_type.end_location
      else
        return_type = arrow_type
      end

      # The old form is recorded where its edit can be made: a def written
      # in a `.ri` file with a `name : T` or a `: R`.
      old_signature = nil
      # A def written with `-> R` may still hold an old `& : T`.
      old_return = arrow_type ? nil : return_type
      if iyi? && (@ris_old_restrictions.present? || old_return)
        if (stop = end_location) && signature_start.filename == stop.filename
          old_signature = RisOldSignature.new(signature_start, stop, @ris_old_restrictions.dup, old_return)
        end
      end
      @ris_old_restrictions.clear

      skip_space
      free_var_bounds = nil
      if @token.type.ident? && @token.value == "forall"
        next_token_skip_space
        free_vars, free_var_bounds = parse_def_free_vars
        ris_check_bare_after_bound(free_vars, free_var_bounds, params, return_type) if iyi?
      end

      skip_space
      where_bounds = nil
      if @token.type.ident? && @token.value == "where"
        where_location = @token.location
        next_token_skip_space
        where_bounds = parse_where_bounds
        iyi_check_method_where(where_location, where_bounds, free_vars, is_abstract)
      end

      # `fail` is the keyword in this def's body, and in no other (SPEC 7.7).
      outer_fail_type = @ris_fail_type
      @ris_fail_type = arrow_type

      if is_abstract
        body = Nop.new
      else
        slash_is_regex!
        skip_statement_end

        end_location = token_end_location

        if @token.keyword?(:end)
          body = Expressions.from(extra_assigns).at(@token.location)
          next_token_skip_space
        else
          iyi_opened "def", def_location
          body = parse_expressions
          if extra_assigns.size > 0
            exps = [] of ASTNode
            exps.concat extra_assigns
            if body.is_a?(Expressions)
              exps.concat body.expressions
            else
              exps.push body
            end
            body = Expressions.from(exps).at(body)
          end
          body, end_location, _ = parse_exception_handler body, implicit: true
          iyi_closed
        end
      end

      @ris_fail_type = outer_fail_type
      @def_nest -= 1
      @doc_enabled = @wants_doc

      node = Def.new name, params, body, receiver, block_param, return_type, @is_macro_def, @block_arity, is_abstract, splat_index, double_splat: double_splat, free_vars: free_vars
      node.free_var_bounds = free_var_bounds
      node.where_bounds = where_bounds
      node.ris_arrow_type = arrow_type
      node.ris_old_signature = old_signature
      node.ris_source = iyi?
      node.name_location = name_location
      set_visibility node
      node.end_location = end_location
      node
    end

    # ris: `-> T ! E` is not ris: a def's errors are members of T, the union
    # its callers get (SPEC 7.7).
    private def ris_bang_error : NoReturn
      raise "a def's errors are members of its return type: write " \
            "`-> T | E`, not `-> T ! E` (SPEC 7.7)", @token
    end

    # iyi: `def f(a : Int32) -> Int32` is another language's return arrow.
    # It parsed as a proc literal opening the body, and the report was
    # "expecting token '.', not 'NEWLINE'" - true of the parse and nothing
    # to do with the mistake. A `.cr` keeps the parse it always had.
    #
    # ris: the arrow is the signature form (SPEC 7.7): `def f(a: Int32) ->
    # Int32`. The type after it is read as any type, so `A -> B` there is a
    # proc type.
    # ris: a def's `-> R` (SPEC 7.7) is read in a `.ri` file, and in a macro
    # expansion of any file: a std macro written in ris (`getter x: T`)
    # expands to `def x -> T`, and a `.cr` caller reads its expansion in the
    # other language, which has no `def f -> ...` of its own to confuse.
    private def ris_arrow_allowed? : Bool
      iyi? || @filename.is_a?(VirtualFile)
    end

    private def iyi_return_arrow : ASTNode
      unexpected_token unless ris_arrow_allowed?
      next_token_skip_space
      parse_bare_proc_type
    end

    # iyi: `def hello(x : T) : String where T : Greet`, Rust's bound on a
    # function's own type parameter. Outside every type there is no
    # associated type for `where` to bound, and the name was bound by
    # nothing: with no caller the def passed `check`, and with one it was
    # "undefined constant T" with "Did you mean 'U'?" carried as the edit.
    # `forall` takes the same bounds, so the edit is the keyword. Beside a
    # `forall` the same `where` was let through, and bounded the `forall`'s
    # own name; there the edit is to move the bound, not to retype a keyword.
    #
    # And on an `abstract def`: a requirement is answered by every impl,
    # whatever its associated types are, so there is nothing for the bound to
    # withhold. `abstract def first : Elem where Elem : Show` with `Elem =
    # Float64` compiled, and a call through the trait printed 1.5.
    private def iyi_check_method_where(location : Location, bounds : Hash(String, ASTNode), free_vars : Array(String)?, is_abstract : Bool) : Nil
      return unless iyi?
      name, bound = bounds.first
      if is_abstract
        ::raise SyntaxException.new("`where` can't bound a requirement: every includer answers an `expect def`, whatever its " \
                                    "associated types are, so `where #{name} has #{bound}` would withhold nothing. `where` goes " \
                                    "on a default method, which the types that don't meet it go without (iyi SPEC II.6)",
          location.line_number, location.column_number, @filename, 5)
      end
      return unless @type_nest == 0
      refusal = SyntaxException.new("`where` bounds a `type Elem` of the module a method is written in; " \
                                    "a method's own type parameter is introduced by `forall`, which takes the " \
                                    "same bounds: `forall #{name} has #{bound}` (SPEC 7.7)",
        location.line_number, location.column_number, @filename, 5)
      refusal.suggestion = "forall" unless free_vars
      ::raise refusal
    end

    # iyi: `def max : Elem where Elem : Comparable` (iyi SPEC II.6).
    #
    # `forall` introduces a name and may bound it; `where` bounds a name that
    # is already in scope — an associated type of the enclosing trait. Keeping
    # the two separate keeps `forall`'s rule intact: a name it did not
    # introduce is not its business.
    private def parse_where_bounds : Hash(String, ASTNode)
      bounds = {} of String => ASTNode
      loop do
        check Token::Kind::CONST
        name = @token.value.to_s
        if bounds.has_key?(name)
          raise "duplicate `where` bound for #{name}", @token
        end
        name_location = @token.location
        next_token_skip_space

        # ris: `where Elem has Cmp` (SPEC 7.7).
        unless kind = ris_bound_follows?(name)
          raise "a bound is written `#{name} has M` (SPEC 7.7)", @token
        end
        bounds[name] = bound = parse_iyi_bound
        ris_old_bound(kind, name, bound, name_location)
        skip_space

        break unless @token.type.op_comma?
        next_token_skip_space_or_newline
      end
      bounds
    end

    # iyi: `def area : Float64` with no body, inside a trait, and the next
    # `def` under it.
    #
    # A requirement in a trait is spelled `abstract def` (iyi SPEC II.6); a
    # plain `def` opens a body, so the second `def` is read as nested and
    # the report is "can't define def inside def", which is true of the
    # parse and false of the mistake. Somebody arriving from a language
    # whose interfaces list bare signatures writes this first.
    private def check_iyi_bodiless_trait_def
      return unless iyi? && @inside_trait_or_impl && @def_nest > 0

      raise <<-MSG, @token
        can't define def inside def: the `def` above it has no `end`

        A method a module requires of its includers has no body and says
        so - `expect def name -> Type` (SPEC 7.8). A `def` with a body
        ends with `end`.
        MSG
    end

    # iyi: `def sort!` (iyi SPEC III.1.7, decision A).
    #
    # `!` is no longer part of a name, so by here it has been left as its own
    # token. After a `def` name there is nothing to propagate, and the author
    # almost certainly meant a Crystal-style mutating name — so this is the one
    # place that still explains the convention rather than reporting a stray
    # token.
    private def check_iyi_def_bang
      return unless iyi? && @token.type.op_bang?

      raise <<-MSG, @token
        `!` can't be part of a name in iyi

        Name the form that changes its receiver so it says so and the copy
        after the participle — `sort_in_place` mutates, `sorted` returns a new
        value. Postfix `!` propagates an error, and a name has none.
        MSG
    end

    # iyi: `def or` (iyi SPEC III.1.3). `.or` and `.or_panic` are recognised
    # at the call site by name, so a method of either name can never be
    # called: `def or` compiled, and `A.new.or(5)` was then refused as a
    # recovery with "no member of App::Main::A implements `Error`".
    #
    # `group` is reserved the same way (III.4.9): a bare `group do ... end`
    # is the compiler's group wherever it is written, so a program's own
    # `def group` compiled and its call was lowered as a group: "undefined
    # method 'join' for Spawner". The prelude's is the group, and is left.
    private def check_iyi_reserved_def_name
      return unless iyi?
      if @token.value == "group" && !iyi_prelude_file?
        raise "`group` is a reserved name in ris: `group do ... end` is the task " \
              "group the compiler knows by name, so a method called `group` would " \
              "be lowered as one (iyi SPEC III.4.9)", @token
      end
      return unless @token.value.in?("or", "or_panic")

      raise "`#{@token.value}` is a reserved name in ris: `.#{@token.value}` is the " \
            "error recovery the compiler knows by name, so a method called " \
            "`#{@token.value}` could never be called (iyi SPEC III.1.3)", @token
    end

    # iyi: a file of the prelude: one beside the `prelude.ri` of an `iyi/`
    # directory, which is where RIS_PATH finds the prelude, so a copy of it
    # a gate patches in a scratch directory is the prelude too (it was
    # refused by a `src/ris/` path test). An expansion is the file it
    # expands in: the prelude's `property group : IyiGroup?` writes a `def
    # group` into a virtual file.
    private def iyi_prelude_file? : Bool
      return false unless filename = @token.location.original_filename
      dir = ::File.dirname(filename)
      ::File.basename(dir) == "ris" && ::File.exists?(::File.join(dir, "prelude.ri"))
    end

    # iyi: `items.sort_by! { |x| ... }` — the same mistake at a call site.
    #
    # By here the `!` has been read as a propagation, and what follows it is
    # a block or an argument list, which a propagation cannot take: the
    # author wrote a Crystal bang method. Said here, because the token that
    # would otherwise be reported is the `{`, and "unexpected token" beside
    # a call that reads correctly in the other language teaches nothing.
    private def check_iyi_bang_call(atomic)
      return unless atomic.is_a?(Propagate) && (call = atomic.exp).is_a?(Call)
      # `println!("{}", x)`, `vec![1, 2]`: Rust's macros, which drew the
      # sentence below about Crystal's bang pairs and `sort_in_place` - or,
      # for `vec![`, "undefined local variable or method 'vec'".
      if call.obj.nil? && call.args.empty? && (spelling = IYI_RUST_MACROS[call.name]?) &&
         (@token.type.op_lparen? || (@token.type.op_lsquare? && call.name == "vec"))
        raise "`#{call.name}!` is Rust's macro, and ris has none of those: #{spelling}", call.name_location || @token.location
      end
      return unless @token.type.op_lcurly? || @token.type.op_lparen? || @token.keyword?(:do)

      # An argument list was told `!` "takes no block" too: `nomacro!(1)`.
      taken = @token.type.op_lparen? ? "arguments" : "block"
      raise <<-MSG, @token
        `#{call.name}!` is not a method here: `!` propagates an error, and takes no #{taken}

        `!` can't be part of a name in ris (iyi SPEC III.1.7a), so the pair
        Crystal spells `#{call.name}` and `#{call.name}!` is spelled after the
        participle for the copy and with `_in_place` for the one that changes
        its receiver — `sorted`, `sort_in_place`, `sorted_by`, `sort_in_place_by`.
        MSG
    end

    # iyi: the Rust macros a program opens with, and their spelling here.
    IYI_RUST_MACROS = {
      "println"   => "`puts x` writes a line, and a string interpolates where `{}` did: `puts \"x is \#{x}\"`",
      "print"     => "`print x` writes without the line break, and a string interpolates where `{}` did: `print \"x is \#{x}\"`",
      "eprintln"  => "`stderr.puts x` writes a line to standard error, and a string interpolates where `{}` did: `\"x is \#{x}\"`",
      "format"    => "a string interpolates where `{}` did: `\"x is \#{x}\"`",
      "panic"     => "`raise \"why\"` panics (iyi SPEC III.1.4)",
      "todo"      => "`raise \"not yet\"` panics (iyi SPEC III.1.4)",
      "vec"       => "an array is its literal, `[1, 2, 3]`, and an empty one says its type, `[] of Int32`",
      "assert"    => "`assert x == 1, \"why\"` panics when the condition is false",
      "assert_eq" => "`assert_eq a, b, \"why\"` panics showing both values when they differ",
    }

    # iyi: whether the current `!` token has a space or tab right before it.
    private def iyi_space_before_bang? : Bool
      start = @token.start
      start > 0 && @reader.string.byte_at(start - 1).unsafe_chr.in?(' ', '\t')
    end

    # iyi: a detached `!` with nothing after it on its line: `v = g(x) !`.
    # It read as propagation after a `)` and as the negation of the next
    # line otherwise. Only an attached `!` propagates (iyi SPEC III.1.2), and
    # a detached one that negates nothing is the attached form misspelt.
    private def iyi_check_detached_bang(subject : ASTNode?) : Nil
      return unless iyi? && iyi_space_before_bang?
      location = @token.location
      nothing_follows = peek_ahead do
        next_token_skip_space
        type = @token.type
        type.newline? || type.eof? || type.op_semicolon? || type.op_comma? ||
          type.op_rparen? || type.op_rsquare? || type.op_rcurly? || @token.keyword?(:end)
      end
      return unless nothing_follows

      attached = subject ? "`#{subject}!`" : "`f(x)!`"
      raise <<-MSG, location
        a `!` with a space before it doesn't propagate: write it attached, #{attached}

        Only an attached `!` propagates an error, so that `f !x` keeps meaning
        `f(!x)`, and this one has nothing after it to negate (iyi SPEC III.1.2).
        MSG
    end

    # iyi: `macro method_missing` (iyi SPEC III.3).
    #
    # It requires an open method set, and R-3 closes that by construction: a
    # type's methods are its own module's declarations plus its impls, all
    # known from export metadata. A hook that answers calls nobody declared
    # would make that set unknowable, which is the one thing the compilation
    # model needs it to be.
    #
    # Cheap to give up, and counted rather than assumed: one occurrence in the
    # whole Crystal standard library — the hook definition itself — none in
    # Kemal, against `responds_to?` across 34 files.
    private def check_iyi_method_missing(name)
      return unless iyi? && name == "method_missing"

      raise <<-MSG, @token
        `method_missing` doesn't exist in iyi

        It needs a method set that is open to names nobody declared, and R-3
        closes that: a type's methods are what its module declares plus its
        impls. Use compile-time `responds_to?`, which is what Crystal code
        reaches for anyway — see iyi SPEC III.3.
        MSG
    end

    def check_valid_def_name
      if @token.value.in?(Keyword::IS_A_QUESTION, Keyword::AS, Keyword::AS_QUESTION, Keyword::RESPONDS_TO_QUESTION, Keyword::NIL_QUESTION)
        raise "'#{@token.value}' is a pseudo-method and can't be redefined", @token
      end
    end

    def check_valid_def_op_name
      if @token.type.op_bang?
        raise "'!' is a pseudo-method and can't be redefined", @token
      end
    end

    # Returns the free variable names and, for iyi, the trait each one is
    # bounded by — `forall B : IntoBody` (iyi SPEC II.7 rule 3). A bound is a
    # trait path and nothing else: there is no separate constraint language,
    # so what you can bound by is what you can implement.
    # ris: `forall T has A, B` reads as a bare second parameter B, not a
    # second bound on T (SPEC 7.7). One the signature never names is that
    # mistake: refused, naming the form that repeats the parameter.
    private def ris_check_bare_after_bound(free_vars : Array(String), bounds : Hash(String, ASTNode)?, params : Array(Arg), return_type : ASTNode?) : Nil
      return unless bounds
      written = String.build do |io|
        params.each { |param| io << param.restriction << ' ' }
        io << return_type
      end
      free_vars.each_with_index do |name, i|
        next if i == 0 || bounds.has_key?(name)
        previous = free_vars[i - 1]
        next unless bound = bounds[previous]?
        next if written.matches?(/\b#{Regex.escape(name)}\b/)
        raise "`forall #{previous} has #{bound}, #{name}`: #{name} is a new type parameter the signature never uses; " \
              "a parameter takes one bound, `#{previous} has #{bound}`; drop `#{name}` (SPEC 7.7)"
      end
    end

    def parse_def_free_vars : {Array(String), Hash(String, ASTNode)?}
      free_vars = [] of String
      bounds = nil
      while true
        check :CONST
        free_var = @token.value.to_s
        raise "duplicated free variable name: #{free_var}", @token if free_vars.includes?(free_var)
        free_vars << free_var

        name_location = @token.location
        next_token_skip_space

        if kind = ris_bound_follows?(free_var)
          bounds ||= {} of String => ASTNode
          bounds[free_var] = bound = parse_iyi_bound
          ris_old_bound(kind, free_var, bound, name_location)
          skip_space
        end

        if @token.type.op_comma?
          next_token_skip_space
          check :CONST
        else
          break
        end
      end
      {free_vars, bounds}
    end

    # A bound, and a supertrait, is a trait as a type position names it, so a
    # parameterised one carries its arguments: `forall T : Into(String)`,
    # `where Elem : Into(String)`, `trait Ord(T) : Cmp(T)`. Read as a path,
    # the arguments were left behind — any `Into` met the bound, a `B` with
    # only `impl Into(Int32)` passed `forall T : Into(String)` and printed 2,
    # `(Float64)` on a def's line became its body's first statement, and the
    # supertrait was "expecting any of these tokens: ;, NEWLINE, SPACE (not
    # '(')".
    private def parse_iyi_bound : ASTNode
      parse_generic
    end

    def compute_block_arg_yields(block_arg)
      block_arg_restriction = block_arg.restriction

      # Unwrap parens unions
      while block_arg_restriction.is_a?(Union) && block_arg_restriction.singleton?
        block_arg_restriction = block_arg_restriction.types.first
      end

      if block_arg_restriction.is_a?(ProcNotation)
        @block_arity = block_arg_restriction.inputs.try(&.size) || 0
      else
        @block_arity = 0
      end
    end

    record ArgExtras,
      block_arg : Arg?,
      default_value : Bool,
      splat : Bool,
      double_splat : Bool

    def parse_param(params, extra_assigns, parentheses, found_default_value, found_splat, found_double_splat, allow_restrictions)
      annotations = nil

      # Parse annotations first since they would be before any actual param tokens.
      # Do this in a loop to account for multiple annotations.
      while @token.type.op_at_lsquare?
        (annotations ||= Array(Annotation).new) << parse_annotation
        skip_space_or_newline
      end

      if @token.type.op_amp?
        next_token
        space_after_amp = @token.type.space? || @token.type.newline?
        skip_space_or_newline

        if @token.type.op_colon? && !space_after_amp && !iyi? # anonymous block arg without space
          warnings.add_warning_at @token.location, "space required before colon in type restriction (run `ris check format --fix` to fix this)"
        end

        block_param = parse_def_block_param(extra_assigns, annotations)
        # ris: a nameless block param is `&: T` (SPEC 7.7); `& : T` is old.
        if iyi? && space_after_amp && block_param.name.empty? && (old = block_param.restriction)
          @ris_old_restrictions << old
        end
        skip_space_or_newline
        # When block_param.name is empty, this is an anonymous parameter.
        # An anonymous parameter should not conflict other parameters names.
        # (In fact `params` may contain anonymous splat parameter. See #9108).
        # So check is skipped.
        unless block_param.name.empty?
          conflict_param = params.any?(&.name.==(block_param.name))
          conflict_double_splat = found_double_splat && found_double_splat.name == block_param.name
          if conflict_param || conflict_double_splat
            raise "duplicated def parameter name: #{block_param.name}", block_param.location.not_nil!
          end
        end
        return ArgExtras.new(block_param, false, false, false)
      end

      if found_double_splat
        raise "only block parameter is allowed after double splat"
      end

      splat = false
      double_splat = false
      param_location = @token.location
      allow_external_name = true

      case @token.type
      when .op_star?
        if found_splat
          unexpected_token
        end

        splat = true
        allow_external_name = false
        next_token_skip_space
      when .op_star_star?
        double_splat = true
        allow_external_name = false
        next_token_skip_space
      else
        # not a splat
      end

      found_space = false

      if splat && (@token.type.op_comma? || @token.type.op_rparen?)
        param_name = ""
        allow_restrictions = false
      else
        param_location = @token.location
        param_name, external_name, found_space, _uses_param = parse_param_name(param_location, extra_assigns, allow_external_name: allow_external_name)

        params.each do |param|
          if param.name == param_name
            raise "duplicated def parameter name: #{param_name}", param_location
          end

          if param.external_name == external_name
            raise "duplicated def parameter external name: #{external_name}", param_location
          end
        end

        if @token.type.symbol?
          raise "space required after colon in type restriction", @token
        end
      end

      default_value = nil
      restriction = nil

      found_colon = false

      if allow_restrictions && @token.type.op_colon?
        # ris: `name: Type` is the signature form (SPEC 7.7); `name : Type`
        # is the old one, recorded for its warning.
        if !default_value && !found_space && !iyi?
          raise "space required before colon in type restriction", @token
        end
        old_colon = iyi? && found_space

        next_token_skip_space_or_newline

        location = @token.location
        splat_restriction = false
        if (splat && @token.type.op_star?) || (double_splat && @token.type.op_star_star?)
          splat_restriction = true
          next_token
        end

        restriction = parse_bare_proc_type
        @ris_old_restrictions << restriction if old_colon

        if splat_restriction
          restriction = splat ? Splat.new(restriction) : DoubleSplat.new(restriction)
          restriction.at(location)
        end
        found_colon = true
      end

      if @token.type.op_eq?
        raise "splat parameter can't have default value", @token if splat
        raise "double splat parameter can't have default value", @token if double_splat

        slash_is_regex!
        next_token_skip_space_or_newline

        case @token.type
        when .magic?
          default_value = MagicConstant.new(@token.type).at(@token.location)
          next_token
        else
          @no_type_declaration += 1
          default_value = parse_op_assign
          @no_type_declaration -= 1
        end

        skip_space
      else
        if found_default_value && !found_splat && !splat && !double_splat
          raise "parameter must have a default value", param_location
        end
      end

      unless found_colon
        if @token.type.symbol?
          raise "the syntax for a parameter with a default value V and type T is `param : T = V`", @token
        end

        if allow_restrictions && @token.type.op_colon?
          raise "the syntax for a parameter with a default value V and type T is `param : T = V`", @token
        end
      end

      raise "BUG: param_name is nil" unless param_name

      param = Arg.new(param_name, default_value, restriction, external_name: external_name, parsed_annotations: annotations).at(param_location)
      params << param
      push_var param

      ArgExtras.new(nil, !!default_value, splat, !!double_splat)
    end

    def parse_def_block_param(extra_assigns, annotations : Array(Annotation)?)
      name_location = @token.location

      if @token.type.op_rparen? || @token.type.newline? || @token.type.op_colon?
        param_name = ""
      else
        param_name, _external_name, found_space, uses_param = parse_param_name(name_location, extra_assigns, allow_external_name: false)
        @uses_block_arg = true if uses_param
        skip_space_or_newline if iyi?
      end

      if @token.type.op_colon?
        # ris: `&block: T -> U` is the signature form (SPEC 7.7).
        unless iyi? || param_name.empty? || found_space
          warnings.add_warning_at @token.location, "space required before colon in type restriction (run `ris check format --fix` to fix this)"
        end
        next_token_skip_space_or_newline

        location = @token.location

        type_spec = parse_bare_proc_type
        @ris_old_restrictions << type_spec if iyi? && found_space && !param_name.empty?
      end

      block_param = Arg.new(param_name, restriction: type_spec, parsed_annotations: annotations).at(name_location)

      push_var block_param

      @block_arg_name = block_param.name

      block_param
    end

    def parse_param_name(location, extra_assigns, allow_external_name)
      do_next_token = true
      found_string_literal = false
      invalid_internal_name = nil
      external_name_token = nil

      if allow_external_name && (@token.type.ident? || string_literal_start?)
        name_location = @token.location
        external_name_token = @token.dup
        if @token.type.ident?
          if @token.keyword? && invalid_internal_name?(@token.value)
            invalid_internal_name = @token.dup
          end
          external_name = @token.value.to_s
          next_token
        else
          external_name = parse_string_without_interpolation("external name")
          found_string_literal = true
        end

        if external_name.empty?
          raise "external parameter name cannot be empty", name_location
        end

        found_space = @token.type.space? || @token.type.newline?
        skip_space
        do_next_token = false
      end

      case @token.type
      when .ident?
        if @token.keyword? && invalid_internal_name?(@token.value)
          raise "cannot use '#{@token}' as a parameter name", @token
        end

        param_name = @token.value.to_s
        if param_name == external_name
          raise "when specified, external name must be different than internal name", @token
        end

        check_valid_param_name

        uses_param = false
        do_next_token = true
      when .instance_var?
        # Transform `def foo(@x); end` to `def foo(x); @x = x; end`
        param_name = @token.value.to_s[1..-1]
        if param_name == external_name
          raise "when specified, external name must be different than internal name", @token
        end

        # If it's something like @select, we can't transform it to:
        #
        #     @select = select
        #
        # because if someone uses `to_s` later it will produce invalid code.
        # So we do something like:
        #
        # def method(select __arg0)
        #   @select = __arg0
        # end
        #
        # The external name defaults to the internal one unless otherwise
        # specified (i.e. `def method(foo @select)`).
        if invalid_internal_name?(param_name)
          external_name ||= param_name
          param_name = temp_arg_name
        end

        ivar = InstanceVar.new(@token.value.to_s).at(location)
        var = Var.new(param_name).at(location)
        assign = Assign.new(ivar, var).at(location)
        if extra_assigns
          extra_assigns.push assign
        else
          raise "can't use @instance_variable here"
        end
        uses_param = true
        do_next_token = true
      when .class_var?
        param_name = @token.value.to_s[2..-1]
        if param_name == external_name
          raise "when specified, external name must be different than internal name", @token
        end

        # Same case as :INSTANCE_VAR for things like @select
        if invalid_internal_name?(param_name)
          external_name ||= param_name
          param_name = temp_arg_name
        end

        cvar = ClassVar.new(@token.value.to_s).at(location)
        var = Var.new(param_name).at(location)
        assign = Assign.new(cvar, var).at(location)
        if extra_assigns
          extra_assigns.push assign
        else
          raise "can't use @@class_var here"
        end
        uses_param = true
        do_next_token = true
      else
        if external_name
          if found_string_literal
            unexpected_token "expected parameter internal name"
          end
          if invalid_internal_name
            raise "cannot use '#{invalid_internal_name}' as a parameter name", invalid_internal_name
          end
          param_name = external_name
          if external_name_token.nil?
            raise "missing external name token"
          end
          check_valid_param_name(external_name_token)
        else
          unexpected_token
        end
      end

      if do_next_token
        next_token
        found_space = @token.type.space? || @token.type.newline?
      end

      skip_space

      {param_name, external_name, found_space, uses_param}
    end

    def invalid_internal_name?(keyword)
      case keyword
      when Keyword
        case keyword
        # These names are handled as keyword by `Parser#parse_atomic_without_location`.
        # We cannot assign value into them and never reference them,
        # so they are invalid internal name.
        when .begin?, Keyword::NIL, .true?, .false?, .yield?, .with?, .abstract?,
             .def?, .macro?, .require?, .case?, .select?, .if?, .unless?, .include?,
             .extend?, .class?, .struct?, .module?, .enum?, .while?, .until?, .return?,
             .next?, .break?, .lib?, .fun?, .alias?, .pointerof?, .sizeof?, .offsetof?,
             .instance_sizeof?, .typeof?, .private?, .protected?, .asm?, .out?,
             .self?, Keyword::IN, .end?, .alignof?, .instance_alignof?
          true
        else
          false
        end
      when String
        case keyword
        when "begin", "nil", "true", "false", "yield", "with", "abstract",
             "def", "macro", "require", "case", "select", "if", "unless", "include",
             "extend", "class", "struct", "module", "enum", "while", "until", "return",
             "next", "break", "lib", "fun", "alias", "pointerof", "sizeof", "offsetof",
             "instance_sizeof", "typeof", "private", "protected", "asm", "out",
             "self", "in", "end", "alignof", "instance_alignof"
          true
        else
          false
        end
      else
        false
      end
    end

    def check_valid_param_name(token : Token = @token)
      param_name = token.value.to_s
      if param_name[-1]?.in?('?', '!')
        warnings.add_warning_at(token.location, "invalid parameter name: #{param_name}")
      end
    end

    def parse_if(check_end = true)
      location = @token.location

      slash_is_regex!
      next_token_skip_space_or_newline

      cond = parse_op_assign_no_control allow_suffix: false
      parse_if_after_condition cond, location, check_end
    end

    def parse_if_after_condition(cond, location, check_end)
      iyi_check_braced_body("if", cond)
      iyi_opened "if", location if check_end
      slash_is_regex!
      skip_statement_end

      a_then = parse_expressions
      skip_statement_end

      else_location = nil
      a_else = nil
      if @token.type.ident?
        case @token.value
        when Keyword::ELSE
          else_location = @token.location
          next_token_skip_space
          if iyi? && @token.keyword?(:if) && @token.line_number == else_location.try(&.line_number)
            @iyi_else_if = @token.location
          end
          skip_statement_end
          a_else = parse_expressions
        when Keyword::ELSIF
          else_location = @token.location
          a_else = iyi_nest { parse_if check_end: false }
        end
      end

      end_location = token_end_location
      if check_end
        check_ident :end
        iyi_closed
        next_token_skip_space
      end

      node = If.new(cond, a_then, a_else).at(location).at_end(end_location)
      node.else_location = else_location
      node
    end

    def parse_unless
      location = @token.location

      slash_is_regex!
      next_token_skip_space_or_newline

      cond = parse_op_assign_no_control allow_suffix: false
      parse_unless_after_condition(cond, location)
    end

    def parse_unless_after_condition(cond, location)
      iyi_check_braced_body("unless", cond)
      iyi_opened "unless", location
      slash_is_regex!
      skip_statement_end

      a_then = parse_expressions
      skip_statement_end

      a_else = nil
      if @token.keyword?(:else)
        else_location = @token.location
        next_token_skip_statement_end
        a_else = parse_expressions
      end

      check_ident :end
      iyi_closed
      end_location = token_end_location
      next_token_skip_space

      node = Unless.new(cond, a_then, a_else).at(location).at_end(end_location)
      node.else_location = else_location
      node
    end

    # iyi: `if err != nil {` and `while i < 3 {`, the braced body of Go, Rust
    # and the C family. The `{` opened a tuple literal as the body's first
    # statement, so Go's error check was "void value expression" at the
    # `return` inside it, and a braced `while` was "expecting 'end' to close
    # the while that began at line 2, not the end of the file".
    private def iyi_check_braced_body(keyword : String, cond : ASTNode) : Nil
      return unless iyi? && @token.type.op_lcurly?
      message = "a body is not braced: `#{keyword} #{cond}` ends its line, the body follows on the next, and `end` closes it"
      if cond.is_a?(Call) && cond.name == "!=" && cond.args.first?.is_a?(NilLiteral) && cond.obj.to_s.starts_with?("err")
        message += ". An error is a value of the union a call returns, not a second result to test: " \
                   "`g(x)!` propagates it, and `case` handles it (iyi SPEC III.1.2)"
      end
      raise message, @token
    end

    def set_visibility(node)
      if visibility = @visibility
        node.visibility = visibility
      end
      node
    end

    def parse_var_or_call(global = false, force_call = false, location = @token.location)
      end_location = token_end_location
      doc = @token.doc

      check AtomicWithMethodCheck

      if @token.type.op_bang?
        # only trigger from `parse_when_expression`
        obj = Var.new("self").at(location)
        return parse_negation_suffix(obj)
      end

      case @token.value
      when Keyword::IS_A_QUESTION
        obj = Var.new("self").at(location)
        return parse_is_a(obj)
      when Keyword::AS
        # iyi: `y = x as Int64`, the cast of Rust, Kotlin and TypeScript: a
        # bare `as` with no `(` is an `as` on an implicit self, and the
        # report was "there's no self in this scope".
        if iyi? && current_char != '('
          raise "`as` is a method call here, not an operator: `x.as(Int64)` narrows a union to a member, and a number converts with `x.to_i64`", location
        end
        obj = Var.new("self").at(location)
        return parse_as(obj)
      when Keyword::AS_QUESTION
        obj = Var.new("self").at(location)
        return parse_as?(obj)
      when Keyword::RESPONDS_TO_QUESTION
        obj = Var.new("self").at(location)
        return parse_responds_to(obj)
      when Keyword::NIL_QUESTION
        unless @in_macro_expression
          obj = Var.new("self").at(location)
          return parse_nil?(obj)
        end
      else
        # Not a special call, go on
      end

      name = @token.value.to_s
      name_location = @token.location

      if force_call && !@token.value
        name = @token.type.to_s
      end

      is_var = var?(name)

      # If the name is a var and '+' or '-' follow, never treat the name as a call
      # iyi: unless `::` asked for the top level's method: `::foo + 1` read
      # the local `foo`, and `::foo += 1` assigned it.
      if is_var && !global && next_comes_plus_or_minus?
        var = Var.new(name)
        var.doc = doc
        var.location = name_location
        var.end_location = end_location
        next_token
        return var
      end

      @wants_regex = false
      # Some keyword tokens (e.g. `self`, `super`) early-return from the
      # lexer without resetting `@slash_is_regex`, so it can persist from
      # an earlier `slash_is_regex!` and make `self/2` or `super/2` lex
      # as a regex. The atomic we've just parsed is a value, so the next
      # `/` is always division.
      slash_is_not_regex!
      next_token

      name_followed_by_space = @token.type.space?
      if name_followed_by_space
        # We don't want the next token to be a regex literal if the call's name is
        # a variable in the current scope (it's unlikely that there will be a method
        # with that name that accepts a regex as a first argument).
        # This allows us to write: a = 1; b = 2; a /b
        @wants_regex = !is_var
      end

      case name
      when "super"
        @calls_super = true
      when "initialize"
        @calls_initialize = true
      when "previous_def"
        @calls_previous_def = true
      else
        # Not a special call
      end

      # iyi: `match x {` and `match x` with `in` arms under it: a call to
      # `match`, recorded before its arguments are read because the brace
      # block is one of them, and its `1 => ...` is where the parse fails.
      if iyi? && name == "match" && name_followed_by_space && !is_var && @iyi_match_lookalike.nil?
        @iyi_match_lookalike = name_location
      end

      outer_field_call = @ris_field_call
      @ris_field_call = iyi? && !is_var && (name_followed_by_space || @token.type.op_lparen?) && RIS_FIELD_MACROS.includes?(name)
      call_args = preserve_stop_on_do(@stop_on_do) { parse_call_args stop_on_do_after_space: @stop_on_do }
      @ris_field_call = outer_field_call

      if call_args
        args = call_args.args
        block = call_args.block
        block_arg = call_args.block_arg
        named_args = call_args.named_args
        has_parentheses = call_args.has_parentheses
        force_call ||= has_parentheses || (args.try(&.empty?) == false) || (named_args.try(&.empty?) == false)
        # iyi: `fn f(x : Int32)` is a call to `fn` with a call for its
        # argument, and parses; what fails is the `: Int32` after it or
        # the `end` under it, and the sentence for either names this.
        if !is_var && !has_parentheses && name.in?("fn", "func", "function") && args.try(&.first?).is_a?(Call) && @iyi_def_lookalike.nil?
          @iyi_def_lookalike = {name, name_location}
        end

        # iyi: `for i in 0..3` is a call to `for` with a variable for its
        # argument, and the `in` after it is a keyword `case` owns.
        if !is_var && !has_parentheses && name == "for" && args.try(&.first?).is_a?(Var | Call) &&
           @iyi_for_lookalike.nil?
          @iyi_for_lookalike = {name, name_location}
        end

        # iyi: `const LIMIT = 10` is a call to `const` whose argument is an
        # assignment to a constant, so it parses, and the answer it drew
        # was the semantic's `can't declare constant dynamically` — true of
        # the shape and silent about the word. `pub const LIMIT = 10` drew
        # "can't apply `pub` to const", which reads as if `const` were a
        # thing here. Every other arrival from another language is met with
        # this one's spelling (`IYI_ARRIVAL_CALL_HINTS`), and these five
        # words are what introduces a constant in the languages people come
        # from. The shape is checked too, so a call to something actually
        # named `const` is still a call.
        if !is_var && !has_parentheses && name.in?("const", "val", "final", "let", "var") &&
           (assignment = args.try(&.first?)).is_a?(Assign) && (constant = assignment.target).is_a?(Path)
          raise "there is no `#{name}`: a constant is `#{constant} = ...`, " \
                "uppercase is what makes it one, and `pub #{constant} = ...` " \
                "is how a module exports it (iyi SPEC R-2)", name_location
        end

        # iyi: `fn main() {` and `func main() {`, the first line of a Rust
        # or Go program: a call to `fn` whose argument is a call to `main`
        # with a brace block. It parses, and the semantic said "'main' is
        # not expected to be invoked with a block". `package main`, Go's
        # line above it, is a call too, and drew "wrong number of arguments
        # for 'main'" with the runtime's `main(argc, argv)` for an overload.
        if iyi? && !is_var && !has_parentheses && args && args.size == 1 && (inner = args.first).is_a?(Call) && inner.obj.nil?
          if name.in?("fn", "func", "function") && inner.block
            main = inner.name == "main" ? ", and a program needs no `main`: its top-level code is what runs" : ""
            raise "there is no `#{name}`: a function is `def #{inner.name}(args) -> Type`, " \
                  "and its body runs to `end`, not braces#{main}", name_location
          end
          if name == "package" && inner.args.empty? && !inner.has_parentheses? && !inner.block
            raise "there is no `package`: a file's identity is its `module` header " \
                  "(`module app/#{inner.name}`, iyi SPEC R-1), and a program's entry file needs none", name_location
          end
        end

        # iyi: `interface Greet` and `protocol Greet` (TypeScript, Go, Java,
        # Swift): a call with a constant for its argument. The report was
        # the `end` under it, "nothing is open for it to close", or a
        # return-type mismatch on a top-level `def area`.
        if iyi? && !is_var && !has_parentheses && name.in?("interface", "protocol") && args && args.size == 1 && (required = args.first).is_a?(Path)
          raise "there is no `#{name}`: a set of required methods is a module (`module #{required}` with " \
                "`expect def name -> Type` lines), taken by `include #{required}` in a type's body (SPEC 7.8)", name_location
        end

        # iyi: `export def f` and `async def f`: a call whose argument is a
        # def, which the semantic refused as "can't declare def
        # dynamically", a macro-expansion condition nobody wrote.
        if iyi? && !is_var && !has_parentheses && args && args.size == 1 && args.first.is_a?(Def)
          case name
          when "export"
            raise "there is no `export`: `pub def f -> Int32` marks a def as part of the module's surface (iyi SPEC R-2)", name_location
          when "async"
            raise "there is no `async`: concurrency is a group - `group do |g|`, a line `t = g.spawn { fetch }`, then `end` - " \
                  "and `t.value` waits for a task's answer (iyi SPEC III.4)", name_location
          end
        end
      else
        has_parentheses = false
      end

      if call_args && call_args.stopped_on_do_after_space
        # This is the case when we have:
        #
        #     x = 1
        #     foo x do
        #         ^~~~
        #     end
        #
        # In this case, since x is a variable and the previous call (foo)
        # doesn't have parentheses, we don't parse "x do end" as an invocation
        # to a method x with a block. Instead, we just stop on x and we don't
        # consume the block, leaving the block for 'foo' to consume.
        block = parse_curly_block(block)
      elsif @stop_on_do && call_args && call_args.has_parentheses
        # This is the case when we have:
        #
        #    foo x(y) do
        #        ^~~~~~~
        #    end
        #
        # We don't want to attach the block to `x`, but to `foo`.
        block = parse_curly_block(block)
      else
        block = parse_block(block)
      end

      if block && block_arg
        raise "can't use captured and non-captured blocks together", location
      end

      node =
        if block || block_arg || global
          call = Call.new(name, (args || [] of ASTNode), block, block_arg, named_args, global)
          call.name_location = name_location
          call.has_parentheses = has_parentheses
          # iyi: `group do ... end` is compiler-known (iyi SPEC III.4.9) —
          # the typed expansion needs to know this is *the* group, not a
          # method sharing the name; recognising it here is what makes
          # `group` a reserved name in an iyi file, and only there.
          call.iyi_group = true if iyi? && name == "group" && block && !global && (args.nil? || args.empty?)
          call
        else
          if args
            maybe_var = !force_call && is_var
            if maybe_var
              Var.new(name)
            else
              call = Call.new(name, args, nil, nil, named_args, global)
              call.name_location = name_location
              call.has_parentheses = has_parentheses
              call
            end
          else
            if @no_type_declaration == 0 && @token.type.op_colon?
              unless name_followed_by_space || iyi?
                warnings.add_warning_at(@token.location, "space required before colon in type declaration (run `ris check format --fix` to fix this)")
              end
              declare_var = parse_type_declaration(Var.new(name).at(location).at_end(end_location), old: name_followed_by_space)
              end_location = declare_var.end_location

              # Don't declare a local variable if it happens directly as an argument
              # of a call, like `property foo : Int32` (we don't want `foo` to be a
              # local variable afterwards.)
              push_var declare_var unless @call_args_start_locations.includes?(location)
              declare_var
            elsif (!force_call && is_var)
              if @block_arg_name && !@uses_block_arg && name == @block_arg_name
                @uses_block_arg = true
              end
              Var.new(name)
            else
              if !force_call && !named_args && !global && @assigned_vars.includes?(name)
                raise "can't use variable name '#{name}' inside assignment to variable '#{name}'", location
              end

              call = Call.new(name, [] of ASTNode, nil, nil, named_args, global)
              call.name_location = name_location
              call.has_parentheses = has_parentheses
              call
            end
          end
        end
      node.doc = doc
      node.location = location
      node.end_location = block.try(&.end_location) || call_args.try(&.end_location) || end_location
      node
    end

    def next_comes_plus_or_minus?
      pos = current_pos
      while current_char.ascii_whitespace?
        next_char_no_column_increment
      end
      comes_plus_or_minus = current_char.in?('+', '-')
      self.current_pos = pos
      comes_plus_or_minus
    end

    def preserve_stop_on_do(new_value = false, &)
      old_stop_on_do = @stop_on_do
      @stop_on_do = new_value
      value = yield
      @stop_on_do = old_stop_on_do
      value
    end

    def parse_block(block, stop_on_do = false)
      if @token.keyword?(:do)
        return block if stop_on_do

        raise "block already specified with &" if block
        parse_block2 do |body|
          body, end_location, _ = parse_exception_handler body, implicit: true
          {body, end_location}
        end
      else
        parse_curly_block(block)
      end
    end

    def parse_curly_block(block)
      if @token.type.op_lcurly?
        raise "block already specified with &" if block
        parse_block2 do |body|
          check :OP_RCURLY
          end_location = token_end_location
          slash_is_not_regex!
          @wants_regex = false
          next_token_skip_space
          {body, end_location}
        end
      else
        block
      end
    end

    def parse_block2(&)
      location = @token.location
      block_params, splat_index, unpacks = parse_block_params(location)

      with_lexical_var_scope do
        push_vars block_params

        unpacks.try &.each do |index, expressions|
          push_block_vars(expressions)
        end

        block_body = parse_expressions
        block_body, end_location = yield block_body

        Block.new(block_params, block_body, splat_index, unpacks).at(location).at_end(end_location)
      end
    end

    def parse_block_params(location)
      block_params = [] of Var
      all_names = [] of String
      param_index = 0
      splat_index = nil
      unpacks = nil

      slash_is_regex!
      next_token_skip_space
      if @token.type.op_bar?
        next_token_skip_space_or_newline
        while true
          var, found_splat, unpack_expressions = parse_block_param(
            found_splat: !!splat_index,
            all_names: all_names,
          )
          splat_index ||= param_index if found_splat
          block_params << var

          if unpack_expressions
            unpacks ||= {} of Int32 => Expressions
            unpacks[param_index] = Expressions.new(unpack_expressions)
          end

          next_token_skip_space_or_newline

          case @token.type
          when .op_comma?
            next_token_skip_space_or_newline
            break if @token.type.op_bar?
          when .op_bar?
            break
          else
            raise "expecting ',' or '|', not #{@token}", @token
          end

          param_index += 1
        end
        next_token_skip_statement_end
      else
        skip_statement_end
      end

      {block_params, splat_index, unpacks}
    end

    def parse_block_param(found_splat, all_names : Array(String))
      if @token.type.op_star?
        if found_splat
          raise "splat block parameter already specified", @token
        end
        found_splat = true
        next_token
      end

      location = @token.location

      case @token.type
      when .ident?
        if @token.keyword? && invalid_internal_name?(@token.value)
          raise "cannot use '#{@token}' as a block parameter name", @token
        end

        param_name = @token.value.to_s
        check_valid_param_name

        if all_names.includes?(param_name)
          raise "duplicated block parameter name: #{param_name}", @token
        end
        all_names << param_name
      when .underscore?
        param_name = "_"
      when .op_lparen?
        next_token_skip_space_or_newline

        unpack_expressions = [] of ASTNode
        found_splat_in_nested_expression = false

        while true
          sub_location = @token.location
          sub_var, new_found_splat_in_nested_expression, sub_unpack_expressions = parse_block_param(
            found_splat: found_splat_in_nested_expression,
            all_names: all_names,
          )

          unpack_expression =
            if sub_unpack_expressions
              Expressions.new(sub_unpack_expressions).at(sub_location)
            elsif sub_var.name == "_"
              Underscore.new.at(sub_location)
            else
              sub_var
            end

          if new_found_splat_in_nested_expression && !found_splat_in_nested_expression
            unpack_expression = Splat.new(unpack_expression).at(sub_location)
          end
          found_splat_in_nested_expression = new_found_splat_in_nested_expression

          unpack_expressions << unpack_expression

          next_token_skip_space_or_newline
          case @token.type
          when .op_comma?
            next_token_skip_space_or_newline
            break if @token.type.op_rparen?
          when .op_rparen?
            break
          else
            raise "expecting ',' or ')', not #{@token}", @token
          end
        end

        param_name = ""
      else
        raise "expecting block parameter name, not #{@token.type}", @token
      end

      var = Var.new(param_name).at(location)
      {var, found_splat, unpack_expressions}
    end

    def push_block_vars(node)
      case node
      when Expressions
        node.expressions.each do |expression|
          push_block_vars(expression)
        end
      when Var
        push_var node
      when Underscore
        # Nothing to do
      when Splat
        push_block_vars(node.exp)
      else
        raise "BUG: unexpected block var: #{node} (#{node.class})"
      end
    end

    record CallArgs,
      args : Array(ASTNode)?,
      block : Block?,
      block_arg : ASTNode?,
      named_args : Array(NamedArgument)?,
      stopped_on_do_after_space : Bool,
      end_location : Location?,
      has_parentheses : Bool

    def parse_call_args(stop_on_do_after_space = false, allow_curly = false, control = false)
      case @token.type
      when .op_lcurly?
        nil
      when .op_lparen?
        slash_is_regex!

        args = [] of ASTNode
        end_location = nil

        open("call") do
          # We found a parentheses, so calls inside it will get the `do`
          # attached to them
          @stop_on_do = false
          found_double_splat = false

          next_token_skip_space_or_newline
          while !@token.type.op_rparen?
            if call_block_arg_follows?
              return parse_call_block_arg(args, true)
            end

            if @ris_field_call && @token.type.ident? && current_char == ':' && peek_next_char.in?(' ', '\t')
              # ris: `record(P, x: T)` declares the field (SPEC 7.7).
              var = Var.new(@token.value.to_s).at(@token.location).at_end(token_end_location)
              next_token
              args << parse_type_declaration(var)
            elsif named_tuple_start?
              return parse_call_args_named_args(@token.location, args, first_name: nil, allow_newline: true)
            else
              arg = parse_call_arg(found_double_splat)
              if @token.type.op_colon? && arg.is_a?(StringLiteral)
                return parse_call_args_named_args(arg.location.not_nil!, args, first_name: arg.value, allow_newline: true)
              else
                args << arg
                found_double_splat = arg.is_a?(DoubleSplat)
              end
            end

            skip_space
            if @token.type.op_comma?
              slash_is_regex!
              next_token_skip_space_or_newline
            else
              skip_space_or_newline
              check :OP_RPAREN
              break
            end
          end
          end_location = token_end_location
          @wants_regex = false
          next_token_skip_space
        end

        CallArgs.new args, nil, nil, nil, false, end_location, has_parentheses: true
      when .space?
        slash_is_not_regex!
        end_location = token_end_location
        next_token

        if stop_on_do_after_space && @token.keyword?(:do)
          return CallArgs.new nil, nil, nil, nil, true, end_location, has_parentheses: false
        end

        if control && @token.keyword?(:do)
          unexpected_token
        end

        parse_call_args_space_consumed check_plus_and_minus: true, allow_curly: allow_curly, control: control
      else
        nil
      end
    end

    def parse_call_args_space_consumed(check_plus_and_minus = true, allow_curly = false, control = false, end_token : Token::Kind = :OP_RPAREN,
                                       allow_beginless_range = false)
      if @token.keyword?(:end) && !next_comes_colon_space?
        return nil
      end

      case @token.type
      when .op_amp?
        return nil if current_char.ascii_whitespace?
      when .op_plus?, .op_minus?
        if check_plus_and_minus
          return nil if current_char.ascii_whitespace?
        end
      when .op_lcurly?
        return nil unless allow_curly
      when .char?, .string?, .delimiter_start?, .string_array_start?, .symbol_array_start?,
           .number?, .ident?, .symbol?, .instance_var?, .class_var?, .const?, .global?,
           .op_dollar_tilde?, .op_dollar_question?, .global_match_data_index?, .op_lparen?,
           .op_bang?, .op_lsquare?, .op_lsquare_rsquare?, .op_tilde?, .op_minus_gt?,
           .op_lcurly_lcurly?, .magic?, .underscore?
        # Nothing
      when .op_star?, .op_star_star?
        if current_char.ascii_whitespace?
          return nil
        end
      when .op_colon_colon?
        if current_char.ascii_whitespace?
          return nil
        end
      when .op_period_period?, .op_period_period_period?
        return nil unless allow_beginless_range
      else
        return nil
      end

      case @token.value
      when Keyword::IF, Keyword::UNLESS, Keyword::WHILE, Keyword::UNTIL, Keyword::RESCUE, Keyword::ENSURE
        return nil unless next_comes_colon_space?
      when Keyword::YIELD
        return nil if @stop_on_yield > 0 && !next_comes_colon_space?
      else
        # keep going
      end

      args = [] of ASTNode
      end_location = nil

      # On calls without parentheses we want to stop on `do`.
      # The exception is when parsing `return`, `break`, `yield`
      # and `next` arguments (marked with the `control` flag),
      # because this:
      #
      # ```
      # return foo do
      # end
      # ```
      #
      # must always be parsed as the block belonging to `foo`,
      # never to `return`.
      @stop_on_do = true unless control

      found_double_splat = false

      while !@token.type.newline? && !@token.type.op_semicolon? && !@token.type.eof? && @token.type != end_token && !@token.type.op_colon? && !end_token?
        if call_block_arg_follows?
          return parse_call_block_arg(args, false)
        end

        if @ris_field_call && @token.type.ident? && current_char == ':' && peek_next_char.in?(' ', '\t')
          # ris: `getter x: T` declares the field, as `getter x : T` did
          # (SPEC 7.7); it is not a named argument.
          var = Var.new(@token.value.to_s).at(@token.location).at_end(token_end_location)
          next_token
          arg = parse_type_declaration(var)
          args << arg
          end_location = arg.end_location
        elsif @token.type.ident? && current_char == ':'
          return parse_call_args_named_args(@token.location, args, first_name: nil, allow_newline: false)
        else
          arg = parse_call_arg(found_double_splat)
          if @token.type.op_colon? && arg.is_a?(StringLiteral)
            return parse_call_args_named_args(arg.location.not_nil!, args, first_name: arg.value, allow_newline: false)
          else
            args << arg
            found_double_splat = arg.is_a?(DoubleSplat)
          end
          end_location = arg.end_location
        end

        skip_space

        if @token.type.op_comma?
          location = @token.location
          slash_is_regex!
          next_token_skip_space_or_newline
          raise "invalid trailing comma in call", location if (@token.keyword?(:end) && !next_comes_colon_space?) || @token.type.eof?
        else
          break
        end
      end

      CallArgs.new args, nil, nil, nil, false, end_location, has_parentheses: false
    end

    def parse_call_args_named_args(location, args, first_name, allow_newline)
      named_args = parse_named_args(location, first_name: first_name, allow_newline: allow_newline)

      if call_block_arg_follows?
        return parse_call_block_arg(args, check_paren: allow_newline, named_args: named_args)
      end

      check :OP_RPAREN if allow_newline

      # Prefer the end location of the last named argument when available.
      # Using `token_end_location` would produce an off-by-one column
      # in some cases (see issue #16092).
      end_location = named_args.last?.try(&.end_location) unless allow_newline
      end_location ||= token_end_location

      if allow_newline
        next_token_skip_space
      else
        skip_space
      end
      CallArgs.new args, nil, nil, named_args, false, end_location, has_parentheses: allow_newline
    end

    def parse_named_args(location, first_name = nil, allow_newline = false)
      named_args = [] of NamedArgument
      while true
        if first_name
          name = first_name
          first_name = nil
        else
          if named_tuple_start?
            name = @token.value.to_s
            next_token_never_a_symbol
          elsif string_literal_start?
            name = parse_string_without_interpolation("named argument")
          else
            raise "expected named argument, not #{@token}", location
          end
        end

        if name.empty?
          raise "named argument cannot have an empty name", location
        end

        if named_args.any? { |arg| arg.name == name }
          raise "duplicated named argument: #{name}", location
        end

        check :OP_COLON
        slash_is_regex!
        next_token_skip_space_or_newline

        if @token.keyword?(:out)
          value = parse_out
        else
          @call_args_start_locations << @token.location
          value =
            begin
              parse_op_assign
            ensure
              @call_args_start_locations.pop
            end
        end

        named_args << NamedArgument.new(name, value).at(location)
        skip_space
        if @token.type.op_comma?
          next_token_skip_space_or_newline
          if @token.type.op_rparen? || @token.type.op_amp? || @token.type.op_rsquare?
            break
          end
        elsif @token.type.newline? && allow_newline
          skip_space_or_newline
          break
        else
          break
        end

        location = @token.location
      end
      named_args
    end

    def parse_call_arg(found_double_splat = false)
      @call_args_start_locations.push @token.location

      if @token.keyword?(:out)
        if found_double_splat
          raise "out argument not allowed after double splat"
        end

        parse_out
      else
        location = @token.location
        splat = nil
        case @token.type
        when .op_star?
          unless current_char.ascii_whitespace?
            if found_double_splat
              raise "splat not allowed after double splat"
            end

            splat = :single
            next_token
          end
        when .op_star_star?
          unless current_char.ascii_whitespace?
            splat = :double
            next_token
          end
        else
          # not a splat
        end

        arg = parse_op_assign_no_control

        if found_double_splat && splat != :double
          raise "argument not allowed after double splat", arg.location.not_nil!
        end

        case splat
        when :single
          arg = Splat.new(arg).at(location).at_end(arg)
        when :double
          arg = DoubleSplat.new(arg).at(location).at_end(arg)
        else
          # no splat
        end

        arg
      end
    ensure
      @call_args_start_locations.pop
    end

    def parse_out
      location = @token.location
      next_token_skip_space_or_newline
      name = @token.value.to_s

      case @token.type
      when .ident?
        var = Var.new(name)
        push_var var
      when .instance_var?
        var = InstanceVar.new(name)
      when .underscore?
        var = Underscore.new
      else
        if iyi?
          raise "`out` starts an FFI output argument, as in " \
                "`Lib.fun(out value)`: use `output` as a local name", location
        end
        raise "expecting variable or instance variable after out"
      end
      var.at(@token.location).at_end(token_end_location)
      next_token
      Out.new(var).at(location).at_end(var)
    end

    def parse_generic_or_global_call
      location = @token.location
      next_token_skip_space_or_newline

      case @token.type
      when .ident?
        set_visibility parse_var_or_call global: true, location: location
      when .const?
        parse_const global: true, location: location
      else
        unexpected_token
      end
    end

    # Parse a **bare** proc type like `A, B, C -> D`.
    # Generally it is entry point of type parsing and
    # it is used on the context expected type (e.g. type restrictions, rhs of `alias` and more)
    def parse_bare_proc_type
      type = parse_type_splat { parse_union_type }

      # To determine to consume comma, looking-ahead is needed.
      # Consider `[ [] of Int32, Foo.new ]`, we want to parse it as `[ ([] of Int32), Foo.new ]` of course.
      # If the parser consumes comma after Int32 quickly, it may cause parsing error.
      unless @token.type.op_minus_gt? || (@token.type.op_comma? && type_start?(consume_newlines: true))
        if type.is_a?(Splat)
          raise "invalid type splat", type.location.not_nil!
        end
        return type
      end

      input_types = [type]
      if !@token.type.op_minus_gt?
        loop do
          next_token_skip_space_or_newline
          input_types << parse_type_splat { parse_union_type }
          break unless @token.type.op_comma? && type_start?(consume_newlines: true)
        end
      end

      parse_proc_type_output(input_types, input_types.first.location)
    end

    def parse_union_type
      type = parse_atomic_type_with_suffix
      return type unless @token.type.op_bar?

      types = [type]
      while @token.type.op_bar?
        next_token_skip_space_or_newline
        types << parse_atomic_type_with_suffix
      end

      Union.new(types).at(type).at_end(types.last)
    end

    def parse_atomic_type_with_suffix
      type = iyi_nest { parse_atomic_type }
      parse_type_suffix type
    end

    def parse_atomic_type
      location = @token.location

      case @token.type
      when .ident?
        case @token.value
        when Keyword::SELF
          # ris: the end too, so an old `def f : self` is found (SPEC 7.7).
          end_location = token_end_location
          next_token_skip_space
          Self.new.at(location).at_end(end_location)
        when "self?"
          end_location = token_end_location
          next_token_skip_space
          make_nilable_type Self.new.at(location).at_end(end_location)
        when Keyword::TYPEOF
          parse_typeof
        else
          # iyi: `int32`, `string`, `bool` where a type goes are another
          # language's spelling of a name this one capitalises.
          if iyi? && (proper = IYI_TYPE_SPELLINGS[@token.value.to_s]?)
            raise "unexpected token: #{@token.to_s.inspect}: a type name is capitalised here - `#{proper}`", @token
          end
          # `x : i32`, `f64`, `usize`: Rust's names, which are not the
          # capitalised spelling of these.
          if iyi? && (proper = IYI_RUST_TYPE_SPELLINGS[@token.value.to_s]?)
            raise "unexpected token: #{@token.to_s.inspect}: Rust's `#{@token}` is `#{proper}` here", @token
          end
          unexpected_token
        end
      when .underscore?
        next_token_skip_space
        Underscore.new.at(location)
      when .const?, .op_colon_colon?
        type = parse_generic
        skip_space
        type
      when .op_lcurly?
        next_token_skip_space_or_newline
        if named_tuple_start? || @token.type.delimiter_start?
          type = make_named_tuple_type parse_named_type_args(:OP_RCURLY)
        else
          type = make_tuple_type parse_union_types(:OP_RCURLY, allow_splats: true)
        end
        check :OP_RCURLY
        end_location = token_end_location
        next_token_skip_space
        type.at(location).at_end(end_location)
      when .op_minus_gt?
        parse_proc_type_output(nil, location)
      when .op_lparen?
        next_token_skip_space_or_newline
        if @token.type.op_rparen?
          # ProcNotation without argument types: `() ->`
          next_token_skip_space
          check :OP_MINUS_GT
          return parse_proc_type_output([] of ASTNode, location)
        end

        type = parse_type_splat { parse_union_type }
        if @token.type.op_rparen?
          end_location = @token.location
          next_token_skip_space
          if @token.type.op_minus_gt? # `(A) -> B` case
            type = parse_proc_type_output([type] of ASTNode, location)
          elsif type.is_a?(Splat)
            raise "invalid type splat", type.location.not_nil!
          else
            type = Union.parens(type).at(location).at_end(end_location)
          end
        else
          input_types = [type]
          while @token.type.op_comma?
            next_token_skip_space_or_newline
            break if @token.type.op_rparen? # allow trailing comma
            input_types << parse_type_splat { parse_union_type }
          end
          if @token.type.op_minus_gt? # `(A, B, C -> D)` case
            type = parse_proc_type_output(input_types, input_types.first.location)
            check :OP_RPAREN
            next_token_skip_space
            unless @token.type.op_minus_gt?
              # Usually the parenthesis is encoded in a Union instance.
              # But not when nesting proc notations like `(->) ->`.
              type = Union.parens(type).at(type)
            end
          else # `(A, B, C) -> D` case
            check :OP_RPAREN
            next_token_skip_space
            type = parse_proc_type_output(input_types, location)
          end
        end
        type
      else
        unexpected_token
      end
    end

    def parse_union_types(end_token : Token::Kind, *, allow_splats = false)
      type = allow_splats ? parse_type_splat { parse_union_type } : parse_union_type
      types = [type]

      while @token.type.op_comma?
        next_token_skip_space_or_newline
        break if @token.type == end_token # allow trailing comma
        type = allow_splats ? parse_type_splat { parse_union_type } : parse_union_type
        types << type
      end

      types
    end

    # Parse generic type path like `A::B(C, D)?`.
    # This method is used to parse not only a type, but also an expression represents type.
    # And it also consumes prefix `::` to specify global path.
    def parse_generic(expression = false)
      location = @token.location

      global = false
      if @token.type.op_colon_colon?
        next_token_skip_space_or_newline
        global = true
      end

      parse_generic global, location, expression
    end

    def parse_generic(global, location, expression)
      path = parse_path(global, location)
      type = parse_type_args(path)

      # Nilable suffixes without any spaces are consumed here
      # for expression represents nilable type. Typically such an expression
      # is appeared in macro expression. (e.g. `{% if T <= Int32? %} ... {% end %}`)
      # Note that the parser cannot consume any spaces because it conflicts ternary operator.
      while expression && @token.type.op_question?
        end_location = token_end_location
        next_token
        type = make_nilable_expression(type).at_end(end_location)
      end

      type
    end

    # Parse type path.
    # It also consumes prefix `::` to specify global path.
    def parse_path
      location = @token.location

      global = false
      if @token.type.op_colon_colon?
        next_token_skip_space_or_newline
        global = true
      end

      parse_path(global, location)
    end

    def parse_path(global, location)
      names = [check_const]
      end_location = token_end_location

      @wants_regex = false
      next_token
      while @token.type.op_colon_colon?
        colons = @token.location
        next_token_skip_space_or_newline
        # iyi: `App::Util::helper(1)`, Rust's path to a function, was
        # "expecting token 'CONST', not 'helper'".
        if iyi? && @token.type.ident?
          refusal = SyntaxException.new("a module's function is called with `.`: `#{names.join("::")}.#{@token.value}`; " \
                                        "`::` reaches a type or a constant", colons.line_number, colons.column_number, @filename, 2)
          refusal.suggestion = "."
          ::raise refusal
        end
        names << check_const
        end_location = token_end_location

        @wants_regex = false
        next_token
      end

      Path.new(names, global).at(location).at_end(end_location)
    end

    def parse_type_args(name)
      return name unless @token.type.op_lparen?

      next_token_skip_space_or_newline
      args = [] of ASTNode
      if named_tuple_start? || string_literal_start?
        named_args = parse_named_type_args(:OP_RPAREN)
      elsif !@token.type.op_rparen?
        args << parse_type_splat { parse_type_arg }
        while @token.type.op_comma?
          next_token_skip_space_or_newline
          break if @token.type.op_rparen? # allow trailing comma
          args << parse_type_splat { parse_type_arg }
        end

        has_int = args.any? do |arg|
          arg.is_a?(NumberLiteral) || arg.is_a?(SizeOf) || arg.is_a?(InstanceSizeOf) ||
            arg.is_a?(AlignOf) || arg.is_a?(InstanceAlignOf) || arg.is_a?(OffsetOf)
        end

        if @token.type.op_minus_gt? && !has_int
          args = [parse_proc_type_output(args, args.first.location)] of ASTNode
        end
      end

      skip_space_or_newline
      check :OP_RPAREN
      end_location = token_end_location
      next_token

      Generic.new(name, args, named_args).at(name).at_end(end_location)
    end

    def parse_named_type_args(end_token : Token::Kind)
      named_args = [] of NamedArgument

      while @token.type != end_token
        name_location = @token.location
        if named_tuple_start?
          name = @token.value.to_s
          next_token
        elsif string_literal_start?
          name = parse_string_without_interpolation("named argument")
        else
          raise "expected '#{end_token}' or named argument, not #{@token}", @token
        end

        if name.empty?
          raise "named argument cannot have an empty name", name_location
        end

        if named_args.any? { |arg| arg.name == name }
          raise "duplicated key: #{name}", @token
        end

        check :OP_COLON
        next_token_skip_space_or_newline

        type = parse_bare_proc_type
        skip_space

        named_args << NamedArgument.new(name, type).at(name_location)

        if @token.type.op_comma?
          next_token_skip_space_or_newline
        else
          skip_space_or_newline
          check end_token
          break
        end
      end

      named_args
    end

    def parse_type_splat(&)
      location = @token.location

      splat = false
      if @token.type.op_star?
        next_token_skip_space_or_newline
        splat = true
      end

      type = yield
      type = Splat.new(type).at(location) if splat
      type
    end

    def parse_type_arg
      if @token.type.number?
        num = NumberLiteral.new(@token.value.to_s, @token.number_kind).at(@token.location)
        next_token_skip_space
        return num
      end

      case @token
      when .keyword?(:sizeof)
        parse_sizeof
      when .keyword?(:instance_sizeof)
        parse_instance_sizeof
      when .keyword?(:alignof)
        parse_alignof
      when .keyword?(:instance_alignof)
        parse_instance_alignof
      when .keyword?(:offsetof)
        parse_offsetof
      else
        parse_union_type
      end
    end

    def parse_type_suffix(type)
      loop do
        end_location = token_end_location
        case @token.type
        when .op_period?
          next_token_skip_space_or_newline
          check_ident :class
          end_location = token_end_location
          next_token_skip_space
          type = Metaclass.new(type).at(type).at_end(end_location)
        when .op_question?
          next_token_skip_space
          type = make_nilable_type(type).at_end(end_location)
        when .op_star?
          next_token_skip_space
          type = make_pointer_type(type).at_end(end_location)
        when .op_star_star?
          next_token_skip_space
          type = make_pointer_type(make_pointer_type(type)).at_end(end_location)
        when .op_lsquare?
          next_token_skip_space_or_newline
          size = parse_type_arg
          skip_space_or_newline
          check :OP_RSQUARE
          end_location = token_end_location
          next_token_skip_space
          type = make_static_array_type(type, size).at_end(end_location)
        else
          return type
        end
      end
    end

    def parse_proc_type_output(input_types, location)
      has_output_type = type_start?(consume_newlines: false)

      # iyi: a list of types with no `->` after it is no proc type: Go's
      # `def f : (Int32, String)` and `impl Greet for U, V` were both
      # "expecting token '->', not 'NEWLINE'", a proc type neither meant.
      if iyi? && !@token.type.op_minus_gt? && (inputs = input_types) && inputs.size > 1
        list = inputs.join(", ")
        at = location || @token.location
        if implemented = @iyi_impl_trait
          raise "an `impl` names one type: #{inputs.map { |type| "`impl #{implemented} for #{type}`" }.join(" and ")}, " \
                "each holding the module's methods", at
        end
        raise "`#{list}` is a list of types, and a type is one: several values are a tuple, `Tuple(#{list})`, " \
              "returned as `{a, b}`; a proc type ends in `->`, `#{list} -> Nil`", at
      end

      check :OP_MINUS_GT
      end_location = token_end_location
      next_token_skip_space

      if has_output_type
        skip_space_or_newline
        output_type = parse_union_type
        end_location = output_type.end_location
      end

      ProcNotation.new(input_types, output_type).at(location).at_end(end_location)
    end

    def make_nilable_type(type)
      Union.new([type, Path.global("Nil").at(type)]).at(type)
    end

    def make_nilable_expression(type)
      type = Generic.new(Path.global("Union").at(type), [type, Path.global("Nil").at(type)]).at(type)
      type.suffix = :question
      type
    end

    def make_pointer_type(type)
      type = Generic.new(Path.global("Pointer").at(type), [type] of ASTNode).at(type)
      type.suffix = :asterisk
      type
    end

    def make_static_array_type(type, size)
      type = Generic.new(Path.global("StaticArray").at(type), [type, size] of ASTNode).at(type)
      type.suffix = :bracket
      type
    end

    def make_tuple_type(types)
      Generic.new(Path.global("Tuple"), types)
    end

    def make_named_tuple_type(named_args)
      Generic.new(Path.global("NamedTuple"), [] of ASTNode, named_args: named_args)
    end

    # Looks ahead next tokens to check whether they indicate type.
    def type_start?(*, consume_newlines)
      peek_ahead do
        if consume_newlines
          next_token_skip_space_or_newline
        else
          next_token_skip_space
        end

        type_start?
      rescue
        false
      end
    end

    def type_start?
      while @token.type.op_lparen? || @token.type.op_lcurly?
        next_token_skip_space_or_newline
      end

      # TODO: the below conditions are not complete, and there are many false-positive or true-negative examples.

      case @token.type
      when .ident?
        return false if named_tuple_start?
        case @token.value
        when Keyword::TYPEOF
          true
        when Keyword::SELF, "self?"
          next_token_skip_space
          delimiter_or_type_suffix?
        else
          false
        end
      when .const?
        return false if named_tuple_start?
        type_path_start?
      when .op_colon_colon?
        next_token
        type_path_start?
      when .underscore?, .op_minus_gt?
        true
      when .op_star?
        next_token_skip_space_or_newline
        type_start?
      else
        false
      end
    end

    def type_path_start?
      while @token.type.const?
        next_token
        break unless @token.type.op_colon_colon?
        next_token_skip_space_or_newline
      end

      skip_space
      delimiter_or_type_suffix?
    end

    def delimiter_or_type_suffix?
      case @token.type
      when .op_period?
        next_token_skip_space_or_newline
        @token.keyword?(:class)
      when .op_question?, .op_star?, .op_star_star?
        # They are conflicted with operators, so more look-ahead is needed.
        next_token_skip_space
        delimiter_or_type_suffix?
      when .op_minus_gt?, .op_bar?, .op_comma?, .op_eq_gt?, .newline?, .eof?,
           .op_eq?, .op_semicolon?, .op_lparen?, .op_rparen?, .op_lsquare?, .op_rsquare?
        # -> | , => \n EOF = ; ( ) [ ]
        true
      else
        false
      end
    end

    def parse_typeof
      location = @token.location

      next_token_skip_space
      check :OP_LPAREN
      next_token_skip_space_or_newline
      if @token.type.op_rparen?
        raise "missing typeof argument"
      end

      with_lexical_var_scope do
        exps = [] of ASTNode
        while !@token.type.op_rparen?
          exps << parse_op_assign
          if @token.type.op_comma?
            next_token_skip_space_or_newline
          else
            skip_space_or_newline
            check :OP_RPAREN
          end
        end

        end_location = token_end_location
        next_token_skip_space

        TypeOf.new(exps).at(location).at_end(end_location)
      end
    end

    def parse_visibility_modifier(modifier)
      doc = @token.doc
      location = @token.location

      next_token_skip_space
      exp = parse_op_assign

      modifier = VisibilityModifier.new(modifier, exp).at(location)
      modifier.doc = doc
      exp.doc = doc
      modifier
    end

    def parse_asm
      next_token_skip_space
      check :OP_LPAREN
      next_token_skip_space_or_newline
      text = parse_string_without_interpolation("asm")
      skip_space_or_newline

      volatile = false
      alignstack = false
      intel = false
      can_throw = false

      part_index = 0
      until @token.type.op_rparen?
        if @token.type.op_colon_colon?
          next_token_skip_space_or_newline
          part_index += 2
        elsif @token.type.op_colon?
          next_token_skip_space_or_newline
          part_index += 1
        else
          unexpected_token
        end

        case part_index
        when 1
          if @token.type.delimiter_start?
            outputs = parse_asm_operands
          end
        when 2
          if @token.type.delimiter_start?
            inputs = parse_asm_operands
          end
        when 3
          if @token.type.delimiter_start?
            clobbers = parse_asm_clobbers
          end
        when 4
          if @token.type.delimiter_start?
            volatile, alignstack, intel, can_throw = parse_asm_options
          end
        else break
        end
      end

      check :OP_RPAREN

      end_location = token_end_location

      next_token_skip_space

      Asm.new(text, outputs, inputs, clobbers, volatile, alignstack, intel, can_throw).at_end(end_location)
    end

    def parse_asm_operands
      operands = [] of AsmOperand
      while true
        operands << parse_asm_operand
        if @token.type.op_comma?
          next_token_skip_space_or_newline
        end
        break unless @token.type.delimiter_start?
      end
      operands
    end

    def parse_asm_operand
      text = parse_string_without_interpolation("constraint")
      check :OP_LPAREN
      next_token_skip_space_or_newline
      exp = parse_expression
      check :OP_RPAREN
      next_token_skip_space_or_newline
      AsmOperand.new(text, exp)
    end

    def parse_asm_clobbers
      clobbers = [] of String
      while true
        clobbers << parse_string_without_interpolation("asm clobber")
        skip_space_or_newline
        if @token.type.op_comma?
          next_token_skip_space_or_newline
        end
        break unless @token.type.delimiter_start?
      end
      clobbers
    end

    def parse_asm_options
      volatile = false
      alignstack = false
      intel = false
      can_throw = false
      while true
        location = @token.location
        option = parse_string_without_interpolation("asm option")
        skip_space_or_newline
        case option
        when "volatile"
          volatile = true
        when "alignstack"
          alignstack = true
        when "intel"
          intel = true
        when "unwind"
          can_throw = true
        else
          raise "unknown asm option: #{option}", location
        end

        if @token.type.op_comma?
          next_token_skip_space_or_newline
        end
        break unless @token.type.delimiter_start?
      end
      {volatile, alignstack, intel, can_throw}
    end

    def parse_yield_with_scope
      location = @token.location
      next_token_skip_space
      @stop_on_yield += 1
      @block_arity ||= 1
      scope = parse_op_assign
      @stop_on_yield -= 1
      skip_space
      check_ident :yield
      parse_yield scope, location
    end

    def parse_yield(scope = nil, location = @token.location)
      end_location = token_end_location
      next_token

      call_args = preserve_stop_on_do { parse_call_args control: true }

      if call_args
        args = call_args.args
        end_location = nil
      end

      block_arity = (@block_arity ||= 0)
      if args && args.size > block_arity
        @block_arity = args.size
      end

      Yield.new(args || [] of ASTNode, scope, !!call_args.try(&.has_parentheses)).at(location).at_end(end_location)
    end

    def parse_break
      parse_control_expression Break
    end

    def parse_return
      parse_control_expression Return
    end

    # ris: `fail expr` in a `-> T` def is `return expr`, and the semantic
    # pass checks expr's type against T's Error members (SPEC 7.7).
    def parse_ris_fail(fail_type : ASTNode)
      location = @token.location
      node = parse_control_expression(Return).at(location)
      unless node.exp
        raise "`fail` needs a value: `fail SomeError.new(...)`, or a bare `return` for nil (SPEC 7.7)", location
      end
      node.ris_fail_type = fail_type.clone
      node
    end

    def parse_next
      parse_control_expression Next
    end

    def parse_control_expression(klass)
      end_location = token_end_location
      next_token

      call_args = preserve_stop_on_do { parse_call_args allow_curly: true, control: true }
      args = call_args.args if call_args

      if args && !args.empty?
        if args.size == 1 && !args.first.is_a?(Splat)
          node = klass.new(args.first)
        else
          tuple = TupleLiteral.new(args).at(args.first).at_end(args.last)
          node = klass.new(tuple)
        end
      else
        node = klass.new.at_end(end_location)
      end

      node
    end

    def parse_lib
      doc = @token.doc
      location = @token.location
      next_token_skip_space_or_newline

      name_location = @token.location
      name = parse_path
      check StatementEnd
      skip_statement_end

      body = push_visibility { parse_lib_body_expressions }

      check_ident :end
      end_location = token_end_location
      next_token_skip_space

      lib_def = LibDef.new(name, body).at(location).at_end(end_location)
      lib_def.name_location = name_location
      lib_def.doc = doc
      lib_def
    end

    def parse_lib_body
      next_token_skip_statement_end
      Expressions.from(parse_lib_body_expressions)
    end

    private def parse_lib_body_expressions
      expressions = [] of ASTNode
      while true
        skip_statement_end
        break if end_token?
        expressions << parse_lib_body_exp
      end
      expressions
    end

    def parse_lib_body_exp
      location = @token.location
      parse_lib_body_exp_without_location.at(location)
    end

    def parse_lib_body_exp_without_location
      case @token.type
      when .op_at_lsquare?
        parse_annotation
      when .ident?
        case @token.value
        when Keyword::ALIAS
          parse_alias
        when Keyword::FUN
          parse_fun_def(top_level: false)
        when Keyword::TYPE
          parse_type_def
        when Keyword::STRUCT
          @inside_c_struct = true
          node = parse_c_struct_or_union union: false
          @inside_c_struct = false
          node
        when Keyword::UNION
          parse_c_struct_or_union union: true
        when Keyword::ENUM
          parse_enum_def
        else
          unexpected_token
        end
      when .const?
        ident = parse_path(global: false, location: @token.location)
        skip_space
        check :OP_EQ
        next_token_skip_space_or_newline
        value = parse_expression
        skip_statement_end
        Assign.new(ident, value)
      when .global?
        doc = @token.doc
        location = @token.location
        name = @token.value.to_s[1..-1]
        next_token
        spaced = @token.type.space? || @token.type.newline?
        skip_space_or_newline
        if @token.type.op_eq?
          next_token_skip_space
          check IdentOrConst
          real_name = @token.value.to_s
          next_token
          spaced = @token.type.space?
          skip_space
        end
        check :OP_COLON
        next_token_skip_space_or_newline
        type = parse_bare_proc_type

        if name[0].ascii_uppercase?
          raise "external variables must start with lowercase, use for example `$#{name.underscore} = #{name}: #{type}`", location
        end
        # ris: a lib global is `$x: T` (SPEC 7.7).
        if spaced
          written = ris_written(type)
          shown = real_name ? "$#{name} = #{real_name}: #{written}" : "$#{name}: #{written}"
          ris_old_colon(type, ": ", "old lib global: write `#{shown}`", location)
        end

        skip_statement_end
        ExternalVar.new(name, type, real_name)
          .at(location).tap(&.doc=(doc))
      when .op_lcurly_lcurly?
        parse_percent_macro_expression
      when .op_lcurly_percent?
        parse_percent_macro_control
      else
        unexpected_token
      end
    end

    IdentOrConst = [:IDENT, :CONST] of Token::Kind

    def parse_fun_def(top_level, require_body = false)
      location = @token.location
      doc = @token.doc

      with_isolated_var_scope(require_body) do
        next_token_skip_space_or_newline

        name_location = @token.location
        name = if top_level
                 check_ident
               else
                 check IdentOrConst
                 @token.value.to_s
               end

        # ris: not past the line: a `->` on the next line opens a proc
        # literal in the body, not the result (SPEC 7.7).
        next_token_skip_space

        if @token.type.op_eq?
          next_token_skip_space_or_newline
          case @token.type
          when .ident?, .const?
            real_name = @token.value.to_s
            next_token_skip_space
          when .delimiter_start?
            real_name = parse_string_without_interpolation("fun name")
            skip_space
          else
            unexpected_token
          end
        else
          real_name = name
        end

        params = [] of Arg
        varargs = false

        if @token.type.op_lparen?
          next_token_skip_space_or_newline
          while !@token.type.op_rparen?
            if @token.type.op_period_period_period?
              varargs = true
              next_token_skip_space_or_newline
              check :OP_RPAREN
              break
            end

            if @token.type.ident?
              param_name = @token.value.to_s
              param_location = @token.location

              next_token
              spaced = @token.type.space? || @token.type.newline?
              skip_space_or_newline
              check :OP_COLON
              next_token_skip_space_or_newline
              param_type = parse_bare_proc_type
              # ris: `fun f(x: T)` (SPEC 7.7).
              ris_old_colon(param_type, ": ", "old fun parameter: write `#{param_name}: #{ris_written(param_type)}`", param_location) if spaced
              skip_space_or_newline

              params.each do |param|
                if param.name == param_name
                  raise "duplicated fun parameter name: #{param_name}", param_location
                end
              end

              params << Arg.new(param_name, nil, param_type).at(param_location)

              push_var_name param_name if require_body
            else
              if top_level
                raise "top-level fun parameter must have a name", @token
              end
              param_type = parse_union_type
              params << Arg.new("", nil, param_type).at(param_type)
            end

            if @token.type.op_comma?
              next_token_skip_space_or_newline
            else
              skip_space_or_newline
              check :OP_RPAREN
              break
            end
          end
          end_location = token_end_location
          next_token_skip_space
        end

        # ris: `fun f(x: T) -> R`, the arrow on the line of the `)` or the
        # name (SPEC 7.7); `: R` is old.
        if @token.type.op_minus_gt?
          next_token_skip_space_or_newline
          end_location = token_end_location
          return_type = parse_bare_proc_type
        elsif @token.type.op_colon?
          next_token_skip_space_or_newline
          end_location = token_end_location
          return_type = parse_bare_proc_type
          ris_old_colon(return_type, " -> ", "old fun result: write `fun #{name}#{params.empty? ? "" : "(...)"} -> #{ris_written(return_type)}`", location)
        end

        skip_statement_end

        if require_body
          @fun_nest += 1

          if @token.keyword?(:end)
            body = Nop.new
            end_location = token_end_location
            next_token
          else
            body = parse_expressions
            body, end_location, _ = parse_exception_handler body, implicit: true
          end

          @fun_nest -= 1
        else
          body = nil
        end

        fun_def = FunDef.new name, params, return_type, varargs, body, real_name
        fun_def.name_location = name_location
        fun_def.doc = doc
        fun_def.at(location).at_end(end_location)
      end
    end

    def parse_alias
      doc = @token.doc

      next_token_skip_space_or_newline

      name = parse_path

      skip_space
      check :OP_EQ
      next_token_skip_space_or_newline

      value = parse_bare_proc_type
      end_location = value.end_location
      skip_space

      alias_node = Alias.new(name, value).at_end(end_location)
      alias_node.doc = doc
      alias_node
    end

    def parse_pointerof
      next_token_skip_space

      check :OP_LPAREN
      next_token_skip_space_or_newline

      if @token.keyword?(:self)
        raise "can't take address of self", @token.line_number, @token.column_number
      end

      exp = parse_op_assign
      skip_space_or_newline

      end_location = token_end_location
      check :OP_RPAREN
      next_token_skip_space

      PointerOf.new(exp).at_end(end_location)
    end

    def parse_sizeof
      parse_sizeof SizeOf
    end

    def parse_instance_sizeof
      parse_sizeof InstanceSizeOf
    end

    def parse_alignof
      parse_sizeof AlignOf
    end

    def parse_instance_alignof
      parse_sizeof InstanceAlignOf
    end

    def parse_sizeof(klass)
      sizeof_location = @token.location
      next_token_skip_space

      check :OP_LPAREN
      next_token_skip_space_or_newline

      location = @token.location
      exp = parse_bare_proc_type.at(location)

      skip_space_or_newline

      end_location = token_end_location
      check :OP_RPAREN
      next_token_skip_space

      klass.new(exp).at(sizeof_location).at_end(end_location)
    end

    def parse_offsetof
      offsetof_location = @token.location
      next_token_skip_space
      check :OP_LPAREN

      next_token_skip_space_or_newline
      type_location = @token.location
      type = parse_bare_proc_type.at(type_location)

      skip_space
      check :OP_COMMA

      next_token_skip_space_or_newline
      offset = case @token.type
               when .instance_var?
                 InstanceVar.new(@token.value.to_s)
               when .number?
                 raise "expecting an integer offset, not '#{@token}'", @token if !@token.number_kind.i32?
                 NumberLiteral.new(@token.value.to_s, @token.number_kind)
               else
                 raise "expecting an instance variable or a integer offset, not '#{@token}'", @token
               end
      offset.at(@token.location)

      next_token_skip_space_or_newline

      end_location = token_end_location
      check :OP_RPAREN
      next_token_skip_space

      OffsetOf.new(type, offset).at(offsetof_location).at_end(end_location)
    end

    def parse_type_def
      doc = @token.doc
      next_token_skip_space_or_newline
      name = check_const
      name_location = @token.location
      next_token_skip_space_or_newline
      check :OP_EQ
      next_token_skip_space_or_newline

      type = parse_bare_proc_type
      skip_space

      typedef = TypeDef.new name, type
      typedef.name_location = name_location
      typedef.doc = doc

      typedef
    end

    def parse_c_struct_or_union(union : Bool)
      doc = @token.doc
      location = @token.location
      next_token_skip_space_or_newline
      name = check_const
      next_token
      check StatementEnd
      skip_statement_end
      body = parse_c_struct_or_union_body_expressions
      check_ident :end
      end_location = token_end_location
      next_token_skip_space

      CStructOrUnionDef.new(name, Expressions.from(body), union: union)
        .at(location).at_end(end_location)
        .tap(&.doc=(doc))
    end

    def parse_c_struct_or_union_body
      next_token_skip_statement_end
      Expressions.from(parse_c_struct_or_union_body_expressions)
    end

    private def parse_c_struct_or_union_body_expressions
      exps = [] of ASTNode

      while true
        case @token.type
        when .ident?
          case @token.value
          when Keyword::INCLUDE
            if @inside_c_struct
              location = @token.location
              exps << parse_include.at(location)
            else
              parse_c_struct_or_union_fields exps
            end
          when Keyword::END
            break
          else
            parse_c_struct_or_union_fields exps
          end
        when .op_lcurly_lcurly?
          exps << parse_percent_macro_expression
        when .op_lcurly_percent?
          exps << parse_percent_macro_control
        when .newline?, .op_semicolon?
          skip_statement_end
        else
          break
        end
      end

      exps
    end

    def parse_c_struct_or_union_fields(exps)
      doc = @token.doc
      vars = [Var.new(@token.value.to_s).at(@token.location).at_end(token_end_location)]

      next_token
      spaced = @token.type.space? || @token.type.newline?
      skip_space_or_newline

      while @token.type.op_comma?
        next_token_skip_space_or_newline
        vars << Var.new(check_ident).at(@token.location).at_end(token_end_location)
        next_token
        spaced = @token.type.space? || @token.type.newline?
        skip_space_or_newline
      end

      check :OP_COLON
      next_token_skip_space_or_newline

      type = parse_bare_proc_type
      # ris: a lib struct's or union's field is `x: T` (SPEC 7.7).
      ris_old_colon(type, ": ", "old lib field: write `#{vars.join(", ")}: #{ris_written(type)}`", vars.last.location) if spaced

      skip_statement_end

      vars.each do |var|
        var.doc = doc
        exps << TypeDeclaration.new(var, type).at(var).at_end(type)
      end
    end

    def parse_enum_def
      location = @token.location
      doc = @token.doc

      next_token_skip_space_or_newline

      name = parse_path
      skip_space

      # ris: `enum E -> T` (SPEC 7.7); `enum E : T` is old.
      if ris_arrow_allowed? && @token.type.op_minus_gt?
        next_token_skip_space_or_newline
        base_type = parse_path
        skip_space
      elsif @token.type.op_colon?
        next_token_skip_space_or_newline
        base_type = parse_path
        ris_old_colon(base_type, " -> ", "old enum base type: write `enum #{name} -> #{ris_written(base_type)}`", location)
        skip_space
      end

      check SemicolonOrNewLine
      skip_statement_end

      members = parse_enum_body_expressions

      check_ident :end
      end_location = token_end_location
      next_token_skip_space

      enum_def = EnumDef.new name, members, base_type
      enum_def.doc = doc
      enum_def.at(location).at_end(end_location)
    end

    def parse_enum_body
      next_token_skip_statement_end
      Expressions.from(parse_enum_body_expressions)
    end

    private def parse_enum_body_expressions
      members = [] of ASTNode
      until end_token?
        location = @token.location
        case @token.type
        when .const?
          constant_name = @token.value.to_s
          member_doc = @token.doc

          next_token_skip_space
          if @token.type.op_eq?
            next_token_skip_space_or_newline
            constant_value = parse_logical_or
          else
            constant_value = nil
          end

          skip_space

          case @token.type
          when .newline?, .op_semicolon?, .eof?
            next_token_skip_statement_end
          else
            unless @token.keyword?(:end)
              raise "expecting ';', 'end' or newline after enum member", location
            end
          end

          arg = Arg.new(constant_name, constant_value).at(location).at_end(constant_value || location)
          arg.doc = member_doc

          members << arg
        when .ident?
          visibility = nil

          case @token.value
          when Keyword::PRIVATE
            visibility = Visibility::Private
            next_token_skip_space
          when Keyword::PROTECTED
            visibility = Visibility::Protected
            next_token_skip_space
          else
            # not a visibility modifier
          end

          def_location = @token.location

          case @token.value
          when Keyword::DEF
            member = parse_def.at(def_location)
            member = VisibilityModifier.new(visibility, member).at(location) if visibility
            members << member
          when Keyword::MACRO
            member = parse_macro.at(def_location)
            member = VisibilityModifier.new(visibility, member).at(location) if visibility
            members << member
          else
            unexpected_token
          end
        when .class_var?
          class_var = ClassVar.new(@token.value.to_s).at(location)

          next_token_skip_space
          check :OP_EQ
          next_token_skip_space_or_newline
          value = parse_op_assign

          members << Assign.new(class_var, value).at(class_var)
        when .op_lcurly_lcurly?
          members << parse_percent_macro_expression
        when .op_lcurly_percent?
          members << parse_percent_macro_control.at(location)
        when .op_at_lsquare?
          members << parse_annotation
        when .newline?, .op_semicolon?
          skip_statement_end
        else
          unexpected_token
        end
      end
      members
    end

    def node_and_next_token(node)
      node.end_location = token_end_location
      next_token
      node
    end

    def end_token?
      case @token.type
      when .op_rcurly?, .op_rsquare?, .op_percent_rcurly?, .eof?
        return true
      end

      if keyword = @token.value.as?(Keyword)
        case keyword
        when .do?, .end?, .else?, .elsif?, .when?, Keyword::IN, .rescue?, .ensure?, .then?
          !next_comes_colon_space?
        else
          false
        end
      else
        false
      end
    end

    def can_be_assigned?(node)
      case node
      when Var, InstanceVar, ClassVar, Path, Global, Underscore
        true
      when Call
        return false if node.has_parentheses?
        no_args = node.args.empty? && node.named_args.nil? && node.block.nil? && node.block_arg.nil?
        return true if Lexer.ident?(node.name) && no_args
        node.name == "[]" && (node.args_in_brackets? || no_args)
      else
        false
      end
    end

    # IDENT CONST ` << < <= == === != =~ !~ >> > >= + - * / // ! ~ % & | ^ ** [] []? []= <=> &+ &- &* &**
    DefOrMacroCheck1 = [
      :IDENT, :CONST, :OP_GRAVE,
      :OP_LT_LT, :OP_LT, :OP_LT_EQ, :OP_EQ_EQ, :OP_EQ_EQ_EQ, :OP_BANG_EQ, :OP_EQ_TILDE,
      :OP_BANG_TILDE, :OP_GT_GT, :OP_GT, :OP_GT_EQ, :OP_PLUS, :OP_MINUS, :OP_STAR, :OP_SLASH,
      :OP_SLASH_SLASH, :OP_BANG, :OP_TILDE, :OP_PERCENT, :OP_AMP, :OP_BAR, :OP_CARET, :OP_STAR_STAR,
      :OP_LSQUARE_RSQUARE, :OP_LSQUARE_RSQUARE_EQ, :OP_LSQUARE_RSQUARE_QUESTION, :OP_LT_EQ_GT,
      :OP_AMP_PLUS, :OP_AMP_MINUS, :OP_AMP_STAR, :OP_AMP_STAR_STAR,
    ] of Token::Kind

    def consume_def_or_macro_name(what : String = "def")
      # Force lexer return if possible a def or macro name
      # cases like: def `, def /, def //
      # that in regular statements states for delimiters
      # here must be treated as method names.
      wants_def_or_macro_name do
        next_token_skip_space_or_newline
        iyi_check_name(DefOrMacroCheck1, "a name after '#{what}'")
      end
      @token.to_s
    end

    # iyi: a place that takes a name or an operator, answered as one
    # sentence rather than the thirty-three tokens it takes: "expecting
    # any of these tokens: IDENT, CONST, `, <<, <, <=, ==, ..." was the
    # answer to `def 1` and to `x.` at the end of a line.
    private def iyi_check_name(token_types : Array(Token::Kind), what : String) : Nil
      return if token_types.any? { |type| @token.type == type }
      not_what = @token.type.eof? ? "the end of the file" : "'#{@token}'"
      raise "expecting #{what}, not #{not_what}", @token
    end

    def consume_def_equals_sign_skip_space
      result = consume_def_equals_sign
      skip_space
      result
    end

    def consume_def_equals_sign
      end_location = token_end_location
      next_token
      if @token.type.op_eq?
        end_location = token_end_location
        next_token
        {true, end_location}
      else
        {false, end_location}
      end
    end

    # If *create_scope* is true, creates an isolated variable scope and returns
    # the yield result, resetting the scope afterwards. Otherwise simply returns
    # the yield result without touching the scopes.
    def with_isolated_var_scope(create_scope = true, &)
      return yield unless create_scope

      begin
        @var_scopes.push(Set(String).new)
        yield
      ensure
        @var_scopes.pop
      end
    end

    # Creates a new variable scope with the same variables as the current scope,
    # and then returns the yield result, resetting the scope afterwards.
    def with_lexical_var_scope(&)
      current_scope = @var_scopes.last.dup
      @var_scopes.push current_scope
      yield
    ensure
      @var_scopes.pop
    end

    def push_vars(vars)
      vars.each do |var|
        push_var var
      end
    end

    def push_var(var : Var | Arg)
      push_var_name var.name.to_s
    end

    def push_var(var : TypeDeclaration)
      var_var = var.var
      case var_var
      when Var
        push_var_name var_var.name
      when InstanceVar
        push_var_name var_var.name
      else
        raise "can't happen"
      end
    end

    def push_var_name(name)
      @var_scopes.last.add name
    end

    def push_var(node)
      # Nothing
    end

    def var_in_scope?(name)
      @var_scopes.last.includes? name
    end

    def open(symbol, location = @token.location, &)
      @unclosed_stack.push Unclosed.new(symbol, location)
      begin
        value = yield
      ensure
        @unclosed_stack.pop
      end
      value
    end

    def check_void_value(exp, location)
      if exp.is_a?(ControlExpression)
        raise "void value expression", location
      end
    end

    def check_void_expression_keyword
      case @token.value
      when Keyword::BREAK, Keyword::NEXT, Keyword::RETURN
        unless next_comes_colon_space?
          raise "void value expression", @token, @token.value.to_s.size
        end
      end
    end

    def check(token_types : Array(Token::Kind))
      return if token_types.any? { |type| @token.type == type }
      iyi_check_python_colon
      raise "expecting any of these tokens: #{token_types.join ", "} (not '#{@token}')", @token
    end

    def check(token_type : Token::Kind)
      return if token_type == @token.type
      iyi_check_python_colon
      # iyi: a closer that is missing names what it would close and where
      # that began, as a missing `end` does: "expecting token ']', not
      # 'puts'" pointed at the next line's first word and said nothing
      # about the `[` two lines up. The upstream sentence stays as its
      # head, because the parser's specs and every reader know it.
      if (unclosed = @unclosed_stack.last?) && iyi_closes?(token_type, unclosed.name)
        raise "expecting token '#{token_type}', not '#{@token}'; the #{unclosed.name} that began at line #{unclosed.location.line_number} is still open", @token
      end
      raise "expecting token '#{token_type}', not '#{@token}'", @token
    end

    # iyi: `if x > 1:`, `def add(a, b):`, `class Foo:` - Python opens a
    # block with a `:` at the end of its line. Nothing here ends a line with
    # one, so where a token was wrong and it is that `:`, the habit is
    # named: `if x > 1:` was "unexpected token: \":\"", and `def add(a, b):`
    # drew a warning to run `iyi fmt` about a return type's colon, which
    # formatting cannot mend.
    private def iyi_check_python_colon : Nil
      return unless iyi? && @token.type.op_colon?
      location = @token.location
      at_line_end = peek_ahead do
        next_token_skip_space
        @token.type.newline? || @token.type.eof?
      end
      return unless at_line_end
      raise "a block is not opened with `:` and indentation here: drop the `:`, and the block runs to `end` (`if x > 1`, its lines, then `end`)", location
    end

    private def iyi_closes?(token_type : Token::Kind, name : String) : Bool
      case token_type
      when .op_rsquare? then name == "array literal"
      when .op_rcurly?  then name.in?("hash literal", "tuple literal", "named tuple literal")
      when .op_rparen?  then name.in?("call", "parenthesized expression")
      else                   false
      end
    end

    def check_ident(value : Keyword)
      return if @token.keyword?(value)
      # iyi: an `end` missing at the end of the file names what it was
      # to close - the innermost construct still open - and where that
      # began: "expecting identifier 'end', not 'EOF'" at the last line
      # sent a reader back through the whole file to find the one
      # unclosed `if`.
      if value == Keyword::END && @token.type.eof? && (open = @iyi_open.last?)
        message = "expecting 'end' to close the #{open[0]} that began at line #{open[1].try(&.line_number)}, not the end of the file"
        # `else if` is legal and opens a second `if` that wants its own
        # `end`; the inner one takes the only `end` written, and the outer
        # is what is left open - the one the writer thought `elsif` had
        # folded away.
        if (else_if = @iyi_else_if) && open[0] == "if" && (began = open[1].try(&.line_number)) && began < else_if.line_number
          message += " - `else if` at line #{else_if.line_number} opens a second `if` that needs its own `end`; `elsif` is the spelling here"
        end
        raise message, @token
      end
      raise "expecting identifier '#{value}', not '#{@token}'", @token
    end

    # iyi: the constructs still open, innermost last, for `check_ident`'s
    # message on a missing `end`: pushed where a construct's body begins,
    # popped once its `end` was seen. A failed parse abandons the stack
    # with the parser.
    @iyi_open = [] of {String, Location?}

    # iyi: where an `else` was followed by `if` on its own line, for the
    # missing-`end` sentence above.
    @iyi_else_if : Location?

    # iyi: the trait of the `impl` whose target is being read, for the
    # sentence `parse_proc_type_output` gives a list of targets.
    @iyi_impl_trait : String?

    def iyi_opened(what : String, location : Location?) : Nil
      @iyi_open << {what, location}
    end

    def iyi_closed : Nil
      @iyi_open.pop?
    end

    def check_ident
      check :IDENT
      @token.value.to_s
    end

    def check_const
      check :CONST
      @token.value.to_s
    end

    def unexpected_token(msg : String? = nil, token : Token = @token)
      iyi_check_python_colon
      token_str = token.type.eof? ? "EOF" : token.to_s.inspect
      if msg
        raise "unexpected token: #{token_str} (#{msg})", @token
      end
      # iyi: the token is not always a slip. `and` and `or` are another
      # language's spelling, and a `:` after `fn f(x : Int32)` is a
      # definition written with another language's keyword, which parsed
      # as a call and then met its return type; both are answered.
      if token.type.ident? && (spelling = IYI_SPELLINGS[token.value.to_s]?)
        raise "unexpected token: #{token_str}: #{spelling}", @token
      end
      if iyi? && token.type.delimiter_start? && token.same?(@token) && (hint = iyi_string_start_hint)
        raise "unexpected string: #{hint}", @token
      end
      if (match = @iyi_match_lookalike) && token.type.op_eq_gt?
        raise "unexpected token: #{token_str}: #{iyi_no_match(match)}", @token
      end
      if (lookalike = @iyi_def_lookalike) && lookalike[1].try(&.line_number) == token.line_number
        raise "unexpected token: #{token_str}: `#{lookalike[0]}` is a call here, not a keyword - a function is `def name(args) -> Type`", @token
      end
      raise "unexpected token: #{token_str}", @token
    end

    # iyi: spellings from other languages the parser meets as a bare
    # identifier where no expression may go, and what they are here.
    IYI_SPELLINGS = {
      "and" => "`&&` is the spelling here",
      "or"  => "`||` is the spelling here",
    }

    # iyi: lowercase spellings of the prelude's scalar names, met where a
    # type is expected, and the name each one is here.
    IYI_TYPE_SPELLINGS = {
      "int"     => "Int32",
      "int8"    => "Int8",
      "int16"   => "Int16",
      "int32"   => "Int32",
      "int64"   => "Int64",
      "int128"  => "Int128",
      "uint8"   => "UInt8",
      "uint16"  => "UInt16",
      "uint32"  => "UInt32",
      "uint64"  => "UInt64",
      "float"   => "Float64",
      "float32" => "Float32",
      "float64" => "Float64",
      "double"  => "Float64",
      "string"  => "String",
      "str"     => "String",
      "bool"    => "Bool",
      "boolean" => "Bool",
      "char"    => "Char",
      "nil"     => "Nil",
      "void"    => "Nil",
    }

    # iyi: Rust's primitive names, and the type each one is here. `usize`
    # is an index or a size, and those are `Int32`.
    IYI_RUST_TYPE_SPELLINGS = {
      "i8"    => "Int8",
      "i16"   => "Int16",
      "i32"   => "Int32",
      "i64"   => "Int64",
      "i128"  => "Int128",
      "u8"    => "UInt8",
      "u16"   => "UInt16",
      "u32"   => "UInt32",
      "u64"   => "UInt64",
      "f32"   => "Float32",
      "f64"   => "Float64",
      "usize" => "Int32",
      "isize" => "Int32",
    }

    # iyi: the first `fn`, `func` or `function` parsed as a command call
    # with a call for its argument - `fn f(x : Int32)` - and where. It
    # is what a stray `end` or a `: Type` after the parenthesis is about.
    @iyi_def_lookalike : {String, Location?}?

    # iyi: the first `for` parsed as a command call — `for i in 0..3` — and
    # where. `in` is a keyword `case` uses, so what the parser met was a
    # keyword with no construct open and it said so: "unexpected 'in': no
    # `case` is open for it", about a line with no `case` anywhere near it.
    @iyi_for_lookalike : {String, Location?}?

    # iyi: where the first `match` parsed as a command call is - `match x`,
    # Rust's and Scala's case - for the `in` or `=>` arm that fails under it.
    @iyi_match_lookalike : Location?

    private def iyi_no_match(match : Location?) : String
      "`match` at line #{match.try(&.line_number)} is a call here, not a keyword - a value is matched " \
      "with `case x`, `when 1 then ...` arms, `else` for the rest and `end` (`in` matches a type)"
    end

    # iyi: a string where none may start, and the word in front of it.
    # `f"hello {name}"`, `"""` and `Puts "x"` were each "unexpected token:
    # \"DELIMITER_START\"", the lexer's own name for a quote.
    private def iyi_string_start_hint : String?
      source = @reader.string
      # A delimiter token's `start` is not where its quote is; its line and
      # column are.
      start = 0
      (@token.line_number - 1).times { start = (source.byte_index('\n', start) || return) + 1 }
      start += @token.column_number - 1
      return unless start < source.bytesize && source.byte_at(start) == '"'.ord
      if start >= 2 && source.byte_at(start - 1) == '"'.ord && source.byte_at(start - 2) == '"'.ord
        return "there is no `\"\"\"`: a string literal may span lines (`\"a` on one line, `b\"` on the next), and a heredoc is `<<-TEXT`, its lines, then `TEXT`"
      end
      finish = start
      while finish > 0 && source.byte_at(finish - 1).unsafe_chr.in?(' ', '\t')
        finish -= 1
      end
      attached = finish == start
      first = finish
      while first > 0 && (source.byte_at(first - 1).unsafe_chr.ascii_alphanumeric? || source.byte_at(first - 1) == '_'.ord)
        first -= 1
      end
      word = source.byte_slice(first, finish - first)
      return if word.empty?
      if attached && word.in?("f", "r", "b", "rb", "br", "fr", "rf", "u")
        "there is no `#{word}\"...\"` prefix: every string interpolates, with `\#{...}` - `\"hello \#{name}\"`"
      elsif word[0].ascii_uppercase?
        "`#{word}` is a constant, and the name of a call is lower-case: `#{word.downcase} \"...\"`"
      end
    end

    def unexpected_token_in_atomic
      # iyi: the file ending inside a literal or a call is what
      # "unterminated" means. A stray `)` inside an array literal was
      # read the same way and reported at the `[`, three lines from the
      # token that is wrong; it is the token now.
      if @token.type.eof? && (unclosed = @unclosed_stack.last?)
        raise "unterminated #{unclosed.name}", unclosed.location
      end

      unexpected_token
    end

    def var?(name)
      return true if @in_macro_expression

      name = name.to_s
      name == "self" || var_in_scope?(name)
    end

    def push_visibility(&)
      old_visibility = @visibility
      @visibility = nil
      value = yield
      @visibility = old_visibility
      value
    end

    def next_token
      token = super

      if token.type.newline? && !@consuming_heredocs && !@heredocs.empty?
        consume_heredocs
      end

      token
    end

    def temp_arg_name
      arg_name = "__arg#{@temp_arg_count}"
      @temp_arg_count += 1
      arg_name
    end
  end

  class StringInterpolation
    include Lexer::HeredocItem
  end
end
