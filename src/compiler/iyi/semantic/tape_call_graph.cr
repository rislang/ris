require "json"

# One specialized graph for tape analyses. Runtime and untravelled artifact
# bodies remain opaque; all dispatch alternatives and lexical callbacks use
# the same collection policy. Effects only grow during the fixed point.
class Iyi::TapeCallGraph
  # One entry for self followed by each argument. Unknown targets use the
  # top of this lattice; foreign calls borrow and retain nothing by default.
  class Contract
    SHRINK     = 1
    RETAIN     = 2
    RESULT     = 4
    SUSPEND    = 8
    # The input is stored in the receiver, whose lifetime bounds the borrow.
    STORE_SELF = 16
    GROW       = 32
    ALL        = SHRINK | RETAIN | RESULT | SUSPEND | STORE_SELF | GROW
    getter parameters : Array(Int32)
    getter allocation : Bool
    getter suspension : Bool

    alias Paths = Hash(Int32, Array(Array(String)))
    getter shrinks : Paths
    getter grows : Paths
    # The fields of a parameter the result views ([] for the whole one).
    getter results : Paths
    alias Store = Tuple(Int32, Array(String), Int32, Array(String))
    getter stores : Array(Store)

    def initialize(@parameters, @allocation = false, @suspension = false,
                   @shrinks = Paths.new, @grows = Paths.new,
                   @stores = [] of Store, @results = Paths.new)
    end

    def self.decode(text : String) : Contract
      parts = text.split(';')
      raise ArgumentError.new("invalid tape call contract") unless ((parts.size == 4 && parts[0] == "3") ||
        (parts.size == 6 && parts[0] == "4") ||
        (parts.size == 7 && parts[0] == "5") ||
        (parts.size == 8 && parts[0] == "6")) && {"0", "1"}.includes?(parts[1]) && {"0", "1"}.includes?(parts[2])
      flags = parts[3].split(',').map(&.to_i)
      raise ArgumentError.new("invalid tape parameter effects") unless flags.all? { |f| f >= 0 && f <= ALL }
      shrinks = parts.size >= 6 ? Paths.from_json(parts[4]) : Paths.new
      grows = parts.size >= 6 ? Paths.from_json(parts[5]) : Paths.new
      results = parts.size == 8 ? Paths.from_json(parts[7]) : Paths.new
      [shrinks, grows, results].each do |paths|
        unless paths.all? { |i, p| i >= 0 && i < flags.size && !p.empty? }
          raise ArgumentError.new("invalid tape field effects")
        end
      end
      stores = parts.size >= 7 ? Array(Store).from_json(parts[6]) : [] of Store
      unless stores.all? { |s| s[0] >= 0 && s[0] < flags.size && s[2] >= 0 && s[2] < flags.size }
        raise ArgumentError.new("invalid tape store effects")
      end
      new(flags, parts[1] == "1", parts[2] == "1", shrinks, grows, stores, results)
    rescue ex : JSON::ParseException | TypeCastError
      raise ArgumentError.new("invalid tape field effects")
    end

    def encode : String
      unless results.empty?
        return "6;#{allocation ? 1 : 0};#{suspension ? 1 : 0};" +
               "#{parameters.join(',')};#{shrinks.to_json};#{grows.to_json};" +
               "#{stores.to_json};#{results.to_json}"
      end
      unless stores.empty?
        return "5;#{allocation ? 1 : 0};#{suspension ? 1 : 0};" +
               "#{parameters.join(',')};#{shrinks.to_json};#{grows.to_json};#{stores.to_json}"
      end
      # Whole-parameter effects retain the existing wire representation.
      # Only a proper field path needs the extended contract.
      if [shrinks, grows].all? do |effects|
           effects.values.all? { |paths| paths.all?(&.empty?) }
         end
        return "3;#{allocation ? 1 : 0};#{suspension ? 1 : 0};" +
               parameters.join(',')
      end
      "4;#{allocation ? 1 : 0};#{suspension ? 1 : 0};" +
        "#{parameters.join(',')};#{shrinks.to_json};#{grows.to_json}"
    end

    def join(other : Contract) : Contract
      count = Math.max(parameters.size, other.parameters.size)
      flags = Array(Int32).new(count) do |i|
        (parameters[i]? || ALL) | (other.parameters[i]? || ALL)
      end
      Contract.new(flags, allocation || other.allocation,
        suspension || other.suspension,
        join_paths(other, SHRINK, shrinks, other.shrinks),
        join_paths(other, GROW, grows, other.grows),
        (stores + other.stores).uniq,
        join_paths(other, RESULT, results, other.results))
    end

    private def join_paths(other, bit, left, right) : Paths
      result = Paths.new
      Math.max(parameters.size, other.parameters.size).times do |i|
        a = (parameters[i]? || ALL) & bit != 0
        b = (other.parameters[i]? || ALL) & bit != 0
        next if (a && !left.has_key?(i)) || (b && !right.has_key?(i))
        paths = (left[i]? || [] of Array(String)) +
                (right[i]? || [] of Array(String))
        result[i] = paths.uniq unless paths.empty?
      end
      result
    end
  end

  def proc_call?(target : Def) : Bool
    body = target.body
    body.is_a?(Primitive) && body.name == "proc_call"
  end

  @contracts = Hash(UInt64, Tuple(String, Contract)).new

  def contract(target : Def) : Contract?
    if text = target.ris_call_contract
      if saved = @contracts[target.object_id]?
        return saved[1] if saved[0] == text
      end
      result = Contract.decode(text)
      unless result.parameters.size == target.args.size + 1
        target.raise "invalid tape contract; rebuild the module with --emit-rimod"
      end
      @contracts[target.object_id] = {text, result}
      result
    elsif target.is_a?(External)
      Contract.new(Array(Int32).new(target.args.size + 1, 0))
    elsif proc_call?(target)
      # Captures are checked where a proc is formed. The proc handle
      # itself cannot be shrunk or retained as a borrowed tape argument.
      Contract.new([0] + Array(Int32).new(target.args.size, Contract::ALL), true, true)
    else
      nil
    end
  rescue ArgumentError
    target.raise "invalid tape contract; rebuild the module with --emit-rimod"
  end

  class Effect
    # Fresh growing result, not general allocation or suspension.
    property allocating = false
    property allocation = false
    property suspension = false
    property cyclic = false
    property shrink : TapeShrinkChecker::Summary?
  end

  @type_names = Hash(Type, String).new

  def type_name(type : Type) : String
    @type_names[type] ||= type.to_s
  end

  getter program : Program
  getter defs = Hash(UInt64, Def).new
  getter effects = Hash(UInt64, Effect).new
  @edges = Hash(UInt64, Set(UInt64)).new
  @targets = Hash(UInt64, Array(Def)?).new
  @reachable = Hash(UInt64, Set(UInt64)).new

  @building_effects = true

  def initialize(@program, node : ASTNode)
    node.accept Graph.new(self, nil)
    @program.const_initializers.each { |i| i.value.accept Graph.new(self, nil) }
    @program.class_var_initializers.each { |i| i.node.accept Graph.new(self, nil) }
    solve_effects(node)
    # Runtime callees are opaque bodies but can still execute a lexical
    # callback. Keep their outgoing callback edges in cycle reachability.
    # Components answer most reach queries in linear time; a full closure
    # per def was quadratic in the program's size.
    find_components
    @edges.each_key do |id|
      @effects[id]?.try { |effect| effect.cyclic = cyclic_id?(id) }
    end
    # A runtime def is opaque to the checks, but whether it answers a
    # growing value it made (`split`'s Array) is read from its body as a
    # user def's is: else a round could keep that value past its end.
    answering = @defs.values
    @effect_defs.each_value do |target|
      answering << target if opaque?(target) && growing_type?(target.type?)
    end
    loop do
      changed = false
      answering.each do |target|
        effect = @effects[target.object_id]
        next if effect.allocating
        summary = Result.new(self)
        fresh = summary.value(target.body)
        if (fresh || summary.returns) && !effect.allocating
          effect.allocating = true
          changed = true
        end
      end
      break unless changed
    end
    @building_effects = false
  end

  # Runtime bodies are opaque to safety proofs, but their known allocation
  # primitives and scheduling APIs still contribute effects. Discover them
  # once, without adding them to the user defs checked by consumers.
  @effect_defs = Hash(UInt64, Def).new

  private def solve_effects(root : ASTNode)
    root.accept Effects.new(self)
    @program.const_initializers.each { |i| i.value.accept Effects.new(self) }
    @program.class_var_initializers.each { |i| i.node.accept Effects.new(self) }
    # A def is scanned again only when a callee it read gains an effect.
    # The flags only ever turn on, so this reaches the full sweeps' fixed
    # point; full sweeps scanned every body about ten times.
    queued = @effect_defs.keys.to_set
    work = Deque(UInt64).new(@effect_defs.keys)
    @effect_seen = @effect_defs.size
    while id = work.shift?
      queued.delete(id)
      target = @effect_defs[id]
      effect = @effects[id]
      next if effect.allocation && effect.suspension
      scan = Effects.new(self)
      @effect_user = id
      target.body.accept scan
      @effect_user = nil
      changed = false
      if scan.allocation && !effect.allocation
        effect.allocation = true
        changed = true
      end
      if scan.suspension && !effect.suspension
        effect.suspension = true
        changed = true
      end
      # A def first met in this scan is scanned in turn.
      @effect_defs.each_key { |other| work << other if queued.add?(other) } if @effect_defs.size > @effect_seen
      @effect_seen = @effect_defs.size
      next unless changed
      @effect_users[id]?.try &.each { |user| work << user if queued.add?(user) }
    end
  end

  @effect_user : UInt64? = nil
  @effect_users = Hash(UInt64, Set(UInt64)).new
  @effect_seen = 0

  # The def being scanned reads *target*'s effect.
  def effect_read(target : Def)
    if user = @effect_user
      (@effect_users[target.object_id] ||= Set(UInt64).new) << user
    end
  end

  def effect_reach(target : Def)
    # During graph construction contracts and runtime seeds are fixed.
    # Seed each definition once; subsequent sweeps only propagate effects.
    return if @building_effects && @effect_defs.has_key?(target.object_id)
    # Once built, the flags below are set the same way on every visit.
    return if !@building_effects && @effect_reached.includes?(target.object_id)
    effect = @effects[target.object_id] ||= Effect.new
    effect.suspension ||= TapeRules.runtime?(@program, target.location) &&
                          (threaded?(target) ||
                           {"sleep", "spawn", "receive", "send"}.includes?(target.name))
    # A travelled body is scanned below: its contract joins every
    # instantiation the producer made, so it would mark them all.
    travelled = target.iyi_body_travelled?
    if !travelled && (checked = contract(target))
      effect.allocation ||= checked.allocation
      effect.allocating ||= checked.allocation && growing_type?(target.type?)
      effect.suspension ||= checked.suspension
    end
    @effect_reached << target.object_id unless @building_effects
    return if target.iyi_from_artifact? && !target.iyi_body_travelled?
    return if @effect_defs.has_key?(target.object_id)
    @effect_defs[target.object_id] = target
    target.body.accept Effects.new(self)
  end

  @effect_reached = Set(UInt64).new
  # Built effects are final: a node's scan answers the same each time.
  # Keyed by identity, which also keeps the node alive.
  @scans = Hash(ASTNode, Tuple(Bool, Bool)).new.compare_by_identity

  private def scan_effects(node : ASTNode) : Tuple(Bool, Bool)
    return scan_effects_uncached(node) if @building_effects
    @scans.fetch(node) { @scans[node] = scan_effects_uncached(node) }
  end

  private def scan_effects_uncached(node : ASTNode) : Tuple(Bool, Bool)
    scan = Effects.new(self)
    node.accept scan
    {scan.allocation, scan.suspension}
  end

  def allocates?(node : ASTNode) : Bool
    scan_effects(node)[0]
  end

  def suspends?(node : ASTNode) : Bool
    scan_effects(node)[1]
  end

  # Whether a round running *node* can get tape data back that `allocates?`
  # does not see: a `yield` or rescue here, or a proc call here or in a
  # callee (a callee's `yield` is this call's block, which is visited).
  def hands_back?(node : ASTNode) : Bool
    @hands_back.fetch(node) do
      scan = HandsBack.new(self)
      node.accept scan
      @hands_back[node] = scan.found
    end
  end

  @hands_back = Hash(ASTNode, Bool).new.compare_by_identity

  def calls_proc?(target : Def) : Bool
    @calls_proc.fetch(target.object_id) do
      return true if proc_call?(target)
      return false if target.iyi_from_artifact? && !target.iyi_body_travelled?
      # A cycle's way back adds nothing to what the walk already finds.
      @calls_proc[target.object_id] = false
      scan = HandsBack.new(self, callee: true)
      target.body.accept scan
      @calls_proc[target.object_id] = scan.found
    end
  end

  @calls_proc = Hash(UInt64, Bool).new

  class HandsBack < Visitor
    getter found = false

    def initialize(@graph : TapeCallGraph, @callee = false)
    end

    def visit(node : Yield | ExceptionHandler)
      @found ||= !@callee
      !@found
    end

    def visit(node : Call)
      return false if @found
      if expanded = node.expanded
        expanded.accept self
        return false
      end
      # As in Effects: the runtime's own proc dispatch is no user callback.
      unless TapeRules.runtime?(@graph.program, node.location)
        @graph.targets(node).try &.each do |target|
          @found ||= @graph.calls_proc?(target)
        end
      end
      !@found
    end

    def visit(node : Def)
      false
    end

    def visit(node : MacroIf | MacroFor | MacroExpression | MacroVerbatim)
      node.expanded.try &.accept(self)
      false
    end

    def visit(node : ASTNode)
      !@found
    end
  end

  def threaded?(target : Def) : Bool
    (target.name == "start" &&
      (target.owner.to_s.includes?("Thread") ||
        target.owner.to_s == "IyiWorkers.class")) ||
      target.name == "spawn_parallel"
  end

  # Whether a node holds a `return`, `break` or `next`.
  class Exits < Visitor
    getter found = false

    def self.any?(node : ASTNode) : Bool
      scan = new
      node.accept scan
      scan.found
    end

    def visit(node : Return | Break | Next)
      @found = true
      false
    end

    def visit(node : ASTNode)
      !@found
    end
  end

  class Effects < Visitor
    getter allocation = false
    getter suspension = false
    TAKES = {"tape_bytes", "growing_state", "text_state", "tape_resize", "take", "grow_onto",
             "tape_scope", "tape="}

    def initialize(@graph : TapeCallGraph)
    end

    def visit(node : Call)
      if expanded = node.expanded
        expanded.accept self
        return false
      end
      return false if node.type?.try(&.no_return?)
      return false if node.name == TapeScopeChecker::MARK ||
                      node.name == TapeScopeChecker::RESET ||
                      node.name == TapeScopeChecker::RESULT_AT
      if TapeScopeChecker.result?(node.name)
        # The wrapper allocates only compiler-managed result storage, but
        # an explicit return still evaluates its original expression here.
        node.args.each &.accept(self)
        return false
      end
      obj = node.obj
      return false if obj.is_a?(Path) &&
                      {"IyiHeap", "IyiMark"}.includes?(obj.names.last?)
      @allocation ||= obj.is_a?(Path) && obj.names.last? == "RisRegion" &&
                      TAKES.includes?(node.name)
      @graph.targets(node).try &.each do |target|
        @graph.effect_reach(target)
        @graph.effect_read(target)
        effect = @graph.effects[target.object_id]
        # Runtime proc dispatch is an implementation detail, not an
        # unknown user callback. Lexical callbacks are visited at the call.
        unless @graph.proc_call?(target) && TapeRules.runtime?(@graph.program, node.location)
          @allocation ||= effect.allocation
          @suspension ||= effect.suspension
        end
      end
      true
    end

    def visit(node : ProcLiteral)
      @graph.effect_reach(node.def)
      @graph.effect_read(node.def)
      effect = @graph.effects[node.def.object_id]
      @allocation ||= effect.allocation
      @suspension ||= effect.suspension
      false
    end

    def visit(node : Def)
      false
    end

    # A branch that ends in a raise never hands its storage on: what it
    # builds (the refusal's sentence) is not the def's allocation. Its
    # suspensions still count. A `return`, `break` or `next` in it may
    # hand a value on, so such a branch counts in full.
    def visit(node : If)
      node.cond.accept self
      {node.then, node.else}.each do |branch|
        if branch.type?.try(&.no_return?) && !Exits.any?(branch)
          saved = @allocation
          branch.accept self
          @allocation = saved
        else
          branch.accept self
        end
      end
      false
    end

    def visit(node : MacroIf | MacroFor | MacroExpression | MacroVerbatim)
      node.expanded.try &.accept(self)
      false
    end

    def visit(node : ASTNode)
      true
    end
  end

  # Cache even absent targets: every consumer sees the same opaque call.
  def targets(call : Call) : Array(Def)?
    @targets.fetch(call.object_id) do
      @targets[call.object_id] = call.target_defs
    end
  end

  def opaque?(target : Def) : Bool
    TapeRules.runtime?(@program, target.location) ||
      (target.iyi_from_artifact? && !target.iyi_body_travelled?)
  end

  def reach(target : Def)
    if opaque?(target)
      runtime_callbacks(target)
      return
    end
    return if @defs.has_key?(target.object_id)
    @defs[target.object_id] = target
    @effects[target.object_id] ||= Effect.new
    @edges[target.object_id] ||= Set(UInt64).new
    target.body.accept Graph.new(self, target)
  end

  @runtime_seen = Set(UInt64).new

  # A runtime def is not checked, but what it calls outside the runtime
  # is: `String.interpolate` calls a value's own `to_s` (SPEC 3.4).
  private def runtime_callbacks(target : Def)
    return if target.iyi_from_artifact? && !target.iyi_body_travelled?
    return unless @runtime_seen.add?(target.object_id)
    target.body.accept RuntimeCalls.new(self)
  end

  class RuntimeCalls < Visitor
    def initialize(@graph : TapeCallGraph)
    end

    def visit(node : Call)
      if expanded = node.expanded
        expanded.accept self
        return false
      end
      @graph.targets(node).try &.each { |t| @graph.reach(t) }
      true
    end

    def visit(node : Def)
      false
    end

    def visit(node : MacroIf | MacroFor | MacroExpression | MacroVerbatim)
      node.expanded.try &.accept(self)
      false
    end

    def visit(node : ASTNode)
      true
    end
  end

  def edge(owner : Def?, target : Def)
    if owner
      (@edges[owner.object_id] ||= Set(UInt64).new).add(target.object_id)
    end
    reach(target)
  end

  private def collect_reachable(from : UInt64, seen : Set(UInt64))
    return unless seen.add?(from)
    @edges[from]?.try &.each { |id| collect_reachable(id, seen) }
  end

  @component = Hash(UInt64, Int32).new
  @component_size = Hash(Int32, Int32).new

  # Tarjan's strongly connected components over the call edges.
  private def find_components
    index = Hash(UInt64, Int32).new
    low = Hash(UInt64, Int32).new
    stack = [] of UInt64
    on_stack = Set(UInt64).new
    counter = 0
    @edges.each_key do |root|
      next if index.has_key?(root)
      work = [{root, @edges[root]?.try(&.to_a) || [] of UInt64, 0}]
      index[root] = low[root] = counter
      counter += 1
      stack << root
      on_stack << root
      until work.empty?
        id, succ, i = work.last
        if i < succ.size
          work[-1] = {id, succ, i + 1}
          to = succ[i]
          if !index.has_key?(to)
            index[to] = low[to] = counter
            counter += 1
            stack << to
            on_stack << to
            work << {to, @edges[to]?.try(&.to_a) || [] of UInt64, 0}
          elsif on_stack.includes?(to)
            low[id] = Math.min(low[id], index[to])
          end
        else
          work.pop
          if parent = work.last?
            low[parent[0]] = Math.min(low[parent[0]], low[id])
          end
          if low[id] == index[id]
            component = @component_size.size
            size = 0
            loop do
              member = stack.pop
              on_stack.delete(member)
              @component[member] = component
              size += 1
              break if member == id
            end
            @component_size[component] = size
          end
        end
      end
    end
  end

  # Whether a path of one or more call edges leads from *id* back to it.
  private def cyclic_id?(id : UInt64) : Bool
    @component_size[@component[id]] > 1 || @edges[id]?.try(&.includes?(id)) == true
  end

  # Whether a path of one or more call edges leads from *from* to *to*.
  private def reachable_id?(from : UInt64, to : UInt64) : Bool
    return false unless @edges.has_key?(from)
    return cyclic_id?(from) if from == to
    return false unless @component.has_key?(to)
    return true if @component[from] == @component[to]
    # Different components: one way at most. An edge back settles it.
    return false if @edges[to]?.try(&.includes?(from))
    reached = @reachable[from] ||= begin
      seen = Set(UInt64).new
      @edges[from].each { |id| collect_reachable(id, seen) }
      seen
    end
    reached.includes?(to)
  end

  # Whether *target* is *owner* or can call back into it.
  def reaches?(target : Def, owner : Def) : Bool
    target.same?(owner) || reachable_id?(target.object_id, owner.object_id)
  end

  def in_cycle?(target : Def) : Bool
    @edges[target.object_id]?.try(&.any? { |id|
      id == target.object_id || reachable_id?(id, target.object_id)
    }) == true
  end

  def cycle?(owner : Def, call : Call) : Bool
    targets(call).try(&.any? do |target|
      target.same?(owner) || reachable_id?(target.object_id, owner.object_id)
    end) || false
  end

  # The defs a *call* in *owner* passes through to reach *owner* again,
  # shortest first, for the refusal to name: `a -> b -> owner`.
  def cycle_path(owner : Def, call : Call) : Array(Def)
    targets(call).try &.each do |target|
      return [owner] if target.same?(owner)
      previous = {target.object_id => 0_u64}
      queue = [target.object_id]
      until queue.empty?
        id = queue.shift
        if id == owner.object_id
          path = [] of Def
          while id != 0_u64
            @defs[id]?.try { |d| path.unshift(d) }
            id = previous[id]
          end
          return path
        end
        @edges[id]?.try &.each do |to|
          next if previous.has_key?(to)
          previous[to] = id
          queue << to
        end
      end
    end
    [] of Def
  end

  def growing?(node : ASTNode) : Bool
    growing_type?(node.type?)
  end

  @growing_types = Hash(Type, Bool).new

  private def growing_type?(type : Type?) : Bool
    return false unless type
    @growing_types.fetch(type) do
      @growing_types[type] = growing_type_uncached?(type)
    end
  end

  private def growing_type_uncached?(type : Type) : Bool
    type = type.remove_typedef
    return type.union_types.any? { |t| growing_type?(t) } if type.is_a?(UnionType)
    name = type_name(type)
    name == "String::Builder" || name.starts_with?("Array(") ||
      name.starts_with?("RisTree(") || TapeOwnerChecker.owner?(@program, type)
  end

  # Whether every def a *call* reaches makes and answers a growing value
  # of its own: not one it forwards from its receiver, arguments or block.
  def makes?(call : Call) : Bool
    found = targets(call)
    !!found && !found.empty? && found.all? do |target|
      @effects[target.object_id]?.try(&.allocating) == true
    end
  end

  def fresh?(node : ASTNode) : Bool
    return false unless growing?(node)
    if node.is_a?(Call)
      return fresh?(node.expanded.not_nil!) if node.expanded
      return true if {"new", "copy_to", "dup"}.includes?(node.name)
      allocated = targets(node).try(&.any? do |target|
        @effects[target.object_id]?.try(&.allocating) == true
      end) || false
      # A forwarding helper can return a fresh argument unchanged.
      allocated || node.obj.try { |obj| fresh?(obj) } == true ||
        node.args.any? { |arg| fresh?(arg) } ||
        node.block.try { |block| Result.new(self).value(block.body) } == true
    elsif node.is_a?(Cast)
      fresh?(node.obj)
    elsif node.is_a?(If) || node.is_a?(Expressions)
      Result.new(self).value(node)
    else
      false
    end
  end

  class Result
    getter returns = false
    @env = Hash(String, Bool).new

    def initialize(@checker : TapeCallGraph)
    end

    def value(node : ASTNode) : Bool
      case node
      when Expressions
        result = false
        node.expressions.each { |exp| result = value(exp) }
        result
      when Assign
        result = value(node.value)
        @env[node.target.as(Var).name] = result if node.target.is_a?(Var)
        result
      when TypeDeclaration
        result = node.value.try { |exp| value(exp) } || false
        @env[node.var.as(Var).name] = result if node.var.is_a?(Var)
        result
      when Var
        @env[node.name]? || false
      when Return
        result = node.exp.try { |exp| value(exp) } || false
        @returns ||= result
        result
      when If
        value(node.cond)
        before = @env.dup
        left = value(node.then)
        left_env = @env
        @env = before
        right = value(node.else)
        left_env.each { |name, fresh| @env[name] = fresh || @env[name]? || false }
        left || right
      when Cast
        value(node.obj)
      when Call
        return value(node.expanded.not_nil!) if node.expanded
        forwarded = node.obj.try { |obj| value(obj) } || false
        node.args.each do |arg|
          fresh = value(arg)
          forwarded ||= fresh
        end
        @checker.fresh?(node) || (@checker.growing?(node) && forwarded)
      else
        false
      end
    end
  end

  class Graph < Visitor
    def initialize(@checker : TapeCallGraph, @owner : Def?)
    end

    def visit(node : Call)
      if expanded = node.expanded
        expanded.accept self
        return false
      end
      targets = @checker.targets(node)
      targets.try &.each { |target| @checker.edge(@owner, target) }
      # A yielding callee executes the lexical callback on its call path,
      # which starts at this caller: its calls are the caller's edges.
      # Hung on the callee, one specialization every block shares (each
      # `g.spawn { }` of an Int32 task is one `spawn`), they joined every
      # caller to every other block's calls, a cycle that was not one.
      if targets && !targets.empty?
        node.block.try &.body.accept Graph.new(@checker, @owner)
      end
      true
    end

    def visit(node : ProcLiteral)
      @checker.edge(@owner, node.def)
      false
    end

    def visit(node : Def)
      false
    end

    def visit(node : MacroIf | MacroFor | MacroExpression | MacroVerbatim)
      node.expanded.try &.accept(self)
      false
    end

    def visit(node : ASTNode)
      true
    end
  end
end
