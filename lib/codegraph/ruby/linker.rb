# frozen_string_literal: true

require_relative "program"
require_relative "rails_dsl"
require_relative "types"
require_relative "core_methods"

module Codegraph
  module Ruby
    # Emits the Ruby half of the graph from per-file facts: declarations, hierarchy, generated Rails
    # methods, schema, routes, constant references and type-resolved call edges. Calls that can't be
    # bound to a definition land in graph unresolved index (name → sites) instead of edges.
    class Linker
      JOB_METHODS = %w[perform_async perform_in perform_at perform_bulk perform_later perform_now perform_inline].freeze
      RSPEC_COUNTS = %w[once twice thrice].freeze
      MAILER_ROOTS = %w[ActionMailer::Base ApplicationMailer].freeze
      CONTROLLER_ROOTS = %w[ActionController::Base ApplicationController ActionController::API].freeze
      LAMBDA_DSL = %w[scope define_method define_singleton_method].freeze
      DIRTY_SUFFIX = /\A(?:saved_change_to_|will_save_change_to_|restore_|clear_)?(.+?)(?:_changed\?|_was|_before_last_save|_in_database|_previously_changed\?|_previously_was|_change|_previous_change|_change_to_be_saved|_before_type_cast|_came_from_user\?|_will_change!|\?)?\z/

      def initialize(facts_by_file, graph:, schema:, routes:, views: nil)
        @facts = facts_by_file
        @graph = graph
        @schema = schema
        @routes = routes
        @views = views
        @view_contexts = {}
        @unresolved = {}
        @pending_strings = []
      end

      attr_reader :program, :dsl, :unresolved, :pending_strings

      def link
        @program = Program.new(@facts)
        @dsl = RailsDsl.new(@program, schema_tables: @schema.tables, schema_file: @schema.file).apply
        @factories = build_factories
        @types = Types.new(@program, @dsl, factories: @factories)
        build_view_contexts
        emit_declarations
        emit_methods
        emit_hierarchy
        emit_schema
        emit_dsl_edges
        emit_routes
        emit_factories
        @facts.each { |file, facts| emit_file(file, facts) }
        emit_templates
        emit_pending_strings
        @graph.unresolved.merge!(@unresolved)
        collect_word_sites
        self
      end

      def caller_id(file, scope_id, method_index, line: nil)
        facts = @facts[file]
        method = method_index && facts[:methods][method_index]
        return spec_id(file) if method&.dig(:let)
        return method_node_id(file, method) if method

        scope = @program.scope(file, scope_id)
        return view_id(file) if @view_contexts.key?(file)
        return spec_id(file) if in_spec?(file, scope_id)
        return lambda_owner(file, scope_id, line) || "rb:#{scope.qname}" if scope && %i[class module].include?(scope.kind)

        file_id(file)
      end

      private
      def emit_declarations
        @program.decls.each_value do |decl|
          id = "rb:#{decl.qname}"
          decl.scopes.each do |scope|
            @graph.add_node(id, kind: decl.kind, name: decl.qname, lang: :ruby, file: scope.file, line: scope.fact[:line], end_line: scope.fact[:end_line])
          end
          node = @graph.node(id)
          node[:props][:superclass] = decl.superclass if decl.superclass
          node[:props][:ancestors] = @program.ancestors(decl.qname).drop(1)
          node[:props][:table] = @dsl.table_for(decl.qname) if decl.kind == :class && @dsl.model?(decl.qname)
          node[:props][:concern] = true if @program.concern?(decl.qname)
          parent = decl.qname.rpartition("::").first
          @graph.add_edge("rb:#{parent}", id, :contains) if !parent.empty? && @program.decls.key?(parent)
        end
        @program.consts.each_value do |const|
          id = "rb:#{const[:qname]}"
          next if @graph.node?(id)

          @graph.add_node(id, kind: :constant, name: const[:qname], lang: :ruby, file: const[:file], line: const[:line], value: const[:literal].is_a?(Symbol) ? nil : const[:literal])
          owner = const[:qname].rpartition("::").first
          @graph.add_edge(ensure_const_node(owner), id, :contains) unless owner.empty?
        end
      end

      def emit_methods
        @program.methods.each do |owner, sides|
          sides.each do |side, methods|
            methods.each_value do |method|
              id = @program.method_id(owner, side, method[:name])
              @graph.add_node(
                id, kind: :method, name: method[:name], lang: :ruby, file: method[:file], line: method[:line],
                    end_line: method[:end_line], owner:, singleton: side == :singleton, visibility: method[:visibility],
                    params: method[:params], generated_by: method[:generated_by], column: method[:column],
                    returns: describe_type(method), module_function: method[:module_function]
              )
              @graph.add_edge("rb:#{owner[/\A[^@]+/]}", id, :contains) unless owner.start_with?("Object@") || owner == "Object"
              emit_method_relations(owner, side, method, id)
            end
          end
        end
      end

      def emit_method_relations(owner, side, method, id)
        if method[:alias_of]
          target = @program.lookup(owner, method[:alias_of], singleton: side == :singleton)
          @graph.add_edge(id, @program.method_id(target[:owner], target[:side], target[:name]), :alias_of, file: method[:file], line: method[:line]) if target
        end
        if method[:delegate_to]
          target = delegate_target(owner, method)
          @graph.add_edge(id, target, :delegates_to, file: method[:file], line: method[:line], via: method[:delegate_to]) if target
          add_unresolved(method[:delegate_method], id, method[:file], method[:line]) unless target
          via = @program.lookup(owner, method[:delegate_to].to_s, singleton: false)
          @graph.add_edge(id, @program.method_id(via[:owner], via[:side], via[:name]), :calls, file: method[:file], line: method[:line], confidence: :exact, via: "delegate") if via
        end
        @graph.add_edge(id, "db:#{method[:column]}", :maps_to_column) if method[:column]
        return if method[:generated_by] || (side == :singleton && method[:name] == "new")

        overridden = @program.lookup(owner, method[:name], singleton: side == :singleton, after: [owner, side])
        return unless overridden && overridden[:owner] != owner

        @graph.add_edge(id, @program.method_id(overridden[:owner], overridden[:side], overridden[:name]), :overrides, file: method[:file], line: method[:line])
      end

      def delegate_target(owner, method)
        receiver, = @types.delegate_receiver(method.merge(owner:))
        bound = bind(receiver, method[:delegate_method])
        bound && @program.method_id(bound[:owner], bound[:side], bound[:name])
      end

      def emit_hierarchy
        @program.decls.each_value do |decl|
          id = "rb:#{decl.qname}"
          if decl.superclass
            scope = decl.scopes.find { it.fact[:superclass] } || decl.scopes.first
            @graph.add_edge(id, ensure_const_node(decl.superclass), :inherits, file: scope.file, line: scope.fact[:line])
          end
          decl.mixins.each do |mixin|
            next if mixin[:qname] == decl.qname

            type = { include: :includes, extend: :extends, prepend: :prepends }[mixin[:kind]]
            @graph.add_edge(id, ensure_const_node(mixin[:qname]), type, file: mixin[:file], line: mixin[:line])
          end
        end
      end

      def collect_word_sites
        names = @schema.tables.each_value.flat_map { |table| table.columns.map(&:name) }.to_set
        names.merge(@graph.nodes.each_value.filter_map { it[:kind] == :view && it[:id][%r{\Aview:app/views/layouts/(?:.*/)?(\w+)[^/]*\z}, 1] })
        @facts.each do |file, facts|
          next if file.start_with?("spec/", "test/")

          facts[:words].each { |word, line| (@graph.word_sites[word] ||= []) << [file, line] if names.include?(word) }
        end
      end

      def emit_schema
        @schema.tables.each_value do |table|
          table_id = "db:#{table.name}"
          @graph.add_node(table_id, kind: :table, name: table.name, lang: :sql, file: @schema.file, line: table.line)
          table.columns.each do |column|
            column_id = "db:#{table.name}.#{column.name}"
            @graph.add_node(column_id, kind: :column, name: "#{table.name}.#{column.name}", lang: :sql, file: @schema.file, line: column.line, type: column.type, null: column.null)
            @graph.add_edge(table_id, column_id, :contains)
          end
        end
        @dsl.models.each do |qname, table|
          @graph.add_edge("rb:#{qname}", "db:#{table}", :backed_by) if table && @schema.tables.key?(table)
        end
      end

      def emit_dsl_edges
        @dsl.edges.each do |owner, target, type, fact, props|
          from = "rb:#{owner}"
          case target
          in [:method, name]
            method = @program.lookup(owner, name, singleton: false) || @program.lookup(owner, name, singleton: true)
            if method
              @graph.add_edge(from, @program.method_id(method[:owner], method[:side], method[:name]), type, file: fact[:file], line: fact[:line], **props)
            else
              add_unresolved(name, from, fact[:file], fact[:line], owner)
            end
          else
            @graph.add_edge(from, "rb:#{target}", type, file: fact[:file], line: fact[:line], **props)
          end
        end
      end

      def emit_routes
        @route_helpers = {}
        @routes.each do |route|
          id = "route:#{route[:verb]} #{route[:path]}"
          props = { verb: route[:verb], path: route[:path], helper: route[:helper], controller: route[:controller], action: route[:action], mount: route[:mount] }
          # Rails serves the first of two routes with the same verb and path.
          props = {} if @graph.node?(id)
          @graph.add_node(id, kind: :route, name: "#{route[:verb]} #{route[:path]}", lang: :ruby, file: route[:file], line: route[:line], **props)
          @route_helpers[route[:helper]] ||= id if route[:helper]
          next unless route[:controller] && route[:action]

          controller = "#{route[:controller].camelize}Controller"
          @graph.add_edge(id, "rb:#{controller}", :references, file: route[:file], line: route[:line], via: "route") if @program.decls.key?(controller)
          method = @program.lookup(controller, route[:action], singleton: false)
          target = method ? @program.method_id(method[:owner], method[:side], method[:name]) : "rb:#{controller}##{route[:action]}"
          ensure_external(target, route[:action]) unless method
          @graph.add_edge(id, target, :routes_to, file: route[:file], line: route[:line])
        end
      end

      def emit_factories
        @factory_facts.each do |fact|
          id = "factory:#{fact[:name]}"
          @graph.add_node(id, kind: :factory, name: fact[:name], lang: :ruby, file: fact[:file], line: fact[:line], aliases: fact[:aliases].presence)
          qname = @factories[fact[:name]]
          @graph.add_edge(id, "rb:#{qname}", :builds, file: fact[:file], line: fact[:line]) if qname
          parent = factory_names[(fact[:parent_option].presence || fact[:parent]).to_s]
          @graph.add_edge(id, "factory:#{parent}", :inherits, file: fact[:file], line: fact[:line]) if parent
        end
      end

      def emit_file(file, facts)
        @graph.add_node(file_id(file), kind: :file, name: file, lang: :ruby, file:, line: 1)
        emit_spec(file, facts) if spec_file?(file, facts)
        @current_lets = nil
        facts[:refs].each { emit_ref(file, it) }
        facts[:calls].each { emit_call(file, facts, it) }
        facts[:strings].each { emit_string(file, it) }
      end

      def emit_spec(file, facts)
        @graph.add_node(spec_id(file), kind: :spec, name: file, lang: :ruby, file:, line: 1)
        facts[:scopes].each do |scope|
          next unless scope[:kind] == :spec_group && scope[:described]

          qname, known = @program.resolve_const(scope[:described][:path], file, scope[:described][:scope])
          @graph.add_edge(spec_id(file), "rb:#{qname}", :tests, file:, line: scope[:line]) if known
        end
      end

      def emit_ref(file, ref)
        qname, known = @program.resolve_const(ref[:const][:path], file, ref[:const][:scope])
        return if ref[:string] && !(known && @program.decls.key?(qname))

        @graph.add_edge(caller_id(file, ref[:scope], ref[:method], line: ref[:line]), ensure_const_node(qname), :references, file:, line: ref[:line], via: ref[:string] ? "string" : nil)
      end

      # `query.public_send(name)` reaches the methods named by the list being looped over, or else by a constant in the same file.
      def emit_dynamic_send(from, type, call, file, facts)
        mark_dynamic_send(type, call)
        return unless type && %i[instance singleton].include?(type[0]) && call[:receiver] != [:self]

        names = call[:items] ? @dsl.names_in(call[:items], file) : facts[:listed].uniq
        names.each do |word|
          method = bind(type, word)
          next unless method && method[:owner] == type[1] && method[:visibility] == :public

          @graph.add_edge(from, @program.method_id(method[:owner], method[:side], method[:name]), :dispatches, file:, line: call[:line], confidence: :heuristic, via: call[:via], receiver: type[1])
        end
      end

      def mark_dynamic_send(type, call)
        node = type && @graph.node("rb:#{type[1]}")
        node[:props][:dynamic_send] = [node[:props][:dynamic_send], call[:via] == "public_send" ? :public : :any].compact.min_by { it == :any ? 0 : 1 } if node
      end

      # `Wisper.subscribe(Fraud, on: [:paid])` calls `Fraud.paid` when that event is sent.
      def emit_listener(from, call, ctx, file)
        type, confidence = @types.resolve(call[:listener], ctx)
        side = { instance: :instance, singleton: :singleton }[type&.first] or return
        methods = @program.methods.dig(type[1], side) || {}
        methods.each_value do |method|
          next if method[:visibility] != :public || call[:events]&.exclude?(method[:name])

          @graph.add_edge(from, @program.method_id(type[1], side, method[:name]), :dispatches, file:, line: call[:line], confidence:, via: "subscribe", receiver: type[1])
        end
      end

      # `friendly_id :name_and_number` in a class body: a macro given one of the class's own methods.
      def emit_named_method(from, type, call, file)
        return unless type&.first == :singleton

        call[:symbols].each do |name|
          method = @program.methods.dig(type[1], :instance, name)
          to = method && @program.method_id(type[1], :instance, name)
          next if method.nil? || method[:generated_by] || @graph.in_edges(to).any? { it[:from] == from && it[:type] != :contains }

          @graph.add_edge(from, to, :references, file:, line: call[:line], confidence: :heuristic, via: call[:name])
        end
      end

      # Only app classes: `ActiveRecord::Base.descendants` would otherwise vouch for every model.
      def mark_enumerated(type)
        node = type&.first == :singleton && @graph.node("rb:#{type[1]}")
        node[:props][:enumerated] = true if node && node[:locations].any? { it[:file].start_with?("app/") }
      end

      def emit_class_pattern(file, string)
        return if in_spec?(file, string[:scope])

        pattern = string[:value]
        if string[:const]
          qname, = @program.resolve_const(string[:const][:path], file, string[:const][:scope])
          prefix = @program.consts.dig(qname, :literal)
          return unless prefix.is_a?(String)

          pattern = "#{prefix}#{pattern}"
        end
        if string[:namespace]
          qname, = @program.resolve_const(string[:namespace][:path], file, string[:namespace][:scope])
          pattern = "#{qname}#{pattern}"
        end
        namespace = pattern.delete_prefix("::")[/\A((?:[A-Z]\w*::)+)[\w*:]+\z/, 1]&.delete_suffix("::")
        node = namespace && @graph.node("rb:#{namespace}")
        node[:props][:class_patterns] = [*node[:props][:class_patterns], pattern.delete_prefix("::")].uniq if node
      end

      def emit_call(file, facts, call)
        from = caller_id(file, call[:scope], call[:method], line: call[:line])
        ctx = context_for(file, facts, call)
        name = call[:name]
        return emit_super(file, facts, call, from) if call[:receiver] == [:super]

        return if call[:receiver] == [:self] && ctx.lets&.call(name)

        type, confidence = @types.resolve(call[:receiver], ctx)
        return emit_dynamic_send(from, type, call, file, facts) if name == Extractor::DYNAMIC_SEND
        return emit_runtime_const(from, type, name, call, file) if name.start_with?("::")

        emit_listener(from, call, ctx, file) if call[:listener]
        emit_named_method(from, type, call, file) if call[:symbols]
        mark_enumerated(type) if %w[descendants subclasses].include?(name) && !in_spec?(file, call[:scope])

        emit_columns(from, type, call, file) if call[:columns]
        emit_policy(from, call, ctx, file) if call[:policy]
        emit_string_dispatch(from, call, file) if call[:class_arg] && JOB_METHODS.include?(name)
        method = bind(type, name)
        method ||= ctx.controller && call[:receiver] == [:self] && @program.lookup(ctx.controller, name, singleton: false)
        type = nil if type == [:instance, "Object"] && ctx.lets
        others = emit_alternatives(from, type, method, call, ctx, file)
        if method
          to = @program.method_id(method[:owner], method[:side], method[:name])
          @graph.add_edge(from, to, :calls, file:, line: call[:line], confidence:, via: call[:via], receiver: type&.dig(1))
          emit_dispatch(from, type, method, file, call, confidence)
        elsif type&.first == :singleton && JOB_METHODS.include?(name) && (perform = @program.lookup(type[1], "perform", singleton: false))
          @graph.add_edge(from, @program.method_id(perform[:owner], perform[:side], perform[:name]), :dispatches, file:, line: call[:line], confidence:, via: name, receiver: type[1])
        elsif type && name == "new"
          @graph.add_edge(from, ensure_const_node(type[1]), :instantiates, file:, line: call[:line], confidence:)
          constructor = @program.lookup(type[1], "initialize", singleton: false)
          @graph.add_edge(from, @program.method_id(constructor[:owner], :instance, "initialize"), :calls, file:, line: call[:line], confidence:, via: "new", receiver: type[1]) if constructor
        elsif others.any?
          nil
        elsif (route = route_helper(name, call))
          @graph.add_edge(from, route, :uses_route, file:, line: call[:line])
        elsif type.nil? && (unique = guess(name, call, file))
          @graph.add_edge(from, unique, :calls, file:, line: call[:line], confidence: :heuristic, via: "unique_name")
        elsif (mailer_action = mailer_dispatch(type, name))
          @graph.add_edge(from, mailer_action, :calls, file:, line: call[:line], confidence:, via: "mailer")
        elsif call[:receiver] == [:self] && type&.first == :instance && (implementations = subclass_implementations(type[1], name)).any?
          implementations.each { @graph.add_edge(from, @program.method_id(it[:owner], it[:side], it[:name]), :dispatches, file:, line: call[:line], confidence: :heuristic, via: "subclass", receiver: type[1]) }
        else
          # A guessed class without the method was probably the wrong guess.
          add_unresolved(name, from, file, call[:line], (type[1] if type && confidence != :heuristic), confidence)
        end
      end

      # The receiver's other possible types, as in `(a || b).total`.
      def emit_alternatives(from, type, method, call, ctx, file)
        return [] if [[:self], nil].include?(call[:receiver]) || call[:receiver][0] == :const

        @types.alternatives(call[:receiver], ctx).filter_map do |other, confidence|
          next if other == type

          @graph.add_edge(from, ensure_const_node(other[1]), :instantiates, file:, line: call[:line], confidence:) if other[0] == :singleton && call[:name] == "new"
          bound = bind(other, call[:name])
          next if bound.nil? || bound.equal?(method)

          @graph.add_edge(from, @program.method_id(bound[:owner], bound[:side], bound[:name]), :calls, file:, line: call[:line], confidence:, via: "alternative", receiver: other[1])
          emit_dispatch(from, other, bound, file, call, confidence)
          bound
        end
      end

      # `self.class::LIMIT` reads whichever subclass defines it; with an unknown receiver, any class might.
      def emit_runtime_const(from, type, name, call, file)
        owners = type ? [@program.ancestors(type[1]).find { @program.declared?("#{it}#{name}") }, *subclasses(type[1])].compact : const_owners(name)
        owners.map { "#{it}#{name}" }.select { @program.declared?(it) }.uniq.each do |qname|
          @graph.add_edge(from, "rb:#{qname}", :references, file:, line: call[:line], confidence: type ? :inferred : :heuristic, via: "runtime class")
        end
      end

      def const_owners(name)
        @const_owners ||= @program.consts.keys.group_by { "::#{it.rpartition('::').last}" }.transform_values { |qnames| qnames.map { it.rpartition("::").first } }
        @const_owners[name] || []
      end

      def emit_policy(from, call, ctx, file)
        record, = @types.resolve(call[:policy][:record], ctx)
        names = [call[:policy][:headless].camelize] if call[:policy][:headless]
        names ||= @program.ancestors(record[1]) if record && %i[instance singleton relation].include?(record[0])
        policy = names&.map { "#{it}Policy" }&.find { @program.decls.key?(it) }
        return unless policy

        target =
          if call[:name] == "policy_scope"
            @program.lookup("#{policy}::Scope", "resolve", singleton: false)
          elsif call[:name] == "authorize"
            query = call[:policy][:query] || "#{call[:policy][:action]}?"
            @program.lookup(policy, query, singleton: false)
          end
        @graph.add_edge(from, "rb:#{policy}", :references, file:, line: call[:line], via: call[:name])
        @graph.add_edge(from, @program.method_id(target[:owner], target[:side], target[:name]), :calls, file:, line: call[:line], confidence: :inferred, via: call[:name], receiver: policy) if target
      end

      def emit_columns(from, type, call, file)
        return unless type && %i[instance singleton relation].include?(type[0])

        table = @dsl.table_for(type[1])
        columns = table && @schema.tables[table]&.columns&.map(&:name)
        return unless columns

        edge_type = call[:columns][:write] ? :writes_column : :reads_column
        call[:columns][:keys].each do |key|
          column = [key, "#{key}_id"].find { columns.include?(it) }
          @graph.add_edge(from, "db:#{table}.#{column}", edge_type, file:, line: call[:line], via: call[:name]) if column
        end
      end

      def emit_string_dispatch(from, call, file)
        qname, known = @program.resolve_const(call[:class_arg], file, 0)
        entry = known && @program.lookup(qname, "call", singleton: true)
        targets = entry ? late_bound_targets(entry, qname) : []
        targets = [entry] if targets.empty? && entry
        targets.each do |target|
          @graph.add_edge(from, @program.method_id(target[:owner], target[:side], target[:name]), :dispatches, file:, line: call[:line], confidence: :inferred, via: "#{call[:name]}(string)")
        end
      end

      def emit_super(file, facts, call, from)
        method = call[:method] && facts[:methods][call[:method]]
        return unless method && !method[:let]

        owner = @program.owner_of(file, method[:scope])
        side = method[:singleton] ? :singleton : :instance
        target = @program.lookup(owner, method[:name], singleton: method[:singleton], after: [owner, side])
        return unless target

        @graph.add_edge(from, @program.method_id(target[:owner], target[:side], target[:name]), :super, file:, line: call[:line])
      end

      def emit_dispatch(from, type, method, file, call, confidence)
        return unless type && type[0] == :singleton

        receiver = type[1]
        targets = late_bound_targets(method, receiver)
        targets << @program.lookup(receiver, "perform", singleton: false) if JOB_METHODS.include?(method[:name]) || JOB_METHODS.include?(call[:name])
        targets.compact.uniq.each do |target|
          @graph.add_edge(from, @program.method_id(target[:owner], target[:side], target[:name]), :dispatches, file:, line: call[:line], confidence:, via: method[:name], receiver:)
        end
      end

      # Methods a base-class method reaches on `self` that the receiver class overrides, e.g.
      # `def self.call = new.call` + `def call = perform` makes `Sub.call` dispatch to `Sub#perform`.
      # A base class calling a method on self that only its subclasses define (template method).
      def subclass_implementations(qname, name)
        subclasses(qname).filter_map { @program.lookup(it, name, singleton: false) }.uniq
      end

      def subclasses(qname)
        @subclasses ||= @program.decls.keys.each_with_object({}) do |klass, index|
          @program.ancestors(klass).drop(1).each { (index[it] ||= []) << klass }
        end
        @subclasses[qname] || []
      end

      def late_bound_targets(method, receiver, depth = 0, seen = Set.new)
        return (@late_bound ||= {})[[method.object_id, receiver]] ||= late_bound_targets(method, receiver, 1, seen).uniq if depth.zero?
        return [] if depth > 8 || !method[:index] || !seen.add?(method.object_id)

        calls_in(method).flat_map do |call|
          next super_targets(method, receiver, depth, seen) if call[:receiver] == [:super]
          # The receiver's own calls are already bound to it.
          next [] if method[:owner] == receiver

          ctx = Types::Ctx.new(file: method[:file], scope: call[:scope], owner: receiver, singleton: method[:side] == :singleton)
          type, = @types.resolve(call[:receiver], ctx)
          next [] unless type && type[1] == receiver && %i[instance singleton].include?(type[0])

          singleton = type[0] == :singleton
          name = call[:name]
          if singleton && name == "new" && !@program.lookup(receiver, name, singleton:)
            name = "initialize"
            singleton = false
          end
          target = @program.lookup(receiver, name, singleton:)
          next [] unless target

          base = @program.lookup(method[:owner], name, singleton:)
          inherited = late_bound_targets(target, receiver, depth + 1, seen)
          target.equal?(base) ? inherited : [target, *inherited]
        end
      end

      # `super` in a concern lands on whatever follows the concern in the receiver's own ancestors.
      def super_targets(method, receiver, depth, seen)
        singleton = method[:side] == :singleton
        after = [method[:owner], method[:side]]
        target = @program.lookup(receiver, method[:name], singleton:, after:)
        return [] unless target

        inherited = late_bound_targets(target, receiver, depth + 1, seen)
        target.equal?(@program.lookup(method[:owner], method[:name], singleton:, after:)) ? inherited : [target, *inherited]
      end

      def calls_in(method)
        @calls_by_method ||= Hash.new { |hash, file| hash[file] = (@facts[file]&.dig(:calls) || []).group_by { it[:method] } }
        @calls_by_method[method[:file]][method[:index]] || []
      end

      # Controller and mailer lazy lookups: `t(".done")` in Admin::TripsController#update → admin.trips.update.done.
      def action_i18n_prefix(file, string)
        method = string[:method] && @facts.dig(file, :methods, string[:method])
        return unless method && !string[:singleton]

        owner = @program.owner_of(file, method[:scope])
        return unless owner.end_with?("Controller", "Mailer")

        "#{owner.delete_suffix('Controller').underscore.tr('/', '.')}.#{method[:name]}"
      end

      def emit_string(file, string)
        from = caller_id(file, string[:scope], string[:method], line: string[:line])
        case string[:kind]
        when :i18n
          key = string[:value].to_s
          if key.start_with?(".")
            prefix = @view_contexts.dig(file, :i18n_prefix) || action_i18n_prefix(file, string)
            return unless prefix

            key = "#{prefix}#{key}"
          end
          id = "i18n:#{key}"
          @graph.add_node(id, kind: :i18n_key, name: key, lang: :yaml, dynamic: key.include?("*") || nil) unless @graph.node?(id)
          @graph.add_edge(from, id, :translates, file:, line: string[:line], dynamic: key.include?("*") || nil)
        when :key_literal
          @graph.key_literals << [from, string[:value], file, string[:line]]
        when :i18n_candidate
          wrapper = ruby_i18n_wrappers[string[:fn]]
          return unless wrapper

          key = "#{wrapper[:prefix]}#{string[:value]}#{wrapper[:suffix]}"
          @graph.add_node("i18n:#{key}", kind: :i18n_key, name: key, lang: :yaml) unless @graph.node?("i18n:#{key}")
          @graph.add_edge(from, "i18n:#{key}", :translates, file:, line: string[:line], via: string[:fn])
        when :flag
          id = "flag:#{string[:value]}"
          @graph.add_node(id, kind: :flag, name: string[:value].to_s, lang: :ruby) unless @graph.node?(id)
          @graph.add_edge(from, id, :uses_flag, file:, line: string[:line])
        when :factory
          name = factory_names[string[:value].to_s]
          @graph.add_edge(from, "factory:#{name}", :uses_factory, file:, line: string[:line]) if name
        when :class_pattern
          emit_class_pattern(file, string)
        when :render, :render_partial, :vite, :sprockets, :layout, :template, :path_literal
          @pending_strings << string.merge(file:, from:)
        end
      end

      def build_view_contexts
        return unless @views

        controllers = @program.decls.keys.select { it.end_with?("Controller", "Mailer") }
        @facts.each_key do |file|
          @view_contexts[file] = @views.context(file, controllers) if file.start_with?("app/views/")
        end
      end

      def emit_templates
        return unless @views

        @views.template_files.each { |file| @graph.add_node(view_id(file), kind: :view, name: @views.logical_path(file), lang: :erb, file:, line: 1) }
        emit_route_templates
        @program.decls.each_key do |qname|
          next unless qname.end_with?("Controller", "Mailer") && @program.class?(qname)

          base = qname.delete_suffix("Controller").underscore
          base = qname.underscore if qname.end_with?("Mailer")
          emit_conventional_layout(qname, base)
          @program.methods.dig(qname, :instance)&.each_value do |method|
            next if method[:visibility] != :public || method[:generated_by]

            @views.templates_for("#{base}/#{method[:name]}").each do |template|
              @graph.add_node(view_id(template), kind: :view, name: @views.logical_path(template), lang: :erb, file: template, line: 1)
              @graph.add_edge(@program.method_id(qname, :instance, method[:name]), view_id(template), :renders, file: method[:file], line: method[:line], implicit: true)
            end
          end
        end
      end

      # Rails picks layouts/<controller> without being told to; ApplicationController's is layouts/application.
      def emit_conventional_layout(qname, base)
        layout = @views.template_for("layouts/#{base}")
        return unless layout

        decl = @program.decls[qname].scopes.first
        @graph.add_edge("rb:#{qname}", view_id(layout), :renders, file: decl.file, line: decl.fact[:line], implicit: true)
      end

      # Partials are looked up in the rendering controller's view directory, then in each superclass's. A shared
      # partial can be rendered by any controller, so a name found in neither is matched against every directory.
      def partial_targets(string)
        file = string[:file]
        controller = @view_contexts.dig(file, :controller)
        controller ||= @program.owner_of(file, string[:scope]) unless @view_contexts.key?(file)
        prefixes = controller ? @program.ancestors(controller).select { it.end_with?("Controller", "Mailer") }.map { it.delete_suffix("Controller").underscore } : []
        @views.partials_for(string[:value], file, prefixes: [*prefixes, "application"]).map { view_id(it) }
      end

      # Actions with a template but no method, which Rails renders straight from the route.
      def emit_route_templates
        @routes.each do |route|
          next unless route[:controller] && route[:action]

          @views.templates_for("#{route[:controller]}/#{route[:action]}").each do |template|
            @graph.add_edge("route:#{route[:verb]} #{route[:path]}", view_id(template), :renders, file: route[:file], line: route[:line], implicit: true)
          end
        end
      end

      def emit_pending_strings
        @pending_strings.each do |string|
          pending_targets(string).each do |target|
            type = target.start_with?("js:") ? :mounts : :renders
            if type == :mounts && !target.match?(/\.([cm]?[jt]sx?|vue|svelte|astro)\z/)
              target = target.sub("js:", "asset:")
              @graph.add_node(target, kind: :asset, name: File.basename(target), lang: :js, file: target.delete_prefix("asset:"), line: 1)
            end
            next if @graph.out_edges(string[:from], type:).any? { it[:to] == target && it[:line] == string[:line] }

            path = target.delete_prefix("view:")
            @graph.add_node(target, kind: :view, name: @views.logical_path(path), lang: :erb, file: path, line: 1) if type == :renders && !@graph.node?(target)
            @graph.add_edge(string[:from], target, type, file: string[:file], line: string[:line])
          end
        end
      end

      def pending_targets(string)
        return [] unless @views

        value = string[:value]
        in_view = @view_contexts.key?(string[:file])
        case string[:kind]
        when :vite then [@views.pack_for(value)&.then { "js:#{it}" }].compact
        when :path_literal then [@views.pack_literal(value)&.then { "js:#{it}" }, *partial_targets(string), *@views.templates_for(value).map { view_id(it) }].compact
        when :sprockets then [@views.sprockets_for(value)&.then { "js:#{it}" }].compact
        when :template then value.include?("/") ? @views.templates_for(value).map { view_id(it) } : []
        when :layout then in_view ? partial_targets(string) : @views.templates_for("layouts/#{value.delete_prefix('layouts/')}").map { view_id(it) }
        when :render_partial then partial_targets(string)
        else in_view ? partial_targets(string) : action_templates(string)
        end
      end

      def action_templates(string)
        value = string[:value]
        owner = @program.owner_of(string[:file], string[:scope])
        logical = value.include?("/") ? [value] : @program.ancestors(owner).select { it.end_with?("Controller", "Mailer") }.map { "#{it.delete_suffix('Controller').underscore}/#{value}" } + ["application/#{value}"]
        logical.lazy.map { |name| @views.templates_for(name).map { view_id(it) } }.find(&:any?) || []
      end

      def bind(type, name)
        case type
        in [:instance, qname] then @program.lookup(qname, name, singleton: false) || dirty_column(qname, name)
        in [:singleton | :relation, qname] then @program.lookup_on_class(qname, name)
        else nil
        end
      end

      def dirty_column(qname, name)
        return unless @dsl.model?(qname)

        match = name.match(DIRTY_SUFFIX)
        column = match && (match[1] || match[2])
        return if column.nil? || column == name

        method = @program.lookup(qname, column, singleton: false)
        method if method&.dig(:generated_by) == :column
      end

      def mailer_dispatch(type, name)
        return unless type&.first == :singleton && @program.ancestors(type[1]).any? { MAILER_ROOTS.include?(it) }

        method = @program.lookup(type[1], name, singleton: false)
        method && @program.method_id(method[:owner], method[:side], method[:name])
      end

      def route_helper(name, call)
        match = name.match(/\A(.+)_(?:path|url)\z/)
        return unless match

        receiver = call[:receiver]
        helpers = receiver.is_a?(Array) && receiver[0] == :call && %w[url_helpers helpers].include?(receiver[2])
        return unless receiver == [:self] || helpers

        @route_helpers[match[1]]
      end

      def context_for(file, facts, call)
        owner = @view_contexts.key?(file) ? @view_contexts[file][:owner] : @program.owner_of(file, call[:scope])
        Types::Ctx.new(
          file:, scope: call[:scope], owner:, singleton: @view_contexts.key?(file) ? false : call[:singleton],
          controller: @view_contexts.dig(file, :controller),
          **scope_context(file, facts, call[:scope])
        )
      end

      def scope_context(file, facts, scope_id)
        (@scope_context ||= {})[[file, scope_id]] ||= { described: described_for(file, facts, scope_id), lets: lets_for(file, facts, scope_id) }
      end

      def described_for(file, facts, scope_id)
        while scope_id
          scope = facts[:scopes][scope_id]
          if scope[:kind] == :spec_group && scope[:described]
            qname, known = @program.resolve_const(scope[:described][:path], file, scope[:described][:scope])
            return qname if known
          end
          scope_id = scope[:parent]
        end
        nil
      end

      def lets_for(file, facts, scope_id)
        return unless in_spec?(file, scope_id)

        @let_index ||= {}
        index = @let_index[file] ||= facts[:methods].select { it[:let] }.group_by { it[:scope] }
        lambda do |name|
          current = scope_id
          while current
            found = index[current]&.reverse&.find { it[:name] == name }
            return found if found

            current = facts[:scopes][current][:parent]
          end
          nil
        end
      end

      def lambda_owner(file, scope_id, line)
        return unless line

        @lambda_index ||= {}
        index = @lambda_index[file] ||= @facts[file][:dsl].select { LAMBDA_DSL.include?(it[:name]) && it[:end_line] && it[:args].first.is_a?(Symbol) && it[:args].first != :__expr__ }
        dsl = index.find { it[:scope] == scope_id && it[:line] < line && line <= it[:end_line] }
        return unless dsl

        owner = @program.owner_of(file, scope_id)
        side = dsl[:name] == "define_method" && !dsl[:sclass] ? :instance : :singleton
        @program.method_id(owner, side, dsl[:args].first.to_s)
      end

      def build_factories
        @factory_facts = @facts.flat_map { |file, facts| facts[:factories].map { it.merge(file:) } }
        by_name = @factory_facts.index_by { it[:name] }
        resolve = lambda do |fact, depth = 0|
          return nil if depth > 5

          if fact[:class]
            qname, known = @program.resolve_const(fact[:class], fact[:file], fact[:scope])
            known ? qname : nil
          elsif (parent = by_name[fact[:parent_option] || fact[:parent]])
            resolve.call(parent, depth + 1)
          else
            qname, known = @program.resolve_const(fact[:name].camelize, fact[:file], fact[:scope])
            known ? qname : nil
          end
        end
        @factory_facts.each_with_object({}) do |fact, table|
          qname = resolve.call(fact)
          next unless qname

          table[fact[:name]] ||= qname
          fact[:aliases].each { table[it] ||= qname }
        end
      end

      def ruby_i18n_wrappers
        @ruby_i18n_wrappers ||= begin
          wrappers = @facts.values.flat_map { it[:i18n_wrappers] || [] }
          wrappers.group_by { it[:name] }.select { |_, found| found.uniq.one? }.transform_values(&:first)
        end
      end

      def factory_names
        @factory_names ||= @factory_facts.each_with_object({}) do |fact, table|
          table[fact[:name]] = fact[:name]
          fact[:aliases].each { table[it] ||= fact[:name] }
        end
      end

      # A bare call reaches only what is mixed in, and RSpec's own words are never the app's.
      def guess(name, call, file)
        unique = unique_method(name)
        return if unique.nil? || (RSPEC_COUNTS.include?(name) && in_spec?(file, call[:scope]))

        owner = @graph.node(unique)&.dig(:props, :owner)
        unique unless call[:receiver] == [:self] && @program.class?(owner) && owner != "Object"
      end

      def unique_method(name)
        @unique_methods ||= begin
          defined = {}
          @program.methods.each do |owner, sides|
            next if owner.include?("@") || @program.standalone_only?(owner)

            sides.each do |side, methods|
              methods.each_value { |m| (defined[m[:name]] ||= []) << @program.method_id(owner, side, m[:name]) }
            end
          end
          defined.select { |key, ids| ids.size == 1 && CoreMethods.exclude?(key) }.transform_values(&:first)
        end
        @unique_methods[name]
      end

      def add_unresolved(name, from, file, line, receiver = nil, confidence = nil)
        (@unresolved[name] ||= []) << [from, file, line, receiver, confidence]
      end

      def ensure_const_node(qname)
        id = "rb:#{qname}"
        @graph.add_node(id, kind: :external, name: qname, lang: :ruby) unless @graph.node?(id)
        id
      end

      def ensure_external(id, name)
        @graph.add_node(id, kind: :external, name:, lang: :ruby) unless @graph.node?(id)
      end

      def describe_type(method)
        return unless method[:rtype]

        method[:rtype].then { |kind, qname| kind == :relation ? "#{qname}::ActiveRecord_Relation" : qname }
      end

      def method_node_id(file, method)
        owner = @view_contexts.key?(file) ? @view_contexts[file][:owner] : @program.owner_of(file, method[:scope])
        @program.method_id(owner, method[:singleton] ? :singleton : :instance, method[:name])
      end

      def in_spec?(file, scope_id)
        scopes = @facts[file][:scopes]
        while scope_id
          return true if scopes[scope_id][:kind] == :spec_group

          scope_id = scopes[scope_id][:parent]
        end
        false
      end

      def spec_file?(file, facts) = file.end_with?("_spec.rb") || facts[:scopes].any? { it[:kind] == :spec_group }

      def spec_id(file) = "spec:#{file}"

      def view_id(file) = "view:#{file}"

      def file_id(file) = "file:#{file}"
    end
  end
end
