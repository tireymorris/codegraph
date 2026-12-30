# frozen_string_literal: true

require "active_support/core_ext/enumerable"
require "active_support/core_ext/object/blank"
require "prism"

module Codegraph
  module Ruby
    # Turns one Ruby source into per-file facts: lexical scopes, definitions, DSL calls, call sites with
    # symbolic receiver types, constant references. Facts never reference other files, so they cache per file.
    class Extractor
      ELEMENT_ITERATORS = %i[
        each map flat_map collect select filter reject find detect find_each each_with_index each_with_object
        filter_map sort_by group_by min_by max_by sum any? all? none? count partition index_by each_slice
        find_in_batches in_batches each_cons uniq_by to_h index_with many? one? delete_if keep_if take_while
        drop_while sum_by find_all
      ].freeze
      KEY_ITERATORS = (ELEMENT_ITERATORS + %i[each_key each_pair]).freeze
      ALWAYS_PRIVATE = %w[initialize initialize_copy initialize_dup initialize_clone respond_to_missing?].freeze
      # Macros that change or define the methods they name instead of calling them.
      NAMING_MACROS = %i[
        private public protected private_class_method public_class_method module_function private_constant attr_reader attr_writer attr_accessor
        alias_method undef_method remove_method define_method delegate memoize memo_wise attribute helper_method ruby2_keywords
      ].freeze
      ATTR_MACROS = %i[attr_reader attr_writer attr_accessor].freeze
      SELF_YIELDERS = %i[tap then yield_self with_lock].freeze
      FACTORY_METHODS = %i[create build build_stubbed create_list build_list build_stubbed_list].freeze
      SEND_METHODS = %i[send public_send __send__ try try!].freeze
      DYNAMIC_SEND = "<dynamic send>"
      PATH_LITERAL = %r{\A[\w-]+(?:/[\w.-]+)+\z}
      VISIBILITY = %i[private public protected private_class_method public_class_method module_function].freeze
      SPEC_GROUPS = %i[describe context feature shared_examples shared_context shared_examples_for].freeze
      SPEC_EXAMPLES = %i[it specify example scenario].freeze
      SPEC_LETS = %i[let let! subject subject!].freeze
      ROOT = 0
      CLASS_NAME = /\A(?:::)?[A-Z][A-Za-z0-9]*(?:::[A-Z][A-Za-z0-9]*)*\z/
      READ_ONLY_COLUMN_METHODS = Set[*%i[where rewhere find_by find_by! exists? order reorder pluck pick select group sum maximum minimum average]].freeze
      COLUMN_ARG_METHODS = %i[
        update update! update_columns update_column assign_attributes create create! new build find_or_create_by
        find_or_create_by! find_or_initialize_by create_or_find_by update_all insert insert_all upsert upsert_all
        where rewhere find_by find_by! exists? order reorder pluck pick select group sum maximum minimum average
        increment! decrement! toggle! touch
      ].freeze

      HANDLERS = {
        class_node: :visit_class,
        module_node: :visit_module,
        singleton_class_node: :visit_singleton_class,
        def_node: :visit_def,
        call_node: :visit_call,
        constant_read_node: :visit_const_ref,
        constant_path_node: :visit_const_ref,
        constant_write_node: :visit_const_write,
        constant_path_write_node: :visit_const_write,
        local_variable_write_node: :visit_lvar_write,
        local_variable_or_write_node: :visit_lvar_write,
        instance_variable_write_node: :visit_ivar_write,
        instance_variable_or_write_node: :visit_ivar_write,
        multi_write_node: :visit_multi_write,
        call_or_write_node: :visit_attribute_update,
        call_and_write_node: :visit_attribute_update,
        call_operator_write_node: :visit_attribute_update,
        alias_method_node: :visit_alias,
        super_node: :visit_super,
        forwarding_super_node: :visit_super,
        symbol_node: :visit_word,
        block_node: :visit_block_node,
        lambda_node: :visit_lambda,
        string_node: :visit_string, interpolated_string_node: :visit_interpolated_string, assoc_node: :visit_assoc
      }.freeze
      KEY_LITERAL = /\A[a-z_][\w-]*(\.[\w-]+)+\z/

      Context = Struct.new(:scope, :method_index, :singleton, :env, :view, :sclass, :class_methods, :factory, :symbol_params, :loops, keyword_init: true) do
        def with(**changes) = Context.new(**to_h, **changes)
      end

      def self.extract(source, file:, view: false) = new(source, file:, view:).extract

      def initialize(source, file:, view: false)
        @source = source
        @file = file
        @view = view
        @facts = {
          file:, scopes: [{ id: ROOT, kind: :root, path: nil, parent: nil, line: 1 }],
          methods: [], mixins: [], consts: [], dsl: [], calls: [], refs: [], ivars: [], strings: [], i18n_wrappers: [], factories: [],
          words: {}, listed: [], errors: []
        }
        @visibility = {}
      end

      def extract
        result = Prism.parse(@source, filepath: @file)
        @facts[:errors] = result.errors.first(3).map { "#{it.location.start_line}: #{it.message}" }
        visit(result.value, Context.new(scope: ROOT, method_index: nil, singleton: false, env: {}, view: @view))
        @facts
      end

      private
      def visit(node, ctx)
        return unless node

        (@local_strings ||= {})[[ctx.method_index, node.name]] = node.value if node.is_a?(Prism::LocalVariableWriteNode) && ctx.method_index
        handler = HANDLERS[node.type]
        handler ? send(handler, node, ctx) : visit_children(node, ctx)
      end

      # Column names also turn up as bare symbols (permit lists, dashboards) and inside SQL strings.
      def visit_word(node, _ctx)
        words = node.is_a?(Prism::SymbolNode) ? [node.unescaped.scrub] : node.unescaped.scrub.scan(/\A\w+\z|[a-z]+(?:_[a-z0-9]+)+/)
        words.each { @facts[:words][it] ||= node.location.start_line }
      end

      def visit_children(node, ctx) = node.compact_child_nodes.each { visit(it, ctx) }

      # Dotted literals may be translation keys passed around as data; the linker keeps only defined keys.
      def visit_string(node, ctx)
        visit_word(node, ctx)
        value = node.unescaped.scrub
        return unless value.valid_encoding?

        record_script_routes(node, ctx) if ctx.view

        @facts[:strings] << { kind: :path_literal, value:, scope: ctx.scope, method: ctx.method_index, line: node.location.start_line, singleton: ctx.singleton } if value.match?(PATH_LITERAL)
        @facts[:refs] << { scope: ctx.scope, method: ctx.method_index, const: { path: value, scope: ROOT }, line: node.location.start_line, string: true } if value.include?("::") && value.match?(CLASS_NAME)
        return unless value.match?(KEY_LITERAL) && !ctx.view

        @facts[:strings] << { kind: :key_literal, value:, scope: ctx.scope, method: ctx.method_index, line: node.location.start_line, singleton: ctx.singleton }
      end

      # js-routes puts every path helper on a global `Routes` for scripts in templates.
      def record_script_routes(node, ctx)
        node.unescaped.scrub.each_line.with_index do |line, index|
          line.scan(/\bRoutes\.(\w+_(?:path|url))\b/) { |(name)| @facts[:calls] << call_fact(name, [:self], node, ctx).merge(line: node.location.start_line + index) }
        end
      end

      def visit_class(node, ctx)
        visit(node.superclass, ctx)
        superclass = type_of(node.superclass, ctx) if node.superclass
        struct = class_constructor(node.superclass)
        superclass = [:const, { path: struct == :data ? "Data" : "Struct", scope: ROOT }] if struct && struct != :class_new
        members = struct_members(node.superclass, ctx) if struct
        scope = add_scope(:class, const_path(node.constant_path), ctx, node, superclass:, struct_members: members)
        visit(node.body, ctx.with(scope:, method_index: nil, singleton: true, env: {}))
      end

      def visit_module(node, ctx)
        scope = add_scope(:module, const_path(node.constant_path), ctx, node)
        visit(node.body, ctx.with(scope:, method_index: nil, singleton: true, env: {}))
      end

      def visit_singleton_class(node, ctx)
        return visit_children(node, ctx) unless node.expression.is_a?(Prism::SelfNode)

        saved = @visibility[[ctx.scope, true]]
        @visibility[[ctx.scope, true]] = :public
        visit(node.body, ctx.with(singleton: true, method_index: nil, env: {}, sclass: true))
        @visibility[[ctx.scope, true]] = saved
      end

      def visit_def(node, ctx)
        module_function = @visibility[[ctx.scope, false]] == :module_function && !ctx.sclass
        singleton = [node.receiver.is_a?(Prism::SelfNode), ctx.sclass, module_function].any?
        env = param_env(node.parameters, method: node.name.to_s)
        index = @facts[:methods].size
        @facts[:methods] << {
          scope: ctx.scope, name: node.name.to_s, singleton:, line: node.location.start_line,
          end_line: node.location.end_line, visibility: !singleton && ALWAYS_PRIVATE.include?(node.name.to_s) ? :private : current_visibility(ctx, singleton),
          params: param_names(node.parameters), returns: nil, class_methods_block: ctx.class_methods
        }
        copy_to_module(index) if module_function
        body_ctx = Context.new(scope: ctx.scope, method_index: index, singleton:, env:, view: ctx.view)
        visit(node.parameters, body_ctx)
        visit(node.body, body_ctx)
        @facts[:methods][index][:returns] = return_type(node.body, body_ctx)
        prefix = node.body&.child_nodes&.last if node.name == :table_name_prefix
        @facts[:dsl] << { scope: ctx.scope, name: "table_name_prefix=", args: [prefix.unescaped.scrub], line: node.location.start_line } if prefix.is_a?(Prism::StringNode)
        node.name
      end

      def visit_call(node, ctx)
        return visit_spec_group(node, ctx) if spec_group?(node, ctx)
        return visit_let(node, ctx) if SPEC_LETS.include?(node.name) && node.receiver.nil? && spec_scope?(ctx)
        return visit_factory_dsl(node, ctx) if factory_dsl?(node, ctx)
        return visit_body_dsl(node, ctx) if node.receiver.nil? && ctx.method_index.nil? && class_body?(ctx)
        return visit_self_writer(node, ctx) if node.receiver.is_a?(Prism::SelfNode) && ctx.method_index.nil? && class_body?(ctx) && node.name.end_with?("=")

        return visit_runner(node, ctx) if node.receiver.nil? && node.name == :runner && string_like?(node.arguments&.arguments&.first)

        record_flag_tags(node, ctx) if SPEC_EXAMPLES.include?(node.name) && node.receiver.nil? && spec_scope?(ctx)
        record_call(node, ctx)
        visit(node.receiver, ctx)
        visit(node.arguments, ctx)
        visit_erb(node, ctx) if node.name == :new && node.receiver.is_a?(Prism::ConstantReadNode) && node.receiver.name == :ERB
        visit_call_block(node, ctx)
      end

      # `ERB.new("<%= total %>")` runs its tags on whatever object renders it, usually the one that holds it.
      def visit_erb(node, ctx)
        text = node.arguments&.arguments&.first
        text = text.receiver if text.is_a?(Prism::CallNode) && text.name == :freeze
        return unless string_like?(text)

        parts = text.is_a?(Prism::StringNode) ? [text.content_loc] : text.parts.map(&:location)
        return if parts.empty?

        code = parts.map(&:slice).join.split(/(<%.*?%>)/m).map { |part| (tag = part[/\A<%(?![#%])[-=]*(.*?)-?%>\z/m, 1]) ? ";#{tag};" : part.gsub(/[^\n]/, "") }.join
        parsed = Prism.parse("#{"\n" * (parts.first.start_line - 1)}#{code}")
        visit(parsed.value, ctx.with(singleton: ctx.method_index ? ctx.singleton : false)) if parsed.success?
      end

      def visit_call_block(node, ctx)
        block = node.block
        return unless block

        if block.is_a?(Prism::BlockArgumentNode)
          sym = block.expression
          record_raw_call(sym.unescaped.scrub, [:elem, type_of(node.receiver, ctx) || [:self]], node, ctx) if sym.is_a?(Prism::SymbolNode)
          return visit(block, ctx)
        end

        env = ctx.env.dup
        params = block_param_names(block)
        receiver_type = node.receiver ? type_of(node.receiver, ctx) : [:self]
        if ELEMENT_ITERATORS.include?(node.name) && params.first
          env[params.first] = [:or, [:elem, receiver_type], [:named, params.first]]
        elsif SELF_YIELDERS.include?(node.name) && params.first
          env[params.first] = receiver_type
        end
        params.drop(1).each { env[it] ||= [:named, it] }
        params.first && (env[params.first] ||= [:named, params.first])
        symbols = ELEMENT_ITERATORS.include?(node.name) && params.first && symbol_list(node.receiver)
        items = KEY_ITERATORS.include?(node.name) && params.first && loop_items(node.receiver, ctx)
        loops = items ? { **(ctx.loops || {}), params.first.to_s => items } : ctx.loops
        visit(block.body, ctx.with(env:, loops:, symbol_params: symbols ? { **(ctx.symbol_params || {}), params.first.to_s => symbols } : ctx.symbol_params))
      end

      def visit_block_node(node, ctx) = visit(node.body, ctx.with(env: ctx.env.dup))

      def visit_lambda(node, ctx)
        env = ctx.env.dup
        block_param_names(node).each { env[it] ||= [:named, it] }
        visit(node.body, ctx.with(env:))
      end

      def visit_body_dsl(node, ctx)
        name = node.name
        args = node.arguments&.arguments || []
        case name
        when :include, :extend, :prepend
          kind = ctx.sclass && !ctx.class_methods ? :extend : name
          args.reverse_each do |arg|
            next @facts[:mixins] << { scope: ctx.scope, kind:, line: node.location.start_line } if arg.is_a?(Prism::SelfNode)

            ref = const_ref(arg, ctx)
            ref ? @facts[:mixins] << { scope: ctx.scope, kind:, const: ref, line: node.location.start_line } : visit(arg, ctx)
            visit_const_ref(arg, ctx) if ref
          end
        when *VISIBILITY
          visit_visibility(node, args, ctx)
        when :included, :class_methods, :extended, :prepended, :class_eval, :instance_eval, :concerning
          block_ctx = ctx.with(env: {})
          block_ctx = block_ctx.with(class_methods: true, sclass: true) if name == :class_methods
          visit(block_body(node), block_ctx)
        else
          @facts[:dsl] << {
            scope: ctx.scope, singleton: ctx.singleton, name: name.to_s, args: args.map { literal(it, ctx) },
            line: node.location.start_line, end_line: node.location.end_line, block: !node.block.nil?, sclass: ctx.sclass,
            visibility: current_visibility(ctx, false), loop: (loop_names(args.first, ctx) if name == :define_method)
          }
          record_string(:layout, args.first.unescaped.scrub, node, ctx) if name == :layout && args.first.is_a?(Prism::StringNode)
          record_raw_call(name.to_s, [:self], node, ctx, columns: column_args(node, args, ctx), **named_in(node, args, ctx))
          args.each { visit(it, ctx) }
          visit_call_block(node, ctx.with(method_index: nil))
        end
      end

      def visit_self_writer(node, ctx)
        @facts[:dsl] << {
          scope: ctx.scope, singleton: true, name: node.name.to_s, args: (node.arguments&.arguments || []).map { literal(it, ctx) },
          line: node.location.start_line, end_line: node.location.end_line, block: false
        }
        visit_children(node, ctx) unless node.name == :ignored_columns=
      end

      def visit_visibility(node, args, ctx)
        if args.empty?
          @visibility[[ctx.scope, ctx.sclass || false]] = node.name
          return
        end

        args.each do |arg|
          if arg.is_a?(Prism::DefNode)
            name = visit_def(arg, ctx)
            apply_visibility(ctx.scope, name.to_s, node.name, ctx)
          else
            visit(arg, ctx)
            names = ATTR_MACROS.include?(arg.try(:name)) ? attr_names(arg) : Array(literal(arg, ctx))
            names.each { apply_visibility(ctx.scope, it.to_s, node.name, ctx) }
          end
        end
      end

      # `module_function` makes a public method on the module and leaves a private one for classes that include it.
      def copy_to_module(index)
        method = @facts[:methods][index]
        @facts[:methods] << method.merge(singleton: false, visibility: :private, module_function: :copy)
        method.merge!(singleton: true, visibility: :public, module_function: :original)
      end

      def apply_visibility(scope, name, visibility, ctx)
        if visibility == :module_function
          index = @facts[:methods].rindex { it[:scope] == scope && it[:name] == name && !it[:singleton] }
          return unless index

          copy_to_module(index)
          @facts.values_at(:calls, :strings).flatten.each { it[:singleton] = true if it[:method] == index }
          return
        end
        @facts[:dsl] << { scope:, singleton: true, name: visibility.to_s, args: [name], line: nil, block: false, sclass: ctx.sclass }
      end

      def attr_names(node)
        names = (node.arguments&.arguments || []).grep(Prism::SymbolNode).map { it.unescaped.scrub }
        readers = node.name == :attr_writer ? [] : names
        readers + (node.name == :attr_reader ? [] : names.map { "#{it}=" })
      end

      def visit_spec_group(node, ctx)
        args = node.arguments&.arguments || []
        described = const_ref(args.first, ctx) if args.first
        scope = add_scope(:spec_group, nil, ctx, node, described:)
        args.each { visit(it, ctx) }
        inside = ctx.with(scope:, method_index: nil, singleton: false, env: {})
        record_flag_tags(node, inside)
        visit(block_body(node), inside)
      end

      # `it "opens", flipper: :late_hours` runs with the flag on.
      def record_flag_tags(node, ctx)
        tags = node.arguments&.arguments&.last
        return unless tags.is_a?(Prism::KeywordHashNode)

        value = tags.elements.grep(Prism::AssocNode).find { it.key.is_a?(Prism::SymbolNode) && it.key.unescaped == "flipper" }&.value
        flags = value.is_a?(Prism::ArrayNode) ? value.elements : [value]
        flags.grep(Prism::SymbolNode).each { record_string(:flag, it.unescaped.scrub, node, ctx) }
      end

      def visit_let(node, ctx)
        args = node.arguments&.arguments || []
        name = args.first.is_a?(Prism::SymbolNode) ? args.first.unescaped.scrub : "subject"
        body = node.block.is_a?(Prism::BlockNode) ? node.block.body : nil
        index = @facts[:methods].size
        @facts[:methods] << {
          scope: ctx.scope, name:, singleton: false, line: node.location.start_line, end_line: node.location.end_line,
          visibility: :public, params: [], returns: nil, let: true
        }
        @facts[:methods] << @facts[:methods][index].merge(name: "subject") if name != "subject" && node.name.to_s.start_with?("subject")
        body_ctx = ctx.with(env: ctx.env.dup)
        visit(body, body_ctx)
        @facts[:methods][index][:returns] = return_type(body, body_ctx)
      end

      def visit_factory_dsl(node, ctx)
        args = node.arguments&.arguments || []
        options = literal(args.last, ctx).is_a?(Hash) ? literal(args.last, ctx) : {}
        @facts[:factories] << {
          name: literal(args.first, ctx).to_s, class: options[:class]&.to_s, parent_option: options[:parent]&.to_s,
          parent: ctx.factory, line: node.location.start_line, scope: ctx.scope,
          aliases: Array(options[:aliases]).map(&:to_s)
        }
        visit(block_body(node), ctx.with(factory: literal(args.first, ctx).to_s))
      end

      def visit_const_ref(node, ctx)
        ref = const_ref(node, ctx)
        if ref
          @facts[:refs] << { scope: ctx.scope, method: ctx.method_index, const: ref, line: node.location.start_line }
        else
          record_raw_call("::#{node.name}", type_of(node.parent, ctx), node, ctx)
          visit_children(node, ctx)
        end
      end

      # `order.total ||= 1` both reads and writes the attribute.
      def visit_attribute_update(node, ctx)
        receiver = node.receiver ? type_of(node.receiver, ctx) : [:self]
        [node.read_name, node.write_name].each { record_raw_call(it.to_s, receiver, node, ctx) }
        visit_children(node, ctx) unless node.read_name == :ignored_columns
      end

      def listed_names(node)
        case node
        when Prism::SymbolNode, Prism::StringNode then [node.unescaped.scrub]
        when Prism::ArrayNode, Prism::HashNode, Prism::AssocNode then node.compact_child_nodes.flat_map { listed_names(it) }
        when Prism::CallNode then node.receiver ? listed_names(node.receiver) : []
        else []
        end
      end

      def visit_const_write(node, ctx)
        @facts[:listed].concat(listed_names(node.value).grep(/\A[a-z_]\w*[?!]?\z/))
        name = node.is_a?(Prism::ConstantWriteNode) ? node.name.to_s : const_path(node.target)
        value = node.value
        class_like = class_constructor(value)
        if class_like
          superclass = class_like == :class_new ? type_of(value.arguments&.arguments&.first, ctx) : nil
          superclass ||= [:const, { path: class_like == :data ? "Data" : "Struct", scope: ROOT }]
          scope = add_scope(:class, name, ctx, node, superclass:, struct_members: struct_members(value, ctx))
          visit(value.arguments, ctx)
          visit(value.block&.body, ctx.with(scope:, method_index: nil, singleton: true, env: {}))
        else
          (@const_symbols ||= {})[name] = symbol_list(value) if symbol_list(value)
          @facts[:consts] << {
            scope: ctx.scope, name:, line: node.location.start_line, value: type_of(value, ctx), literal: literal(value, ctx),
            items: loop_items(value, ctx)
          }
          visit(value, ctx)
        end
      end

      def visit_lvar_write(node, ctx)
        type = type_of(node.value, ctx)
        ctx.env[node.name.to_s] = merge_types(ctx.env[node.name.to_s], type, ctx.env.key?(node.name.to_s))
        visit(node.value, ctx)
      end

      def visit_ivar_write(node, ctx)
        type = type_of(node.value, ctx)
        @facts[:ivars] << { scope: ctx.scope, singleton: ctx.singleton, name: node.name.to_s, value: type }
        visit(node.value, ctx)
      end

      def visit_multi_write(node, ctx)
        node.lefts.each { ctx.env[it.name.to_s] = nil if it.respond_to?(:name) && it.type == :local_variable_target_node }
        visit(node.value, ctx)
      end

      def visit_alias(node, ctx)
        @facts[:dsl] << {
          scope: ctx.scope, singleton: ctx.singleton, name: "alias_method",
          args: [literal(node.new_name, ctx), literal(node.old_name, ctx)], line: node.location.start_line, block: false
        }
      end

      def visit_super(node, ctx)
        @facts[:calls] << call_fact("super", [:super], node, ctx)
        visit_children(node, ctx)
      end

      def record_call(node, ctx)
        return if ctx.view && node.receiver.is_a?(Prism::InstanceVariableReadNode) && node.receiver.name == :@output_buffer
        return if ctx.view && node.name == :freeze && node.receiver.is_a?(Prism::StringNode)

        name = node.name.to_s
        receiver = node.receiver ? type_of(node.receiver, ctx) : [:self]
        args = node.arguments&.arguments || []
        if SEND_METHODS.include?(node.name) && args.first.is_a?(Prism::SymbolNode)
          record_raw_call(args.first.unescaped.scrub, receiver, node, ctx, via: name)
        elsif SEND_METHODS.include?(node.name) && args.first.is_a?(Prism::LocalVariableReadNode) && (symbols = ctx.symbol_params&.[](args.first.name.to_s))
          symbols.each { record_raw_call(it, receiver, node, ctx, via: name) }
        elsif SEND_METHODS.include?(node.name) && args.first && !args.first.is_a?(Prism::StringNode)
          items = ctx.loops&.[](args.first.name.to_s) if args.first.is_a?(Prism::LocalVariableReadNode)
          record_raw_call(DYNAMIC_SEND, receiver, node, ctx, via: name, items:)
        elsif node.name == :method && args.first.is_a?(Prism::SymbolNode)
          record_raw_call(args.first.unescaped.scrub, receiver, node, ctx, via: "method")
        end
        record_raw_call("new", type_of(args.first, ctx), node, ctx, via: "raise") if node.name == :raise && args.first && const_path(args.first)
        record_strings(node, args, ctx)
        record_const_get(node, args, ctx) if node.name == :const_get
        record_factory_associations(node, args, ctx) if ctx.factory
        class_args = record_class_name_strings(args, ctx)
        @facts[:calls] << call_fact(name, receiver, node, ctx, args: args.size, safe: node.safe_navigation?,
                                                               class_arg: class_args.first, columns: column_args(node, args, ctx),
                                                               policy: policy_args(node, args, ctx), **passed_args(receiver, args, ctx), **named_in(node, args, ctx))
      end

      # What a call on a class, or on `self`, hands over, by position or keyword.
      def passed_args(receiver, args, ctx)
        return { forwards: true } if receiver == [:self] && args.first.is_a?(Prism::ForwardingArgumentsNode)
        return {} unless args.any? && (receiver == [:self] || receiver&.first == :const)

        positional = args.take_while { !it.is_a?(Prism::SplatNode) && !it.is_a?(Prism::KeywordHashNode) }
        passed = positional.each_with_index.to_h { |arg, position| [position, type_of(arg, ctx)] }
        keywords = args.last.is_a?(Prism::KeywordHashNode) ? args.last.elements : []
        keywords.each { passed[it.key.unescaped] = type_of(it.value, ctx) if it.is_a?(Prism::AssocNode) && it.key.is_a?(Prism::SymbolNode) }
        { passed: passed.compact }
      end

      def visit_runner(node, ctx)
        arg = node.arguments.arguments.first
        code = if arg.is_a?(Prism::StringNode)
                 arg.unescaped.scrub
               else
                 arg.parts.map { it.is_a?(Prism::StringNode) ? it.unescaped.scrub : "nil" }.join
               end
        padded = ("\n" * (node.location.start_line - 1)) + code
        visit(Prism.parse(padded).value, ctx)
        node.arguments.arguments.drop(1).each { visit(it, ctx) }
      end

      def string_like?(node) = node.is_a?(Prism::StringNode) || node.is_a?(Prism::InterpolatedStringNode)

      def record_class_name_strings(args, ctx)
        args.filter_map do |arg|
          next unless arg.is_a?(Prism::StringNode) && arg.unescaped.scrub.match?(CLASS_NAME)

          @facts[:refs] << { scope: ctx.scope, method: ctx.method_index, const: { path: arg.unescaped.scrub, scope: ROOT }, line: arg.location.start_line, string: true } unless arg.unescaped.scrub.include?("::")
          arg.unescaped.scrub
        end
      end

      def policy_args(node, args, ctx)
        return unless node.receiver.nil? && %i[authorize policy policy_scope].include?(node.name) && args.first

        query = args[1].is_a?(Prism::SymbolNode) ? args[1].unescaped.scrub : nil
        { record: type_of(args.first, ctx), headless: (args.first.unescaped.scrub if args.first.is_a?(Prism::SymbolNode)), query:, action: ctx.method_index && @facts[:methods][ctx.method_index][:name] }
      end

      def column_args(node, args, _ctx)
        return unless COLUMN_ARG_METHODS.include?(node.name)

        keys = args.flat_map do |arg|
          case arg
          when Prism::SymbolNode then [arg.unescaped.scrub]
          when Prism::KeywordHashNode, Prism::HashNode
            arg.elements.filter_map { it.key.unescaped.scrub if it.is_a?(Prism::AssocNode) && it.key.is_a?(Prism::SymbolNode) }
          else []
          end
        end
        keys.presence && { keys:, write: READ_ONLY_COLUMN_METHODS.exclude?(node.name) }
      end

      # The values a block parameter takes: { names:, const:, except: }, where const is resolved once every file is known.
      def loop_items(node, ctx)
        case node
        when Prism::ArrayNode
          names = node.elements.map { literal(it, ctx) }
          { names: names.map(&:to_s) } if names.all? { it.is_a?(String) || (it.is_a?(Symbol) && it != :__expr__) }
        when Prism::HashNode
          keys = node.elements.map { literal(it.key, ctx) if it.is_a?(Prism::AssocNode) }
          { names: keys.map(&:to_s) } if keys.all? { it.is_a?(String) || (it.is_a?(Symbol) && it != :__expr__) }
        when Prism::ConstantReadNode, Prism::ConstantPathNode then const_ref(node, ctx)&.then { { const: it } }
        when Prism::CallNode
          return unless node.receiver
          return loop_items(node.receiver, ctx) if %i[freeze keys uniq].include?(node.name)
          return unless %i[excluding without].include?(node.name)

          items = loop_items(node.receiver, ctx)
          items&.merge(except: Array(items[:except]) + node.arguments.arguments.flat_map { literal(it, ctx) }.map(&:to_s))
        end
      end

      # `define_method("paint_#{name}!")` inside a loop: the loop's items and the text around the name.
      def loop_names(node, ctx)
        parts = node.respond_to?(:parts) ? node.parts : [node]
        parts = parts.map { it.is_a?(Prism::EmbeddedStatementsNode) ? it.statements&.body&.first : it }
        variables, texts = parts.partition { !it.is_a?(Prism::StringNode) }
        variable = variables.first
        variable = variable.receiver if variable.is_a?(Prism::CallNode) && %i[to_s to_sym].include?(variable.name)
        items = variables.one? && variable.is_a?(Prism::LocalVariableReadNode) && ctx.loops&.[](variable.name.to_s)
        return unless items

        position = parts.index(variables.first)
        { items:, prefix: texts.first(position).map { it.unescaped.scrub }.join, suffix: texts.drop(position).map { it.unescaped.scrub }.join }
      end

      # `%i[a b]`, `[:a, :b].freeze`, or a constant in this file holding one — names a block parameter can take.
      def symbol_list(node)
        case node
        when Prism::ArrayNode then node.elements.all?(Prism::SymbolNode) ? node.elements.map { it.unescaped.scrub } : nil
        when Prism::CallNode then node.name == :freeze && node.receiver ? symbol_list(node.receiver) : nil
        when Prism::ConstantReadNode then @const_symbols&.[](node.name.to_s)
        end
      end

      def record_raw_call(name, receiver, node, ctx, **extra)
        @facts[:calls] << call_fact(name, receiver, node, ctx, **extra)
      end

      # `t("a.#{x}")` and `t(:b, scope: [:a, var])` become key patterns with `*` for the parts only known at runtime.
      def record_i18n(node, args, ctx)
        args = [local_string(args.first, ctx), *args.drop(1)] if args.first.is_a?(Prism::LocalVariableReadNode)
        options = args.grep(Prism::KeywordHashNode).flat_map(&:elements).grep(Prism::AssocNode)
        scope = options.find { it.key.is_a?(Prism::SymbolNode) && it.key.unescaped.scrub == "scope" }&.value
        keys = i18n_patterns(args.first, ctx)
        keys = ["*"] if keys.empty? && scope
        return if keys.empty?

        record_i18n_wrapper(args.first, scope, ctx)

        parts = if scope.is_a?(Prism::ArrayNode) then scope.elements.map { i18n_pattern(it) || "*" }
                elsif scope then [i18n_pattern(scope) || "*"]
                else []
                end
        keys.each do |key|
          @facts[:strings] << { kind: :i18n, value: [*parts, key].join("."), scope: ctx.scope, method: ctx.method_index, line: node.location.start_line, singleton: ctx.singleton }
        end
      end

      # A method that passes its first parameter (optionally inside an interpolated key) to `t` is a
      # translation helper; calls to it with literal keys are linked by the linker.
      def record_i18n_wrapper(arg, scope, ctx)
        method = ctx.method_index && @facts[:methods][ctx.method_index]
        param = method && method[:params].first
        return unless param

        prefix = if scope
                   "#{Array(scope.is_a?(Prism::ArrayNode) ? scope.elements.map { i18n_pattern(it) } : i18n_pattern(scope)).join('.')}."
                 else
                   ""
                 end
        suffix = ""
        if arg.is_a?(Prism::InterpolatedStringNode)
          holes = arg.parts.grep_v(Prism::StringNode)
          return unless holes.one? && param_read?(holes.first, param)

          at = arg.parts.index(holes.first)
          prefix += arg.parts[0...at].map { it.unescaped.scrub }.join
          suffix = arg.parts[(at + 1)..].map { it.unescaped.scrub }.join
        elsif !param_read?(arg, param)
          return
        end
        return if prefix.include?("*") || suffix.include?("*")

        @facts[:i18n_wrappers] << { name: method[:name], prefix:, suffix: }
      end

      def local_string(node, ctx)
        @local_strings&.[]([ctx.method_index, node.name]) || node
      end

      def param_read?(node, param)
        node = node.statements&.body&.first if node.is_a?(Prism::EmbeddedStatementsNode) && node.statements&.body&.one?
        node = node.receiver while node.is_a?(Prism::CallNode) && node.receiver && node.arguments.nil?
        node.is_a?(Prism::LocalVariableReadNode) && node.name.to_s == param
      end

      def i18n_patterns(node, ctx)
        case node
        when Prism::IfNode then [node.statements&.body&.last, node.subsequent&.then { it.is_a?(Prism::ElseNode) ? it.statements&.body&.last : it }].flat_map { i18n_patterns(it, ctx) }
        when Prism::OrNode then i18n_patterns(node.left, ctx) + i18n_patterns(node.right, ctx)
        when Prism::InterpolatedStringNode, Prism::InterpolatedSymbolNode
          [node.parts.map { |part| part.is_a?(Prism::StringNode) ? part.unescaped.scrub : embedded_constant(part, ctx) || "*" }.join]
        else [i18n_pattern(node)].compact
        end
      end

      def embedded_constant(part, ctx)
        read = part.is_a?(Prism::EmbeddedStatementsNode) && part.statements&.body&.one? ? part.statements.body.first : nil
        value = read.is_a?(Prism::LocalVariableReadNode) ? local_string(read, ctx) : nil
        value.is_a?(Prism::StringNode) ? value.unescaped.scrub : nil
      end

      def i18n_pattern(node)
        case node
        when Prism::StringNode, Prism::SymbolNode then node.unescaped.scrub
        when Prism::InterpolatedStringNode, Prism::InterpolatedSymbolNode
          node.parts.map { it.is_a?(Prism::StringNode) ? it.unescaped.scrub : "*" }.join
        when Prism::OrNode then i18n_pattern(node.right)
        when Prism::CallNode then node.name == :fetch && node.arguments ? i18n_pattern(node.arguments.arguments.last) : nil
        end
      end

      def record_strings(node, args, ctx)
        first = args.first
        if first.is_a?(Prism::KeywordHashNode) && %i[render render_to_string].include?(node.name)
          %w[partial action].each do |option|
            pair = first.elements.grep(Prism::AssocNode).find { it.key.is_a?(Prism::SymbolNode) && it.key.unescaped.scrub == option }
            i18n_patterns(pair.value, ctx).each { record_string(option == "partial" ? :render_partial : :render, it, node, ctx) } if pair
          end
          return
        end
        return i18n_patterns(first, ctx).each { record_string(:render, it, node, ctx) } if %i[render render_to_string].include?(node.name) && node.receiver.nil? && (first.is_a?(Prism::InterpolatedStringNode) || first.is_a?(Prism::IfNode))

        @facts[:strings] << { kind: :i18n_candidate, fn: node.name.to_s, value: first.unescaped.scrub, scope: ctx.scope, method: ctx.method_index, line: node.location.start_line, singleton: ctx.singleton } if node.receiver.nil? && (first.is_a?(Prism::StringNode) || first.is_a?(Prism::SymbolNode)) && first.unescaped.scrub.match?(/\A[a-z_]\w*(\.\w+)*\z/) && %i[t translate].exclude?(node.name)
        return record_i18n(node, args, ctx) if %i[t translate].include?(node.name) && [nil, "I18n"].include?(node.receiver && const_path(node.receiver))
        return unless first.is_a?(Prism::StringNode) || first.is_a?(Prism::SymbolNode)

        value = first.unescaped.scrub
        receiver = node.receiver && const_path(node.receiver)
        kind =
          if receiver == "Flipper" && %i[enabled? enable disable [] enable_actor disable_actor].include?(node.name)
            :flag
          elsif FACTORY_METHODS.include?(node.name) && first.is_a?(Prism::SymbolNode) && [nil, "FactoryBot"].include?(receiver)
            :factory
          elsif %i[render render_to_string].include?(node.name) && node.receiver.nil?
            :render
          elsif %i[redirect_to].include?(node.name)
            nil
          elsif node.name.to_s.start_with?("vite_", "javascript_importmap_tags") && node.receiver.nil?
            :vite
          elsif node.name == :javascript_include_tag && node.receiver.nil?
            :sprockets
          end
        return unless kind

        @facts[:strings] << {
          kind:, value:, scope: ctx.scope, method: ctx.method_index, line: node.location.start_line, singleton: ctx.singleton
        }
      end

      # `"Rules::#{name}"` or `"#{PREFIX}#{name}"`: a class name completed at runtime. The linker keeps only
      # patterns that start inside a known namespace.
      def visit_interpolated_string(node, ctx)
        first, *rest = node.parts
        read = first.statements&.body&.first if first.is_a?(Prism::EmbeddedStatementsNode)
        const = read && const_path(read)
        head = first.unescaped.scrub if first.is_a?(Prism::StringNode)
        if rest.any? && (const || head&.match?(/\A(?:::)?[A-Z]\w*::/))
          tail = rest.map { it.is_a?(Prism::StringNode) ? it.unescaped.scrub : "*" }.join
          record_string(:class_pattern, "#{head}#{tail}", node, ctx, const: const && { path: const, scope: ctx.scope })
        end
        visit_children(node, ctx)
      end

      # `template:`/`layout:` options reach `render` through wrappers and option hashes, so any pair naming a real template counts.
      def visit_assoc(node, ctx)
        i18n_patterns(node.value, ctx).each { record_string(node.key.unescaped.scrub.to_sym, it, node, ctx) } if node.key.is_a?(Prism::SymbolNode) && %w[template layout].include?(node.key.unescaped.scrub)
        visit_children(node, ctx)
      end

      # `Providers.const_get("#{name}Provider")` names a class under Providers.
      def record_const_get(node, args, ctx)
        return unless (path = const_path(node.receiver)) && args.first

        tail = i18n_patterns(args.first, ctx).presence || ["*"]
        tail.each { record_string(:class_pattern, "::#{it}", node, ctx, namespace: { path:, scope: ctx.scope }) }
      end

      def record_string(kind, value, node, ctx, **)
        @facts[:strings] << { kind:, value:, scope: ctx.scope, method: ctx.method_index, line: node.location.start_line, singleton: ctx.singleton, ** }
      end

      # Inside a factory, a bare attribute naming another factory is an implicit association, and
      # `factory: :name` an explicit one; the linker keeps only names that are real factories.
      def record_factory_associations(node, args, ctx)
        names = []
        names << node.name.to_s if node.receiver.nil? && args.empty? && node.block.nil?
        args.grep(Prism::KeywordHashNode).each do |hash|
          hash.elements.each do |pair|
            next unless pair.is_a?(Prism::AssocNode) && pair.key.is_a?(Prism::SymbolNode) && pair.key.unescaped.scrub == "factory"

            value = pair.value.is_a?(Prism::ArrayNode) ? pair.value.elements.first : pair.value
            names << value.unescaped.scrub if value.is_a?(Prism::SymbolNode)
          end
        end
        names << args.first.unescaped.scrub if node.name == :association && args.first.is_a?(Prism::SymbolNode) && names.empty?
        names.each do |name|
          @facts[:strings] << { kind: :factory, value: name, scope: ctx.scope, method: ctx.method_index, line: node.location.start_line, singleton: ctx.singleton }
        end
      end

      # Symbols handed to a macro in a class body, and the object handed to `Wisper.subscribe`.
      def named_in(node, args, ctx)
        if node.name == :subscribe && node.receiver && const_path(node.receiver) == "Wisper" && args.first
          events = args.last.is_a?(Prism::KeywordHashNode) && args.last.elements.find { it.is_a?(Prism::AssocNode) && it.key.is_a?(Prism::SymbolNode) && it.key.unescaped == "on" }
          { listener: type_of(args.first, ctx), events: events ? listed_names(events.value) : nil }
        elsif node.receiver.nil? && ctx.method_index.nil? && ctx.singleton && NAMING_MACROS.exclude?(node.name)
          { symbols: args.grep(Prism::SymbolNode).map { it.unescaped.scrub }.presence }
        else
          {}
        end
      end

      def call_fact(name, receiver, node, ctx, **extra)
        {
          name:, receiver:, scope: ctx.scope, method: ctx.method_index, singleton: ctx.singleton,
          line: node.location.start_line, col: node.location.start_column, **extra.compact
        }
      end

      def type_of(node, ctx)
        case node
        when nil then nil
        when Prism::SelfNode then [:self]
        when Prism::ConstantReadNode, Prism::ConstantPathNode
          ref = const_ref(node, ctx)
          ref && [:const, ref]
        when Prism::CallNode then call_type(node, ctx)
        when Prism::LocalVariableReadNode then ctx.env[node.name.to_s]
        when Prism::InstanceVariableReadNode then [:ivar, node.name.to_s]
        when Prism::StringNode, Prism::InterpolatedStringNode, Prism::XStringNode then [:lit, "String"]
        when Prism::IntegerNode then [:lit, "Integer"]
        when Prism::FloatNode then [:lit, "Float"]
        when Prism::ArrayNode then [:lit, "Array"]
        when Prism::HashNode then [:lit, "Hash"]
        when Prism::SymbolNode then [:lit, "Symbol"]
        when Prism::RegularExpressionNode, Prism::InterpolatedRegularExpressionNode then [:lit, "Regexp"]
        when Prism::RangeNode then [:lit, "Range"]
        when Prism::ParenthesesNode then node.body.is_a?(Prism::StatementsNode) ? type_of(node.body.body.last, ctx) : nil
        when Prism::StatementsNode then type_of(node.body.last, ctx)
        when Prism::OrNode then either(type_of(node.left, ctx), type_of(node.right, ctx))
        when Prism::AndNode then type_of(node.right, ctx)
        when Prism::IfNode then either(type_of(node.statements, ctx), type_of(node.subsequent, ctx))
        when Prism::UnlessNode then either(type_of(node.statements, ctx), type_of(node.else_clause, ctx))
        when Prism::CaseNode then [*node.conditions, node.else_clause].map { type_of(it, ctx) }.reduce { |left, right| either(left, right) }
        when Prism::ReturnNode then type_of(node.arguments.arguments.first, ctx) if node.arguments&.arguments&.one?
        when Prism::InstanceVariableOrWriteNode, Prism::LocalVariableOrWriteNode, Prism::LocalVariableWriteNode,
             Prism::InstanceVariableWriteNode, Prism::ImplicitNode
          type_of(node.value, ctx)
        when Prism::BeginNode, Prism::WhenNode, Prism::ElseNode then type_of(node.statements, ctx)
        end
      end

      # `order.with_lock { charge }` is the charge, not the order.
      def block_value(node, receiver, ctx)
        param = block_param_names(node.block).first
        type_of(node.block.body, param ? ctx.with(env: ctx.env.merge(param => receiver)) : ctx)
      end

      def call_type(node, ctx)
        name = node.name
        args = node.arguments&.arguments || []
        if node.receiver.nil?
          return [:factory, literal(args.first, ctx).to_s, name.to_s.end_with?("_list")] if FACTORY_METHODS.include?(name) && args.first.is_a?(Prism::SymbolNode)
          return [:described] if name == :described_class
          return [:call, [:self], name.to_s] if args.empty? || %i[raise fail puts p].exclude?(name)

          return nil
        end
        return [:const, { path: node.receiver.unescaped.scrub, scope: ROOT }] if %i[constantize safe_constantize].include?(name) && node.receiver.is_a?(Prism::StringNode) && node.receiver.unescaped.scrub.match?(CLASS_NAME)

        receiver = type_of(node.receiver, ctx)
        return nil unless receiver
        return [:new, receiver] if name == :new
        return receiver if name == :set && receiver[0] == :const
        return receiver if %i[presence itself freeze dup clone reload lock! tap].include?(name)
        return block_value(node, receiver, ctx) if SELF_YIELDERS.include?(name) && node.block.is_a?(Prism::BlockNode)

        [:call, receiver, name.to_s]
      end

      def return_type(body, ctx)
        last = body.is_a?(Prism::StatementsNode) ? body.body.last : body
        last = last.statements&.body&.last if last.is_a?(Prism::BeginNode)
        returned_early(body).map { type_of(it, ctx) }.reduce(type_of(last, ctx)) { |left, right| either(left, right) }
      end

      def returned_early(node)
        return [] if node.nil? || node.is_a?(Prism::DefNode) || node.is_a?(Prism::LambdaNode)
        return [node] if node.is_a?(Prism::ReturnNode)

        node.compact_child_nodes.flat_map { returned_early(it) }
      end

      def merge_types(existing, incoming, defined)
        return incoming unless defined
        return existing if incoming.nil? || existing == incoming

        either(existing, incoming)
      end

      # Any of several types, unlike `:or`, whose right side is only a guess for when the left is unknown.
      def either(left, right)
        return left || right if left.nil? || right.nil? || left == right

        [:either, left, right]
      end

      def add_scope(kind, path, ctx, node, **extra)
        id = @facts[:scopes].size
        @facts[:scopes] << {
          id:, kind:, path:, parent: ctx.scope, line: node.location.start_line, end_line: node.location.end_line, **extra
        }
        id
      end

      def block_body(node) = node.block.is_a?(Prism::BlockNode) ? node.block.body : nil

      def class_body?(ctx)
        kind = @facts[:scopes][ctx.scope][:kind]
        %i[class module].include?(kind)
      end

      def spec_scope?(ctx) = spec_chain?(ctx.scope)

      def spec_chain?(scope)
        while scope
          return true if @facts[:scopes][scope][:kind] == :spec_group

          scope = @facts[:scopes][scope][:parent]
        end
        false
      end

      def spec_group?(node, ctx)
        return false unless node.block.is_a?(Prism::BlockNode) && SPEC_GROUPS.include?(node.name)
        return const_path(node.receiver) == "RSpec" if node.receiver

        spec_scope?(ctx) || ctx.scope == ROOT
      end

      def factory_dsl?(node, ctx)
        node.receiver.nil? && node.name == :factory && !class_body?(ctx) && node.arguments&.arguments&.first.is_a?(Prism::SymbolNode)
      end

      def current_visibility(ctx, singleton)
        return :public if singleton && !ctx.sclass

        visibility = @visibility[[ctx.scope, ctx.sclass || false]] || :public
        visibility == :module_function ? :public : visibility
      end

      def class_constructor(node)
        return unless node.is_a?(Prism::CallNode) && node.receiver

        receiver = const_path(node.receiver)
        return :struct if receiver == "Struct" && node.name == :new
        return :class_new if receiver == "Class" && node.name == :new
        return :data if receiver == "Data" && node.name == :define

        nil
      end

      def struct_members(node, ctx) = (node.arguments&.arguments || []).filter_map { literal(it, ctx) if it.is_a?(Prism::SymbolNode) }.map(&:to_s)

      def const_ref(node, ctx)
        path = const_path(node)
        path && { path:, scope: ctx.scope }
      end

      def const_path(node)
        case node
        when Prism::ConstantReadNode then node.name.to_s
        when Prism::ConstantPathNode
          return "::#{node.name}" if node.parent.nil?

          parent = const_path(node.parent)
          parent && "#{parent}::#{node.name}"
        end
      end

      def literal(node, ctx)
        case node
        when Prism::SymbolNode then node.unescaped.scrub.to_sym
        when Prism::StringNode then node.unescaped.scrub
        when Prism::IntegerNode, Prism::FloatNode then node.value
        when Prism::TrueNode then true
        when Prism::FalseNode then false
        when Prism::NilNode then nil
        when Prism::ArrayNode then node.elements.map { literal(it, ctx) }
        when Prism::KeywordHashNode, Prism::HashNode
          node.elements.each_with_object({}) do |element, hash|
            next unless element.is_a?(Prism::AssocNode)

            key = literal(element.key, ctx)
            hash[key.is_a?(String) ? key.to_sym : key] = literal(element.value, ctx)
          end
        when Prism::ConstantReadNode, Prism::ConstantPathNode then const_ref(node, ctx)&.then { { const: it } }
        when Prism::LambdaNode then :__lambda__
        when Prism::CallNode
          return node.receiver.unescaped.scrub if node.name == :freeze && node.receiver.is_a?(Prism::StringNode)

          node.receiver.nil? && node.arguments.nil? ? { call: node.name.to_s } : :__expr__
        else :__expr__
        end
      end

      def param_env(params, method: nil)
        env = param_names(params).index_with { |name| [:named, name] }
        return env unless method && params

        [*params.requireds, *params.optionals].each_with_index { |param, position| env[param.name.to_s] = [:param, param.name.to_s, position, method] if param.respond_to?(:name) }
        params.keywords.each { |param| env[param.name.to_s] = [:param, param.name.to_s, param.name.to_s, method] }
        env
      end

      def param_names(params)
        return [] unless params

        names = params.requireds.filter_map { it.respond_to?(:name) ? it.name.to_s : nil }
        names += params.optionals.map { it.name.to_s }
        names += params.keywords.map { it.name.to_s }
        names << params.rest.name.to_s if params.rest.respond_to?(:name) && params.rest.name
        names
      end

      def block_param_names(block)
        params = block.parameters
        params = params.parameters if params.is_a?(Prism::BlockParametersNode)
        return [] unless params.is_a?(Prism::ParametersNode)

        params.requireds.flat_map do |param|
          case param
          when Prism::MultiTargetNode then param.lefts.filter_map { it.respond_to?(:name) ? it.name.to_s : nil }
          else param.respond_to?(:name) ? [param.name.to_s] : []
          end
        end
      end
    end
  end
end
