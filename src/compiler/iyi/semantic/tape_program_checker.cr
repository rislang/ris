# Program storage is the outermost root. Track its provenance through calls
# and aliases; an unknown result is request-owned. This is deliberately
# conservative until general owner roots (step 3) exist.
class Iyi::TapeProgramChecker
  # Abstract storage identities preserve aliases, including references held
  # in request structs/arrays that themselves refer to program containers.
  class Epoch
    property version = 0_u64
  end

  class Origin
    getter kind : Symbol
    getter fields = {} of String => Origin
    getter element : Origin?

    def element=(value : Origin?)
      return value if @element == value
      @version += 1
      @epoch.try { |epoch| epoch.version += 1 }
      @element = value
    end
    @sorted_fields : Array(String)? = nil

    def sorted_fields : Array(String)
      @sorted_fields ||= fields.keys.sort
    end

    # Link changes of this origin, for `Shape#unchanged?`.
    getter version = 0_u64

    def put_field(name : String, value : Origin)
      return value if fields[name]? == value
      @version += 1
      @epoch.try { |epoch| epoch.version += 1 }
      @sorted_fields = nil unless fields.has_key?(name)
      fields[name] = value
    end

    def initialize(@kind, @epoch : Epoch? = nil)
    end

    def program? : Bool
      @kind == :program || @kind == :scalar
    end

    def request? : Bool
      @kind == :request || @kind == :local
    end

    Scalar  = Origin.new(:scalar)
    Program = Origin.new(:program)
    Unknown = Origin.new(:unknown)
  end

  # Branches usually read the same bindings. Copy on the first write and
  # remember changed names instead of copying and rejoining every local.
  class Env
    getter vars : Hash(String, Origin)
    getter writes = Set(String).new
    delegate :[], :[]?, :keys, :values, :each, to: vars

    def initialize(@vars = Hash(String, Origin).new, @shared = false)
    end

    def []=(name : String, origin : Origin)
      return origin if @vars[name]?.try(&.same?(origin))
      @writes << name
      if @shared
        @vars = @vars.dup
        @shared = false
      end
      @vars[name] = origin
    end

    def dup
      @shared = true
      Env.new(@vars, true)
    end

    def ==(other : Env)
      vars == other.vars
    end
  end
  READ_VIEWS = {"[]", "[]?", "first", "first?", "last", "last?", "fetch",
                "finish", "as_tape", "view", "as_view", "unchecked", "__loop_fetch",
                "find", "max_by", "min_by", "pop", "pop?", "string",
                "rest", "peek", "scan", "check", "scan_until", "check_until"}
  YIELDS_VIEWS = {"each", "each_with_index", "each_child", "each_line",
                  "find", "map", "select", "reject", "reduce", "max_by",
                  "min_by", "count", "any?", "all?", "sort_in_place",
                  "sort_in_place_by"}
  WRITES = {"<<", "push", "[]=", "__loop_store", "unchecked_store", "clear",
            "pop", "pop?", "shift", "truncate", "reserve", "append", "put",
            "leaf", "open", "close", "write_bytes", "append_bytes",
            "sort_in_place", "sort_in_place_by", "load", "concat",
            "write_bytes_at", "offset=", "advance", "reset", "terminate",
            "scan", "skip", "scan_until", "skip_until", "__ris_text_reset"}

  @origin_epoch = Epoch.new
  @signature_epoch = 0_u64
  @signatures = Hash(Array(Origin), String).new

  private def new_origin(kind : Symbol) : Origin
    Origin.new(kind, @origin_epoch)
  end

  @active = Set(UInt64).new
  @isolated = {} of UInt64 => Symbol
  @joining = Set({UInt64, UInt64}).new
  @globals = {} of UInt64 => Bool
  @settled = {} of Tuple(UInt64, String, Bool) => Symbol
  # A completed walk with unchanged inputs can also answer a structured
  # value. Save its graph, numbering input aliases in signature order;
  # replay creates fresh local nodes and keeps every link to the inputs.
  record SavedOrigin, kind : Symbol, fields : Hash(String, Int32),
    element : Int32?, shared : Bool
  record SavedResult, inputs : Int32, nodes : Array(SavedOrigin), result : Int32,
    effects : Bool = false
  @settled_values = {} of Tuple(UInt64, String, Bool) => SavedResult

  @program_context = false
  @initializing = false
  @self_safe : Origin = Origin::Unknown
  @self_tape = false
  @self_type : Type? = nil
  @returned : Origin? = nil
  @root_types : Set(Type)? = nil

  class Binding
    getter block : Block, env : Env, program : Bool, origin : Origin, tape : Bool
    getter parent : Binding?
    getter type : Type?

    def initialize(@block, @env, @program, @origin, @parent, @tape, @type)
    end
  end

  @binding : Binding?
  @has_threads = false
  @mutations = [] of ASTNode

  getter graph : TapeCallGraph

  def initialize(@program : Program, @graph : TapeCallGraph)
  end

  def tape?(node : ASTNode) : Bool
    !!node.type?.try { |type| TapeChecker.tape_in(@program, type) }
  end

  def run(node : ASTNode) : Nil
    @program.const_initializers.each { |init| initializer(init.value) }
    @program.class_var_initializers.each { |init| initializer(init.node) }
    roots = @program.const_initializers.any? { |init| tape?(init.value) } ||
            @program.class_var_initializers.any? do |init|
              init.owner.class_vars[init.name]?.try(&.type?).try do |type|
                TapeChecker.tape_in(@program, type)
              end
            end
    unless roots
      use = ProgramUse.new(@program, @graph)
      node.accept(use)
      return unless use.found
    end
    value(node, Env.new)
    if @has_threads && (write = @mutations.first?)
      write.raise "program tape writes require a single kernel thread;\n" \
                  "initialize state before starting threads and only read it"
    end
  end

  private def initializer(node : ASTNode)
    return if TapeRules.runtime?(@program, node.location)
    saved = @program_context
    saved_initializing = @initializing
    @program_context = false
    @initializing = true
    result = value(node, Env.new)
    type = node.type?
    fixed = type.is_a?(GenericClassInstanceType) &&
      type.generic_type == @program.static_array
    static_elements = fixed && result.kind == :local &&
      result.element.try(&.program?)
    refuse(node) if tape?(node) && !result.program? && !static_elements
    @program_context = saved
    @initializing = saved_initializing
  end

  private def refuse(node : ASTNode)
    node.raise "cannot store request tape data on the program tape;\n" \
               "copy it with .copy_to(Program.tape)"
  end

  # The lowering copies both the prefix and appended bytes into the
  # companion field's construction-time owner, even for an unknown self.
  # A same-field reset either copies there or returns that already-owned
  # field while lazy; the preceding source assignment is checked normally.
  private def growing_text_rebind?(node : Assign, target : InstanceVar) : Bool
    call = node.value
    return false unless call.is_a?(Call)
    same_field_reset = call.name == "__ris_text_reset" &&
      call.args.first?.as?(InstanceVar).try(&.name) == target.name
    return false unless call.name == "append" || same_field_reset
    slot = call.obj
    return false unless slot.is_a?(InstanceVar) &&
      slot.name == "@__ris_text_#{target.name.lchop('@')}"
    @graph.targets(call).try(&.any? do |callee|
      @graph.type_name(callee.owner) == "RisTextGrowth" &&
        TapeRules.runtime?(@program, callee.location)
    end) == true
  end

  # The slot of a growing local String (`text << x`): the compiler made it
  # in this frame, whatever text the local started from. A growing field's
  # slot is an instance variable and follows its object.
  private def local_growth?(node : Call, target : Def) : Bool
    @graph.type_name(target.owner) == "RisTextGrowth" && !node.obj.is_a?(InstanceVar)
  end

  @tape_fields = Hash(Tuple(Type, String), Bool).new

  private def field_holds_tape?(type : Type?, name : String) : Bool
    return true unless type.is_a?(InstanceVarContainer)
    @tape_fields.fetch({type, name}) do
      field = type.lookup_instance_var?(name).try(&.type?)
      @tape_fields[{type, name}] = field ? !!TapeChecker.tape_in(@program, field) : true
    end
  end

  private def mutation(node : ASTNode)
    @mutations << node unless @program_context || @initializing
  end

  private def active_origin : Origin
    new_origin(@program_context ? :program : :request)
  end

  private def join(a : Origin, b : Origin) : Origin
    return b if a.kind == :scalar
    return a if b.kind == :scalar || a.same?(b)
    if a.kind != b.kind
      return Origin::Unknown unless a.request? && b.request?
      # Neither is program storage. Keep the one that may refer to some,
      # so a read through the join stays as careful as through either.
      a, b = b, a if a.kind == :local
    end
    return a unless a.request?
    key = {a.object_id, b.object_id}
    return Origin::Unknown unless @joining.add?(key)
    b.fields.each do |name, origin|
      a.put_field(name, a.fields[name]?.try { |old| join(old, origin) } || origin)
    end
    if element = b.element
      a.element = a.element.try { |old| join(old, element) } || element
    end
    @joining.delete(key)
    a
  end

  private def viewed(origin : Origin) : Origin
    return origin if origin.kind == :local
    origin.program? ? Origin::Program : Origin::Unknown
  end

  def value(node : ASTNode, env : Env) : Origin
    safe = case node
           when Expressions
             result = Origin::Program
             node.expressions.each { |exp| result = value(exp, env) }
             result
           when Var
             env[node.name]? || Origin::Unknown
           when Self
             @self_safe
           when InstanceVar
             # A scalar self is an object off the tape: what its fields
             # hold is not known to be program storage.
             @self_safe.fields[node.name]? ||
               (@self_safe.kind == :scalar ? Origin::Unknown : viewed(@self_safe))
           when ClassVar, Global, Path, StringLiteral
             Origin::Program
           when Assign
             if node.target.is_a?(Path) ||
                (node.target.is_a?(ClassVar) && !node.target.type?)
               return Origin::Program # Declaration, initialized separately.
             end
             result = value(node.value, env)
             case target = node.target
             when Var
               env[target.name] = result
             when ClassVar, Global
               if tape?(node.value)
                 refuse(node) unless result.program?
                 mutation(node)
               end
             when InstanceVar
               # `@field << x` lowers with a rebind for a String field. On
               # any other field that branch is dead and its value untyped:
               # it stores nothing, and must not read as storing a scalar.
               return Origin::Scalar unless node.value.type?
               growing_text = growing_text_rebind?(node, target)
               result = viewed(@self_safe) if growing_text
               # Shared lattice values are not object identities. Recording
               # a field on Unknown would lend it to every unknown receiver.
               unless shared?(@self_safe) ||
                      (result.same?(Origin::Scalar) && !field_holds_tape?(@self_type, target.name))
                 @self_safe.put_field(target.name, @self_safe.fields[target.name]?.try do |old|
                   join(old, result)
                 end || result)
               end
               if @self_tape && program_target?(@self_safe, node, @self_type)
                 refuse(node) if tape?(node.value) && !result.program? && !growing_text
                 mutation(node)
               end
             end
             result
           when UninitializedVar
             origin = new_origin(:local)
             if variable = node.var.as?(Var)
               env[variable.name] = origin
             end
             origin
           when TypeDeclaration
             return Origin::Program if node.var.is_a?(ClassVar) || node.var.is_a?(Path)
             if exp = node.value
               result = value(exp, env)
               env[node.var.as(Var).name] = result if node.var.is_a?(Var)
               result
             else
               Origin::Program
             end
           when Call
             call(node, env)
           when If
             value(node.cond, env)
             left, right = env.dup, env.dup
             a, b = value(node.then, left), value(node.else, right)
             # A local assigned in one branch only is nil after the other:
             # that branch adds no storage to it.
             (left.writes | right.writes).each do |name|
               env[name] = join(left[name]? || Origin::Scalar,
                 right[name]? || Origin::Scalar)
             end
             join(a, b)
           when While
             loop do
               previous = env.dup
               value(node.cond, env)
               value(node.body, env)
               previous.each do |name, origin|
                 env[name] = join(origin, env[name]? || Origin::Unknown)
               end
               break if env == previous
             end
             Origin::Program
           when Return
             result = node.exp.try { |exp| value(exp, env) } || Origin::Program
             @returned = @returned.try { |old| join(old, result) } || result
             result
           when Cast
             value(node.obj, env)
           when Primitive
             node.name == "allocate" ? active_origin : Origin::Unknown
           when ProcLiteral
             # A `defer` lowers to a proc that runs in this frame on panic:
             # its body sees these locals, not unknown ones.
             if node.def.iyi_defer?
               value(node.def.body, env)
             else
               previous = @program_context
               @program_context = false
               reach(node.def, Array(Origin).new, Origin::Unknown, nil)
               @program_context = previous
             end
             Origin::Program
           when Yield
             args = node.exps.map { |exp| value(exp, env) }
             if binding = @binding
               block, outer = binding.block, binding.env
               saved_program, saved_self = @program_context, @self_safe
               saved_binding, saved_tape = @binding, @self_tape
               saved_type = @self_type
               @binding, @self_tape = binding.parent, binding.tape
               @self_type = binding.type
               @program_context, @self_safe = binding.program, binding.origin
               block.args.each_with_index { |arg, i| outer[arg.name] = args[i]? || Origin::Unknown }
               result = value(block.body, outer)
               @program_context, @self_safe = saved_program, saved_self
               @binding, @self_tape = saved_binding, saved_tape
               @self_type = saved_type
               result
             else
               Origin::Unknown
             end
           when ClassDef, ModuleDef
             # Type bodies contain executable module initialization too.
             # Only method and macro declarations are deferred code.
             value(node.body, Env.new)
           when Def, FunDef, Macro
             Origin::Program
           else
             node.accept Children.new(self, env, node)
             Origin::Unknown
           end
    tape?(node) ? safe : Origin::Scalar
  end

  private def call(node : Call, env : Env) : Origin
    if expanded = node.expanded
      return value(expanded, env)
    end
    receiver = (obj = node.obj) ? value(obj, env) : @self_safe
    args = node.args.map { |arg| value(arg, env) }
    node.named_args.try &.each { |arg| value(arg.value, env) }
    node.block_arg.try { |arg| value(arg, env) }
    receiver_type = node.obj.try(&.type?)
    if receiver_type.is_a?(GenericClassInstanceType) &&
       receiver_type.generic_type == @program.static_array
      if node.name == "[]=" || node.name == "unsafe_put"
        stored = args.last
        refuse(node) if receiver.program? && !stored.program?
        unless shared?(receiver)
          receiver.element = receiver.element.try do |old|
            join(old, stored)
          end || stored
        end
        return stored
      elsif node.name == "[]" || node.name == "unsafe_fetch"
        return receiver.element || viewed(receiver)
      end
    end
    targets = @graph.targets(node)
    return Origin::Unknown unless targets
    result : Origin? = nil
    targets.each do |target|
      runtime = TapeRules.runtime?(@program, target.location)
      if runtime && node.name == "__ris_program_init"
        node.raise "program initializer is private; use .copy_to(Program.tape)" unless node.program_initializer?
        if block = node.block
          saved = @program_context
          @program_context = true
          result = value(block.body, env)
          @program_context = saved
        end
      elsif runtime && TapeScopeChecker.result?(node.name)
        result = args[1]? || Origin::Unknown
      elsif runtime && node.name == "copy_to"
        # Only a copy onto the program's tape writes program storage.
        destination = node.args.first?.try { |a| a.type?.try { |t| @graph.type_name(t) } } || ""
        mutation(node) if destination.includes?("Program::TapeOwner")
        result = destination == "Program::TapeOwner" ? Origin::Program : Origin::Unknown
      elsif runtime && ((@graph.type_name(target.owner) == "Program::TapeOwner" && node.name == "run") ||
            (@graph.type_name(target.owner) == "RisRegion.class" &&
            (node.name.starts_with?("program_") || node.name == "release_program")))
        unless TapeRules.runtime?(@program, node.location) ||
               TapeRules.std?(node.location)
          node.raise "Program.tape.run is private; use .copy_to(Program.tape)"
        end
        result = Origin::Program
      elsif runtime
        threaded = @graph.threaded?(target)
        @has_threads = true if threaded
        if @program_context && @graph.suspends?(node)
          node.raise "program tape initializers cannot suspend; initialize before spawning fibers"
        end
        tape_receiver = node.obj.try { |obj| tape?(obj) } ||
                        TapeChecker.tape?(@program, target.owner)
        writes = WRITES.includes?(node.name) || node.name.starts_with?("append_")
        if tape_receiver && {"push", "<<", "[]=", "__loop_store", "unchecked_store", "leaf", "open", "put"}.includes?(node.name)
          if stored = args.last?
            unless shared?(receiver)
              receiver.element = receiver.element.try { |old| join(old, stored) } || stored
            end
          end
        end
        if tape_receiver && !local_growth?(node, target) &&
           program_target?(receiver, node, node.obj ? node.obj.try(&.type?) : @self_type) && writes
          node.args.each_with_index do |arg, i|
            copies_bytes = @graph.type_name(target.owner) == "String::Builder" ||
                           @graph.type_name(target.owner) == "RisTextGrowth" ||
                           (@graph.type_name(target.owner) == "Array(UInt8)" && node.name == "append")
            if target.owner.is_a?(GenericClassInstanceType) &&
               target.owner.as(GenericClassInstanceType).generic_type.name == "Array"
              copies_bytes ||= @graph.type_name(target.owner) == "Array(String)" ||
                               @graph.type_name(target.owner).starts_with?("Array(Array(")
            end
            if target.owner.is_a?(GenericClassInstanceType) &&
               target.owner.as(GenericClassInstanceType).generic_type.name == "Hash"
              copies_bytes ||= @graph.type_name(arg.type) == "String" ||
                               @graph.type_name(arg.type).starts_with?("Array(")
            end
            refuse(arg) if tape?(arg) && !args[i].program? && !copies_bytes
          end
          mutation(node)
        end
        yielded : Origin? = nil
        if block = node.block
          outer = env.dup
          block.args.each do |arg|
            outer[arg.name] = YIELDS_VIEWS.includes?(node.name) ? (receiver.element || viewed(receiver)) : active_origin
          end
          saved = @program_context
          @program_context = false if node.name == "tape"
          loop do
            before = env.dup
            yielded = value(block.body, outer)
            env.each do |name, origin|
              next if block.args.any? { |arg| arg.name == name }
              merged = join(origin, outer[name]? || Origin::Unknown)
              env[name] = outer[name] = merged
            end
            break if env == before
          end
          @program_context = saved
        end
        # A runtime constructor that takes the program owner (`on_program`,
        # or `owner: Program.tape`) builds its object there.
        program_owned = (node.name == "on_program" &&
                        target.owner.is_a?(MetaclassType)) ||
                        node.args.each_with_index.any? do |arg, i|
                          target.args[i]?.try(&.name) == "owner" &&
                            arg.type?.try { |t| @graph.type_name(t) } == "Program::TapeOwner"
                        end
        origin = if node.name == "view" && @graph.type_name(target.owner) == "String.class"
                   Origin::Program
                 elsif program_owned
                   Origin::Program
                 elsif node.name == "__ris_text_reset" && @graph.type_name(target.owner) == "RisTextGrowth"
                   input = args.first? || Origin::Unknown
                   # A lazy slot can still return its original input.
                   # Once reserved, reset copies into its captured owner.
                   TapeChecker.possible_string?(node.type?) ?
                     join(viewed(receiver), input) : input
                 elsif local_growth?(node, target) && node.name == "append"
                   active_origin
                 elsif node.name == "append" && @graph.type_name(target.owner) == "RisTextGrowth"
                   viewed(receiver)
                 elsif READ_VIEWS.includes?(node.name) && tape_receiver
                   receiver.element || viewed(receiver)
                 elsif {"<<", "concat"}.includes?(node.name) && tape_receiver
                   receiver
                 else
                   made = active_origin
                   if tape_receiver
                     made.element = receiver.element
                   elsif node.name == "new"
                     made.element = yielded
                   end
                   made
                 end
        result = result.try { |old| join(old, origin) } || origin
      else
        binding = node.block.try { |block| Binding.new(block, env, @program_context, @self_safe, @binding, @self_tape, @self_type) }
        reached = reach(target, args, receiver, binding)
        result = result.try { |old| join(old, reached) } || reached
      end
    end
    tape?(node) ? (result || Origin::Unknown) : Origin::Scalar
  end

  private def reach(target : Def, args : Array(Origin), receiver : Origin,
                    binding : Binding?) : Origin
    if @graph.opaque?(target)
      # A constant's initializer runs on the program tape: what an artifact's
      # def makes there is program storage, and with program inputs alone it
      # can view nothing else (`LANDER = UdpSocket.bind(...)` from std/udp's
      # artifact; its source walk found the same).
      if @program_context && !binding &&
         ([receiver] + args).all? { |origin| origin.program? }
        return new_origin(:program)
      end
      return Origin::Unknown
    end
    unless @program_context
      inputs = [receiver] + args
      # Library code names no program root of a .ri file: it reaches one
      # only through an input that is surely program storage.
      unless user?(target)
        if inputs.none? { |origin| contains_program?(origin, definite: true) } &&
           !touches_program?(target) &&
           (!binding || binding.env.values.none? do |origin|
             contains_program?(origin, definite: true)
           end)
          return new_origin(:local)
        end
      end
      if inputs.none? { |origin| contains_program?(origin) } &&
         !touches_program?(target) &&
         (!binding || binding.env.values.none? { |origin| contains_program?(origin) })
        if binding
          placeholders = binding.block.args.map { new_origin(:local) }
          saved_self, saved_tape = @self_safe, @self_tape
          saved_binding, saved_program = @binding, @program_context
          saved_type = @self_type
          @self_safe, @self_tape = binding.origin, binding.tape
          @self_type = binding.type
          @binding, @program_context = binding.parent, binding.program
          placeholders.each_with_index do |origin, i|
            binding.env[binding.block.args[i].name] = origin
          end
          yielded = value(binding.block.body, binding.env)
          @self_safe, @self_tape = saved_self, saved_tape
          @self_type = saved_type
          @binding, @program_context = saved_binding, saved_program
          if !contains_program?(yielded) &&
             binding.env.values.none? { |origin| contains_program?(origin) } &&
             (inputs + placeholders).none? { |origin| contains_program?(origin) }
            return new_origin(:local)
          end
        else
          return new_origin(:local)
        end
      end
    end
    # Reuse completed library checks only for isolated inputs. No input
    # may carry program storage (including immutable program strings),
    # and no callback can supply a different lexical environment.
    isolated = !@program_context && !binding && !user?(target) &&
      ([receiver] + args).none? do |origin|
        contains_program?(origin, definite: true)
      end
    if isolated && (kind = @isolated[target.object_id]?)
      return kind == :scalar ? Origin::Scalar : new_origin(kind)
    end
    # With no block, a walk reads only the callee, the context and its
    # inputs' structure: kinds, fields, elements and which of them are one
    # origin (`signature`). A later call whose inputs have the same
    # structure would make the same stores and find the same refusals,
    # raised on the first walk. Reuse requires unchanged inputs, so no
    # store is lost. Shared origins and fresh empty results need only a
    # kind; structured results replay their graph with links to this
    # call's inputs.
    inputs = [receiver] + args
    key = {target.object_id, binding ? "" : signature(inputs), @program_context}
    if !binding
      if kind = @settled[key]?
        return reused(kind)
      end
      if saved = @settled_values[key]?
        return replay(saved, inputs)
      end
    end
    return Origin::Unknown unless @active.add?(target.object_id)
    walked = binding ? nil : input_shape(inputs)
    singletons = singleton_state
    previous_self, previous_return, previous_binding = @self_safe, @returned, @binding
    previous_tape = @self_tape
    previous_type = @self_type
    @self_type = target.owner?
    @self_tape = target.owner?.try { |owner| TapeChecker.tape?(@program, owner) } || false
    @self_safe, @returned, @binding = receiver, nil, binding
    env = Env.new
    env["self"] = receiver
    target.args.each_with_index { |arg, i| env[arg.name] = args[i]? || Origin::Unknown }
    result = value(target.body, env)
    if returned = @returned
      result = join(result, returned)
    end
    @self_safe, @returned, @binding = previous_self, previous_return, previous_binding
    @self_tape = previous_tape
    @self_type = previous_type
    @active.delete(target.object_id)
    # A result or an input acquiring a program alias makes this call
    # context-sensitive. Unknown results are not reusable either. Global
    # mutations and thread use otherwise remain recorded from this check.
    if isolated && walked.try(&.unchanged?)
      if !target.type?.try { |type| TapeChecker.tape_in(@program, type) } &&
         result.kind == :scalar
        @isolated[target.object_id] = :scalar
      elsif fresh?(result, walked.not_nil!)
        # Reuse a fresh, empty request result: it cannot depend on the
        # caller's tape state. The inputs held no program storage and are
        # unchanged, no block or program context was seen, and the result
        # is no input nor reached from one. Had the callee kept it in a
        # program root, that store was refused on this walk. A later call
        # makes another such value; refusals were raised once.
        @isolated[target.object_id] = result.kind
      end
    end
    if walked && walked.unchanged?
      if shared?(result)
        @settled[key] = result.kind
      elsif fresh?(result, walked)
        @settled[key] = result.kind == :request ? :fresh_request : :fresh_local
      else
        @settled_values[key] = save_result(inputs, result)
      end
    elsif walked && singletons == singleton_state
      # The walk stored into its inputs. Callers walk again with fresh
      # origins of the same structure: record the stores and replay them,
      # as the walk would make them again.
      @settled_values[key] = save_effects(walked.origins, result)
    end
    result
  end

  private def number_origins(origin : Origin, origins : Array(Origin),
                             numbers : Hash(UInt64, Int32)) : Int32
    if number = numbers[origin.object_id]?
      return number
    end
    number = origins.size
    numbers[origin.object_id] = number
    origins << origin
    origin.sorted_fields.each do |name|
      number_origins(origin.fields[name], origins, numbers)
    end
    origin.element.try { |child| number_origins(child, origins, numbers) }
    number
  end

  private def save_result(inputs : Array(Origin), result : Origin) : SavedResult
    origins = [] of Origin
    numbers = {} of UInt64 => Int32
    inputs.each { |origin| number_origins(origin, origins, numbers) }
    count = origins.size
    answer = number_origins(result, origins, numbers)
    nodes = origins.map do |origin|
      SavedOrigin.new(origin.kind,
        origin.fields.transform_values { |child| numbers[child.object_id] },
        origin.element.try { |child| numbers[child.object_id] }, shared?(origin))
    end
    SavedResult.new(count, nodes, answer)
  end

  private def replay(saved : SavedResult, inputs : Array(Origin)) : Origin
    origins = [] of Origin
    numbers = {} of UInt64 => Int32
    inputs.each { |origin| number_origins(origin, origins, numbers) }
    saved.nodes.skip(saved.inputs).each do |node|
      origins << (node.shared ? reused(node.kind) : new_origin(node.kind))
    end
    saved.nodes.each_with_index do |node, i|
      next if (i < saved.inputs && !saved.effects) || node.shared
      origin = origins[i]
      next if shared?(origin)
      node.fields.each { |name, child| origin.put_field(name, origins[child]) }
      origin.element = node.element.try { |child| origins[child] }
    end
    origins[saved.result]
  end

  private def number_inputs(inputs : Array(Origin)) : Array(Origin)
    origins = [] of Origin
    numbers = {} of UInt64 => Int32
    inputs.each { |origin| number_origins(origin, origins, numbers) }
    origins
  end

  # The shared origins' links: a walk that changed them is not replayed.
  private def singleton_state
    {Origin::Unknown, Origin::Scalar, Origin::Program}.map do |origin|
      {origin.fields.size, origin.element.try(&.object_id)}
    end
  end

  # The inputs' origins as numbered before the walk, each with its links
  # after it, and the origins the walk made that they or the result reach.
  private def save_effects(before : Array(Origin), result : Origin) : SavedResult
    origins = before.dup
    numbers = {} of UInt64 => Int32
    before.each_with_index { |origin, i| numbers[origin.object_id] = i }
    answer = number_origins(result, origins, numbers)
    before.each do |origin|
      origin.sorted_fields.each do |name|
        number_origins(origin.fields[name], origins, numbers)
      end
      origin.element.try { |child| number_origins(child, origins, numbers) }
    end
    nodes = origins.map do |origin|
      SavedOrigin.new(origin.kind,
        origin.fields.transform_values { |child| numbers[child.object_id] },
        origin.element.try { |child| numbers[child.object_id] }, shared?(origin))
    end
    SavedResult.new(before.size, nodes, answer, effects: true)
  end

  private def shared?(origin : Origin) : Bool
    origin.same?(Origin::Unknown) || origin.same?(Origin::Scalar) ||
      origin.same?(Origin::Program)
  end

  private def reused(kind : Symbol) : Origin
    case kind
    when :unknown       then Origin::Unknown
    when :scalar        then Origin::Scalar
    when :program       then Origin::Program
    when :fresh_request then new_origin(:request)
    else                     new_origin(:local)
    end
  end

  # The inputs' structure with identities numbered in the order met, the
  # shared origins by name: equal for inputs a walk cannot tell apart.
  private def signature(inputs : Array(Origin)) : String
    if @signature_epoch != @origin_epoch.version
      @signatures.clear
      @signature_epoch = @origin_epoch.version
    end
    # Retain input identities as the key. Aliases stay distinct, and the
    # epoch invalidates every transitive shape after a field/element write.
    @signatures.fetch(inputs) do
      seen = {} of UInt64 => Int32
      @signatures[inputs] = String.build do |io|
        inputs.each { |origin| sign(origin, seen, io); io << ';' }
      end
    end
  end

  private def sign(origin : Origin, seen, io) : Nil
    if shared?(origin)
      io << origin.kind
      return if origin.fields.empty? && origin.element.nil?
    end
    if number = seen[origin.object_id]?
      io << '#' << number
      return
    end
    seen[origin.object_id] = seen.size
    io << origin.kind << '{'
    origin.sorted_fields.each do |name|
      io << name << ':'
      sign(origin.fields[name], seen, io)
      io << ','
    end
    if element = origin.element
      io << '['
      sign(element, seen, io)
      io << ']'
    end
    io << '}'
  end

  # Whether *result* is a new, empty request value: not one of the origins
  # *shape* (the inputs and all they reach) records.
  private def fresh?(result : Origin, shape) : Bool
    result.request? && result.fields.empty? && result.element.nil? &&
      !shape.has_key?(result.object_id)
  end

  # A reused scalar check must not lose input aliases or field stores.
  # Record identities, not just kinds: two request holders can later be
  # given different program aliases by their caller. Each origin counts
  # its own link changes: the inputs and all they reach are unchanged
  # when none of the origins reached before the walk changed a link.
  class Shape
    getter origins : Array(Origin)
    @versions : Array(UInt64)
    @ids : Set(UInt64)? = nil

    def initialize(@origins)
      @versions = @origins.map(&.version)
    end

    def unchanged? : Bool
      @origins.each_with_index.all? { |(origin, i)| origin.version == @versions[i] }
    end

    def has_key?(id : UInt64) : Bool
      (@ids ||= @origins.map(&.object_id).to_set).includes?(id)
    end
  end

  # The inputs' origins in signature order, to record what a walk stores
  # into them (`save_effects`).
  private def input_shape(inputs : Array(Origin)) : Shape
    Shape.new(number_inputs(inputs))
  end

  @contains_epoch = 0_u64
  @contains_program = Hash(Tuple(Origin, Bool), Bool).new

  private def contains_program?(origin : Origin, definite = false) : Bool
    if @contains_epoch != @origin_epoch.version
      @contains_program.clear
      @contains_epoch = @origin_epoch.version
    end
    @contains_program.fetch({origin, definite}) do
      @contains_program[{origin, definite}] = contains_program?(origin, Set(UInt64).new, definite)
    end
  end

  private def contains_program?(origin : Origin, seen : Set(UInt64),
                                definite : Bool) : Bool
    return false unless seen.add?(origin.object_id)
    return true if origin.kind == :program
    return true if origin.kind == :unknown && !definite
    origin.fields.any? { |_, field| contains_program?(field, seen, definite) } ||
      origin.element.try { |element| contains_program?(element, seen, definite) } ||
      false
  end

  # Whether a write at *node* may land in program storage. In a .ri file
  # an unknown origin may be an alias of a root; library code holds one
  # only when handed it, so there it must be program storage itself: a
  # request value that merely refers to program data is no such target.
  #
  # An unknown value of a type no program root can reach, by any path of
  # fields and elements, is no alias of one either.
  private def program_target?(origin : Origin, node : ASTNode, type : Type?) : Bool
    return false if origin.request?
    file = node.location.try(&.original_filename)
    if file && file.ends_with?(".ri") && !TapePointerCheckerLibrary.library?(node.location)
      return true if origin.kind == :program || !type
      return root_type?(type)
    end
    origin.kind == :program
  end

  private def root_type?(type : Type) : Bool
    type = type.remove_typedef
    case type
    when UnionType
      type.union_types.any? { |member| root_type?(member) }
    when VirtualType
      root_types.includes?(type.base_type) ||
        type.base_type.all_subclasses.any? { |sub| root_types.includes?(sub) }
    else
      root_types.includes?(type)
    end
  end

  private def root_types : Set(Type)
    @root_types ||= begin
      seen = Set(Type).new
      @program.const_initializers.each do |init|
        init.value.type?.try { |type| reach_type(type, seen) }
      end
      class_var_types(@program, Set(Type).new, seen)
      seen
    end
  end

  private def class_var_types(container : Type, visited : Set(Type),
                              seen : Set(Type)) : Nil
    return unless visited.add?(container)
    if container.is_a?(ClassVarContainer)
      container.class_vars?.try &.each_value do |var|
        var.type?.try { |type| reach_type(type, seen) }
      end
    end
    container.types?.try &.each_value do |type|
      class_var_types(type, visited, seen)
    end
  end

  private def reach_type(type : Type, seen : Set(Type)) : Nil
    type = type.remove_typedef
    case type
    when UnionType
      type.union_types.each { |member| reach_type(member, seen) }
      return
    when VirtualType
      reach_type(type.base_type, seen)
      type.base_type.all_subclasses.each { |sub| reach_type(sub, seen) }
      return
    end
    return unless seen.add?(type)
    case type
    when TupleInstanceType
      type.tuple_types.each { |member| reach_type(member, seen) }
    when NamedTupleInstanceType
      type.entries.each { |entry| reach_type(entry.type, seen) }
    when PointerInstanceType
      reach_type(type.element_type, seen)
    when GenericClassInstanceType
      type.type_vars.each_value do |var|
        var.type?.try { |t| reach_type(t, seen) } if var.is_a?(Var)
      end
    end
    if type.is_a?(InstanceVarContainer)
      type.all_instance_vars.each do |name, ivar|
        # A growing field's slot is reached only through that field's
        # own appends, which are checked on its object.
        next if name.starts_with?("@__ris_text_")
        ivar.type?.try { |t| reach_type(t, seen) }
      end
    end
  end

  private def user?(target : Def) : Bool
    file = target.location.try(&.original_filename)
    !!file && file.ends_with?(".ri") && !TapePointerCheckerLibrary.library?(target.location)
  end

  private def touches_program?(target : Def) : Bool
    @globals.fetch(target.object_id) do
      finder = GlobalUse.new(@program, @graph)
      target.body.accept(finder)
      @globals[target.object_id] = finder.found
    end
  end

  # A method with only isolated request inputs and no path to a program
  # root cannot affect program storage. Its result is isolated too. This
  # keeps the analysis proportional to code that can actually share state.
  class GlobalUse < Visitor
    getter found = false
    @seen = Set(UInt64).new

    def initialize(@program : Program, @graph : TapeCallGraph)
    end

    def visit(node : ClassVar)
      @found = true if node.type?.try do |type|
                         TapeChecker.tape_in(@program, type)
                       end
      false
    end

    # A type name such as `Str` is no storage; only a constant is.
    def visit(node : Path)
      @found = true if node.target_const &&
                       node.type?.try do |type|
                         TapeChecker.tape_in(@program, type)
                       end
      false
    end

    def visit(node : Call)
      return false if @found
      if expanded = node.expanded
        expanded.accept self
        return false
      end
      threaded = @graph.targets(node).try &.any? do |target|
        @graph.threaded?(target)
      end
      owner_api = @graph.targets(node).try &.any? do |target|
        @graph.type_name(target.owner) == "Program::TapeOwner"
      end
      if threaded || owner_api || node.name == "copy_to" ||
         node.name == "__ris_program_init" || node.name == "release_program" ||
         node.name.starts_with?("program_")
        @found = true
      end
      @graph.targets(node).try &.each do |target|
        break if @found
        next if @graph.opaque?(target)
        target.body.accept(self) if @seen.add?(target.object_id)
      end
      true
    end

    def visit(node : ProcLiteral)
      unless @graph.opaque?(node.def)
        node.def.body.accept(self) if @seen.add?(node.def.object_id)
      end
      false
    end

    def visit(node : Def)
      false
    end

    def visit(node : ASTNode)
      !@found
    end
  end

  # No program storage means no program-store question. Avoid interpreting
  # parsers and other large call graphs when all their data is request-owned.
  class ProgramUse < Visitor
    getter found = false
    @seen = Set(UInt64).new

    def initialize(@program : Program, @graph : TapeCallGraph)
    end

    # A class variable declared with a nil initializer (`@@r : R? = nil`)
    # is no initializer root, yet a later store makes it one.
    def visit(node : ClassVar)
      @found = true if node.type?.try do |type|
                         TapeChecker.tape_in(@program, type)
                       end
      false
    end

    def visit(node : Call)
      return false if @found
      if expanded = node.expanded
        expanded.accept self
        return false
      end
      if node.name == "copy_to" ||
         (node.name == "__ris_program_init" && !node.program_initializer?) ||
         @graph.targets(node).try(&.any? { |target| @graph.type_name(target.owner) == "Program::TapeOwner" })
        @found = true
      end
      @graph.targets(node).try &.each do |target|
        break if @found
        next if @graph.opaque?(target)
        target.body.accept(self) if @seen.add?(target.object_id)
      end
      true
    end

    def visit(node : ProcLiteral)
      unless @graph.opaque?(node.def)
        node.def.body.accept(self) if @seen.add?(node.def.object_id)
      end
      false
    end

    def visit(node : Def)
      false
    end

    def visit(node : ASTNode)
      !@found
    end
  end

  class Children < Visitor
    def initialize(@checker : TapeProgramChecker, @env : Env, @root : ASTNode)
    end

    def visit(node : ASTNode)
      return true if node.same?(@root)
      @checker.value(node, @env)
      false
    end
  end
end
