# Intraprocedural view liveness. Events follow evaluation order, including
# the use of earlier operands when their enclosing call finally runs.
# Specialized call summaries converge before checking view liveness.
class Iyi::TapeShrinkChecker
  alias Guards = Array(Tuple(UInt64, Bool))
  # An index view (Array::Link) survives growth but not a shrink.
  record View, root : UInt64, born : Int32, guards : Guards = Guards.new,
    index : Bool = false, argument : Bool = false
  # `argument` marks only the temporary handle loan from argument_value.
  # Roots name storage handles; views retain the storage a value borrows.
  # Holder slots carry those borrows separately so replacement can kill them.
  record Value, roots : Array(UInt64), views : Array(View),
    procs : Array(ProcLiteral) = [] of ProcLiteral,
    unknown_proc : Bool = false
  record Use, views : Array(View), node : ASTNode, guards : Guards,
    holder : String = "", roots : Array(UInt64) = [] of UInt64
  record Shrink, roots : Array(UInt64), at : Int32, node : Call, chain : String,
    guards : Guards, growth : Bool = false, last_use : Int32? = nil
  record Summary, seeds : Array(UInt64), shrinks : Hash(UInt64, String), result : Value,
    stores : Hash(UInt64, Value) = Hash(UInt64, Value).new,
    retains : Array(UInt64) = [] of UInt64,
    grows : Hash(UInt64, String) = Hash(UInt64, String).new,
    yields : Array(Value) = [] of Value
  # Snapshots share variable bindings until the first write. Slot maps
  # remain independent: stores can replace or remove nested root paths.
  class Env
    getter vars : Hash(String, Value)
    getter slots : Hash(UInt64, Value)
    getter writes = Set(String).new
    @shared : Bool
    delegate :[], :[]?, :keys, to: vars

    def initialize(@vars = Hash(String, Value).new,
                   @slots = Hash(UInt64, Value).new, @shared = false)
    end

    def []=(key : String, value : Value)
      return value if @vars[key]? == value
      @writes << key
      if @shared
        @vars = @vars.dup
        @shared = false
      end
      @vars[key] = value
    end

    def dup
      @shared = true
      Env.new(vars, slots.dup, true)
    end

    def replace(other : Env)
      @writes.concat(@vars.keys)
      @writes.concat(other.vars.keys)
      snapshot = other.dup
      @vars = snapshot.vars
      @shared = true
      @slots = snapshot.slots
    end

    def ==(other : Env)
      vars == other.vars && slots == other.slots
    end
  end

  EMPTY  = Value.new([] of UInt64, [] of View)
  SHRINK = {"clear", "truncate", "pop", "pop?", "shift", "shift?",
            "pop_n", "resize", "delete_at", "delete", "reject!", "select!"}
  VIEWS = {"finish", "span", "slice", "view", "slice_from", "[]", "[]?", "first", "first?",
           "last", "last?", "fetch", "values_at", "to_unsafe", "to_slice",
           "iterator", "each", "each_with_index", "each_byte", "each_line"}
  # String methods that answer a view of their receiver's bytes.
  TEXT_VIEWS = {"strip", "lstrip", "rstrip", "chomp", "lchop", "rchop",
                "byte_slice", "rpartition", "partition", "split", "lines",
                "as_tape", "view", "to_s", "itself", "not_nil!", "as"}
  @global_roots = Hash(UInt64, UInt64).new
  @global_ids = Set(UInt64).new
  @pooled_roots = Set(UInt64).new
  @parameter_roots = Set(UInt64).new
  # What a default's expression made, with its type (`default_values`).
  @default_roots = Hash(UInt64, Type?).new
  @condition_storage : Array(UInt64)? = nil
  @loop_storage = [] of View
  # Empty uses advance evaluation time but carry no liveness information.
  @uses = [] of Use?
  @shrinks = [] of Shrink

  # An owner has one named construction. Intern paths from that declaration
  # (or a call seed) so sibling fields never share an identity.
  @fields = Hash(Tuple(UInt64, String), UInt64).new
  @parents = Hash(UInt64, Tuple(UInt64, String)).new
  # The reverse of @parents: a root's field roots, as they are made.
  @children = Hash(UInt64, Array(UInt64)).new
  @next_root = 0_u64
  @yield_values = [] of Value
  @yield_slots = Hash(UInt64, Value).new
  @returns = EMPTY
  # The returns that are not a String: a String return of a def whose
  # result is a union holding String moves down (`__iyi_scope_result`).
  @kept_returns = EMPTY
  @callback_chain = [] of String
  @active_procs = Set(UInt64).new
  @guards = Guards.new
  # Set by an If one of whose branches never falls through: the guard of
  # the branch that does, which the rest of its block runs under.
  @fallthrough = Guards.new
  @root_births = Hash(UInt64, Int32).new
  @root_types = Hash(UInt64, Type).new
  @root_scopes = Hash(UInt64, Array(UInt64)).new
  @scopes = [] of UInt64
  # SPEC 1.1, 3.2: the scopes around the walk that free their scratch
  # when they end - explicit `tape` blocks, marked defs, loop rounds and
  # blocks - innermost last, and for each fresh root the innermost one it
  # was made in. Its storage ends with that scope, so it may not be
  # stored where the destination was declared outside it.
  @tape_blocks = [] of UInt64
  @tape_kinds = Hash(UInt64, String).new
  # A marked def's result or a block's value being checked: it leaves its
  # scope through RESULT, not by a store.
  @leaving : UInt64? = nil
  # Locals bound in a loop round to data made in it: read after the loop,
  # they would view freed scratch.
  @dead = Hash(String, ASTNode).new
  @root_tapes = Hash(UInt64, UInt64).new
  @root_tape_sets = Hash(UInt64, Array(UInt64)).new
  # Per solved def, the node that wrote each stored root; while a call
  # applies a callee's stores, the callee's site for the current root.
  @store_sites = Hash(UInt64, Hash(UInt64, ASTNode)).new
  # An empty provenance value may be a scalar/nil store or a fresh tape
  # value. Keep every store's kind; mixed paths remain conservative.
  @store_kinds = Hash(UInt64, Hash(UInt64, UInt8)).new

  private def plain_store?(node : ASTNode) : Bool
    source = case node
             when Assign then node.value
             when Call
               node.name.ends_with?("=") ? node.args.last? : nil
             end
    while source.is_a?(Cast)
      source = source.obj
    end
    source ? !reference?(source) : false
  end

  @store_site : ASTNode? = nil
  @checking = false
  @unproved = [] of Call
  @retains = [] of UInt64
  @text_roots = Set(UInt64).new
  @text_copies = Set(UInt64).new

  # Slots live in the environment, so branch and loop joins include stores.
  private def root_birth(root : UInt64) : Int32
    @root_births[root]? || @parents[root]?.try { |p| root_birth(p[0]) } || 0
  end

  private def root_scope(root : UInt64) : Array(UInt64)
    @root_scopes[root]? || @parents[root]?.try { |p| root_scope(p[0]) } || [] of UInt64
  end

  private def stored(v : Value, env : Env) : Value
    return v if v.roots.empty? || env.slots.empty?
    views = v.views
    copied = false
    env.slots.each do |root, contents|
      next if contents.views.empty?
      if contains_root?(v.roots, root)
        unless copied
          views = views.dup
          copied = true
        end
        views.concat(contents.views)
      end
    end
    return v unless copied
    Value.new(v.roots, views.uniq, v.procs, v.unknown_proc)
  end

  private def read_slots(v : Value, env : Env, type : Type?,
                         fields : Array(UInt64)) : Value
    result = Value.new([] of UInt64, v.views, v.procs, v.unknown_proc)
    v.roots.each do |root|
      contents = env.slots[root]?
      if !fields.includes?(root)
        result = merge(result, Value.new([root], [] of View))
      elsif contents && !value_holder?(type) && !env.slots.each_key.any? { |key|
              key != root && contains_root?([root], key)
            }
        result = merge(result, contents)
      else
        result = merge(result, read_back(Value.new([root], [] of View), type, env))
      end
    end
    stored(result, env)
  end

  # A field read without a recorded store bounds a lifetime, not an
  # identity. Include every compatible owner already in scope at or above
  # that holder; parameter roots also bound caller storage.
  private def copied_root?(root : UInt64) : Bool
    return true if @copied_roots.includes?(root)
    @parents[root]?.try { |parent| copied_root?(parent[0]) } || false
  end

  # Where an opaque contract call last shrank this field's owner: a field
  # read back without a recorded store was refilled by that callee, so
  # it holds nothing from before the call (std/yaml's parse_all setting
  # `@error`, as its summary's store would say).
  @contract_refills = Hash(UInt64, Int32).new

  private def refilled_at(root : UInt64) : Int32
    at = @contract_refills[root]? || 0
    if parent = @parents[root]?
      at = Math.max(at, refilled_at(parent[0]))
    end
    at
  end

  private def read_back(v : Value, type : Type?, env : Env) : Value
    return v unless type && @checking
    unresolved = v.roots.select do |r|
      @parents.has_key?(r) && !env.slots.has_key?(r) && !copied_root?(r)
    end
    return v if unresolved.empty?
    candidates = [] of UInt64
    @root_types.to_a.each do |root, candidate|
      candidate_roots(root, candidate, type).each do |candidate_root|
        if unresolved.any? { |r| root_scope(candidate_root).all? { |scope| root_scope(r).includes?(scope) } }
          candidates << candidate_root
        end
      end
    end
    born = unresolved.min_of { |r| Math.max(root_birth(r), refilled_at(r)) }
    return v if candidates.empty?
    Value.new((v.roots - unresolved + candidates).uniq,
      (v.views.reject { |view| unresolved.includes?(view.root) } +
       candidates.map { |r| View.new(r, born, @guards.dup) }).uniq, v.procs, v.unknown_proc)
  end

  private def candidate_roots(root : UInt64, type : Type, wanted : Type,
                              seen = Set(Type).new) : Array(UInt64)
    type = type.remove_typedef
    if wanted.is_a?(UnionType)
      return wanted.union_types.flat_map do |member|
        candidate_roots(root, type, member, seen.dup)
      end.uniq
    end
    return [] of UInt64 unless seen.add?(type)
    name = type_name(type)
    target = type_name(wanted.remove_typedef)
    compatible = name == target ||
                 ({"String", "String::Span"}.includes?(target) &&
                  {"String::Builder", "Array(UInt8)"}.includes?(name))
    result = compatible ? [root] : [] of UInt64
    # A reference field does not own the bytes it views. By-value nesting
    # does: inspect it even when its getter has not yet been called.
    if type.struct? && type.is_a?(InstanceVarContainer) &&
       !storage_type?(type) && !{"String", "String::Span"}.includes?(name)
      type.instance_vars.each do |field, var|
        if field_type = var.type?
          next if {"String", "String::Span"}.includes?(type_name(field_type))
          next if field_type.is_a?(PointerInstanceType)
          result.concat(candidate_roots(field_root(root, field), field_type,
            wanted, seen.dup))
        end
      end
    end
    result
  end

  private def relative_path(root : UInt64, base : UInt64) : Array(String)?
    return [] of String if root == base
    if parent = @parents[root]?
      relative_path(parent[0], base).try { |path| path + [parent[1]] }
    end
  end

  private def aliases(root : UInt64, env : Env,
                      seen = Set(UInt64).new) : Array(UInt64)
    return [] of UInt64 unless seen.add?(root)
    result = [root]
    if parent = @parents[root]?
      aliases(parent[0], env, seen).each do |base|
        result << field_root(base, parent[1])
      end
    end
    env.slots[root]?.try &.roots.each do |source|
      # A constructor's receiver is rebased into the field, not shared
      # by every sibling. Borrowed storage has a separate declaration.
      next if contains_root?([source], root)
      result.concat(aliases(source, env, seen))
    end
    result.uniq
  end

  private def store(roots : Array(UInt64), v : Value, env : Env,
                    node : ASTNode, replace = true, store_kind : UInt8? = nil)
    roots = roots.flat_map do |root|
      if parent = @parents[root]?
        aliases(parent[0], env).map { |base| field_root(base, parent[1]) }
      else
        [root]
      end
    end.uniq
    # Where a def's store is written, for the refusal at its callers: the
    # store itself, or the deeper one a call here carries.
    if solving = @solving
      sites = @store_sites[solving] ||= Hash(UInt64, ASTNode).new
      kinds = @store_kinds[solving] ||= Hash(UInt64, UInt8).new
      # A forwarded borrow may specialize to nil at a caller. Keep it
      # distinct from a fresh or unproved reference when its roots vanish.
      sources = v.roots + v.views.map(&.root)
      borrowed = !sources.empty? && sources.all? do |source|
        parameter_root?(source) || @global_ids.includes?(source) ||
          (copied_root?(source) && root_scope(source).empty?)
      end
      kind = if plain_store?(@store_site || node)
               1_u8
             elsif borrowed
               4_u8
             elsif store_kind == 4_u8 && sources.empty?
               4_u8
             else
               store_kind == 1_u8 ? 1_u8 : 2_u8
             end
      roots.each do |root|
        sites[root] ||= @store_site || node
        kinds[root] = (kinds[root]? || 0_u8) | kind
      end
    end
    # Copy a by-value holder's slots, rather than baking its aggregate
    # roots into the parent. This lets an emptied nested field forget its
    # roots without changing a separate copy of the holder.
    copies = Hash(Array(String), Value).new
    carried = [] of View
    copied = [] of UInt64
    holders = v.roots.select { |source|
      value_holder?(@root_types[source]?)
    }.to_set
    unless holders.empty?
      # Walk each slot's bounded parent path once. Scanning every slot
      # for every possible source made broad loop joins quadratic.
      env.slots.each do |root, contents|
        ancestor = root
        path = [] of String
        while parent = @parents[ancestor]?
          path.unshift(parent[1])
          ancestor = parent[0]
          next unless holders.includes?(ancestor)
          copies[path.dup] = merge(copies[path]? || EMPTY, contents)
          carried.concat(contents.views)
          copied << ancestor
        end
      end
    end
    if @checking && !@text_only
      complete = stored(v, env)
      roots.each { |root| check_store(root, complete, node) }
    end
    v = Value.new(v.roots - copied,
      (v.views - carried).uniq, v.procs, v.unknown_proc)
    # An array/builder handle aliases storage; it is not itself a live
    # element view. Otherwise consuming that handle to clear it would
    # falsely keep a view alive across its own clear.
    borrowed = v.roots.reject do |root|
      type = @root_types[root]?
      value_holder?(type) || storage_type?(type)
    end
    v = Value.new(v.roots, (v.views + borrowed.map { |r| view(r) }).uniq, v.procs, v.unknown_proc)
    roots.each do |root|
      # A folded slot represents several concrete fields. Replacing one
      # must preserve the borrows held by the others.
      strong = replace && roots.size == 1 && !@folded_roots.includes?(root)
      if strong
        drop_tree(env.slots, root)
      end
      env.slots[root] = strong ? v : merge(env.slots[root]? || EMPTY, v)
      copies.each do |path, contents|
        destination = root
        fits = true
        path.each do |name|
          unless field_fits?(destination, name)
            fits = false
            break
          end
          destination = field_root(destination, name)
        end
        next unless fits
        env.slots[destination] = strong && !@folded_roots.includes?(destination) ? contents : merge(env.slots[destination]? || EMPTY, contents)
      end
    end
  end

  # Removes *root* and every field root under it from *slots*: what
  # `slots.reject! { contains_root?([root], key) }` did, without walking
  # every slot on each store (most of a long top level's check time).
  private def drop_tree(slots : Hash(UInt64, Value), root : UInt64) : Nil
    pending = [root]
    while current = pending.pop?
      slots.delete(current)
      if children = @children[current]?
        pending.concat(children)
      end
    end
  end

  private def value_holder_uncached(type : Type?) : Bool
    return false unless type
    type = type.remove_typedef
    if type.is_a?(UnionType)
      members = type.union_types.select { |t| TapeChecker.tape_in(@program, t) }
      return !members.empty? && members.all? { |t| value_holder?(t) }
    end
    type.struct? && TapeChecker.tape?(@program, type) &&
      !TapeOwnerChecker.owner?(@program, type) && !storage_type?(type) &&
      !{"String", "String::Span"}.includes?(type_name(type))
  end

  private def source_roots(v : Value) : Array(UInt64)
    # A holder a one-call def handed on holds what the call made, which
    # no slot view names: it is a source itself.
    v.roots.reject do |r|
      value_holder?(@root_types[r]?) && !@handed.includes?(r) &&
        !@made_structs.includes?(r)
    end + v.views.map(&.root)
  end

  private def source_scope(root : UInt64) : Array(UInt64)
    declaration = root
    object = false
    while parent = @parents[declaration]?
      declaration = parent[0]
      object ||= @parents.has_key?(declaration) && object_type?(field_type(declaration))
    end
    # Storage reached through a field holding an object (an exchange's
    # @client, the caller's HTTPClient) is that object's, which the holder
    # references and does not own: no scope of the holder's ends it.
    return [] of UInt64 if object
    type = @root_types[declaration]?
    # A copied tape handle's header is not the owner of its bytes. Only
    # named owners introduce a shorter lifetime than the caller's tape;
    # a holder's recorded roots carry any such owner through the copy.
    type && TapeOwnerChecker.owner?(@program, type) ? root_scope(root) : [] of UInt64
  end

  private def check_store(root : UInt64, v : Value, node : ASTNode)
    if @checking && !@text_only
      destinations = root_scope(root)
      sources = source_roots(v)
      kept = [] of UInt64
      # A slot's own appends and a builder's copy the bytes; a store into
      # any other named place keeps the text.
      target_type = root_type(root)
      unless within_growth?(root) || (target_type.nil? && !@parents.has_key?(root)) ||
             target_type.try { |t| type_name(t.remove_typedef) == "String::Builder" }
        kept = v.roots.select { |r| scope_storage?(r) }
        sources += kept
      end
      sources.uniq.each do |source|
        # A struct is stored by value: its bytes are copied, and what its
        # fields hold is checked through the value's views.
        next if struct_value?(source) && !@handed.includes?(source) &&
                !kept.includes?(source)
        scope = source_scope(source)
        unless scope.all? { |part| destinations.includes?(part) }
          STDERR.puts "DBG scope source=#{root_name(source)} type=#{@root_types[source]?} scope=#{scope} dest=#{root_name(root)} type=#{@root_types[root]?} scope=#{destinations} at #{node.location}" if ENV["RIS_DBG"]?
          node.raise "cannot store a view beyond its owner scope; " \
                     "copy it with copy_to(owner) before storing it"
        end
        if (block = tape_of(source)) && !leaving?(source) && outside?(root, block)
          STDERR.puts "DBG store #{root_name(source)} #{@root_types[source]?} sv=#{struct_value?(source)} dst=#{root_name(root)} at #{node.location}" if ENV["RIS_DBG"]?
          message = scope_message(block)
          # The store is in a method this call reaches (a handler's
          # `call`): point at that line, and name the call that reaches it.
          site = @store_site
          if site && site.location && !site.same?(node) &&
             (call_at = node.location)
            # A library's store is the library's to keep: the program's
            # call is what hands it the short-lived value, so the error
            # stands there and names the library's line.
            store_file = site.location.try(&.original_filename) || ""
            call_file = call_at.original_filename || ""
            if TapeScopeRuntime.library_file?(store_file) &&
               !TapeScopeRuntime.library_file?(call_file)
              node.raise "#{message}\nThis call hands it to a store that " \
                         "keeps it, at #{File.expand_path(store_file)}:" \
                         "#{site.location.not_nil!.line_number}"
            end
            site.raise "#{message}\nThis store runs inside the tape block " \
                       "of the call at " \
                       "#{call_at.original_filename.try { |f| File.expand_path(f) }}:" \
                       "#{call_at.line_number}"
          end
          refuse(node, message)
        end
      end
    end
  end

  # Plain structs that stand for storage ending with their own scope: a
  # String local's growth slot and the running tape a copy was put on.
  private def scope_storage?(root : UInt64) : Bool
    text_growth?(root) || current_tape?(root)
  end

  private def current_copy?(root : UInt64) : Bool
    return true if @current_copies.includes?(root)
    @parents[root]?.try { |parent| current_copy?(parent[0]) } || false
  end

  private def within_growth?(root : UInt64) : Bool
    return true if text_growth?(root)
    @parents[root]?.try { |parent| within_growth?(parent[0]) } || false
  end

  private def text_growth?(root : UInt64) : Bool
    @root_types[root]?.try { |type| type_name(type.remove_typedef) == "RisTextGrowth" } || false
  end

  private def current_tape?(root : UInt64) : Bool
    @root_types[root]?.try { |type| type_name(type.remove_typedef) == "RisCurrentTape" } || false
  end

  # The innermost explicit `tape` block *root* was made in, if any.
  private def tape_of(root : UInt64) : UInt64?
    declaration = root
    while true
      if block = @root_tapes[declaration]?
        return block
      end
      parent = @parents[declaration]?
      return nil unless parent
      # An object a field holds is referenced, not made on the holder's
      # tape (see source_scope).
      return nil if declaration != root && object_type?(field_type(declaration))
      declaration = parent[0]
    end
  end

  private def copying_text?(node : ASTNode) : Bool
    return false unless node.is_a?(Call) &&
      {"build", "interpolate", "interpolation"}.includes?(node.name)
    return false unless node.obj.try(&.type?).try { |t|
      t.metaclass? && t.instance_type.to_s == "String"
    }
    targets = @graph.targets(node)
    !!targets && !targets.empty? &&
      targets.all? { |d| TapeRules.runtime?(@program, d.location) }
  end

  # A runtime def with no summary that makes and answers a growing value
  # (`split`'s Array) made it here, in this scope: a round keeping it must
  # copy it (SPEC 1.1, 3.6). Its items view the text it read; an input
  # Array's own storage is copied from, not viewed (`a + b`). Kept out of
  # `evaluate`, whose frame a long `case` chain multiplies.
  @[NoInline]
  private def runtime_made(node : Call, derived : Value) : Value
    @root_types[node.object_id] = node.type
    @root_scopes[node.object_id] = @scopes.dup
    @runtime_made << node.object_id
    note_fresh(node.object_id)
    read = derived.roots.reject { |root| storage_type?(root_type(root)) }
    Value.new([node.object_id],
      (derived.views + read.map { |root| view(root) }).uniq)
  end

  # Text an unmarked def's call made, on its caller's scratch.
  @unmarked_texts = Set(UInt64).new

  # Arrays a runtime def made and answered (`split`): their items view
  # its inputs, not the Array's own storage.
  @runtime_made = Set(UInt64).new

  # Text built inside a `tape` block - an interpolation, or a call that
  # allocates and answers a String viewing none of its inputs - is that
  # block's storage, as an allocated Array is.
  private def tape_text(node : ASTNode, result : Value) : Value
    if @tape_blocks.empty?
      # An unmarked def (a one-call body) makes its call's text in its
      # caller's scratch: the caller checks a store of it (SPEC 3.6).
      # Summaries are solved unchecked, so this is noted either way.
      if node.is_a?(Call) && TapeChecker.possible_string?(node.type?) &&
         !VIEWS.includes?(node.name) && !TEXT_VIEWS.includes?(node.name) &&
         node.name != "copy_to" &&
         node.obj.try(&.type?.try(&.to_s)) != "RisTextGrowth" &&
         (copying_text?(node) || (!node.expanded && @graph.allocates?(node)))
        @unmarked_texts << node.object_id
      elsif node.is_a?(StringInterpolation)
        @unmarked_texts << node.object_id
      end
      return result
    end
    return result unless @checking
    return result unless TapeChecker.possible_string?(node.type?)
    # A call that allocates and answers text made its bytes, though its
    # summary may show only the inputs it read (interpolation, inspect):
    # unless it is known to answer a view, the text is fresh too.
    # A copy is on its owner (copy_to(Program.tape)), not this block.
    return result if node.is_a?(Call) && node.name == "copy_to"
    # Growing text answers the text grown, in its own reservation.
    return result if node.is_a?(Call) && node.obj.try(&.type?.try(&.to_s)) == "RisTextGrowth"
    # These runtime constructors copy every input byte. Their output is
    # independent even when the inputs view a local owner's fields.
    copied_text = copying_text?(node)
    result = EMPTY if copied_text
    viewing = !(result.roots.empty? && result.views.empty?)
    return result if viewing && node.is_a?(Call) &&
                     (VIEWS.includes?(node.name) || TEXT_VIEWS.includes?(node.name))
    return result if viewing && !node.is_a?(Call)
    # A view of a builder's or an Array's storage is what it says. Not
    # text a String's own method made: `s.downcase` of an Array's item
    # views the item's bytes and is fresh, as one of a parameter is.
    text_method = node.is_a?(Call) &&
                  node.obj.try(&.type?).try { |t| type_name(t.remove_typedef) } == "String"
    if viewing && !text_method && (result.roots + result.views.map(&.root)).all? { |r|
         !@runtime_made.includes?(r) && storage_type?(root_type(r)) &&
           type_name(root_type(r).not_nil!.remove_typedef) != "String"
       }
      return result
    end
    made = copied_text || node.is_a?(StringInterpolation) ||
           (node.is_a?(Call) && !node.expanded && @graph.allocates?(node))
    return result unless made
    @made_texts << node.object_id
    @root_scopes[node.object_id] = @scopes.dup
    @root_types[node.object_id] = node.type
    @root_births[node.object_id] = @uses.size
    note_fresh(node.object_id)
    Value.new([node.object_id], result.views, result.procs, result.unknown_proc)
  end

  # A scope refusal (SPEC 3.6). With RIS_SCOPE_ERRORS=all every one is
  # listed on standard error, one line each, and the first is raised when
  # the walk ends: a migration sees them all at once, and still fails.
  @first_refusal : {ASTNode, String}? = nil

  def refuse(node : ASTNode, message : String, holds : String = "") : Nil
    node.raise message unless ENV["RIS_SCOPE_ERRORS"]? == "all"
    loc = node.location
    detail = holds.empty? ? "" : " [#{holds}]"
    STDERR.puts "refused #{loc.try(&.original_filename)}:#{loc.try(&.line_number)}: #{message.lines.first}#{detail}"
    @first_refusal ||= {node, message}
  end

  # What a store of data made in *block* says, by the kind of scope.
  private def scope_message(block : UInt64) : String
    kind = @tape_kinds[block]? || "tape block"
    if kind == "tape block"
      "cannot store data made in this tape block where it " \
      "outlives the block (SPEC 3.2): its storage ends " \
      "with the block.\nCopy it with .copy_to(owner) onto the " \
      "destination's owner, or build it on the destination " \
      "(write into its String::Builder)"
    else
      "cannot store data made in this #{kind} where it outlives the " \
      "#{kind} (SPEC 1.1, 3.6): every def, loop round and block frees " \
      "its scratch when it ends.\nCopy it with .copy_to(owner) onto the " \
      "destination's owner, write it into a parameter (a " \
      "String::Builder or Array the caller owns), clear and refill a " \
      "value made before, or read the value before the loop"
    end
  end

  # Storage a constructor or an unmarked call makes, put into *roots*:
  # it is on the innermost scope's scratch, so a destination from outside
  # that scope would keep a view of it past its end (SPEC 3.6).
  private def refuse_fresh_store(roots : Array(UInt64), node : ASTNode) : Nil
    return unless @checking && !@text_only
    return unless block = @tape_blocks.last?
    return unless roots.any? { |r| outside?(r, block) }
    STDERR.puts "DBG refuse-fresh #{roots.map { |r| "#{root_name(r)}:#{@root_types[r]?}" }.join(",")} at #{node.location}" if ENV["RIS_DBG"]?
    refuse(node, scope_message(block))
  end

  private def note_fresh(root : UInt64) : Nil
    if block = @tape_blocks.last?
      @root_tapes[root] = block
      @root_tape_sets[root] = @tape_blocks.dup
    end
  end

  # Whether *root* is known to live outside the tape block *block*: a
  # binding or allocation from before it, a parameter, `self` or program
  # data. A callee's own new holder, which reaches here without any of
  # these, is made during the call and so inside the block.
  private def outside?(root : UInt64, block : UInt64) : Bool
    return false if within?(root, block)
    declaration = root
    while true
      return true if @root_scopes.has_key?(declaration) ||
                     @parameter_roots.includes?(declaration) ||
                     @global_ids.includes?(declaration)
      parent = @parents[declaration]?
      return false unless parent
      declaration = parent[0]
    end
  end

  # Whether *root* was declared or made inside the tape block *block*.
  private def within?(root : UInt64, block : UInt64) : Bool
    return true if root_scope(root).includes?(block)
    declaration = root
    while true
      if blocks = @root_tape_sets[declaration]?
        return blocks.includes?(block)
      end
      parent = @parents[declaration]?
      return false unless parent
      declaration = parent[0]
    end
  end

  @relevant_names = Set(String).new
  @relevant_variables = Hash(UInt64, Set(String)).new

  def relevant_variable?(node : Var) : Bool
    reference?(node) || proc_type?(node.type?)
  end

  class VariableScan < Visitor
    getter names = Set(String).new

    def initialize(@checker : TapeShrinkChecker)
    end

    def visit(node : Var)
      @names << node.name if @checker.relevant_variable?(node)
      false
    end

    def visit(node : Call)
      if expanded = node.expanded
        expanded.accept self
        false
      else
        true
      end
    end

    def visit(node : ProcLiteral)
      node.def.body.accept self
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

  private def relevant_variables(body : ASTNode) : Set(String)
    @relevant_variables[body.object_id] ||= begin
      scan = VariableScan.new(self)
      body.accept scan
      scan.names
    end
  end

  # Only proved program roots exempt an outer assignment from the lexical
  # lifetime rule. Repeated visits (branches/rounds) must all prove it.
  @program_stores = Hash(UInt64, Bool).new
  @collect_program_stores = false

  # Where to collect `@program_stores` from, until someone asks.
  property program_store_root : ASTNode?

  # The collection walks every def once more (a fifth of the tape check),
  # so it waits for a store the lexical rule would refuse.
  def program_store?(node : ASTNode) : Bool
    if root = @program_store_root
      @program_store_root = nil
      collect_program_stores(root)
    end
    @program_stores[node.object_id]? || false
  end

  private def bind(target : Var, v : Value, env : Env, node : ASTNode)
    if @collect_program_stores
      complete = stored(v, env)
      roots = (complete.roots + complete.views.map(&.root)).flat_map do |r|
        resolved_roots(r, env)
      end
      program = !roots.empty? && roots.all? do |root|
        ancestry(root).any? { |r| @global_ids.includes?(r) }
      end
      id = node.object_id
      @program_stores[id] = @program_stores.fetch(id, true) && program
    end
    @dead.delete(target.name)
    # Scalar-only locals can never be read as storage. Keeping their
    # declaration roots made branches and loop fixed points copy and join
    # thousands of bindings that carry no tape information. Scan all uses,
    # including captures, so an initially scalar local later holding tape
    # still keeps its original declaration scope.
    return unless @relevant_names.includes?(target.name)
    binding = "#binding:#{target.name}"
    declaration = env[binding]? || begin
      @root_scopes[target.object_id] = @scopes.dup
      env[binding] = Value.new([target.object_id], [] of View)
    end
    if @checking && !@text_only && reference?(target) &&
       !target.type?.try(&.remove_typedef.is_a?(PointerInstanceType))
      complete = stored(v, env)
      declaration.roots.each { |root| check_store(root, complete, node) }
    end
    type = one_class(target.type?)
    if type.is_a?(InstanceVarContainer) && !type.struct? && !storage_type?(type)
      # A class alias reads its fields when used; it does not snapshot the
      # old borrows of those fields across a later clear or replacement.
      held = env.slots.flat_map do |root, contents|
        !contents.views.empty? && contains_root?(v.roots, root) ? contents.views : [] of View
      end
      v = Value.new(v.roots, v.views - held, v.procs, v.unknown_proc)
    end
    env[target.name] = v
  end

  private def translated(v : Value, summary : Summary,
                         inputs : Array(Value), allocation : UInt64? = nil) : Value
    roots = v.roots.flat_map { |r| placed(r, summary, inputs, allocation) }.uniq
    views = v.views.flat_map do |v|
      placed(v.root, summary, inputs, allocation).map { |r| view(r).copy_with(index: v.index) }
    end
    Value.new(roots, views)
  end

  # A callee's root at this call; what a default made is made here.
  private def placed(root : UInt64, summary : Summary, inputs : Array(Value),
                     allocation : UInt64?) : Array(UInt64)
    # A default is made here even when the callee's summary also answers
    # it as the call's own allocation: a marked callee's allocation is
    # its scratch, dropped at its stores, and the default would be lost.
    default = allocation && @default_roots.has_key?(root)
    found = default ? [] of UInt64 : translate(root, summary, inputs, allocation)
    return found unless found.empty? && allocation && @default_roots.has_key?(root)
    @default_roots[root].try { |type| @root_types[root] = type }
    @root_scopes[root] = @scopes.dup
    note_fresh(root)
    [root]
  end

  # Resolve a borrowed intermediate field before following its children.
  # The field slot is a reference, not storage owned by the holder.
  #
  # ris: *done* keeps each root's answer for one call. Roots shared by
  # several borrowed sources were walked once per path, which grew
  # exponentially: the acme exercise built from its artifacts never ended.
  private def resolved_roots(root : UInt64, env : Env,
                             seen = Set(UInt64).new,
                             done = {} of UInt64 => Array(UInt64)) : Array(UInt64)
    if found = done[root]?
      return found
    end
    return [root] unless seen.add?(root)
    type = root_type(root).try(&.remove_typedef)
    contents = env.slots[root]?
    # An opaque by-value holder forwards its fields from the source
    # holder. Resolve that source before following a growing field:
    # copying the holder does not give its reservations a new lifetime.
    if contents && type && !storage_type?(type) &&
       (class_instance?(type) || value_holder?(type))
      borrowed = contents.roots.reject do |source|
        contains_root?([source], root)
      end
      unless borrowed.empty?
        return done[root] = borrowed.flat_map { |r| resolved_roots(r, env, seen.dup, done) }.uniq
      end
    end
    if parent = @parents[root]?
      return done[root] = resolved_roots(parent[0], env, seen, done).map do |base|
        field_root(base, parent[1])
      end.uniq
    end
    [root]
  end

  @[NoInline]
  private def resolved(v : Value, env : Env) : Value
    Value.new(v.roots.flat_map { |r| resolved_roots(r, env) }.uniq,
      v.views.flat_map do |v|
        resolved_roots(v.root, env).map { |r| v.copy_with(root: r) }
      end.uniq, v.procs, v.unknown_proc)
  end

  private def view(root : UInt64) : View
    View.new(root, @uses.size, @guards.dup)
  end

  @construction_roots = [] of UInt64

  # A borrowed field refers to its caller's value, not to storage being
  # constructed. Retain the target identity for its newly built fields.
  private def construction_target?(root : UInt64, env : Env) : Bool
    return false unless contains_root?(@construction_roots, root)
    current = root
    loop do
      if contents = env.slots[current]?
        sources = contents.roots
        if !sources.empty? && sources.all? { |source|
             !contains_root?(@construction_roots, source) &&
               (parameter_root?(source) || @global_ids.includes?(source))
           }
          return false
        end
      end
      parent = @parents[current]?
      break unless parent
      current = parent[0]
    end
    true
  end

  private def shrink(roots : Array(UInt64), node : Call, chain : String,
                     env : Env, growth = false)
    return if @text_only && !chain.includes?("text reset")
    if @checking && !@text_only && roots.any? { |r| construction_target?(r, env) }
      refuse(node, "cannot grow or shrink the target during in-place " \
                   "construction (SPEC 2.2): grow after new, in a " \
                   "separate call on the named value (via #{chain})")
    end
    @shrinks << Shrink.new(roots, @uses.size, node, chain, @guards.dup,
      growth)
    # What is made after it - a callee's refill of what it cleared - is
    # born after it.
    @uses << nil
  end

  # Reset invalidates the bytes behind the companion, not the object
  # holding it. The binding being replaced is the one permitted holder.
  private def text_root?(root : UInt64) : Bool
    return true if @text_roots.includes?(root)
    if parent = @parents[root]?
      parent[1].starts_with?("@__ris_text_") || text_root?(parent[0])
    else
      false
    end
  end

  private def text_reset(roots : Array(UInt64), node : Call, env : Env,
                         cause : String)
    shrink(roots, node, cause, env)
    # Every view of every variable and slot asks the same few roots: one
    # ancestry walk per root, not per view (a long top level made this
    # check most of a build: std_smtp_exercise, 35 s of 63).
    covered = Hash(UInt64, Bool).new
    within = ->(root : UInt64) {
      covered.fetch(root) { covered[root] = contains_root?(roots, root) }
    }
    env.vars.each do |name, v|
      next if name == "self" || name.starts_with?("__temp_") ||
              name.starts_with?("#") || name.starts_with?("@")
      use(Value.new([] of UInt64,
        v.views.select { |view| within.call(view.root) }),
        node, name)
    end
    env.slots.each do |slot, v|
      # If-expression scope records are evaluation temporaries, not
      # retained holders. Named allocations and field paths have types.
      next unless @parents.has_key?(slot) || @root_types.has_key?(slot)
      own = roots.any? do |root|
        next true if contains_root?([root], slot)
        parent = @parents[root]?
        field = @parents[slot]?
        parent && field && parent[0] == field[0] &&
          parent[1] == "@__ris_text_#{field[1].lchop('@')}"
      end
      helper_input = if parent = @parents[slot]?
                       node.name == "__ris_text_reset_#{parent[1].lchop('@')}"
                     else
                       false
                     end
      unless own && !helper_input
        use(Value.new([] of UInt64,
          v.views.select { |view| within.call(view.root) }),
          node, root_name(slot))
      end
    end
    use(Value.new([] of UInt64,
      @returns.views.select { |view| within.call(view.root) }),
      node, "returned value")
    # A view made by the reset is born after the invalidation.
    use(EMPTY, node)
  end

  # A branch that ends in `return` leaves the def: nothing used after it
  # in the def's text runs after its shrinks (a caller sees them through
  # the summary). Uses inside the branch still count.
  private def leave_branch(branch : ASTNode, from : Int32) : Nil
    return unless @checking
    last = branch.is_a?(Expressions) ? branch.expressions.last? : branch
    return unless last.is_a?(Return)
    (from...@shrinks.size).each do |i|
      shrink = @shrinks[i]
      @shrinks[i] = shrink.copy_with(last_use: shrink.last_use || @uses.size)
    end
  end

  private def compatible?(a : Guards, b : Guards) : Bool
    !a.any? { |x| b.any? { |y| x[0] == y[0] && x[1] != y[1] } }
  end

  private def chain(name : String) : String
    (@callback_chain + [name]).join(" -> ")
  end

  private def fresh : UInt64
    @next_root += 1
  end

  # Unknown field paths fold at this depth; known paths fold by type.
  FIELD_DEPTH = 6

  @folded_roots = Set(UInt64).new

  private def field_root(root : UInt64, name : String) : UInt64
    # Fold repeated fields onto their ancestor. Recursive calls can walk
    # arbitrarily deep containers; conflating these paths keeps the effect
    # domain finite and conservatively aliases their storage. A deep path
    # of distinct names (@frames.@conn.@state.@socket...) folds too, or
    # each level makes new roots and a loop's state grows past use.
    ancestor = root
    depth = 0
    base = nil
    while parent = @parents[ancestor]?
      # A same-named field is the same one only on the same owner type: a
      # socket's @state inside a connection's @state is another field.
      # Unknown types fold, which conflates and so stays sound; depth bounds
      # the rest.
      if parent[1] == name && name != "[]" &&
         same_owner?(parent[0], base ||= field_type(root))
        @folded_roots << ancestor
        return ancestor
      end
      ancestor = parent[0]
      depth += 1
    end
    if depth >= FIELD_DEPTH && !field_type(root)
      @folded_roots << root
      return root
    end
    @fields[{root, name}] ||= begin
      id = fresh
      @parents[id] = {root, name}
      (@children[root] ||= [] of UInt64) << id
      id
    end
  end

  # Whether *base*'s type, when known, has the instance variable *name*.
  # Unknown types and synthetic names fit, keeping the effect.
  private def field_fits?(base : UInt64, name : String) : Bool
    return true unless name.starts_with?('@') && !name.starts_with?("@__")
    type = field_type(base)
    return true unless type
    type_fits?(type.remove_typedef, name)
  end

  # root_type, seeing through pointers and unions on the way down.
  private def same_owner?(other : UInt64, base : Type?) : Bool
    type = field_type(other)
    return true unless base && type
    type.remove_typedef == base.remove_typedef
  end

  private def field_type(root : UInt64) : Type?
    if type = @root_types[root]?
      return type
    end
    parent = @parents[root]?
    return nil unless parent
    owners = [field_type(parent[0]).try(&.remove_typedef)].compact
    found = [] of Type
    while owner = owners.pop?
      case owner
      when UnionType
        owner.union_types.each { |member| owners << member.remove_typedef }
      when PointerInstanceType
        owners << owner.element_type.remove_typedef
      when InstanceVarContainer
        if parent[1] == "[]" && owner.is_a?(GenericClassInstanceType)
          key = type_name(owner).starts_with?("Hash(") ? "V" : "T"
          owner.type_vars[key]?.as?(Var).try(&.type?).try { |t| found << t }
        else
          owner.instance_vars[parent[1]]?.try(&.type?).try { |t| found << t }
        end
      end
    end
    found.size == 1 ? found[0] : nil
  end

  private def type_fits?(type : Type, name : String) : Bool
    case type
    when UnionType
      type.union_types.any? { |member| type_fits?(member.remove_typedef, name) }
    when PointerInstanceType
      type_fits?(type.element_type.remove_typedef, name)
    when NilType
      false
    when InstanceVarContainer
      type.instance_vars.has_key?(name)
    else
      true
    end
  end

  private def seed_env(target : Def, seeds : Array(UInt64),
                       owner_aliases = false) : Env
    env = Env.new
    env["self"] = Value.new([seeds[0]], [] of View)
    if owner = target.owner?
      @root_types[seeds[0]] = owner
    end

    target.args.each_with_index do |arg, i|
      @root_types[seeds[i + 1]] = arg.type if arg.type?
      env[arg.name] = reference?(arg) ? Value.new([seeds[i + 1]], [] of View) : EMPTY
    end
    # Owner parameters are references: two compatible formals may name
    # the same instance. Check that case without merging summary seeds.
    if owner_aliases
      seeds.each_with_index do |seed, i|
        next unless type = @root_types[seed]?
        next unless TapeOwnerChecker.owner?(@program, type)
        # A constructor's newly allocated self cannot alias its inputs.
        constructing = TapeScopeChecker.constructor?(target)
        next if constructing && i == 0
        roots = seeds.select do |other|
          @root_types[other]? == type && (!constructing || other != seeds[0])
        end
        name = i == 0 ? "self" : target.args[i - 1].name
        env[name] = Value.new(roots, [] of View)
      end
    end
    env
  end

  private def translate(root : UInt64, summary : Summary,
                        inputs : Array(Value), allocation : UInt64? = nil) : Array(UInt64)
    if i = summary.seeds.index(root)
      input = inputs[i]? || EMPTY
      input.roots.empty? ? input.views.map(&.root) : input.roots
    elsif parent = @parents[root]?
      bases = translate(parent[0], summary, inputs, allocation)
      # A view taken as a base (a String an argument borrows) has none of
      # the callee's fields: mapping them there would invent paths such as
      # String.@stream.@tls, which then alias unrelated storage.
      bases = bases.select { |base| field_fits?(base, parent[1]) }
      bases.map do |base|
        mapped = field_root(base, parent[1])
        if @text_only && (type = @root_types[root]?)
          @root_types[mapped] ||= type
        end
        mapped
      end
    elsif @global_ids.includes?(root)
      [root]
    elsif allocation && summary.result.roots.includes?(root)
      @copied_roots << allocation if copied_root?(root)
      @current_copies << allocation if current_copy?(root)
      [allocation]
    elsif @text_only && allocation && @text_copies.includes?(root)
      # A fresh copy stored inside a returned holder is independent too.
      # Keep its identity instead of losing it at the call boundary and
      # broadening the holder's next field read to every in-scope String.
      copied = field_root(allocation, "#text_copy")
      if type = @root_types[root]?
        @root_types[copied] = type
      end
      [copied]
    else
      [] of UInt64
    end
  end

  # Text or storage a callee made itself: no seed, field or program data,
  # and not a copy onto an owner.
  private def callee_made?(root : UInt64, summary : Summary,
                           inputs : Array(Value)) : Bool
    (@made_texts.includes?(root) || @unmarked_texts.includes?(root) ||
     @root_tapes.has_key?(root)) &&
      !@parents.has_key?(root) && !summary.seeds.includes?(root) &&
      !@global_ids.includes?(root) && !copied_root?(root) &&
      !current_copy?(root) && translate(root, summary, inputs).empty?
  end

  # Do not solve a second provenance lattice for programs with no
  # executable growing-String reset. Definitions alone do not count.
  def self.text_resets?(graph : TapeCallGraph, root : ASTNode) : Bool
    scan = TextResetScan.new
    root.accept(scan)
    graph.defs.each_value { |target| target.body.accept(scan) }
    graph.program.const_initializers.each { |i| i.value.accept(scan) }
    graph.program.class_var_initializers.each { |i| i.node.accept(scan) }
    scan.found?
  end

  class TextResetScan < Visitor
    getter? found = false

    def visit(node : Call)
      if node.name == "__ris_text_reset" &&
         node.obj.try(&.type?.try(&.to_s)) == "RisTextGrowth" &&
         TapeChecker.possible_string?(node.type?)
        @found = true
      end
      node.expanded.try &.accept(self)
      !@found
    end

    def visit(node : Def | Macro)
      false
    end

    def visit(node : ASTNode)
      !@found
    end
  end

  @reset_summaries = Hash(UInt64, Summary).new

  # *order* other than nil solves in that order and stops after the
  # summaries: RIS_SHRINK_ORDER=all compares orders in one build.
  def initialize(@program : Program, @graph : TapeCallGraph,
                 @text_only : Bool = false, @order : String? = nil)
  end

  def self.order_probes?
    ENV["RIS_SHRINK_ORDER"]? == "all"
  end

  private def summary(target : Def) : Summary?
    # Every summary read while solving is a dependency: the caller is
    # solved again when it changes. The call graph alone misses some
    # (a `new` reading its `initialize`), and a missed one left a stale
    # summary that depended on the order defs were solved in.
    if (caller = @solving) && caller != target.object_id
      (@summary_callers[target.object_id] ||= Set(UInt64).new) << caller
    end
    @text_only ? @reset_summaries[target.object_id]? :
      @graph.effects[target.object_id]?.try(&.shrink)
  end

  private def save_summary(target : Def, value : Summary)
    if @text_only
      @reset_summaries[target.object_id] = value
    else
      @graph.effects[target.object_id].shrink = value
    end
  end

  @solving : UInt64?
  @owned_defs : Hash(Type, Array(Def))? = nil

  WHOLE = ["*"]

  # What an unknown proc can do to a value it is handed: only what that
  # value's own methods do, or the methods of what they hand out (a
  # getter's field, a returned value). It cannot touch a private field
  # but through a method, so a method's summary says which fields it
  # shrinks (*retain* false) or retains (*retain* true). Nil: nothing;
  # WHOLE: the whole value; else those fields. Storage (Array, Hash,
  # Builder, RisTree), pointers, procs, modules, abstract and virtual
  # types, runtime methods and anything unknown are WHOLE. A summary read
  # while solving makes this def solved again when it changes.
  private def handed_effect(type : Type?, retain : Bool,
                            seen = Set(Type).new) : Array(String)?
    return WHOLE unless type
    type = type.remove_typedef
    if type.is_a?(UnionType)
      names = [] of String
      type.union_types.each do |member|
        found = handed_effect(member, retain, seen)
        return WHOLE if found == WHOLE
        names.concat(found) if found
      end
      return names.empty? ? nil : names.uniq
    end
    return nil if type.is_a?(NilType) || type.is_a?(BoolType) ||
                  type.is_a?(CharType) || type.is_a?(IntegerType) ||
                  type.is_a?(FloatType) || type.is_a?(SymbolType) ||
                  type.is_a?(EnumType)
    name = type_name(type)
    # A String is immutable, but a proc may keep it.
    return (retain ? WHOLE : nil) if name == "String"
    return WHOLE if storage_type?(type) || name.starts_with?("Pointer(") ||
                    name.starts_with?("Slice(") || name.includes?("View(") ||
                    name == "String::Span" || name.starts_with?("Array::Link(")
    return WHOLE if type.is_a?(ProcInstanceType) || type.is_a?(VirtualType) ||
                    type.is_a?(VirtualMetaclassType) || type.abstract? ||
                    type.module? || !type.is_a?(InstanceVarContainer)
    # A type with no fields holds no storage to shrink or keep.
    return nil if type.instance_vars.empty? && !type.is_a?(GenericClassInstanceType)
    # A type met again is being decided further up.
    return nil unless seen.add?(type)
    names = [] of String
    # Object, Reference, Value and Struct give every type the same generic
    # methods (identity, hashing, inspection, dup): none frees or keeps
    # storage.
    owners = ([type] + type.ancestors).reject do |owner|
      {"Object", "Reference", "Value", "Struct"}.includes?(type_name(owner))
    end
    owners.each do |owner|
      # A runtime body is opaque: no summary says what it does.
      owner.defs.try &.each_value do |items|
        return WHOLE if items.any? { |item| TapeRules.runtime?(@program, item.def.location) }
      end
      owned_defs[owner]?.try &.each do |method|
        # A constructor runs on a new value, never on one handed over.
        next if method.name == "initialize"
        if caller = @solving
          (@summary_callers[method.object_id] ||= Set(UInt64).new) << caller
        end
        found = summary(method)
        return WHOLE unless found
        roots = retain ? found.retains : found.shrinks.keys + found.grows.keys
        roots.each do |root|
          # Another parameter's effect belongs to that value.
          path = relative_path(root, found.seeds[0])
          next unless path
          return WHOLE if path.empty?
          names << path[0]
        end
        # What a method hands out of the value (its result views a field)
        # is open to the proc as well.
        if handed_effect(method.type?, retain, seen)
          (found.result.roots + found.result.views.map(&.root)).each do |root|
            path = relative_path(root, found.seeds[0])
            names << path[0] if path && !path.empty?
          end
        end
      end
    end
    names.empty? ? nil : names.uniq
  end

  # What a proc's *index*th parameter is declared as; nil when unknown.
  private def proc_argument_type(target : Def, index : Int32) : Type?
    target.args[index]?.try(&.type?) ||
      target.owner?.as?(ProcInstanceType).try(&.arg_types[index]?)
  end

  # Known owner types distinguish repeated names while recursive paths
  # fold onto the same typed ancestor, just as ordinary field roots do.
  private def contract_roots(roots : Array(UInt64),
                             paths : Array(Array(String)), env : Env)
    roots.flat_map do |root|
      paths.flat_map do |path|
        aliases(path.reduce(root) { |r, name| field_root(r, name) }, env)
      end
    end.uniq
  end

  private def handed_field(root : UInt64, name : String) : UInt64
    field_root(root, name)
  end

  private def owned_defs : Hash(Type, Array(Def))
    @owned_defs ||= begin
      map = Hash(Type, Array(Def)).new
      @graph.defs.each_value do |method|
        owner = method.owner?
        (map[owner] ||= [] of Def) << method if owner
      end
      map
    end
  end
  @summary_callers = Hash(UInt64, Set(UInt64)).new

  # Calls in lexical callbacks execute in the enclosing environment too.
  class Dependencies < Visitor
    def initialize(@graph : TapeCallGraph, @caller : UInt64,
                   @callers : Hash(UInt64, Set(UInt64)))
    end

    def visit(node : Call)
      if expanded = node.expanded
        expanded.accept self
        return false
      end
      @graph.targets(node).try &.each do |target|
        (@callers[target.object_id] ||= Set(UInt64).new) << @caller
      end
      true
    end

    def visit(node : ProcLiteral)
      node.def.body.accept self
      false
    end

    def visit(node : Def)
      false
    end

    def visit(node : ASTNode)
      true
    end
  end

  WIDEN_AFTER = 64

  # The order solve visits defs in: callees first (a depth-first
  # post-order over the call graph, roots in definition order).
  private def solve_order(callers : Hash(UInt64, Set(UInt64))) : Array(Def)
    defs = @graph.defs.values
    case @order || ENV["RIS_SHRINK_ORDER"]?
    when "definition" then return defs
    when "reverse"    then return defs.reverse
    end
    callees = Hash(UInt64, Array(UInt64)).new
    callers.each do |callee, ids|
      ids.each { |id| (callees[id] ||= [] of UInt64) << callee }
    end
    order = [] of Def
    seen = Set(UInt64).new
    defs.each do |root|
      next unless seen.add?(root.object_id)
      # An explicit stack: a deep call chain must not overflow ours.
      stack = [{root.object_id, 0}]
      until stack.empty?
        id, next_index = stack.last
        list = callees[id]?
        if list && next_index < list.size
          stack[-1] = {id, next_index + 1}
          callee = list[next_index]
          if @graph.defs.has_key?(callee) && seen.add?(callee)
            stack << {callee, 0}
          end
        else
          stack.pop
          order << @graph.defs[id]
        end
      end
    end
    order
  end

  # Debugging aid: every summary with its roots named by parameter path,
  # so two solve orders can be compared line by line. Two roots of one
  # path print once: the order may mint them differently.
  private def dump_summaries
    lines = @graph.defs.values.compact_map do |target|
      s = summary(target)
      next unless s
      name = ->(root : UInt64) do
        s.seeds.each_with_index do |seed, i|
          if path = relative_path(root, seed)
            return "p#{i}#{path.map { |part| ".#{part}" }.join}"
          end
        end
        "local"
      end
      value = ->(v : Value) do
        (v.roots.map { |r| name.call(r) }.sort +
          v.views.map { |w| "view#{w.index ? "[]" : ""}(#{name.call(w.root)})" }.sort).uniq.join(",")
      end
      owner = target.owner?.try { |o| type_name(o) } || "?"
      text = String.build do |io|
        io << owner << "#" << target.name << " " << target.location
        io << " shrinks=" << s.shrinks.keys.map { |r| name.call(r) }.sort
        io << " grows=" << s.grows.keys.map { |r| name.call(r) }.sort
        io << " result=[" << value.call(s.result) << "]"
        io << " stores=" << s.stores.map { |k, v| "#{name.call(k)}:[#{value.call(v)}]" }.sort
        io << " retains=" << s.retains.map { |r| name.call(r) }.sort
        io << " yields=" << s.yields.map { |v| value.call(v) }.sort
      end
      text
    end
    order = @order || ENV["RIS_SHRINK_ORDER"]?.try { |o| o == "all" ? nil : o }
    kind = @text_only ? "text" : "shrink"
    STDERR.puts "ORDER #{kind} #{order || "callee"}"
    lines.sort.each { |line| STDERR.puts "SUMMARY #{line}" }
  end

  # The size of every table a visit may read and later visits share: they
  # only grow, so an equal size means no visit added a fact.
  private def shared_facts
    {@global_roots.size, @global_ids.size, @pooled_roots.size,
     @parameter_roots.size, @default_roots.size, @fields.size,
     @parents.size, @root_types.size, @root_births.size,
     @root_scopes.size, @tape_kinds.size, @dead.size, @root_tapes.size,
     @root_tape_sets.size, @text_roots.size, @text_copies.size,
     @unmarked_texts.size, @runtime_made.size, @relevant_variables.size,
     @folded_roots.size, @reset_summaries.size, @yields_fresh.size,
     @yielded_roots.size, @made_texts.size, @yields_fresh_at.size,
     @keeps_block.size, @keeps_yield.size, @discards_yield.size,
     @dropped_tapes.size, @instance_makers.size, @copied_roots.size,
     @growth_fallbacks.size, @handed.size, @made_unions.size,
     @socket_errors_made.size, @answers_made.size,
     @made_struct_calls.size, @allocating_structs.size,
     @made_structs.size, @past_owner.size}
  end

  def solve
    @graph.defs.each_value do |target|
      seeds = Array(UInt64).new(target.args.size + 1) { fresh }
      @parameter_roots.concat(seeds)
      save_summary(target, Summary.new(seeds, Hash(UInt64, String).new, EMPTY))
    end
    callers = Hash(UInt64, Set(UInt64)).new
    @graph.defs.each_value do |target|
      target.body.accept Dependencies.new(@graph, target.object_id, callers)
    end
    # Callees before callers: most callers are then solved once, on their
    # callees' final summaries. The fixed point must not depend on the
    # order; RIS_SHRINK_ORDER=definition|reverse picks another one so
    # test/cli/shrink_order.sh can prove that.
    order = solve_order(callers)
    dirty = @graph.defs.keys.to_set
    # Each visit answers from the callees' current summaries alone, so the
    # fixed point is the same in any order: kept answers from earlier
    # visits held what an unsolved callee once seemed to do. A def visited
    # WIDEN_AFTER times keeps them, so a cycle that does not settle ends.
    visits = Hash(UInt64, Int32).new(0)
    # A round that settles ends with a sweep over every def, and only a
    # quiet one ends the solve: a summary read before its callee settled,
    # through an edge neither the call graph nor the reads above record,
    # is read again, so the answer cannot depend on the order.
    # A visit is a function of the summaries it reads (each read is a
    # recorded edge) and the shared root facts. A sweep skips a def when
    # no summary it read changed and no visit added a fact since its last
    # visit began: that visit would give the same answer again.
    full = false
    tick = 0
    facts_at = 0
    stale = Set(UInt64).new
    visited_at = Hash(UInt64, Int32).new(0)
    loop do
      changed = false
      order.each do |target|
        next unless dirty.delete(target.object_id)
        widen = (visits[target.object_id] += 1) > WIDEN_AFTER
        next if full && !widen && !stale.delete(target.object_id) &&
                facts_at < visited_at[target.object_id]
        stale.delete(target.object_id)
        tick += 1
        visited_at[target.object_id] = tick
        facts = shared_facts
        @root_sets.clear
        @solving = target.object_id
        @relevant_names = relevant_variables(target.body)
        old = summary(target).not_nil!
        old_kinds = @store_kinds[target.object_id]?.try(&.dup)
        # What this visit stores, from the current summaries alone.
        unless widen
          @store_kinds.delete(target.object_id)
          @store_sites.delete(target.object_id)
        end
        @uses.clear
        @shrinks.clear
        @contract_refills.clear
        @returns = EMPTY
        @yield_values = [] of Value
        @yield_slots = Hash(UInt64, Value).new
        @kept_returns = EMPTY
        @retains.clear
        env = seed_env(target, old.seeds)
        result = merge(value(target.body, env), @returns)
        effects = widen ? old.shrinks.dup : Hash(UInt64, String).new
        grows = widen ? old.grows.dup : Hash(UInt64, String).new
        @shrinks.each do |effect|
          destination = effect.growth ? grows : effects
          # The shortest chain, then the first by text: a recursive
          # def's chain grows each visit and must not keep it unsettled.
          effect.roots.each do |root|
            known = destination[root]?
            destination[root] = effect.chain if known.nil? ||
              {effect.chain.size, effect.chain} < {known.size, known}
          end
        end
        # Local allocations cannot be exported as parameter effects.
        effects.reject! { |root, _| translate(root, old, old.seeds.map { |r| Value.new([r], [] of View) }).empty? }
        grows.reject! do |root, _|
          translate(root, old, old.seeds.map do |r|
            Value.new([r], [] of View)
          end).empty?
        end
        result = Value.new(result.roots, result.views.map { |v| View.new(v.root, 0, index: v.index) })
        stores = widen ? old.stores.dup : Hash(UInt64, Value).new
        yielded_slots = env.slots.dup
        @yield_slots.each do |root, contents|
          yielded_slots[root] = merge(yielded_slots[root]? || EMPTY, contents)
        end
        yielded_slots.each do |root, contents|
          inputs = old.seeds.map { |r| Value.new([r], [] of View) }
          next if translate(root, old, inputs).empty? &&
                  !contains_root?(result.roots, root) &&
                  !@yield_values.any? { |v| contains_root?(v.roots, root) }
          canonical = Value.new(contents.roots, contents.views.map { |v| View.new(v.root, 0, index: v.index) })
          # Past WIDEN_AFTER a summary only grows, or the solve can flip.
          stores[root] = widen ? merge(stores[root]? || EMPTY, canonical) : canonical
        end
        if widen
          old.yields.each_with_index do |v, i|
            while @yield_values.size <= i
              @yield_values << EMPTY
            end
            @yield_values[i] = merge(@yield_values[i], v)
          end
        end
        updated = Summary.new(old.seeds, effects,
          widen ? merge(old.result, result) : result, stores,
          widen ? (old.retains + @retains).uniq : @retains.uniq, grows, @yield_values.map do |v|
            Value.new(v.roots, v.views.map do |borrow|
              borrow.copy_with(born: 0, guards: Guards.new)
            end)
          end)
        if updated != old || @store_kinds[target.object_id]? != old_kinds
          changed = true
          {callers, @summary_callers}.each do |edges|
            edges[target.object_id]?.try do |ids|
              dirty.concat(ids)
              stale.concat(ids)
            end
          end
          STDERR.puts "DBG missed edge: #{target.owner?.try { |o| type_name(o) }}##{target.name} #{target.location}" if full && ENV["RIS_DBG"]?
        end
        facts_at = tick if shared_facts != facts
        save_summary(target, updated)
      end
      if !changed && !full
        full = true
        dirty = @graph.defs.keys.to_set
        next
      end
      break unless changed
      full = false
    end
    @solving = nil
    dump_summaries if ENV["RIS_DBG_SUMMARY"]?
    return if @text_only || @order
    # Keep field effects precise across artifact boundaries.
    @graph.defs.each_value do |target|
      next if target.is_a?(External)
      summary = summary(target).not_nil!
      effect = @graph.effects[target.object_id]
      shrink_paths = TapeCallGraph::Contract::Paths.new
      grow_paths = TapeCallGraph::Contract::Paths.new
      result_paths = TapeCallGraph::Contract::Paths.new
      stores = [] of TapeCallGraph::Contract::Store
      flags = summary.seeds.map_with_index do |seed, index|
        bits = 0
        shrinks = summary.shrinks.keys.compact_map do |r|
          relative_path(r, seed)
        end.uniq
        grows = summary.grows.keys.compact_map do |r|
          relative_path(r, seed)
        end.uniq
        unless shrinks.empty?
          bits |= TapeCallGraph::Contract::SHRINK
          shrink_paths[index] = shrinks
        end
        unless grows.empty?
          bits |= TapeCallGraph::Contract::GROW
          grow_paths[index] = grows
        end
        result_roots = summary.result.roots + summary.result.views.map(&.root)
        # A returned holder may carry the dependency in a nested slot.
        summary.stores.each do |root, contents|
          if contains_root?(summary.result.roots, root)
            result_roots.concat(contents.roots + contents.views.map(&.root))
          end
        end
        # Which of its fields: a reader answering a view of its builder
        # field answers no text the call made (std/socket's DnsLookup#keep).
        returned = result_roots.compact_map { |r| relative_path(r, seed) }.uniq
        unless returned.empty?
          bits |= TapeCallGraph::Contract::RESULT
          result_paths[index] = returned unless returned.any?(&.empty?)
        end
        # Keep a receiver store distinct from an unbounded escape. The
        # consumer can check the receiver's scope even without the body.
        retained = summary.retains.any? { |r| relative_path(r, seed) }
        summary.stores.each do |destination, contents|
          next unless source_roots(contents).any? { |r| relative_path(r, seed) }
          local_result = contains_root?(summary.result.roots, destination) &&
            translate(destination, summary, summary.seeds.map do |r|
              Value.new([r], [] of View)
            end).empty?
          next if local_result
          if relative_path(destination, summary.seeds[0])
            # The receiver's data kept in its own fields stays with it.
            bits |= TapeCallGraph::Contract::STORE_SELF unless index == 0
          else
            destinations = summary.seeds.map_with_index do |other, i|
              path = relative_path(destination, other)
              path ? {i, path} : nil
            end.compact
            if destinations.empty?
              retained = true
            else
              source_roots(contents).each do |root|
                if path = relative_path(root, seed)
                  destinations.each do |other, destination_path|
                    stores << {index, path, other, destination_path}
                  end
                end
              end
            end
          end
        end
        bits |= TapeCallGraph::Contract::RETAIN if retained
        bits |= TapeCallGraph::Contract::SUSPEND if effect.suspension
        bits
      end
      origin = target.iyi_origin || target
      # Default/named/splat expansions can reorder or omit arguments. A
      # signature is in the written order, never the expansion's order.
      if !origin.same?(target)
        order = [0] + origin.args.map do |arg|
          target.args.index { |actual| actual.name == arg.name }.try { |i| i + 1 }
        end
        [shrink_paths, grow_paths, result_paths].each do |paths|
          mapped = TapeCallGraph::Contract::Paths.new
          order.each_with_index do |old, i|
            mapped[i] = paths[old] if old && paths.has_key?(old)
          end
          paths.clear
          paths.merge!(mapped)
        end
        stores = stores.compact_map do |entry|
          source = order.index(entry[0])
          destination = order.index(entry[2])
          source && destination ? {source, entry[1], destination, entry[3]} : nil
        end
        flags = [flags[0]] + origin.args.map do |arg|
          index = target.args.index { |actual| actual.name == arg.name }
          # An expansion that leaves the parameter out makes its default
          # itself: nothing of the caller's is passed there.
          index ? flags[index + 1] : 0
        end
      end
      checked = TapeCallGraph::Contract.new(flags, effect.allocation, effect.suspension,
        shrink_paths, grow_paths, stores.uniq, result_paths)
      if old = origin.ris_call_contract
        checked = checked.join(TapeCallGraph::Contract.decode(old))
      end
      origin.ris_call_contract = checked.encode
    end
  end

  # Reuse solved holder/call provenance without issuing scope refusals;
  # the lexical checker retains its diagnostics for unproved stores.
  private def collect_program_stores(node : ASTNode)
    @collect_program_stores = true
    @graph.defs.each_value do |target|
      check(target.body, seed_env(target, summary(target).not_nil!.seeds),
        target, provenance_only: true)
    end
    check(node, provenance_only: true)
    @collect_program_stores = false
  end

  def run(node : ASTNode)
    @graph.defs.each_value do |target|
      # The generated helper consumes the field after its rebinding.
      # Check its effect and input at that call site, where the new
      # field value's provenance is available.
      next if @text_only && target.name.starts_with?("__ris_text_reset_") && target.args.empty?
      # @[TapeUnsafe] lets a body hold pointers, not keep freed scratch.
      check(target.body, seed_env(target, summary(target).not_nil!.seeds,
        owner_aliases: true), target)
    end
    check(node)
    @program.const_initializers.each { |i| check(i.value) }
    @program.class_var_initializers.each { |i| check(i.node) }
    if first = @first_refusal
      first[0].raise first[1]
    end
  end

  private def root_name(root : UInt64) : String
    if parent = @parents[root]?
      "#{root_name(parent[0])}.#{parent[1]}"
    else
      @root_types[root]?.try(&.to_s) || "tape"
    end
  end

  private def root_type(root : UInt64) : Type?
    if type = @root_types[root]?
      return type
    end
    if parent = @parents[root]?
      type = one_class(root_type(parent[0]))
      if type.is_a?(InstanceVarContainer)
        return type.instance_vars[parent[1]]?.try(&.type?)
      end
    end
    nil
  end

  # Root arrays are immutable values. Index large ones by identity, keeping
  # the array alive alongside its index so an identity cannot be reused.
  # Clear the cache at definition boundaries to bound its lifetime.
  @root_sets = Hash(UInt64, Tuple(Array(UInt64), Set(UInt64))).new

  # A root's parent is set once, when it is made: its ancestry never
  # changes, so the cache lives as long as the checker.
  @root_ancestry = Hash(UInt64, Array(UInt64)).new

  private def ancestry(root : UInt64) : Array(UInt64)
    @root_ancestry[root] ||= begin
      path = [root]
      while parent = @parents[root]?
        root = parent[0]
        path << root
      end
      path
    end
  end

  private def contains_root?(roots : Array(UInt64), root : UInt64) : Bool
    return false if roots.empty?
    return ancestry(root).includes?(roots.first) if roots.size == 1
    if roots.size > 8
      indexed = @root_sets[roots.object_id] ||= {roots, roots.to_set}
      ancestry(root).any? { |parent| indexed[1].includes?(parent) }
    else
      ancestry(root).any? { |parent| roots.includes?(parent) }
    end
  end

  private def check(body : ASTNode, env = Env.new, owner : Def? = nil,
                    provenance_only = false)
    @relevant_names = relevant_variables(body)
    @root_sets.clear
    @uses.clear
    @shrinks.clear
    @contract_refills.clear
    @marks.clear
    @late_pairs.clear
    @returns = EMPTY
    @kept_returns = EMPTY
    @checking = !provenance_only
    @construction_roots = owner && TapeScopeChecker.constructor?(owner) ?
      (env["self"]? || EMPTY).roots : [] of UInt64
    @unproved.clear
    @scopes.clear
    # Constructors build their locals and fields in the caller's scope.
    @scopes << owner.object_id if owner && !TapeScopeChecker.constructor?(owner)
    @root_scopes.clear
    @root_births.clear
    @tape_blocks.clear
    @root_tapes.clear
    @root_tape_sets.clear
    @dead.clear
    @leaving = nil
    # A marked def frees its scratch when it ends (SPEC 1.1).
    marked = owner && !TapeScopeChecker.constructor?(owner) &&
             summary_marked?(owner)
    if owner && marked
      @tape_blocks << owner.object_id
      @tape_kinds[owner.object_id] = "def"
    end
    live = (env.vars.values + env.slots.values).flat_map(&.roots).to_set
    @root_types.select! { |root, _| live.includes?(root) }
    if @text_only && owner && (type = owner.owner?).is_a?(InstanceVarContainer)
      # Checking a method starts with existing field contents. Seed the
      # unknown old borrow on both branch paths; a definite store kills
      # it, while a store on only one path cannot erase the other path.
      @program.ris_growing_field_names.each do |name|
        next unless TapeChecker.possible_string?(type.instance_vars[name]?.try(&.type?))
        (env["self"]? || EMPTY).roots.each do |root|
          slot = field_root(root, name)
          companion = field_root(root, "@__ris_text_#{name.lchop('@')}")
          env.slots[slot] = Value.new([] of UInt64, [View.new(companion, 0)])
        end
      end
    end
    last = value(body, env)
    return if provenance_only
    result = merge(last, @returns)
    if owner && !TapeScopeChecker.constructor?(owner)
      if marked
        # A String that ends a def whose result is a union with String
        # moves down; the rest is checked.
        leaving = result
        if union_with_text?(owner.type?) || owner.type?.try { |t| one_text_struct?(t.remove_typedef) }
          leaving = merge(moved_text?(body) || ends_in_return?(body) ? EMPTY : last, @kept_returns)
        end
        # A def answering Nil drops its last value: nothing leaves.
        unless owner.type?.try(&.nil_type?)
          check_leaving(owner.object_id, leaving, env, owner.type?, owner)
        end
        @leaving = owner.object_id
      end
      boundary = fresh
      @root_scopes[boundary] = [] of UInt64
      check_store(boundary, stored(result, env), body)
      @leaving = nil
    end
    @checking = false
    @shrinks.each_with_index do |shrink, s|
      if shrink.growth
        next unless shrink.roots.any? do |root|
          @pooled_roots.includes?(root) ||
            (parameter_root?(root) && !class_field_root?(root) &&
             possible_array?(@text_only ? root_type(root) : @root_types[root]?))
        end
      end
      late = @late_pairs[s]? || [] of Use
      (@uses.size + late.size).times do |i|
        # Round 2's uses follow, derived from round 1 (final_round).
        use = i < @uses.size ? @uses[i] : late[i - @uses.size]
        next unless use
        if i < @uses.size
          next if i < shrink.at
          next if (last = shrink.last_use) && i >= last
          next unless compatible?(shrink.guards, use.guards)
        end
        # A holder used whole carries its fields' storage; what it holds
        # through an object reference is that object's own to refill.
        if live = use.views.find { |view| !(shrink.growth && view.index) && view.born <= shrink.at && compatible?(view.guards, shrink.guards) && contains_root?(shrink.roots, view.root) && !through_object?(view.root, use.roots, object_type?(use.node.type?)) }
          action = shrink.growth ? "grow a pool run" : "shrink tape storage"
          shrink.node.raise "cannot #{action} with a live view " \
                            "of #{root_name(live.root)} while shrinking " \
                            "#{shrink.roots.map { |r| root_name(r) }.join(", ")}, " \
                            "used at #{use.node.location}#{use.holder.empty? ? "" : " " + use.holder} via #{shrink.chain}: copy the view first " \
                            "with copy_to(owner), finish using it before " \
                            "shrinking, or keep an index instead of a view"
        end
      end
    end
    if !@text_only && (call = @unproved.first?)
      call.raise "cannot prove opaque callback retain/escape effects; " \
                 "use a directly known callback inside the owning scope, " \
                 "or pass independently owned data instead of tape views"
    end
  end

  # Types are fixed after semantic cleanup; classify each identity once.
  @type_names = Hash(Type, String).new

  private def type_name(type : Type) : String
    @type_names[type] ||= type.to_s
  end

  @storage_type_cache = Hash(Type, Bool).new

  private def storage_type?(type : Type?) : Bool
    return storage_type_uncached(type) unless type
    @storage_type_cache.fetch(type) do
      @storage_type_cache[type] = storage_type_uncached(type)
    end
  end

  @reference_type_cache = Hash(Type, Bool).new

  private def reference_type?(type : Type?) : Bool
    return reference_type_uncached(type) unless type
    @reference_type_cache.fetch(type) do
      @reference_type_cache[type] = reference_type_uncached(type)
    end
  end

  @value_holder_cache = Hash(Type, Bool).new

  private def value_holder?(type : Type?) : Bool
    return value_holder_uncached(type) unless type
    @value_holder_cache.fetch(type) do
      @value_holder_cache[type] = value_holder_uncached(type)
    end
  end

  @proc_type_cache = Hash(Type, Bool).new

  private def proc_type?(type : Type?) : Bool
    return proc_type_uncached(type) unless type
    @proc_type_cache.fetch(type) do
      @proc_type_cache[type] = proc_type_uncached(type)
    end
  end

  private def storage?(node : ASTNode) : Bool
    storage_type?(node.type?)
  end

  private def storage_type_uncached(type : Type?) : Bool
    name = type.try { |t| type_name(t.remove_typedef) } || ""
    name == "String::Builder" || name.starts_with?("Array(") ||
      name.starts_with?("Hash(") || name.starts_with?("RisTree(")
  end

  private def reference?(node : ASTNode) : Bool
    reference_type?(node.type?)
  end

  private def reference_type_uncached(type : Type?) : Bool
    return true if storage_type?(type)
    return false unless type
    name = type_name(type.remove_typedef)
    # The type's own name, not its module's: std/iterator's Stop is a
    # plain value.
    own = name.split('(').first.split("::").last
    name == "String" || name == "String::Span" || name.starts_with?("Array::Link(") || name.includes?("View(") || own.includes?("Iterator") ||
      name.starts_with?("Pointer(") || !!TapeChecker.tape_in(@program, type)
  end

  private def merge(a : Value, b : Value) : Value
    return a if a == b
    if a == EMPTY && b == EMPTY
      EMPTY
    else
      Value.new((a.roots + b.roots).uniq, (a.views + b.views).uniq,
        (a.procs + b.procs).uniq, a.unknown_proc || b.unknown_proc)
    end
  end

  # Joins an If's two branch values. A view only one branch holds lives
  # only on that path: it takes the branch's guard, so a shrink on the
  # other path (whose slot dropped the view) never pairs with it.
  private def merge_branches(a : Value, b : Value, choice : UInt64) : Value
    return merge(a, b) if a.views == b.views
    # Keyed lookups: a value with thousands of views made this quadratic.
    keys_a = a.views.map { |y| {y.root, y.born, y.index} }.to_set
    keys_b = b.views.map { |y| {y.root, y.born, y.index} }.to_set
    only = ->(v : Value, other_keys : Set({UInt64, Int32, Bool}), side : Bool) do
      v.views.map do |x|
        next x if other_keys.includes?({x.root, x.born, x.index})
        next x if x.guards.any? { |g| g[0] == choice }
        x.copy_with(guards: x.guards + [{choice, side}])
      end
    end
    Value.new((a.roots + b.roots).uniq, (only.call(a, keys_b, true) + only.call(b, keys_a, false)).uniq,
      (a.procs + b.procs).uniq, a.unknown_proc || b.unknown_proc)
  end

  # Back edges forget branch choices: the next round can take another
  # branch. Birth positions are canonical while solving, chronological
  # while checking. Allocation roots are AST identities, so this lattice
  # (roots, view roots and proc identities) is finite.
  private def loop_env(env : Env, born : Int32? = nil) : Env
    transform = ->(v : Value) do
      if v.views.empty?
        v
      else
        Value.new(v.roots, v.views.map { |x|
          View.new(x.root, born ? Math.min(born, x.born) : x.born,
            @guards.dup, x.index)
        }.uniq, v.procs, v.unknown_proc)
      end
    end
    Env.new(env.vars.transform_values { |v| transform.call(v) },
      env.slots.transform_values { |v| transform.call(v) })
  end

  private def join_env(a : Env, b : Env) : Env
    result = a.dup
    b.vars.each { |key, v| result[key] = merge(result[key]? || EMPTY, v) }
    b.slots.each { |key, v| result.slots[key] = merge(result.slots[key]? || EMPTY, v) }
    result
  end

  # Nonzero while a loop's settling rounds walk: their events are dropped.
  @settling = 0
  # Marks for the entry views of a final round: born -1 - i is mark i.
  @marks = [] of Tuple(String | UInt64, Int32)
  # Round 2's pairs, derived from round 1: shrink index => uses.
  @late_pairs = Hash(Int32, Array(Use)).new

  private def mark_value(v : Value, source : String | UInt64) : Value
    return v if v.views.empty?
    Value.new(v.roots, v.views.map do |x|
      @marks << {source, x.born}
      x.copy_with(born: -@marks.size)
    end, v.procs, v.unknown_proc)
  end

  # A mark's real birth, through marks of outer rounds kept as marks.
  private def unmark(born : Int32, from : Int32) : Int32
    while born < 0 && -born - 1 >= from
      born = @marks[-born - 1][1]
    end
    born
  end

  private def unmark_value(v : Value, from : Int32) : Value
    return v unless v.views.any? { |x| x.born < 0 && -x.born - 1 >= from }
    Value.new(v.roots, v.views.map { |x| x.copy_with(born: unmark(x.born, from)) }.uniq,
      v.procs, v.unknown_proc)
  end

  private def unmark_env(env : Env, from : Int32) : Env
    Env.new(env.vars.transform_values { |v| unmark_value(v, from) },
      env.slots.transform_values { |v| unmark_value(v, from) })
  end

  # Walks a loop's one final round from its settled head. Round 2 is
  # not walked: its uses are round 1's read from round 1's end state,
  # and their pairs with round 1's shrinks are kept for the final pass.
  private def final_round(body : ASTNode, cond : ASTNode?,
                          head : Env) : Tuple(Value, Env)
    # What round 1 makes is born after every entry view.
    @uses << nil
    a = @uses.size - 1
    shrink_start = @shrinks.size
    from = @marks.size
    round = Env.new(head.vars.map { |k, v| {k, mark_value(v, k)} }.to_h,
      head.slots.map { |k, v| {k, mark_value(v, k)} }.to_h)
    # The loop condition lends an owner's field until this round ends.
    # Re-reading the getter after a clear must not create a new borrow.
    previous = @condition_storage
    fields = [] of UInt64
    @condition_storage = fields
    value(cond, round) if cond
    @condition_storage = previous
    outer_storage = @loop_storage
    @loop_storage += fields.uniq.map { |r| view(r) }
    result = value(body, round)
    @loop_storage = outer_storage
    late_pairs(a, shrink_start, from, round) if @checking
    (a...@uses.size).each do |i|
      use = @uses[i]
      next unless use
      next unless use.views.any? { |x| x.born < 0 && -x.born - 1 >= from }
      @uses[i] = use.copy_with(views: use.views.map { |x| x.copy_with(born: unmark(x.born, from)) })
    end
    @returns = unmark_value(@returns, from)
    @kept_returns = unmark_value(@kept_returns, from)
    result = unmark_value(result, from)
    round = unmark_env(round, from)
    {result, loop_env(round)}
  end

  # Round 2's uses of views carried from round 1, paired with round 1's
  # shrinks by the final pass's rule.
  private def late_pairs(a : Int32, shrink_start : Int32, from : Int32,
                         finish : Env) : Nil
    shrinks = (shrink_start...@shrinks.size).select { |i| @shrinks[i].last_use.nil? }
    return if shrinks.empty?
    b = @uses.size
    (a...b).each do |i|
      use = @uses[i]
      next unless use
      next unless use.views.any? { |x| x.born < 0 && -x.born - 1 >= from }
      views = [] of View
      use.views.each do |x|
        if x.born < 0 && -x.born - 1 >= from
          source = @marks[-x.born - 1][0]
          carried = source.is_a?(String) ? finish[source]? : finish.slots[source]?
          carried.try &.views.each do |w|
            # The carried view keeps the round-1 path that left it.
            views << View.new(w.root, unmark(w.born, from), x.guards + w.guards, w.index)
          end
        elsif x.born <= a
          views << x
        end
      end
      next if views.empty?
      views.uniq!
      shrinks.each do |s|
        shrink = @shrinks[s]
        next unless compatible?(shrink.guards, use.guards)
        if live = views.find { |view| !(shrink.growth && view.index) && view.born <= shrink.at && compatible?(view.guards, shrink.guards) && contains_root?(shrink.roots, view.root) }
          (@late_pairs[s] ||= [] of Use) << use.copy_with(views: [live])
        end
      end
    end
  end

  private def loop_value(body : ASTNode, env : Env,
                         cond : ASTNode? = nil, kind = "loop round",
                         fresh_args : Array(Var)? = nil) : Value
    @scopes << body.object_id
    # A marked body frees its scratch at its end (SPEC 1.1).
    scoped = !TapeScopeChecker.parts(body).nil?
    if scoped
      @tape_blocks << body.object_id
      @tape_kinds[body.object_id] = kind
    end
    fresh_args.try &.each do |arg|
      @root_types[arg.object_id] = arg.type
      @yielded_roots << arg.object_id
      @root_scopes[arg.object_id] = @scopes.dup
      note_fresh(arg.object_id)
    end
    start = @uses.size
    shrink_start = @shrinks.size
    returns = @returns
    kept_returns = @kept_returns
    entry = loop_env(env, start)
    if @settling > 0
      # A settling round keeps no events: one walk is enough, the outer
      # settling loop repeats it until nothing changes.
      round = entry.dup
      value(cond, round) if cond
      result = value(body, round)
      joined = join_env(entry, round)
    else
      head = entry
      loop do
        round = head.dup
        @settling += 1
        begin
          value(cond, round) if cond
          value(body, round)
        ensure
          @settling -= 1
        end
        # Join with the last head, not the entry: a round that rebinds a
        # variable must not drop what earlier rounds made live, or the
        # state swings back and forth and never settles.
        updated = loop_env(join_env(head, round), start)
        # Speculative rounds establish the environment, not event order.
        @uses.truncate(0, start)
        @shrinks.truncate(0, shrink_start)
        @returns = returns
        @kept_returns = kept_returns
        break if updated == head
        head = updated
      end
      result, round = final_round(body, cond, head)
      # A while condition is evaluated once more on the exit edge.
      value(cond, round) if cond
      joined = join_env(head, round)
    end
    joined.vars.each { |key, v| env[key] = v }
    joined.slots.each { |key, v| env.slots[key] = v }
    @scopes.pop
    if scoped
      @tape_blocks.pop
      # A local first bound in the round to the round's data is gone
      # with the round: reading it after the loop is refused.
      if kind == "loop round" && @checking && !@text_only
        joined.vars.each do |key, v|
          next if key.starts_with?("#") || key.starts_with?("__")
          declaration = joined["#binding:#{key}"]?
          next unless declaration
          next unless declaration.roots.any? { |r| root_scope(r).includes?(body.object_id) }
          if source_roots(v).any? { |r| (blocks = root_tapes_of(r)) && blocks.includes?(body.object_id) }
            @dead[key] = body
          end
        end
      end
    end
    result
  end

  # A Hash keeps its key as it keeps its value.
  private def store_hash_key(node : Call, receiver : Value, args : Array(Value), env : Env) : Nil
    return unless node.name == "[]=" && args.size == 2
    return unless node.obj.try(&.type?).try { |t| type_name(t.remove_typedef).starts_with?("Hash(") }
    return unless reference?(node.args.first)
    store(receiver.roots.map { |r| field_root(r, "[]").as(UInt64) }, args.first, env, node, false)
  end

  # These runtime defs keep their last argument, with no summary to say
  # so: `insert`'s and `unshift`'s element and a Set's (SPEC 3.6).
  private def store_kept_argument(node : Call, receiver : Value, args : Array(Value), env : Env) : Nil
    return unless {"unshift", "insert", "add"}.includes?(node.name)
    type = node.obj.try(&.type?)
    return unless type
    name = type_name(type.remove_typedef)
    return unless name.starts_with?("Set(") ? node.name == "add" : (name.starts_with?("Array(") && node.name != "add")
    kept = args.last?
    return unless kept && node.args.last?.try { |arg| reference?(arg) } != false
    store(receiver.roots.map { |r| field_root(r, "[]").as(UInt64) }, kept, env, node, false)
  end

  private def fresh_block_args(node : Call, block : Block, targets : Array(Def)?,
                               yielded : Value, outer : Env) : Array(Var)?
    return nil unless @checking && !@text_only && node.name != "tape"
    return nil unless targets.try(&.any? { |t| yields_fresh?(t) })
    # Judged per argument: `yield name, joined` hands a view and a value
    # the def made; only the made one ends with the def's round.
    fresh = block.args.each_with_index.select do |arg, i|
      reference?(arg) && targets.not_nil!.any? { |t| yields_fresh_at(t).includes?(i) }
    end.map(&.[0]).to_a
    fresh.each do |arg|
      # A struct it yields is a source as well, not a plain value.
      @handed << arg.object_id
      outer[arg.name] = merge(yielded, Value.new([arg.object_id], [] of View))
    end
    fresh
  end

  @[NoInline]
  private def bind_yielded_fields(block : Block, targets : Array(Def)?,
                                  receiver : Value, args : Array(Value),
                                  named : Hash(String, Value), outer : Env)
    # A yielded holder's own scratch and its borrowed fields have
    # separate lifetimes (SPEC 3.1). Rebase both onto the block arg.
    precise = Hash(String, Value).new
    targets.try &.each do |target|
      next unless summary = summary(target)
      actuals = [receiver] + target.args.map_with_index do |arg, i|
        named[arg.external_name]? || args[i]? || EMPTY
      end
      block.args.each_with_index do |arg, i|
        next unless item = summary.yields[i]?
        mapping = summary.copy_with(result: item)
        mapped = translated(item, mapping, actuals, arg.object_id)
        precise[arg.name] = merge(precise[arg.name]? || EMPTY, mapped)
        summary.stores.each do |root, contents|
          next unless contains_root?(item.roots, root)
          destinations = translate(root, mapping, actuals, arg.object_id)
          incoming = translated(contents, mapping, actuals, arg.object_id)
          local = source_roots(contents).any? do |source|
            translate(source, mapping, actuals, arg.object_id).empty?
          end
          destinations.each do |destination|
            kept = local ? merge(incoming,
              Value.new([destination], [view(destination)])) : incoming
            outer.slots[destination] = merge(
              outer.slots[destination]? || EMPTY, kept)
          end
        end
      end
    end
    block.args.each_with_index do |arg, i|
      if targets.try(&.all? { |t| summary(t).try(&.yields[i]?) })
        outer[arg.name] = precise[arg.name]? || EMPTY
      end
    end
  end

  @[NoInline]
  private def yielded_value(node : Yield, env : Env) : Value
    yielded = EMPTY
    node.exps.each_with_index do |exp, i|
      item = value(exp, env)
      use(item, node)
      while @yield_values.size <= i
        @yield_values << EMPTY
      end
      yielded = merge(yielded, item)
      @yield_values[i] = merge(@yield_values[i], item)
      # A forwarded callback's slots disappear when its block ends.
      # Capture the fields at the yield, including every alternative.
      env.slots.each do |root, contents|
        next unless contains_root?(item.roots, root)
        @yield_slots[root] = merge(@yield_slots[root]? || EMPTY, contents)
      end
    end
    reference?(node) ? yielded : EMPTY
  end

  # Whether *target* yields tape data it made itself, or a view of it:
  # a stored block argument would outlive that data. A view of what the
  # caller handed in is no such data. Unknown allocation counts as made.
  @yields_fresh = Hash(UInt64, Bool).new
  @yielded_roots = Set(UInt64).new
  @made_texts = Set(UInt64).new

  # The positions of *target*'s yields that hand data it made.
  @yields_fresh_at = Hash(UInt64, Set(Int32)).new

  def yields_fresh_at(target : Def) : Set(Int32)
    return Set(Int32).new unless yields_fresh?(target)
    @yields_fresh_at[target.object_id]? || Set(Int32).new
  end

  def yields_fresh?(target : Def) : Bool
    id = target.object_id
    known = @yields_fresh[id]?
    return known unless known.nil?
    @yields_fresh[id] = false
    return false if target.is_a?(External)
    scan = YieldScan.new(self)
    loop do
      before = scan.names.size
      target.body.accept scan
      break if scan.names.size == before
    end
    @yields_fresh_at[id] = scan.fresh_at
    @yields_fresh[id] = scan.found
  end

  # Whether runtime *target* stores what its block answers into its
  # receiver (`self[key] = yield old`, Hash#update): the value moves down
  # from the block's round into the caller's scope (the runtime def has
  # no mark), and the receiver keeps it.
  @keeps_block = Hash(UInt64, Bool).new

  def keeps_block_value?(target : Def) : Bool
    id = target.object_id
    known = @keeps_block[id]?
    return known unless known.nil?
    return @keeps_block[id] = false if target.is_a?(External) ||
                                       !TapeRules.runtime?(@program, target.location)
    scan = BlockKeepScan.new
    target.body.accept scan
    @keeps_block[id] = scan.found
  end

  class BlockKeepScan < Visitor
    getter found = false

    def visit(node : Call)
      if {"[]=", "<<", "push", "unshift", "put"}.includes?(node.name) &&
         self_receiver?(node.obj) && node.args.last?.try { |arg| yielded?(arg) }
        @found = true
      end
      !@found
    end

    def visit(node : ASTNode)
      !@found
    end

    # The block's value itself, or one branch of a choice
    # (Hash#merge_in_place's `has_key?(key) ? (yield ...) : value`).
    private def yielded?(arg : ASTNode) : Bool
      case arg
      when Yield       then true
      when Expressions then arg.expressions.last?.try { |e| yielded?(e) } || false
      when If          then yielded?(arg.then) || yielded?(arg.else)
      else                  false
      end
    end

    private def self_receiver?(obj : ASTNode?) : Bool
      obj.nil? || obj.is_a?(Self) || (obj.is_a?(Var) && obj.name == "self")
    end
  end

  # Whether *target* keeps its block's value: `self[key] = yield v`, or
  # `<<`, push or add of it (Hash#update, put_if_absent). The value
  # is the block's, made in the caller's block round (SPEC 3.6).
  @keeps_yield = Hash(UInt64, Bool).new

  # Whether *target* drops its block's value: every `yield` is a
  # statement whose value nothing reads, as in `each`.
  @discards_yield = Hash(UInt64, Bool).new

  # `tape` calls whose value a statement drops.
  @dropped_tapes = Set(UInt64).new

  def discards_yield?(target : Def) : Bool
    @discards_yield.fetch(target.object_id) do
      found = false
      if !target.is_a?(External) && (body = target.body)
        scan = UsedYieldScan.new
        # The body's value is the def's answer, unless it answers nil.
        if target.return_type.try(&.to_s) == "Nil"
          scan.drop(body)
          scan.drop(UsedYieldScan.scoped_value(body) || body)
        end
        body.accept(scan)
        found = scan.yields && !scan.used
      end
      @discards_yield[target.object_id] = found
    end
  end

  class UsedYieldScan < Visitor
    getter used = false
    getter yields = false
    @dropped = Set(UInt64).new

    def drop(node : ASTNode) : Nil
      @dropped << node.object_id
    end

    # A marked def's body: `t = (body); t = __iyi_scope_result(m, t); t`.
    # The wrapped body, whose value is the def's answer.
    def self.scoped_value(body : ASTNode) : ASTNode?
      return nil unless body.is_a?(Expressions)
      exps = body.expressions
      exps.each_with_index do |exp, i|
        result = exps[i + 1]?
        next unless exp.is_a?(Assign) && result.is_a?(Assign)
        target = exp.target
        call = result.value
        next unless target.is_a?(Var) && result.target == target
        next unless call.is_a?(Call) && TapeScopeChecker.result?(call.name)
        return exp.value
      end
      nil
    end

    def visit(node : Expressions)
      last = node.expressions.size - 1
      node.expressions.each_with_index do |e, i|
        drop(e) if i < last || @dropped.includes?(node.object_id)
      end
      true
    end

    def visit(node : While)
      drop(node.body)
      true
    end

    def visit(node : If | Unless)
      if @dropped.includes?(node.object_id)
        drop(node.then)
        drop(node.else)
      end
      true
    end

    def visit(node : Yield)
      @yields = true
      @used ||= !@dropped.includes?(node.object_id)
      true
    end

    def visit(node : Call)
      if expanded = node.expanded
        drop(expanded) if @dropped.includes?(node.object_id)
        expanded.accept self
        return false
      end
      true
    end

    def visit(node : MacroIf | MacroFor | MacroExpression | MacroVerbatim)
      if expanded = node.expanded
        drop(expanded) if @dropped.includes?(node.object_id)
        expanded.accept self
      end
      false
    end

    def visit(node : Def | ProcLiteral)
      false
    end

    def visit(node : ASTNode)
      true
    end
  end

  def keeps_yield?(target : Def) : Bool
    @keeps_yield.fetch(target.object_id) do
      scan = KeptYieldScan.new
      target.body.accept(scan)
      @keeps_yield[target.object_id] = scan.found
    end
  end

  class KeptYieldScan < Visitor
    KEEPS = {"[]=", "<<", "push", "unshift", "add", "insert", "upsert"}
    getter found = false

    def self.yielded?(node : ASTNode?) : Bool
      case node
      when Yield       then true
      when Expressions then yielded?(node.expressions.last?)
      when If          then yielded?(node.then) || yielded?(node.else)
      else                  false
      end
    end

    def visit(node : Call)
      @found ||= KEEPS.includes?(node.name) && node.args.any? { |a| self.class.yielded?(a) }
      true
    end

    def visit(node : Assign)
      @found ||= node.target.is_a?(InstanceVar) && self.class.yielded?(node.value)
      true
    end

    def visit(node : ASTNode)
      true
    end
  end

  def yield_targets(node : Call) : Array(Def)
    @graph.targets(node) || [] of Def
  end

  def fresh_text?(node : ASTNode, names : Set(String)) : Bool
    case node
    when Var               then names.includes?(node.name)
    when StringInterpolation, ArrayLiteral, HashLiteral then reference?(node)
    when TupleLiteral      then node.elements.any? { |e| fresh_text?(e, names) }
    when Expressions       then node.expressions.last?.try { |e| fresh_text?(e, names) } || false
    when If                then fresh_text?(node.then, names) || fresh_text?(node.else, names)
    when Assign            then fresh_text?(node.value, names)
    when Cast, NilableCast then fresh_text?(node.obj, names)
    when Call
      return false unless reference?(node)
      return false if node.name == "copy_to"
      return made_union?(node) if made_union_type?(node.type?)
      obj = node.obj
      if obj && (VIEWS.includes?(node.name) || TEXT_VIEWS.includes?(node.name))
        return fresh_text?(obj, names)
      end
      return true if node.args.any? { |arg| fresh_text?(arg, names) }
      @graph.allocates?(node) || @graph.fresh?(node) || makes_instance?(node)
    else
      false
    end
  end

  # Whether the call runs a class's `new`, directly or in a def it calls:
  # the instance is on the running tape, though no allocation effect says
  # so (a `new` is a compiler primitive).
  @instance_makers = Hash(UInt64, Bool).new

  def makes_instance?(node : Call) : Bool
    return node.type?.try { |t| class_instance?(t.remove_typedef) } || false if node.name == "new"
    @graph.targets(node).try(&.any? { |t| def_makes_instance?(t) }) || false
  end

  private def def_makes_instance?(target : Def) : Bool
    id = target.object_id
    known = @instance_makers[id]?
    return known unless known.nil?
    @instance_makers[id] = false
    return false if target.is_a?(External) || TapeRules.runtime?(@program, target.location)
    scan = InstanceScan.new(self)
    target.body.accept scan
    @instance_makers[id] = scan.found
  end

  class InstanceScan < Visitor
    getter found = false

    def initialize(@checker : TapeShrinkChecker)
    end

    def visit(node : Call)
      if expanded = node.expanded
        expanded.accept self
        return false
      end
      @found ||= @checker.makes_instance?(node)
      !@found
    end

    def visit(node : ASTNode)
      !@found
    end
  end

  class YieldScan < Visitor
    getter names = Set(String).new
    getter found = false
    getter answered = false
    getter fresh_at = Set(Int32).new

    def initialize(@checker : TapeShrinkChecker)
    end

    def visit(node : Return)
      @answered ||= node.exp.try { |e| @checker.fresh_text?(e, names) } || false
      true
    end

    def visit(node : Assign)
      target = node.target
      names << target.name if target.is_a?(Var) && @checker.fresh_text?(node.value, names)
      true
    end

    def visit(node : Yield)
      node.exps.each_with_index do |e, i|
        if @checker.fresh_text?(e, names)
          @fresh_at << i
          @found = true
        end
      end
      true
    end

    def visit(node : Call)
      block = node.block
      # A block over what this def made sees it too: `made.each { |e| yield e }`.
      if block && (@checker.yield_targets(node).any? { |t| @checker.yields_fresh?(t) } ||
         node.obj.try { |obj| @checker.fresh_text?(obj, names) })
        block.args.each { |arg| names << arg.name }
      end
      true
    end

    def visit(node : ASTNode)
      true
    end
  end

  # A block value a runtime def keeps in its receiver (Hash#update) is
  # made at the call, in this scope: stored as `h[key] = value` would be.
  private def keep_block_value(node : Call, block : Block, block_value : Value,
                               receiver : Value, targets : Array(Def)?,
                               env : Env) : Nil
    return unless @checking && !@text_only
    return unless targets && targets.any? { |t| keeps_block_value?(t) }
    type = block.body.type?
    return unless type && TapeChecker.tape_in(@program, type)
    made = block.object_id
    @root_scopes[made] = @scopes.dup
    @root_types[made] = type
    @root_births[made] = @uses.size
    note_fresh(made)
    kept = Value.new([made], block_value.views)
    store(receiver.roots.map { |r| field_root(r, "[]").as(UInt64) }, kept,
      env, node, false)
  end

  # The scopes *root* was made in, outermost first.
  private def root_tapes_of(root : UInt64) : Array(UInt64)?
    declaration = root
    while true
      if blocks = @root_tape_sets[declaration]?
        return blocks
      end
      parent = @parents[declaration]?
      return nil unless parent
      declaration = parent[0]
    end
  end

  # A def's result or a block's value leaves *scope* through RESULT: a
  # String or Array made there moves down to the caller's boundary; any
  # other value made there would have to be copied out, which is refused
  # (SPEC 1.9). What it views from outside is checked as a store.
  # Roots a copy_to made: they are on their owner.
  @copied_roots = Set(UInt64).new
  @growth_fallbacks = Set(UInt64).new
  # copy_to(RisCurrentTape.new): on whichever tape runs the call, so a store
  # of it is as fresh as anything else the callee made there.
  @current_copies = Set(UInt64).new

  private def check_leaving(scope : UInt64, v : Value, env : Env,
                            type : Type?, node : ASTNode) : Nil
    return unless @checking && !@text_only
    complete = stored(v, env)
    flat = flat_result?(type)
    # A struct value is returned by value: what it holds is in its
    # slots' views. A class instance or storage handle is on the tape.
    sources = flat ? complete.views.map(&.root).reject { |r| complete.roots.includes?(r) } : source_roots(complete).reject { |r| struct_value?(r) }
    # A String's views are its own bytes, which move with it.
    # Only a copy on this scope's own tape stays behind.
    sources = sources.select { |source| current_copy?(source) } if text_result?(type)
    sources.each do |source|
      blocks = root_tapes_of(source)
      if flat
        next unless blocks && blocks.includes?(scope)
      else
        # Unknown is refused: what a non-flat value holds must come from
        # a parameter, `self` or program data.
        next if from_caller?(source)
        # RESULT dispatches an Array member of a union to array too.
        # Its state/payload move (or keep their pool), just as for a bare
        # Array. Exempt only the returned handle, never its element views.
        next if complete.roots.includes?(source) &&
                @root_types[source]?.try { |t| type_name(t.remove_typedef).starts_with?("Array(") }
        # Text a call made, in a union RESULT moves down whole (an error
        # or its sentence): it leaves as a String does.
        next if @made_texts.includes?(source) && type && moved_type?(type.remove_typedef)
        # What the def yielded goes back to that def, which holds it.
        next if !node.is_a?(Def) && @yielded_roots.includes?(source)
        # A struct a callee made here leaves as that callee's result did:
        # moved down by RESULT. Not a callee's copy_to(RisCurrentTape.new):
        # KEEP put what it holds on this scope's tape, and RESULT moves
        # only texts down (an Array or view in it would be freed).
        if @made_struct_calls.includes?(source)
          next unless @current_struct_calls.includes?(source) && node.is_a?(Def)
          # A def that ends with copy_to(RisCurrentTape.new) leaves by
          # KEEP at every exit.
          next if node.is_a?(Def) && TapeScopeChecker.keeps?(node.body)
          next if leaving_moved?(@root_types[source]?, type)
          refuse node, "cannot return a callee's copy_to(RisCurrentTape.new) " \
                       "that holds more than texts: this #{node.is_a?(Def) ? "def" : "block"}'s " \
                       "end frees what it holds (SPEC 1.5, 1.9).\nEnd the def " \
                       "with the call alone, or end it with " \
                       "copy_to(RisCurrentTape.new) of the value", root_name(source)
          next
        end
        # A block's value made before the block (the def's builder that
        # its block appends to) is older than the block's scratch.
        next if !node.is_a?(Def) && blocks && !blocks.includes?(scope)
      end
      next if copied_root?(source) && root_scope(source).empty?
      # A struct copied onto the running tape that the def returns: KEEP
      # carries it. A class copy stays refused here, at the return.
      next if node.is_a?(Def) && current_copy?(source) &&
              type.try { |t| struct_only?(t.remove_typedef) } &&
              TapeScopeChecker.keeps?(node.body)
      what = node.is_a?(Def) ? "def `#{node.name}`" : "block"
      refuse node, "cannot return a value made in this #{what}'s scratch: " \
                 "it would have to be copied out (SPEC 1.9).\nEnd the def " \
                 "with the call alone, append to a String or Array " \
                 "parameter, grow a local in place and return it, or " \
                 "write copy_to(owner)", root_name(source)
    end
  end

  # A struct, or a union of structs and Nil (`SigningKey | X509Error`):
  # no class instance a KEEP copy would leave in the scratch.
  private def struct_only?(type : Type) : Bool
    if type.is_a?(UnionType)
      return type.union_types.all? { |t| t.nil_type? || struct_only?(t.remove_typedef) }
    end
    type.struct?
  end

  # Whether each tape member of *source* that *result* can hold is one
  # RESULT moves down whole.
  private def leaving_moved?(source : Type?, result : Type?) : Bool
    return false unless source && result
    members = ->(t : Type) {
      t = t.remove_typedef
      t.is_a?(UnionType) ? t.union_types.map(&.remove_typedef) : [t]
    }
    outs = members.call(result)
    members.call(source).all? do |m|
      !outs.includes?(m) || !TapeChecker.tape_in(@program, m) || moved_type?(m)
    end
  end

  # A String, or an Array whose elements hold no tape storage made with
  # it: what moves down in one memmove. Non-tape values hold no roots.
  private def flat_result?(type : Type?) : Bool
    return true unless type
    type = type.remove_typedef
    if type.is_a?(UnionType)
      return type.union_types.all? { |t| flat_result?(t) }
    end
    # A class instance is on the tape it was made on, fields or not.
    return false if class_instance?(type)
    return true unless TapeChecker.tape_in(@program, type)
    name = type_name(type)
    name == "String" || name.starts_with?("Array(")
  end

  # An instance of a class: `new` put it on the running tape (SPEC 1.3).
  private def class_instance?(type : Type) : Bool
    type.is_a?(InstanceVarContainer) && !type.struct? && !type.is_a?(PrimitiveType) &&
      !type.is_a?(MetaclassType) && type_name(type) != "String" &&
      !type.is_a?(UnionType) && !type.is_a?(VirtualMetaclassType)
  end

  # Whether *root* is storage the caller handed in or program data.
  private def from_caller?(root : UInt64) : Bool
    declaration = root
    while true
      return true if @parameter_roots.includes?(declaration) ||
                     @global_ids.includes?(declaration)
      parent = @parents[declaration]?
      return false unless parent
      declaration = parent[0]
    end
  end

  # A one-call def builds its value in this scope (SPEC 1.5): a non-flat
  # value it answers with no storage its summary can name is taken as
  # made here, so it cannot leave unchecked (unknown is refused).
  private def handed_on(node : ASTNode, result : Value) : Value
    return result unless @checking && !@text_only && !@tape_blocks.empty?
    return result unless node.is_a?(Call)
    # The call's own root, with no slot views behind it: a struct whose
    # fields the summary does not name is no plain value either.
    own = result.roots == [node.object_id]
    # A summarized class result also views its own allocation. That is
    # fresh storage, not a borrow from an input that would exclude it.
    # A tuple or struct can forward a callee's result instead; its own
    # root must not rebind the storage its fields return to this scratch.
    return result unless result.views.empty? ||
                         (own && node.type?.try { |t| class_instance?(t) } &&
                          result.views.all? { |v| v.root == node.object_id })
    return result unless result.roots.empty? || own
    type = node.type?
    return result unless type && TapeChecker.tape_in(@program, type) && !flat_result?(type)
    targets = @graph.targets(node)
    return result unless targets && targets.any? do |t|
      !t.is_a?(External) && !TapeScopeChecker.constructor?(t) &&
        TapeScopeChecker.parts(t.body).nil? && TapeScopeChecker.one_call?(t.body) &&
        !TapeRules.runtime?(@program, t.location)
    end
    # A socket handle (from `accept`) keeps its state on program storage:
    # it is made nowhere, so it is no scratch even when its helper
    # allocates. Other tape structs a helper builds stay this scratch's.
    return result if socket_handle?(type)
    if own
      # An explicit copy keeps its chosen owner through a helper.
      return result if copied_root?(node.object_id) && !current_copy?(node.object_id)
      # Class construction is a primitive, with no allocation effect.
      # Count it as fresh storage too, including forwarding helpers.
      if makes_instance?(node) || targets.any? { |t| @graph.allocates?(t.body) }
        @handed << node.object_id
        # Handing the result on does not extend the caller's scratch.
        # The existing root still belongs to the block making the call,
        # just like a constructor's result (SPEC 3.6).
        @root_scopes[node.object_id] ||= @scopes.dup
        note_fresh(node.object_id)
      end
      return result
    end
    @root_scopes[node.object_id] = @scopes.dup
    @root_types[node.object_id] = type
    @root_births[node.object_id] = @uses.size
    note_fresh(node.object_id)
    @handed << node.object_id
    Value.new([node.object_id], [] of View)
  end

  # A socket, alone or in its union: its state is program storage, or
  # the running tape's when a task owns it (`task_socket`).
  private def socket_handle?(type : Type) : Bool
    type = type.remove_typedef
    socket_union?(type) || type_name(type) == "Std::Socket::IyiSocket"
  end

  # A task's own socket (`accept`, `adopt`, `share_listener`) keeps its
  # state on the running tape, in the scope that makes the call: unlike a
  # connected or a program's socket it is made here, and ends here.
  private def task_socket(node : ASTNode, result : Value, env : Env) : Value
    return result unless @checking && !@text_only && !@tape_blocks.empty?
    return result unless node.is_a?(Call) && makes_task_socket?(node)
    return result if program_listener?(node, env)
    return result if result.roots.includes?(node.object_id) && @handed.includes?(node.object_id)
    @root_scopes[node.object_id] ||= @scopes.dup
    @root_types[node.object_id] = node.type
    @root_births[node.object_id] ||= @uses.size
    note_fresh(node.object_id)
    @handed << node.object_id
    merge(result, Value.new([node.object_id], [] of View))
  end

  # Whether *node* asks a socket this scope sees is the program's: a local
  # with no storage behind it, as `IyiSocket.listen` answers. What it
  # accepts is the program's too. A task's own listener has a root, and a
  # parameter's or a field's owner is not known here.
  private def program_listener?(node : Call, env : Env) : Bool
    return false unless (obj = node.obj).is_a?(Var)
    return false unless obj.type?.try { |t| socket_handle?(t) }
    listener = env[obj.name]?
    !!listener && listener.roots.empty? && listener.views.empty?
  end

  @task_socket_makers = Hash(UInt64, Bool).new

  # Whether *node* may answer a socket made with `task_owned`, itself or
  # down its callees' answers. *off* names the locals known to be false.
  def makes_task_socket?(node : Call, off = Set(String).new) : Bool
    return false unless node.type?.try { |t| socket_handle?(t) }
    # The argument *task_owned*, where the call passes one.
    owned = node.named_args.try(&.find { |a| a.name == "task_owned" }).try(&.value)
    unless owned
      @graph.targets(node).try &.each do |target|
        index = target.args.index { |a| a.external_name == "task_owned" }
        owned ||= node.args[index]? if index
      end
    end
    if owned
      return false if owned.is_a?(BoolLiteral) && !owned.value
      return !(owned.is_a?(Var) && off.includes?(owned.name))
    end
    return false if node.name == "new"
    @graph.targets(node).try(&.any? { |t| def_makes_task_socket?(t) }) || false
  end

  private def def_makes_task_socket?(target : Def) : Bool
    id = target.object_id
    known = @task_socket_makers[id]?
    return known unless known.nil?
    @task_socket_makers[id] = false
    return false if target.is_a?(External)
    scan = TaskSocketScan.new(self)
    target.body.accept scan
    @task_socket_makers[id] = scan.found
  end

  class TaskSocketScan < Visitor
    getter found = false
    @off = Set(String).new

    def initialize(@checker : TapeShrinkChecker)
    end

    # A default argument's local (`task_owned = false`).
    def visit(node : Assign)
      target, value = node.target, node.value
      @off << target.name if target.is_a?(Var) && value.is_a?(BoolLiteral) && !value.value
      !@found
    end

    def visit(node : Call)
      if expanded = node.expanded
        expanded.accept self
        return false
      end
      @found ||= @checker.makes_task_socket?(node, @off)
      !@found
    end

    def visit(node : Def)
      false
    end

    def visit(node : ASTNode)
      !@found
    end
  end

  @handed = Set(UInt64).new
  # Calls whose made union (a connect's SocketError) is their own root.
  @made_unions = Set(UInt64).new

  # RisBoard.take and poll decode the message onto the running tape, in
  # the scope that takes it: what it holds is made here (SPEC 5.2).
  private def board_taken(node : ASTNode, result : Value) : Value
    return result unless @checking && !@text_only && !@tape_blocks.empty?
    return result unless node.is_a?(Call) && {"take", "poll"}.includes?(node.name)
    return result unless (obj = node.obj) && obj.type?.try { |t| {"RisBoard:Module", "RisBoard.class"}.includes?(type_name(t)) }
    type = node.type?
    return result unless type && TapeChecker.tape_in(@program, type) && !flat_result?(type)
    @root_scopes[node.object_id] ||= @scopes.dup
    @root_types[node.object_id] = type
    @root_births[node.object_id] ||= @uses.size
    note_fresh(node.object_id)
    @handed << node.object_id
    merge(result, Value.new([node.object_id], [] of View))
  end

  # An @[OnTape] struct: a value whose fields may hold tape storage.
  # A union with a class instance or a tape struct in it (`Box?`): a call
  # whose def answers such a thing it made made it here, as a `Box`. What
  # the def merely reads (a cache's entry) is the owner's, allocation or not.
  def made_union?(node : Call) : Bool
    return false unless made_union_type?(node.type?)
    @graph.targets(node).try(&.any? { |t| answers_made?(t) }) || false
  end

  private def made_union_type?(type : Type?) : Bool
    type = type.try(&.remove_typedef)
    return false unless type.is_a?(UnionType)
    # A socket's state is on program storage: its handle outlives any scope.
    return false if socket_union?(type)
    type.union_types.any? { |t| class_instance?(t.remove_typedef) || tape_struct?(t) }
  end

  # A type holding a tape struct beside a socket (a SocketError).
  private def socket_error_type?(type : Type?) : Bool
    type = type.try(&.remove_typedef)
    return false unless type
    members = type.is_a?(UnionType) ? type.union_types : [type]
    members.any? do |t|
      type_name(t.remove_typedef) != "Std::Socket::IyiSocket" && tape_struct?(t)
    end
  end

  private def socket_union?(type : Type?) : Bool
    type = type.try(&.remove_typedef)
    type.is_a?(UnionType) &&
      type.union_types.any? { |t| type_name(t.remove_typedef) == "Std::Socket::IyiSocket" }
  end

  # Whether a call answering a socket's union (`IyiSocket | Cancelled |
  # SocketError`) may answer an error whose text it made: a fresh argument
  # (`refusal(fd, "connect to #{peer}")`) on the way down its tail calls.
  # The socket itself is program storage, made nowhere.
  def socket_error_made?(node : ASTNode, depth = 0) : Bool
    return false if depth > 12
    case node
    when Expressions then node.expressions.last?.try { |e| socket_error_made?(e, depth) } || false
    when If          then socket_error_made?(node.then, depth) || socket_error_made?(node.else, depth)
    when Assign      then socket_error_made?(node.value, depth)
    when Cast, NilableCast then socket_error_made?(node.obj, depth)
    when Call
      type = node.type?.try(&.remove_typedef)
      return false unless socket_error_type?(type)
      return true if node.args.any? { |arg| fresh_text?(arg, Set(String).new) }
      @graph.targets(node).try(&.any? { |t| socket_def_error_made?(t, depth + 1) }) || false
    else
      false
    end
  end

  @socket_errors_made = Hash(UInt64, Bool).new

  private def socket_def_error_made?(target : Def, depth : Int32) : Bool
    id = target.object_id
    known = @socket_errors_made[id]?
    return known unless known.nil?
    @socket_errors_made[id] = false
    return false if target.is_a?(External)
    scan = ReturnScan.new
    target.body.accept scan
    made = socket_error_made?(target.body, depth) ||
           scan.exps.any? { |e| socket_error_made?(e, depth) }
    @socket_errors_made[id] = made
  end

  class ReturnScan < Visitor
    getter exps = [] of ASTNode

    def visit(node : Return)
      node.exp.try { |e| @exps << e }
      true
    end

    def visit(node : ASTNode)
      true
    end
  end

  @answers_made = Hash(UInt64, Bool).new

  private def answers_made?(target : Def) : Bool
    id = target.object_id
    known = @answers_made[id]?
    return known unless known.nil?
    @answers_made[id] = false
    return false if target.is_a?(External)
    scan = YieldScan.new(self)
    target.body.accept scan
    @answers_made[id] = scan.answered || fresh_text?(target.body, scan.names)
  end

  # Whether a callee's answer holds text or storage it made itself, or
  # is a copy onto the running tape (`copy_to(RisCurrentTape.new)`):
  # either is made where the call runs. What it views of its inputs, a
  # builder it was handed or program data is not.
  @made_struct_calls = Set(UInt64).new
  # Of those, a callee's copy_to(RisCurrentTape.new): on this scope's
  # tape, not moved down by RESULT unless it is texts alone.
  @current_struct_calls = Set(UInt64).new

  private def answers_current_copy?(summary : Summary, inputs : Array(Value)) : Bool
    (summary.result.roots + summary.result.views.map(&.root)).any? do |root|
      current_copy?(root) && translate(root, summary, inputs).empty?
    end
  end

  private def answers_made_struct?(summary : Summary, inputs : Array(Value)) : Bool
    (summary.result.roots + summary.result.views.map(&.root)).any? do |root|
      callee_made?(root, summary, inputs) ||
        (current_copy?(root) && translate(root, summary, inputs).empty?)
    end
  end

  # A tape struct, or a union of tape structs and Nil.
  private def made_struct_type?(type : Type?) : Bool
    type = type.try(&.remove_typedef)
    return false unless type
    members = type.is_a?(UnionType) ? type.union_types.reject(&.nil_type?) : [type]
    !members.empty? && members.all? { |t| tape_struct?(t) }
  end

  private def tape_struct?(type : Type) : Bool
    type = type.remove_typedef
    type.struct? && !type.is_a?(UnionType) && type_name(type) != "String" &&
      !!TapeChecker.tape_in(@program, type)
  end

  # Struct values whose `new` allocated (a Params making its Arrays): what
  # they hold was made with them, so they are no plain value.
  @allocating_structs = Set(UInt64).new
  @made_structs = Set(UInt64).new

  # An argument a constructor can allocate through: a builder, a pool or a
  # store. An Array or Hash is read as input, which is the common case;
  # one it appends to is not told apart (TODO.md).
  private def owner_argument?(type : Type?) : Bool
    return false unless type = type.try(&.remove_typedef)
    name = type_name(type)
    return true if name == "String::Builder" || name.starts_with?("SlicePool(") ||
                   name.starts_with?("Pool(")
    return false if name.starts_with?("Array(") || name.starts_with?("Hash(")
    class_instance?(type)
  end

  # Whether a constructor given an owner argument still allocates past
  # it: an allocating call naming no owner parameter puts its data on
  # the running tape, though a builder or pool was handed in.
  def allocates_past_owner?(target : Def, owners : Set(String)) : Bool
    return true if owners.empty?
    key = {target.object_id, owners.to_a.sort.join(",")}
    known = @past_owner[key]?
    return known unless known.nil?
    @past_owner[key] = false
    scan = PastOwnerScan.new(self, @graph, owners)
    target.body.accept scan
    @past_owner[key] = scan.found
  end

  @past_owner = Hash(Tuple(UInt64, String), Bool).new

  def owner_parameters(target : Def) : Set(String)
    target.args.select { |a| owner_argument?(a.type?) }.map(&.name).to_set
  end

  class PastOwnerScan < Visitor
    getter found = false

    def initialize(@checker : TapeShrinkChecker, @graph : TapeCallGraph,
                   owners : Set(String))
      @owners = owners.dup
    end

    # A temporary bound to the owner (`__temp = sb`) is the owner.
    def visit(node : Assign)
      target = node.target
      if target.is_a?(Var) && names_owner?(node.value)
        @owners << target.name
        return false
      end
      !@found
    end

    private def names_owner?(node : ASTNode?) : Bool
      case node
      when Var      then @owners.includes?(node.name)
      when InstanceVar then @owners.includes?(node.name)
      when Call     then names_owner?(node.obj)
      else               false
      end
    end

    private def holds_owner?(node : ASTNode) : Bool
      scan = OwnerUse.new(@owners)
      node.accept scan
      scan.found
    end

    class OwnerUse < Visitor
      getter found = false

      def initialize(@owners : Set(String))
      end

      def visit(node : Var | InstanceVar)
        @found ||= @owners.includes?(node.name)
        false
      end

      def visit(node : ASTNode)
        !@found
      end
    end

    def visit(node : Call)
      return false if @found
      if expanded = node.expanded
        expanded.accept self
        return false
      end
      if node.name == "initialize"
        @graph.targets(node).try &.each do |t|
          inner = Set(String).new
          node.args.each_with_index do |a, i|
            next unless arg = t.args[i]?
            inner << arg.name if holds_owner?(a)
          end
          @found ||= inner.empty? ? @graph.allocates?(t.body) : @checker.allocates_past_owner?(t, inner)
        end
        return false
      end
      # Through the owner: what it makes lands on the owner.
      return false if names_owner?(node.obj) ||
                      node.args.any? { |a| names_owner?(a) }
      # A call handed the owner deeper in its arguments: look inside.
      return true if node.args.any? { |a| holds_owner?(a) }
      # Only fresh text or storage counts: a view of an argument
      # (`contents[0, 0]`) is not made here.
      @found ||= @graph.fresh?(node) ||
                 (node.type?.try { |t| TapeChecker.possible_string?(t) } == true &&
                  @graph.allocates?(node))
      STDERR.puts "DBG past-owner #{node.name} at #{node.location}" if @found && ENV["RIS_DBG"]?
      false
    end

    def visit(node : Def)
      false
    end

    def visit(node : ASTNode)
      !@found
    end
  end

  private def struct_value?(root : UInt64) : Bool
    return false if @handed.includes?(root) || @allocating_structs.includes?(root)
    return false unless type = @root_types[root]?
    plain_struct?(type.remove_typedef)
  end

  # A struct holding no storage handle of its own (its tape fields have
  # slots), or a union of such structs and Nil (an error or none).
  private def plain_struct?(type : Type) : Bool
    if type.is_a?(UnionType)
      members = type.union_types.reject(&.nil_type?)
      return !members.empty? && members.size < type.union_types.size + 1 &&
        members.all? { |t| !t.is_a?(UnionType) && plain_struct?(t.remove_typedef) }
    end
    type.struct? && !storage_type?(type) && type_name(type) != "String" &&
      !type.is_a?(PrimitiveType)
  end

  private def foreign_view?(node : Call) : Bool
    node.name == "new" && node.args.size == 2 && !node.block &&
      node.type?.try { |t| type_name(t.remove_typedef) } == "String" &&
      node.args[0].type?.try(&.remove_typedef.is_a?(PointerInstanceType)) || false
  end

  # A String, or a union whose only tape member is String.
  # An expression whose value is a String itself (not a union): the
  # last one of a body counts.
  private def moved_text?(node : ASTNode) : Bool
    while node.is_a?(Expressions) && !node.expressions.empty?
      node = node.expressions.last
    end
    return false unless t = node.type?
    moved_type?(t.remove_typedef)
  end

  # A String, an error struct holding one, or a union of those and
  # plain values: what `__iyi_scope_result` moves down whole.
  private def moved_type?(t : Type) : Bool
    if t.is_a?(UnionType)
      return t.union_types.all? { |m|
        m = m.remove_typedef
        type_name(m) == "String" || one_text_struct?(m) || flat_array?(m) || !TapeChecker.tape_in(@program, m)
      }
    end
    type_name(t) == "String" || one_text_struct?(t) || flat_array?(t)
  end

  # An Array of plain values: `__iyi_scope_result` moves it down whole.
  private def flat_array?(t : Type) : Bool
    type_name(t).starts_with?("Array(") && t.is_a?(GenericClassInstanceType) &&
      t.type_vars["T"]?.try { |v| (vt = v.as?(Var).try(&.type?)) && !TapeChecker.tape_in(@program, vt.remove_typedef) } == true
  end

  # A body whose last expression is a `return`: its value is a return's,
  # judged with the others.
  private def ends_in_return?(node : ASTNode) : Bool
    while node.is_a?(Expressions) && !node.expressions.empty?
      node = node.expressions.last
    end
    # A `while true` that only returns ends no other way either.
    node.is_a?(Return) || !!node.type?.try(&.no_return?)
  end

  # A struct whose tape fields are Strings and whose others are plain
  # numbers, booleans or enums: `__iyi_scope_result` moves its Strings
  # down as a String result's (an error and its sentence).
  private def one_text_struct?(type : Type, depth = 0) : Bool
    # A Tuple of Strings and plain values moves the same way
    # (`__iyi_tuple_move`).
    if type.is_a?(TupleInstanceType)
      members = type.tuple_types.map(&.remove_typedef)
      return members.any? { |m| type_name(m) == "String" } && members.all? { |m|
        type_name(m) == "String" || m.is_a?(IntegerType) || m.is_a?(FloatType) ||
          m.is_a?(BoolType) || m.is_a?(EnumType) || m.is_a?(CharType) || m.nil_type?
      }
    end
    return false unless type.struct? && type.is_a?(InstanceVarContainer) && !type.is_a?(UnionType)
    texts = 0
    type.all_instance_vars.each_value do |ivar|
      it = ivar.type?.try(&.remove_typedef)
      return false unless it
      # `T?`: what `__iyi_text_move` moves as T (a String, or one level
      # down a struct of texts).
      if it.is_a?(UnionType)
        members = it.union_types.map(&.remove_typedef).reject(&.nil_type?)
        return false unless members.size == 1 && members.size < it.union_types.size
        it = members.first
      end
      if type_name(it) == "String"
        texts += 1
      elsif depth == 0 && one_text_struct?(it, 1)
        texts += 1
      elsif TapeChecker.tape_in(@program, it) || !(it.is_a?(IntegerType) || it.is_a?(FloatType) || it.is_a?(BoolType) || it.is_a?(EnumType) || it.is_a?(CharType) || it.nil_type?)
        return false
      end
    end
    texts >= 1
  end

  private def union_with_text?(type : Type?) : Bool
    type = type.try(&.remove_typedef)
    type.is_a?(UnionType) && type.union_types.any? { |t|
      t = t.remove_typedef
      type_name(t) == "String" || one_text_struct?(t) || flat_array?(t)
    }
  end

  private def text_result?(type : Type?) : Bool
    return false unless type
    type = type.remove_typedef
    members = type.is_a?(UnionType) ? type.union_types : [type]
    tape = members.select { |t| TapeChecker.tape_in(@program, t) }
    !tape.empty? && tape.all? { |t| type_name(t.remove_typedef) == "String" }
  end

  # Whether *source* leaves with the def's result being checked: made in
  # the def, or a scope inside it, which RESULT frees and moves past.
  private def leaving?(source : UInt64) : Bool
    return false unless scope = @leaving
    (root_tapes_of(source) || [] of UInt64).includes?(scope)
  end

  # What a callee's checked contract stores, put into the caller's
  # slots: it stores after its own growth and shrinking, as a summarized
  # call does, so a view it hands back is born after them.
  private def contract_stores(checked, actuals : Array(Value), env : Env,
                              call_env : Env, node : ASTNode) : Nil
    checked.stores.each do |source, source_path, destination, destination_path|
      input = actuals[source]? || EMPTY
      output = actuals[destination]? || EMPTY
      # An object's field path names its own field, not one of an object
      # it keeps (a Part keeping its Multipart, std/http's next_part).
      roots = if object_actual?(node, source) && !input.roots.empty?
                input.roots.flat_map { |r| aliases(r, env) }.uniq
              else
                source_roots(input).flat_map { |r| aliases(r, env) }.uniq
              end
      incoming_roots = contract_roots(roots, [source_path], env)
      # A local Array is a view of its allocation, as a summary
      # translates it: with only its roots the store went nowhere.
      holders = output.roots.empty? ? output.views.map(&.root) : output.roots
      destinations = contract_roots(holders, [destination_path], env)
      store(destinations, Value.new(incoming_roots, input.views), call_env,
        node, replace: false)
    end
  end

  # Whether a call's actual *index* (0: the receiver) is a class instance.
  private def object_actual?(node : ASTNode, index : Int32) : Bool
    return false if @text_only || !node.is_a?(Call)
    actual = index == 0 ? node.obj : node.args[index - 1]?
    type = one_class(actual.try(&.type?))
    !type.nil? && class_instance?(type)
  end

  private def summary_marked?(target : Def) : Bool
    !TapeScopeChecker.parts(target.body).nil? ||
      !default_prefix(target.body).nil?
  end

  # A default's expansion: the defaults' assignments, then the marked body
  # as written. They run before the mark, in the caller's scope.
  private def default_prefix(node : ASTNode) : Array(ASTNode)?
    return nil unless node.is_a?(Expressions)
    at = node.expressions.index do |exp|
      exp.is_a?(Assign) && (call = exp.value).is_a?(Call) &&
        call.name == TapeScopeChecker::MARK
    end
    return nil unless at && at > 0
    prefix = node.expressions[0...at]
    prefix.all?(Assign) ? prefix : nil
  end

  # Goose §7.1: a default is checked as the argument written in its place.
  # What it makes belongs to no scope of the callee; each call places it
  # in its own scope (`translated`).
  private def default_values(prefix : Array(ASTNode), env : Env) : Nil
    blocks, scopes = @tape_blocks, @scopes
    @tape_blocks, @scopes = [] of UInt64, [] of UInt64
    begin
      prefix.each do |assign|
        contents = stored(value(assign, env), env)
        source_roots(contents).each do |root|
          next if @parents.has_key?(root) || @parameter_roots.includes?(root) ||
                  @global_ids.includes?(root)
          @default_roots[root] = @root_types[root]? || assign.type?
        end
      end
    ensure
      @tape_blocks, @scopes = blocks, scopes
    end
  end

  private def use(v : Value, node : ASTNode, holder = "")
    @uses << (Use.new(v.views, node, @guards.dup, holder, v.roots) unless v.views.empty?)
  end

  private def proc_type_uncached(type : Type?) : Bool
    return false unless type
    type = type.remove_typedef
    return type.union_types.any? { |member| proc_type?(member) } if type.is_a?(UnionType)
    type.is_a?(ProcInstanceType)
  end

  private def argument_value(node : ASTNode, env : Env) : Value
    input = value(node, env)
    return input if @text_only || !value_holder?(node.type?)
    # A passed holder lends its current storage handles for the call.
    # Read slots here, rather than pinning constructor arguments on the
    # holder after its fields have been replaced.
    borrowed = env.slots.flat_map do |root, contents|
      contains_root?(input.roots, root) ? contents.roots : [] of UInt64
    end.select { |root| storage_type?(field_type(root)) }
    Value.new(input.roots,
      (input.views + borrowed.map { |root| view(root).copy_with(argument: true) }).uniq,
      input.procs, input.unknown_proc)
  end

  # Whether *root* is a field path that passes through a field holding a
  # class instance, under one of *tops* (the value used) or anywhere when
  # the value used is itself an object (*whole*): a holder used whole (an
  # AcmeClient over the caller's HTTPClient, or that HTTPClient) keeps a
  # reference to that object, not a view of its storage, which the object
  # refills through its own methods.
  private def through_object?(root : UInt64, tops : Array(UInt64), whole : Bool) : Bool
    current = root
    object = false
    while parent = @parents[current]?
      above = parent[0]
      return object if tops.includes?(above)
      object ||= @parents.has_key?(above) && object_type?(field_type(above))
      current = above
    end
    whole && object
  end

  private def object_type?(type : Type?) : Bool
    return false unless type
    type = type.remove_typedef
    members = type.is_a?(UnionType) ? type.union_types : [type]
    members.any? { |member| TapeChecker.class_instance?(@program, member) }
  end

  # A local's growing text lives in its slot's reservation: it carries the
  # slot, which ends with the scope that declared the local.
  private def growing_text(node : ASTNode, result : Value, env : Env) : Value
    return result unless node.is_a?(Call) && node.name == "append"
    return result unless node.obj.try(&.type?).try { |t| t.to_s.includes?("RisTextGrowth") }
    guard = node.obj
    guard = guard.expressions.last? if guard.is_a?(Expressions)
    return result unless guard.is_a?(If) && (name = guard.cond.as?(Var).try(&.name))
    # The lowered `slot || (slot = new)`: the slot exists from the local's
    # declaration, so the fallback's `new` is not storage made here.
    fallback = guard.else
    fallback = fallback.value if fallback.is_a?(Assign)
    @growth_fallbacks << fallback.object_id
    made = (env[name]? || EMPTY).roots.reject { |r| @growth_fallbacks.includes?(r) }
    Value.new((result.roots + made).uniq, result.views, result.procs, result.unknown_proc)
  end

  def value(node : ASTNode, env : Env) : Value
    finish_value(node, evaluate(node, env), env)
  end

  # What value adds to evaluate's result for *node*.
  private def finish_value(node : ASTNode, result : Value, env : Env) : Value
    # A connect's union narrowed to its socket (`made.is_a?(IyiSocket)`,
    # `connect(...)!`) holds no error made here.
    if !@made_unions.empty? && result.roots.any? { |r| @made_unions.includes?(r) } &&
       (type = node.type?) && !socket_error_type?(type)
      result = Value.new(result.roots.reject { |r| @made_unions.includes?(r) },
        result.views, result.procs, result.unknown_proc)
    end
    result = tape_text(node, result)
    result = growing_text(node, result, env)
    result = handed_on(node, result)
    result = board_taken(node, result)
    result = task_socket(node, result, env)
    if (fields = @condition_storage) && storage?(node)
      result.roots.each do |root|
        if parent = @parents[root]?
          if type = root_type(parent[0])
            fields << root if TapeOwnerChecker.owner?(@program, type)
          end
        end
      end
    end
    if node.is_a?(Call) && link_type?(node.type?) && !result.views.empty?
      result = Value.new(result.roots,
        result.views.map(&.copy_with(index: true)), result.procs,
        result.unknown_proc)
    end
    if proc_type?(node.type?) && result.procs.empty?
      Value.new(result.roots, result.views, result.procs, true)
    else
      result
    end
  end

  private def link_type?(type : Type?) : Bool
    !!type.try { |t| type_name(t.remove_typedef).starts_with?("Array::Link(") }
  end

  private def possible_array?(type : Type?) : Bool
    return true unless type
    type = type.remove_typedef
    return type.union_types.any? { |t| possible_array?(t) } if type.is_a?(UnionType)
    type.to_s.starts_with?("Array(")
  end

  # A class instance's Array field, or any instance's builder, is its own
  # component, never a pool run: it grows in place in its own
  # reservation (SPEC 2.2).
  private def class_field_root?(root : UInt64) : Bool
    return false unless parent = @parents[root]?
    return false unless parent[1].starts_with?('@')
    type = one_class(root_type(parent[0]))
    return true if type.is_a?(NonGenericClassType) && !type.struct?
    type.is_a?(InstanceVarContainer) &&
      type_name(type.instance_vars[parent[1]]?.try(&.type?).try(&.remove_typedef) || type) == "String::Builder"
  end

  # *type* without its typedef, and a field that may be nil (a reader's
  # decoder) as its one class.
  private def one_class(type : Type?) : Type?
    type = type.try(&.remove_typedef)
    if type.is_a?(NilableType)
      type.not_nil_type.remove_typedef
    elsif type.is_a?(UnionType)
      others = type.union_types.reject(&.nil_type?)
      others.size == 1 ? others.first.remove_typedef : type
    else
      type
    end
  end

  # A callee summary root's type, from the target's owner or parameter
  # down its fields: a caller's path may fold deeper fields onto an
  # ancestor, so the callee's own path says what the field is.
  private def summary_root_type(root : UInt64, summary : Summary, target : Def) : Type?
    if i = summary.seeds.index(root)
      return target.owner? if i == 0
      return target.args[i - 1]?.try(&.type?)
    end
    return nil unless parent = @parents[root]?
    type = one_class(summary_root_type(parent[0], summary, target))
    # A cycle can carry the element slot as well as its Array field.
    # Preserve the element type instead of treating [] as an ivar.
    if parent[1] == "[]" && type.is_a?(GenericClassInstanceType) &&
       type_name(type).starts_with?("Array(")
      return type.type_vars["T"]?.try { |v| v.as?(Var).try(&.type?) }
    end
    return nil unless type.is_a?(InstanceVarContainer)
    type.instance_vars[parent[1]]?.try(&.type?)
  end

  # Whether *type*, a class instance's field (the root's parent a class),
  # is an Array of scalars or a struct holding no storage of its own.
  private def flat_field_type?(type : Type?, root : UInt64) : Bool
    return false unless type
    return false unless parent = @parents[root]?
    # A plain element has no callee storage to retain. Elements holding
    # text or other borrows still need the ordinary store checks.
    if parent[1] == "[]"
      return flat_store_element?(type)
    end
    return false unless parent[1].starts_with?('@')
    type = type.remove_typedef
    return true if type.is_a?(NonGenericClassType) && type.struct? &&
                   !storage_type?(type)
    return false unless type.is_a?(GenericClassInstanceType)
    return false unless type_name(type).starts_with?("Array(")
    element = type.type_vars["T"]?.try { |v| v.as?(Var).try(&.type?) }
    !element.nil? && !reference_type?(element) && !storage_type?(element)
  end

  private def flat_store_element?(type : Type) : Bool
    return true unless reference_type?(type)
    type = type.remove_typedef
    return false if type.is_a?(PointerInstanceType)
    return false if storage_type?(type) || !type.struct?
    return false unless type.is_a?(InstanceVarContainer)
    type.instance_vars.each_value.all? do |var|
      (field = var.type?) && flat_store_element?(field)
    end
  end

  # A class instance's Array of scalars (a byte stage) or struct value:
  # growing or writing it stores no storage of the scope that runs the
  # call. A struct's reference fields have slots of their own.
  private def flat_array_field?(root : UInt64) : Bool
    return false unless class_field_root?(root)
    type = root_type(root).try(&.remove_typedef)
    return true if type.is_a?(NonGenericClassType) && type.struct? &&
                   !storage_type?(type)
    return false unless type.is_a?(GenericClassInstanceType)
    return false unless type_name(type).starts_with?("Array(")
    element = type.type_vars["T"]?.try { |v| v.as?(Var).try(&.type?) }
    !element.nil? && !reference_type?(element) && !storage_type?(element)
  end

  private def parameter_root?(root : UInt64) : Bool
    return true if @parameter_roots.includes?(root)
    @parents[root]?.try { |parent| parameter_root?(parent[0]) } || false
  end

  private def global_value(key : UInt64, type : Type?) : Value
    return EMPTY unless reference_type?(type)
    root = @global_roots[key] ||= fresh
    @global_ids << root
    @root_types[root] = type if type
    Value.new([root], [] of View)
  end

  @[NoInline]
  # One If of an elsif chain, between its else branch and its end.
  private record IfLevel, node : If, env : Env, left : Env, right : Env,
    choice : UInt64, mark : Int32, a : Value, then_after : Guards,
    shrinks_before : Int32

  # An elsif chain (a long `case` too) is walked in a loop, not by
  # recursion, so its length does not grow the compiler's stack.
  private def conditional_value(node : If, env : Env) : Value
    levels = [] of IfLevel
    b = EMPTY
    loop do
      value(node.cond, env)
      left, right = env.dup, env.dup
      choice = fresh
      mark = @guards.size
      @guards << {choice, true}
      @scopes << node.then.object_id
      @fallthrough = Guards.new
      shrinks_before = @shrinks.size
      a = value(node.then, left)
      leave_branch(node.then, shrinks_before)
      then_after = node.then.is_a?(If) || node.then.is_a?(Expressions) ? @fallthrough : Guards.new
      @scopes.pop
      @guards.pop(@guards.size - mark)
      @guards << {choice, false}
      @scopes << node.else.object_id
      @fallthrough = Guards.new
      shrinks_before = @shrinks.size
      levels << IfLevel.new(node, env, left, right, choice, mark, a, then_after, shrinks_before)
      branch = node.else
      if branch.is_a?(If)
        node, env = branch, right
      else
        b = value(branch, right)
        break
      end
    end
    result = EMPTY
    levels.reverse_each.with_index do |level, i|
      b = finish_value(levels[levels.size - i].node, result, levels[levels.size - i].env) if i > 0
      result = finish_conditional(level, b)
    end
    result
  end

  private def finish_conditional(level : IfLevel, b : Value) : Value
    node, env, left, right = level.node, level.env, level.left, level.right
    choice, mark, a = level.choice, level.mark, level.a
    leave_branch(node.else, level.shrinks_before)
    else_after = node.else.is_a?(If) || node.else.is_a?(Expressions) ? @fallthrough : Guards.new
    @scopes.pop
    @guards.pop(@guards.size - mark)
    # What follows an If one of whose branches never falls through runs
    # only after the other: its events are on that branch's guard.
    left_leaves = node.then.type?.is_a?(NoReturnType)
    right_leaves = node.else.type?.is_a?(NoReturnType)
    @fallthrough = if left_leaves && !right_leaves
                     [{choice, false}] + else_after
                   elsif right_leaves && !left_leaves
                     [{choice, true}] + level.then_after
                   else
                     Guards.new
                   end
    # Snapshots share the entry bindings. Join only variables written in
    # either branch; rejoining every inherited binding is quadratic in
    # long cases and nested branches.
    (left.writes | right.writes).each do |key|
      env[key] = merge_branches(left[key]? || EMPTY, right[key]? || EMPTY, choice)
    end
    (left.slots.keys | right.slots.keys).each do |key|
      env.slots[key] = merge_branches(left.slots[key]? || EMPTY, right.slots[key]? || EMPTY, choice)
    end
    result = merge(a, b)
    # This boundary checks a branch result's lifetime; the result itself
    # still names its original roots. While solving there is no lifetime
    # check, and no caller can reach the synthetic boundary slot. Keeping
    # it made loop fixed points copy every earlier conditional's temporaries.
    if @checking && (reference?(node) || proc_type?(node.type?))
      boundary = node.object_id
      @root_scopes[boundary] = @scopes.dup
      store([boundary], result, env, node)
    end
    result
  end

  private def evaluate(node : ASTNode, env : Env) : Value
    case node
    when MacroIf, MacroFor, MacroExpression, MacroVerbatim
      node.expanded.try { |expanded| value(expanded, env) } || EMPTY
    when Expressions
      result = EMPTY
      mark = @guards.size
      prefix = default_prefix(node)
      default_values(prefix, env) if prefix
      exps = prefix ? node.expressions[prefix.size..] : node.expressions
      exps.each_with_index do |exp, i|
        @fallthrough = Guards.new
        # A statement's value is dropped: a `tape` call there takes
        # nothing out of its block.
        @dropped_tapes << exp.object_id if i < exps.size - 1 && exp.is_a?(Call) && exp.name == "tape"
        result = value(exp, env)
        @guards.concat(@fallthrough) if exp.is_a?(If) || exp.is_a?(Expressions)
      end
      # A branch that left (`if ... return`) guards the rest of the block,
      # and what follows the block too.
      @fallthrough = @guards[mark..]
      @guards.pop(@guards.size - mark)
      result
    when Path
      if constant = node.target_const
        global_value(constant.object_id, node.type?)
      else
        EMPTY
      end
    when ClassVar, Global
      global_value(node.var.object_id, node.type?)
    when ReadInstanceVar
      receiver = value(node.obj, env)
      return EMPTY unless reference?(node)
      roots = receiver.roots.map { |root| field_root(root, node.name) }
      roots.each { |root| @root_types[root] ||= node.type }
      # `other.@field` borrows that field, not every sibling in other.
      field = roots.empty? ? receiver : Value.new(roots, [] of View)
      result = read_slots(field, env, node.type?, roots)
      use(result, node)
      result
    when Var, InstanceVar
      if node.is_a?(Var) && (loop_body = @dead[node.name]?) && @checking && !@text_only
        refuse node, "cannot read `#{node.name}` after the loop: its value was " \
                   "made in a loop round, which frees it at its end (SPEC " \
                   "1.1).\nRead the value before the loop ends, or copy it " \
                   "with copy_to(owner)"
      end
      # A local proc keeps its known literal even when its type holds no
      # tape storage (a `String::Builder` parameter, say).
      return EMPTY unless reference?(node) || proc_type?(node.type?)
      v = env[node.name] ||= if node.is_a?(InstanceVar)
                               Value.new((env["self"]? || EMPTY).roots.map { |r| field_root(r, node.name).as(UInt64) }, [] of View)
                             elsif reference?(node)
                               Value.new([node.object_id], [] of View)
                             else
                               EMPTY
                             end
      v.roots.each { |root| @root_types[root] ||= node.type }
      v = stored(v, env)
      if node.is_a?(Var) && node.type?.try { |t| flat_array?(t.remove_typedef) }
        # A narrowed Array of scalars cannot carry a sibling error arm's
        # text storage. Keep Array roots and unknown storage unchanged.
        text_arm = ->(root : UInt64) {
          root_type(root).try { |t| {"String", "String::Builder"}.includes?(type_name(t.remove_typedef)) } == true
        }
        v = Value.new(v.roots.reject { |r| text_arm.call(r) },
          v.views.reject { |view| text_arm.call(view.root) }, v.procs, v.unknown_proc)
      end
      if @text_only && node.is_a?(InstanceVar) && TapeChecker.possible_string?(node.type?) &&
         @program.ris_growing_field_names.includes?(node.name)
        # A separately checked method may read an already-grown field.
        # Until a store proves otherwise, it can borrow its companion.
        borrowed = v.roots.reject { |r| env.slots.has_key?(r) }.compact_map do |root|
          if parent = @parents[root]?
            view(field_root(parent[0], "@__ris_text_#{node.name.lchop('@')}"))
          end
        end
        v = Value.new(v.roots, (v.views + borrowed).uniq)
      end
      use(v, node)
      v
    when Assign
      # Legacy shrink analysis predates this compiler-only operation.
      # The original assignment already binds the new text; its copying
      # reset is checked exclusively by the private text analysis.
      if !@text_only && (call = node.value).is_a?(Call) &&
         ((call.name == "__ris_text_reset" &&
           call.obj.try(&.type?.try(&.to_s)) == "RisTextGrowth") ||
          (node.target.is_a?(InstanceVar) &&
           call.name == "__ris_text_reset_#{node.target.as(InstanceVar).name.lchop('@')}"))
        return EMPTY
      end
      v = value(node.value, env)
      target = node.target
      if target.is_a?(InstanceVar)
        # Scalar fields cannot hold storage or borrows. Exporting empty
        # scalar slots made call summaries manufacture every combination
        # of irrelevant field paths through recursive receiver graphs.
        return v if target.type? && !reference?(target)
        roots = (env["self"]? || EMPTY).roots.map { |r| field_root(r, target.name).as(UInt64) }
        # Fresh growing fields are built into their own slot. A borrowed
        # handle instead keeps the identity of the storage it aliases.
        fresh_field = storage?(node.value) && @graph.fresh?(node.value)
        contents = fresh_field ? EMPTY : v
        refuse_fresh_store(roots, node) if fresh_field
        store(roots, contents, env, node)
      elsif target.is_a?(Var)
        if target.name.starts_with?("__")
          env[target.name] = v
        else
          bind(target, v, env, node)
        end
      end
      v
    when TypeDeclaration
      if exp = node.value
        v = value(exp, env)
        target = node.var
        bind(target, v, env, node) if target.is_a?(Var)
        v
      else
        EMPTY
      end
    when While, Until
      loop_value(node.body, env, node.cond)
    when Cast
      value(node.obj, env)
    when Call
      call_value(node, env)
    when If
      conditional_value(node, env)
    when Yield
      yielded_value(node, env)
    when Return
      result = node.exp.try { |exp| value(exp, env) } || EMPTY
      @returns = merge(@returns, result)
      @kept_returns = merge(@kept_returns, result) unless node.exp.try { |e| moved_text?(e) }
      result
    when Primitive
      node.name == "allocate" ? Value.new([node.object_id], [] of View) : EMPTY
    when ProcLiteral
      Value.new([] of UInt64, [] of View, [node])
    when ClassDef, ModuleDef
      value(node.body, Env.new)
    when Def, FunDef, Macro
      EMPTY
    else
      children = Children.new(self, env, node)
      node.accept children
      if reference?(node)
        use(children.result, node)
        children.result
      else
        EMPTY
      end
    end
  end

  # A call, out of `evaluate`: its locals would otherwise sit in the
  # frame of every nested `evaluate`, and nesting depth decides the stack.
  private def call_value(node : Call, env : Env) : Value
    return value(node.expanded.not_nil!, env) if node.expanded
    # Specialized-out branches retain syntax without executable targets.
    return EMPTY unless node.type?
    # `String.new(pointer, size)` views bytes it does not own (std's
    # mapped files, FFI buffers): it makes nothing on the tape.
    if foreign_view?(node)
      node.args.each { |arg| value(arg, env) }
      return EMPTY
    end
    if node.name == "new"
      # A local container can hold an owner declared in the same scope.
      # Parameter and program roots still carry their longer lifetimes.
      @root_scopes[node.object_id] = @scopes.dup
      @root_types[node.object_id] = node.type
      @root_births[node.object_id] = @uses.size
      note_fresh(node.object_id)
    end
    if @text_only && node.name.in?("copy_to", "new", "dup") &&
       TapeChecker.possible_string?(node.type?)
      @text_copies << node.object_id
    end
    # A call to a top-level def (`::f`, or one the Program owns) takes no
    # self: the caller's self is no input of it.
    top_level = node.global? || (@graph.targets(node).try do |found|
      !found.empty? && found.all? { |t| t.owner?.is_a?(Program) }
    end || false)
    receiver = node.obj.try { |obj| value(obj, env) } ||
               (top_level ? EMPTY : env["self"]?) || EMPTY
    args = node.args.map { |arg| argument_value(arg, env) }
    named = Hash(String, Value).new
    node.named_args.try &.each do |arg|
      named[arg.name] = v = argument_value(arg.value, env)
      args << v
    end
    node.block_arg.try { |arg| args << value(arg, env) }
    # The rest of the work stays out of this frame, which every nested
    # argument repeats.
    call_result(node, env, receiver, args, named)
  end

  # What a call makes of its evaluated receiver and arguments.
  private def call_result(node : Call, env : Env, receiver : Value,
                           args : Array(Value),
                           named : Hash(String, Value)) : Value
    # Scope reception preserves borrowed identities; fresh results may
    # be copied, so forwarding the original is conservative. The global
    # wrapper must not turn an implicit self into a result dependency.
    if node.global? && TapeScopeChecker.result?(node.name) &&
       !@text_only && node.type?.try(&.remove_typedef).is_a?(UnionType) &&
       flat_result?(node.type?)
      # A flat union result (a String or an Array member) moves down
      # whole: it is the value handed in, which a def with several
      # returns answers as one with a single call does (SPEC 1.9).
      return args.last? || EMPTY
    end
    if @text_only && node.global?
      return args.last? || EMPTY if TapeScopeChecker.result?(node.name)
      return EMPTY if node.name.in?(TapeScopeChecker::MARK,
        TapeScopeChecker::RESET, TapeScopeChecker::RESULT_AT)
    end
    # Growing text's companion is its stable reservation identity.
    # Reset has the same invalidation rule as Array#clear. Call summaries
    # carry this effect through methods and field accessors.
    if node.obj.try(&.type?.try(&.to_s)) == "RisTextGrowth"
      if !@text_only && node.name == "__ris_text_reset"
        return args.first? || EMPTY
      end
      # Growing text appends a copy of its argument's bytes: the result
      # views the text grown (its first argument), never the argument.
      if !@text_only && node.name == "append"
        shrink(receiver.roots, node, chain("append"), env, true)
        args.each { |arg| use(arg, node) }
        return args.first? || EMPTY
      end
    end
    if @text_only && node.obj.try(&.type?.try(&.to_s)) == "RisTextGrowth"
      @text_roots.concat(receiver.roots)
      if node.name == "__ris_text_reset"
        return args.first? || EMPTY unless TapeChecker.possible_string?(node.type?)
        text_reset(receiver.roots, node, env, chain("text reset"))
        args.each { |arg| use(arg, node) }
        # With no writer yet, runtime returns the input unchanged.
        # Keep that possible borrow as well as the reservation view.
        return merge(args.first? || EMPTY, Value.new(receiver.roots,
          receiver.roots.map { |root| view(root) }))
      elsif node.name == "append"
        return Value.new(receiver.roots,
          receiver.roots.map { |root| view(root) })
      end
    end
    storage_receiver = node.obj.try { |obj| storage?(obj) } ||
                       @graph.targets(node).try &.any? { |target| storage_type?(target.owner) }
    if storage_receiver && {"<<", "push", "concat", "append", "write_bytes", "unshift"}.includes?(node.name)
      shrink(receiver.roots, node, chain(node.name), env, true)
    end
    if storage_receiver && {"[]=", "__loop_store", "unchecked_store"}.includes?(node.name) &&
       node.obj.try do |obj|
         name = obj.type?.try(&.to_s) || ""
         name.starts_with?("Array(Array(") || name == "Array(String)" ||
           name.starts_with?("Hash(")
       end
      shrink(receiver.roots, node, chain(node.name), env)
    end
    if storage_receiver && SHRINK.includes?(node.name)
      shrink(receiver.roots, node, chain(node.name), env)
      if node.name == "clear" && receiver.roots.size == 1 &&
         !@folded_roots.includes?(receiver.roots.first)
        env.slots.reject! do |key, _|
          contains_root?(receiver.roots, key)
        end
      end
    end
    if storage_receiver && {"<<", "push", "[]=", "__loop_store", "unchecked_store"}.includes?(node.name)
      # A scalar element (a byte into an Array(UInt8)) holds no storage:
      # it is no store a summary should carry.
      # A builder's (or a String grown in place's) `<<` copies the
      # text's bytes: it keeps no view of it.
      builder_copy = node.name == "<<" &&
                     node.obj.try(&.type?).try { |t| {"String::Builder", "String"}.includes?(type_name(t)) }
      if (element = args.last?) && !builder_copy && node.args.last?.try { |arg| reference?(arg) } != false
        store(receiver.roots.map { |r| field_root(r, "[]").as(UInt64) }, element, env, node, false)
      end
      store_hash_key(node, receiver, args, env)
    end
    store_kept_argument(node, receiver, args, env)
    element_result : Value? = nil
    if node.obj.try do |obj|
         obj.type?.try do |t|
           name = type_name(t)
           name.starts_with?("Array(") || name.starts_with?("Hash(")
         end
       end &&
       {"[]", "[]?", "first", "first?", "last", "last?", "fetch", "__loop_fetch"}.includes?(node.name)
      # An indexed read uses the field lent by the loop condition,
      # including when a fresh getter call obtained the same handle.
      use(Value.new([] of UInt64, @loop_storage.select { |v|
        contains_root?(receiver.roots, v.root)
      }), node)
      elements = receiver.roots.map { |r| field_root(r, "[]").as(UInt64) }
      if storage?(node)
        @pooled_roots.concat(elements)
        elements.each { |root| @root_types[root] = node.type }
        element_result = Value.new(elements, [] of View)
      elsif !elements.empty? && elements.all? { |r| env.slots.has_key?(r) }
        element_result = elements.reduce(EMPTY) do |result, root|
          contents = value_holder?(node.type?) ? Value.new([root], [] of View) : env.slots[root]
          merge(result, stored(contents, env))
        end
      end
    end
    inputs = [receiver] + args
    call_result = EMPTY
    result_fields = [] of UInt64
    summarized = false
    incomplete_result = false
    reset_roots = [] of UInt64
    targets = @graph.targets(node)
    # What the receiver's fields held before the call: a callee that
    # clears and refills them drops these from the caller's slots.
    # A summary can replace slots. Keep the handles lent by struct
    # arguments before applying those stores, for their consumed use.
    argument_slots = if !@text_only && node.args.any? { |arg| value_holder?(arg.type?) }
                       env.slots.dup
                     end
    held_before = [] of View
    if !@text_only && !receiver.roots.empty? && targets && !targets.empty?
      env.slots.each do |key, contents|
        held_before.concat(contents.views) if contains_root?(receiver.roots, key)
      end
    end
    if targets && !targets.empty?
      before_calls = env
      after_calls : Env? = nil
      targets.each do |target|
        summary = summary(target)
        call_env = summary && !summary.stores.empty? ? before_calls.dup : before_calls
        boundary = target.is_a?(External) || @graph.proc_call?(target) ||
                   (target.iyi_from_artifact? && !target.iyi_body_travelled?)
        if boundary && target.iyi_from_artifact? && !target.ris_call_contract
          node.raise "imported def lacks a checked tape contract; rebuild the module with --emit-rimod"
        end
        if boundary && (checked = @graph.contract(target))
          # A directly known proc is executed below with its environment.
          unless @graph.proc_call?(target) && !receiver.procs.empty? && !receiver.unknown_proc
            actuals = [receiver] + target.args.map_with_index do |arg, i|
              named[arg.external_name]? || args[i]? || EMPTY
            end
            summarized = true
            self_destinations : Array(UInt64)? = nil
            checked.parameters.each_with_index do |bits, i|
              # Field paths also model ordinary heap/scalar values. Only
              # a tape-capable formal can carry a borrowed storage effect.
              borrowed = i == 0 ? reference_type?(target.owner?) : reference?(target.args[i - 1])
              next unless borrowed
              input = actuals[i]? || EMPTY
              roots = source_roots(input).flat_map { |r| aliases(r, env) }.uniq
              # What the callee grows or shrinks is the argument's own
              # storage, as a summary translates it: not the storage an
              # Array argument's items view (std/socket's ask_upstream
              # clearing `heard`, whose items view a builder).
              own = (input.roots.empty? ? input.views.map(&.root) : input.roots).flat_map { |r| aliases(r, env) }.uniq
              # An unknown proc's argument: what its type's methods can
              # do decides (`handed_effect`); an object's effect is on
              # its fields, so a reference to it stays valid.
              handed = @graph.proc_call?(target) && i > 0 ? proc_argument_type(target, i - 1) : nil
              # A constructor's receiver is the value `new` just made:
              # no view of it exists yet for the constructor's own field
              # growth to move (an imported `initialize` filling Arrays).
              constructing = i == 0 && TapeScopeChecker.constructor?(target) && !handed
              if bits & TapeCallGraph::Contract::SHRINK != 0 && !constructing
                if found = handed ? handed_effect(handed, false) : WHOLE
                  shrunk = if paths = checked.shrinks[i]?
                    contract_roots(own, paths, env)
                  else
                    found == WHOLE ? own : own.flat_map { |r| found.map { |f| handed_field(r, f) } }.uniq
                  end
                  shrink(shrunk, node, chain("#{node.name} (opaque contract)"), env)
                end
              end
              if bits & TapeCallGraph::Contract::GROW != 0 && !constructing
                if found = handed ? handed_effect(handed, false) : WHOLE
                  grown = if paths = checked.grows[i]?
                    contract_roots(own, paths, env)
                  else
                    found == WHOLE ? own : own.flat_map { |r| found.map { |f| handed_field(r, f) } }.uniq
                  end
                  shrink(grown, node, chain("#{node.name} (opaque growth)"), env, true)
                end
              end
              if bits & TapeCallGraph::Contract::RETAIN != 0 && !roots.empty?
                if found = handed ? handed_effect(handed, true) : WHOLE
                  kept = found == WHOLE ? roots : roots.flat_map { |r| found.map { |f| handed_field(r, f) } }.uniq
                  @retains.concat(kept)
                  STDERR.puts "DBG unproved-contract #{node.name} #{kept.map { |r| root_name(r) }.join(",")} at #{node.location}" if ENV["RIS_DBG"]? && @checking
                  @unproved << node if @checking
                end
              end
              # STORE_SELF on the receiver itself keeps it in itself.
              if bits & TapeCallGraph::Contract::STORE_SELF != 0 && i > 0
                # Where the receiver points before this call: a store of
                # one argument made it alias that argument (a parameter),
                # and the next argument then went into the parameter.
                # A class instance keeps the input in itself, not in what
                # it already keeps, and keeps it as a view: as roots in its
                # slot the object would alias it, and the next store into
                # it would go there too (a Part kept its Multipart, which
                # kept a BodyReader of the caller's text: next_part's
                # store into the Part went into that text, from
                # std/http's artifact).
                if (owner = one_class(node.obj.try(&.type?))) && class_instance?(owner)
                  store(receiver.roots, Value.new([] of UInt64,
                    input.views + input.roots.map { |r| view(r) },
                    input.procs, input.unknown_proc), call_env, node, replace: false)
                else
                  self_destinations ||= receiver.roots.flat_map { |r| aliases(r, call_env) }.uniq
                  store(self_destinations, input, call_env, node, replace: false)
                end
              end
              if bits & TapeCallGraph::Contract::RESULT != 0
                # Only a text answer is a view of those fields: a struct
                # answer (DnsLookup#keep's DnsReply) is a value of its own,
                # which a store into an Array must still see.
                text_answer = node.type?.try { |t| type_name(t.remove_typedef) == "String" } || false
                # Text answered from a builder argument views the bytes
                # written into it, as a summarized `texts.finish[at, n]`
                # does: not the builder itself, nor what it was handed
                # (std/uri's resolved_path, whose contract has no paths).
                builder_input = i > 0 && target.args[i - 1]?.try(&.restriction).to_s == "String::Builder"
                if text_answer && builder_input && !checked.results.has_key?(i)
                  call_result = merge(call_result,
                    Value.new([] of UInt64, input.roots.map { |root| view(root) }))
                elsif (paths = checked.results[i]?) && text_answer
                  # Views of the argument's own fields, as a summarized
                  # reader answers: as roots, a field read of the answer
                  # (`got.message`) made paths such as @bytes.@message.
                  fields = input.roots.flat_map do |root|
                    paths.map { |path| path.reduce(root) { |r, name| field_root(r, name) } }
                  end.uniq
                  call_result = merge(call_result,
                    Value.new([] of UInt64, fields.map { |f| view(f) }))
                elsif paths = checked.results[i]?
                  # Any other answer holds only the argument's fields the
                  # contract names, not the whole argument, as a summary
                  # answers (a `String?` header, an exchange's Hash):
                  # what the callee cleared elsewhere is no part of it.
                  fields = input.roots.flat_map do |root|
                    paths.map { |path| path.reduce(root) { |r, name| field_root(r, name) } }
                  end.uniq
                  call_result = merge(call_result, Value.new([] of UInt64, fields.map { |f| view(f) }))
                else
                  call_result = merge(call_result, input)
                end
              end
            end
            # What the callee stores, it stores after its own growth and
            # shrinking, as a summarized call does: a view it hands back
            # is born after them, not before.
            contract_stores(checked, actuals, env, call_env, node)
            # What the receiver's own fields view of its own storage the
            # callee shrank is the callee's to refill, as its summary
            # would replace it: a reader's entry naming its cleared
            # `@pax` holds the new views, born after the call's shrinks.
            # So are an object argument's (a Part next_part refills).
            own = [] of UInt64
            checked.parameters.each_with_index do |bits, i|
              next unless bits & TapeCallGraph::Contract::SHRINK != 0
              next unless i == 0 || object_actual?(node, i)
              own.concat((actuals[i]? || EMPTY).roots.flat_map { |r| aliases(r, env) })
            end
            own.uniq!
            if !@text_only && !own.empty?
              own.each { |r| @contract_refills[r] = @uses.size }
              keys = call_env.slots.keys.select do |key|
                contains_root?(own, key) &&
                  call_env.slots[key].views.any? { |v| contains_root?(own, v.root) }
              end
              keys.each do |key|
                contents = call_env.slots[key]
                call_env.slots[key] = Value.new(contents.roots,
                  contents.views.map { |v| contains_root?(own, v.root) ? view(v.root) : v },
                  contents.procs, contents.unknown_proc)
              end
            end
          end
        elsif summary
          # A proc obtained from a summary can execute a body outside
          # the lexical call tree. Record the summaries it reads too.
          if caller = @solving
            (@summary_callers[target.object_id] ||= Set(UInt64).new) << caller
          end
          summarized = true
          made_here = false
          actuals = [receiver] + target.args.map_with_index do |arg, i|
            named[arg.external_name]? || args[i]? || EMPTY
          end
          summary.shrinks.each do |root, chain|
            roots = translate(root, summary, actuals).flat_map { |r| aliases(r, env) }.uniq
            if @text_only && chain.includes?("text reset")
              reset_roots.concat(roots)
              text_reset(roots, node, env,
                chain("#{node.name} -> #{chain}"))
            else
              shrink(roots, node, chain("#{node.name} -> #{chain}"), env)
              # A callee that clears a field empties it: what the caller
              # knew it held is gone, as after a direct `clear`.
              if !@text_only && chain.ends_with?("clear") && roots.size == 1 &&
                 !@folded_roots.includes?(roots.first)
                call_env.slots.reject! { |key, _| contains_root?(roots, key) }
              end
            end
          end
          summary.grows.each do |root, cause|
            roots = translate(root, summary, actuals).flat_map do |r|
              aliases(r, env)
            end.uniq
            shrink(roots, node, chain("#{node.name} -> #{cause}"), env, true)
          end
          retained = summary.retains.flat_map { |r| translate(r, summary, actuals) }
          @retains.concat(retained)
          STDERR.puts "DBG unproved-summary #{node.name} #{retained.map { |r| root_name(r) }.join(",")} at #{node.location}" if ENV["RIS_DBG"]? && @checking && !retained.empty?
          @unproved << node if @checking && !retained.empty?
          # What the callee makes and answers is this call's allocation,
          # made here: inside any tape block around the call.
          # (Only a growing or text result: a callee that copies onto
          # another owner, `copy_to(Program.tape)`, answers no such thing.)
          # A tape struct (an @[OnTape] answer) holding what the callee
          # allocated is made here the same way.
          # A tape struct a marked callee built from text it made answers
          # no root its summary can name (its views were the callee's):
          # the call's own root stands for it, made here (SPEC 1.5).
          made_struct = !@tape_blocks.empty? && node.name != "copy_to" &&
                        summary_marked?(target) && made_struct_type?(node.type?) &&
                        answers_made_struct?(summary, actuals)
          if !@tape_blocks.empty? && node.name != "copy_to" && (@graph.fresh?(node) ||
             (node.type?.try { |t| TapeChecker.possible_string?(t) || tape_struct?(t) } &&
              @graph.allocates?(node)) || made_union?(node) || made_struct)
            @root_scopes[node.object_id] ||= @scopes.dup
            note_fresh(node.object_id) unless @root_tapes.has_key?(node.object_id)
          end
          # A tape struct a constructor built with storage it allocated (a
          # derived type's Array field) leaves as that call's result, though
          # the summary names only views of the input: `T.new(value)` ending
          # a reader def moves down by RESULT (SPEC 1.5, 1.9).
          if node.name == "new" &&
             node.type?.try { |t| tape_struct?(t) } && @graph.allocates?(node)
            @made_struct_calls << node.object_id
          end
          # A union the callee made (a SocketError beside the socket) is
          # this call's value, though a branch's summary answers none.
          made_here = !@tape_blocks.empty? && socket_union?(node.type?) &&
                      socket_error_made?(node)
          if made_here
            @root_scopes[node.object_id] ||= @scopes.dup
            note_fresh(node.object_id) unless @root_tapes.has_key?(node.object_id)
          end
          # What the callee builds and answers is built here: a store
          # into it is a store into this scope's value.
          @root_scopes[node.object_id] ||= @scopes.dup unless summary.stores.empty?
          summary.stores.each do |root, contents|
            destinations = translate(root, summary, actuals, node.object_id)
            # A store whose contents do not reach this call - an object or
            # storage the callee made, which is on the running tape - put
            # into an object from outside a tape block: the block's
            # scratch is not proved private. (A copy into an Array's own
            # pool shows no contents either; it keeps the block's tape.)
            # Bytes pushed into a builder are copied into its own
            # reservation: its growth, not a store of what the callee made.
            builder = summary_root_type(root, summary, target).try { |t| type_name(t.remove_typedef) == "String::Builder" }
            STDERR.puts "DBG fresh-store #{node.name} root=#{root} type=#{summary_root_type(root, summary, target)} at #{node.location}" if ENV["RIS_DBG"]? && contents.roots.empty? && contents.views.empty?
            store_kind = @store_kinds[target.object_id]?.try &.[root]?
            current_copy = source_roots(contents).any? { |r| current_copy?(r) }
            refuse_fresh_store(destinations, node) if current_copy
            # An unmarked callee (a one-call body) makes its arguments
            # in this scope's scratch: text or storage it made and
            # stored is this scope's, though no root of it translates
            # here (`k.put(n.to_s)`), as a local holding it would be.
            if !@text_only && !summary_marked?(target) &&
               source_roots(contents).any? { |r| callee_made?(r, summary, actuals) }
              refuse_fresh_store(destinations, node)
            end
            refuse_fresh_store(destinations, node) if (store_kind.nil? || store_kind.not_nil! & 2_u8 != 0) && contents.roots.empty? && contents.views.empty? && !summary_marked?(target) && !destinations.all? { |d| flat_array_field?(d) } && !flat_field_type?(summary_root_type(root, summary, target), root) && !builder
            incoming = resolved(
              translated(contents, summary, actuals, node.object_id),
              call_env)
            # A marked callee's own scratch cannot reach its stores: it
            # refused that itself. What it made and stored is not this
            # scope's.
            if !@text_only && summary_marked?(target)
              incoming = Value.new(incoming.roots.reject { |r| r == node.object_id },
                incoming.views.reject { |v| v.root == node.object_id },
                incoming.procs, incoming.unknown_proc)
            end
            # A summary can write on only one branch. It cannot prove
            # that an older foreign text borrow was killed on every
            # path. Keep those borrows until a direct store kills them.
            # The reset's own current binding is the permitted holder.
            destinations.each do |destination|
              next unless @text_only
              previous = stored(call_env.slots[destination]? || EMPTY, call_env)
              kept = Value.new(previous.roots.select do |r|
                text_root?(r) && !contains_root?(reset_roots, r)
              end, previous.views.select do |v|
                text_root?(v.root) && !contains_root?(reset_roots, v.root)
              end)
              incoming = merge(incoming, kept)
            end
            @store_site = @store_sites[target.object_id]?.try &.[root]?
            begin
              # A marked callee refused its own scratch at the store, so
              # what its store answers here is not fresh: a def that only
              # forwards it (`other` in a cycle) must not read it as made.
              kind = !@text_only && summary_marked?(target) ? 1_u8 : store_kind
              # A cycle's summary is still being solved when it is read:
              # an answer that replaced the slot would drop what this
              # def stored, and the store would stay dropped (SPEC 3.7).
              store(destinations, incoming, call_env, node,
                replace: !@graph.in_cycle?(target), store_kind: kind)
            ensure
              @store_site = nil
            end
          end
          # Only a field load needs read-back. Roots forwarded from an
          # argument already name its storage, even when that storage is
          # itself a field of another owner.
          summary.result.roots.each do |root|
            if @parents.has_key?(root)
              result_fields.concat(translate(root, summary, actuals, node.object_id))
            end
          end
          call_result = merge(call_result, translated(summary.result, summary, actuals, node.object_id))
          if made_here
            @root_types[node.object_id] ||= node.type
            @handed << node.object_id
            @made_unions << node.object_id
            unless call_result.roots.includes?(node.object_id)
              call_result = merge(call_result, Value.new([node.object_id], [] of View))
            end
          end
          if made_struct && !call_result.roots.includes?(node.object_id)
            @root_types[node.object_id] ||= node.type
            @handed << node.object_id
            @made_struct_calls << node.object_id
            @current_struct_calls << node.object_id if answers_current_copy?(summary, actuals)
            call_result = merge(call_result, Value.new([node.object_id], [] of View))
          end
          # A travelled body the consumer typed dead past a call it has
          # no implementation for (an `expect def` nothing includes here)
          # still stores what the producer proved it stores: its checked
          # contract says so (std/socket's ask_upstream filling `heard`).
          if target.iyi_body_travelled? && summary.stores.empty? &&
             (checked = @graph.contract(target))
            contract_stores(checked, actuals, env, call_env, node)
          end
        else
          incomplete_result = true
          unless TapeRules.runtime?(@program, target.location)
            inputs.each { |v| shrink((v.roots + v.views.map(&.root)).uniq, node, chain("#{node.name} (opaque)"), env) }
          end
        end
        after_calls = after_calls.try { |previous| join_env(previous, call_env) } || call_env
      end
      if (joined = after_calls) && !joined.same?(env)
        env.replace(joined)
      end
    elsif !TapeRules.runtime?(@program, node.location)
      inputs.each do |v|
        roots = source_roots(v)
        shrink(roots.uniq, node, chain("#{node.name} (unknown)"), env)
        @retains.concat(roots)
        STDERR.puts "DBG unproved #{node.name} #{roots.map { |r| root_name(r) }.join(",")} at #{node.location}" if ENV["RIS_DBG"]? && @checking && !roots.empty?
        @unproved << node if @checking && !roots.empty?
      end
    end
    # Arguments remain evaluated values until the call consumes them.
    consumed = @text_only ? Value.new(receiver.roots,
      receiver.views.reject { |v| contains_root?(reset_roots, v.root) },
      receiver.procs, receiver.unknown_proc) : receiver
    # What the receiver's fields hold is the callee's to order against
    # its own shrinks (a reader refilling its row): a summarized call
    # consumes the receiver, not the views its slots carry.
    if summarized && !@text_only && !receiver.roots.empty?
      held = env.slots.compact_map { |key, contents| contents.views if !contents.views.empty? && contains_root?(receiver.roots, key) }.flatten.concat(held_before).to_set
      receiver_type = one_class(node.obj.try(&.type?))
      class_receiver = receiver_type && class_instance?(receiver_type)
      unless held.empty? && !class_receiver
        remaining = consumed.views.reject do |borrow|
          held.includes?(borrow) ||
            (class_receiver && contains_root?(receiver.roots, borrow.root))
        end
        consumed = Value.new(consumed.roots, remaining,
          consumed.procs, consumed.unknown_proc)
      end
    end
    use(consumed, node)
    # A holder passed to a summarized call is consumed the same way:
    # what its fields hold is the callee's to order against its
    # shrinks (an exchange that clears its last answer for the next).
    # A view the caller keeps elsewhere is still used where it is read.
    args.each_with_index do |arg, i|
      if summarized && !@text_only && !arg.roots.empty? &&
         (arg_type = one_class(node.args[i]?.try(&.type?))) &&
         (class_instance?(arg_type) || value_holder?(arg_type))
        slots = value_holder?(arg_type) ? (argument_slots || env.slots) : env.slots
        held = slots.compact_map { |key, contents| contents.views if !contents.views.empty? && contains_root?(arg.roots, key) }.flatten.to_set
        # argument_value lends these handles as synthetic views. Only
        # discharge one when the call returns a new view of that storage.
        # Otherwise consuming the holder keeps its fields live across
        # the call, including reads on a callee loop's next round.
        # Real views already on the argument are never discharged here.
        handles = slots.flat_map do |key, contents|
          contains_root?(arg.roots, key) ? contents.roots : [] of UInt64
        end.select { |root| storage_type?(field_type(root)) }.to_set
        remaining = arg.views.reject do |borrow|
          if class_instance?(arg_type)
            held.includes?(borrow) || contains_root?(arg.roots, borrow.root)
          else
            borrow.argument && handles.includes?(borrow.root) &&
              call_result.views.any? do |returned|
                returned.root == borrow.root ||
                  slots[returned.root]?.try(&.roots.includes?(borrow.root))
              end
          end
        end
        arg = Value.new(arg.roots, remaining, arg.procs, arg.unknown_proc)
      end
      use(arg, node)
    end
    derived = receiver
    # A builder's `<<` copies its argument and answers the builder: the
    # chained result views no argument storage.
    # A String grown in place copies the same way.
    copied = node.name == "<<" && !node.block &&
             node.obj.try(&.type?).try { |t| {"String::Builder", "String"}.includes?(type_name(t)) } &&
             {"String::Builder", "String"}.includes?(type_name(node.type))
    # String's `+` copies both sides into a new String: it views neither.
    concatenated = node.name == "+" && !node.block && node.args.size == 1 &&
                   node.obj.try(&.type?).try { |t| type_name(t) } == "String" &&
                   node.args[0].type?.try { |t| type_name(t) } == "String" &&
                   type_name(node.type) == "String"
    args.each { |arg| derived = merge(derived, arg) } unless copied
    if block = node.block
      outer = env.dup
      yielded_views = derived.views
      if VIEWS.includes?(node.name)
        yielded_views += receiver.roots.map { |root| view(root) }
      end
      yielded = Value.new(derived.roots, yielded_views)
      block.args.each { |arg| outer[arg.name] = reference?(arg) ? yielded : EMPTY }
      # What the called def made and yields ends with that def or its
      # round: to the block it is scratch (SPEC 3.2, 3.6).
      fresh_args = fresh_block_args(node, block, targets, yielded, outer)
      bind_yielded_fields(block, targets, receiver, args, named, outer)
      # The summary's view of a made argument keeps it made.
      fresh_args.try &.each do |arg|
        outer[arg.name] = merge(outer[arg.name]? || EMPTY, Value.new([arg.object_id], [] of View))
      end
      # What the block is handed is the def's, not the block's scratch:
      # `a.map { |x| x }` gives each element back (SPEC 1.9).
      unless @text_only
        block.args.each do |arg|
          outer[arg.name]?.try { |v| source_roots(v).each { |r| @yielded_roots << r } }
        end
      end
      @callback_chain << "#{node.name} block"
      @scopes << block.object_id
      if node.name == "tape"
        explicit = node.name == "tape" && !node.obj
        if explicit
          @tape_blocks << block.object_id
          @tape_kinds[block.object_id] = "tape block"
        end
        block_value = value(block.body, outer)
        if explicit && !@dropped_tapes.includes?(node.object_id)
          check_leaving(block.object_id, block_value, outer, block.body.type?, block)
        end
        @tape_blocks.pop if explicit
      else
        block_value = loop_value(block.body, outer, kind: "block", fresh_args: fresh_args)
        # A yielder that keeps the block's value stores it in its
        # receiver: `h.update(k) { |v| w.downcase }` (SPEC 3.6).
        if !@text_only && targets.try(&.any? { |t| keeps_yield?(t) })
          # The value moves down to the scope around the block: a
          # receiver from outside that scope would outlive it.
          kept = receiver.roots.flat_map { |r| aliases(r, env) }.uniq
          made = source_roots(block_value).any? do |r|
            root_tapes_of(r).try(&.includes?(block.body.object_id))
          end
          refuse_fresh_store(kept, node) if made
        end
        # A program constant's initializer runs on the program's tape:
        # its value is the constant's, made on its owner. A yielder
        # that drops the value (`each`) takes nothing out of the block.
        unless node.program_initializer? || targets.try { |ts| !ts.empty? && ts.all? { |t| discards_yield?(t) } }
          check_leaving(block.body.object_id, block_value, outer, block.body.type?, block)
        end
      end
      @scopes.pop
      @callback_chain.pop
      keep_block_value(node, block, block_value, receiver, targets, env)
      use(yielded, block)
      env.keys.each { |key| env[key] = merge(env[key], outer[key]? || EMPTY) }
      (@text_only ? (env.slots.keys | outer.slots.keys) : env.slots.keys).each do |key|
        env.slots[key] = merge(env.slots[key]? || EMPTY,
          outer.slots[key]? || EMPTY)
      end
    end
    inputs.each do |input|
      input.procs.each do |literal|
        unless @active_procs.add?(literal.object_id)
          shrink(derived.roots, node,
            chain("#{node.name} (recursive callback)"), env)
          next
        end
        captured = env.dup
        # The callback may receive any of the call's tape arguments.
        literal.def.args.each { |arg| captured[arg.name] = Value.new(derived.roots, derived.views) }
        @callback_chain << "#{node.name} proc"
        loop_value(literal.def.body, captured)
        env.keys.each { |key| env[key] = merge(env[key], captured[key]? || EMPTY) }
        env.slots.each_key { |key| env.slots[key] = merge(env.slots[key], captured.slots[key]? || EMPTY) }
        @callback_chain.pop
        @active_procs.delete(literal.object_id)
      end
    end
    if {"[]", "view", "as_view", "slice_from", "new"}.includes?(node.name) &&
       type_name(node.type).starts_with?("Array::View(")
      source = node.name == "new" ? derived : receiver
      Value.new([] of UInt64,
        source.views + source.roots.map { |root| view(root) })
    elsif node.name == "new" && (type_name(node.type).starts_with?("SlicePool::Run(") ||
                                 type_name(node.type).starts_with?("SlicePool::List("))
      # A list keeps its state in its pool's words: it views the pool.
      # A run borrows initialized slots from its Ary argument. Unlike
      # allocating constructors, it must retain that storage's lifetime.
      Value.new([] of UInt64,
        (derived.views + derived.roots.map { |root| view(root) }).uniq)
    elsif {"copy_to", "dup", "new"}.includes?(node.name) || concatenated
      if reference?(node)
        copying = node.name == "copy_to"
        current = (node.name == "copy_to" && node.args.first?.try(&.type?).try do |t|
            t.to_s.includes?("RisCurrentTape")
          end)
        @root_scopes[node.object_id] = copying && !current ? [] of UInt64 : @scopes.dup
        # copy_to puts the copy on its owner, not here.
        note_fresh(node.object_id) unless copying && !current
        @copied_roots << node.object_id if node.name == "copy_to"
        @current_copies << node.object_id if copying && current && node.name == "copy_to"
        if node.name == "copy_to"
          env.slots.reject! { |root, _| contains_root?([node.object_id], root) }
        end
        # A struct `new` holds what its arguments give it: a value it
        # returns carries their storage (SPEC 1.9).
        # (The constructor's own work, not its arguments': a struct
        # holding a copied sentence is still a plain value.)
        if node.name == "new" && @graph.targets(node).try(&.any? { |t| @graph.allocates?(t.body) })
          @allocating_structs << node.object_id
          # Given nowhere else to put it, what the constructor makes is
          # on the running tape: the value holds this scope's data.
          # An owner argument takes it only if the constructor allocates
          # through it alone; anything else it makes is here.
          if @graph.targets(node).try(&.any? { |t| allocates_past_owner?(t, owner_parameters(t)) })
            @made_structs << node.object_id
          end
        end
        holder = node.name == "new" && struct_value?(node.object_id)
        # Tracked fields carry replaceable borrows. A duplicate on the
        # aggregate would survive an assignment emptying its field.
        tracked = env.slots.each_key.any? do |root|
          contains_root?([node.object_id], root)
        end
        borrowed = if @text_only && node.name.in?("new", "dup") &&
                      type_name(node.type) != "String"
                     derived.views + derived.roots.map { |root| view(root) }
                   elsif holder && !tracked
                     args.flat_map { |a| a.views + a.roots.reject { |r| struct_value?(r) }.map { |root| view(root) } }
                   else
                     [] of View
                   end
        Value.new([node.object_id], borrowed.uniq)
      else
        EMPTY
      end
    elsif copying_text?(node)
      # Keep the same independence in call summaries as at call sites.
      # Formatting reads its inputs; it retains none of their storage.
      env.slots.reject! { |root, _| contains_root?([node.object_id], root) }
      @root_types[node.object_id] = node.type
      @root_scopes[node.object_id] = @scopes.dup
      note_fresh(node.object_id)
      Value.new([node.object_id], [] of View)
    elsif element_result && reference?(node)
      if storage?(node)
        element_result = merge(element_result,
          Value.new([] of UInt64, receiver.roots.map { |r| view(r) }))
      end
      use(element_result, node)
      element_result
    elsif summarized && reference?(node)
      call_result = merge(call_result, derived) if incomplete_result
      # Result views are born after the callee's shrinks. Stored views
      # keep their original birth when read back from a holder.
      call_result = Value.new(call_result.roots,
        call_result.views.map { |v| view(v.root) })
      if !storage?(node) && !VIEWS.includes?(node.name)
        call_result = read_slots(call_result, env, node.type?, result_fields)
      end
      # A returned view can name a builder field. Its storage keeps
      # the declared field type, rather than the view's String type.
      string_view = type_name(node.type) == "String"
      call_result.roots.each do |root|
        @root_types[root] ||= (root_type(root) if string_view) || node.type
      end
      if storage?(node)
        aliases = call_result.roots.flat_map do |root|
          (env.slots[root]?.try(&.roots) || [] of UInt64).reject do |source|
            # Constructor storage built into a field is represented by
            # its receiver until rebased here. It is not an alias of
            # every sibling field in that receiver.
            contains_root?([source], root)
          end
        end
        call_result = merge(call_result, Value.new(aliases, [] of View))
      end
      call_result = resolved(call_result, env)
      call_result = stored(call_result, env)
      views = call_result.views
      array_view = type_name(node.type).starts_with?("Array::View(")
      unless storage?(node) || (value_holder?(node.type?) && !array_view)
        views += call_result.roots.reject { |r| env.slots.has_key?(r) }.map { |r| view(r) }
      end
      result = Value.new(call_result.roots, views)
      use(result, node)
      result
    elsif reference?(node) && storage?(node) && incomplete_result &&
          @graph.makes?(node)
      runtime_made(node, derived)
    elsif reference?(node)
      views = derived.views
      if VIEWS.includes?(node.name) || !storage?(node)
        views = views + derived.roots.map { |root| view(root) }
      end
      Value.new(storage?(node) ? derived.roots : [] of UInt64, views)
    else
      EMPTY
    end
  end

  class Children < Visitor
    getter result = EMPTY

    def initialize(@checker : TapeShrinkChecker, @env : Env, @root : ASTNode)
    end

    def visit(node : ASTNode)
      return true if node.same?(@root)
      @result = @checker.merge_child(@result, @checker.value(node, @env))
      false
    end
  end

  def merge_child(a : Value, b : Value) : Value
    merge(a, b)
  end
end
