# frozen_string_literal: true

module Codegraph
  module Ruby
    # Evaluates the extractor's symbolic type expressions to concrete types:
    # [:instance, qname] | [:singleton, qname] | [:relation, qname] | [:array, type].
    # Each result carries a confidence: :exact (self/constants/new), :inferred (flow + return types),
    # :heuristic (Rails naming: a `proposal` param or `@proposal` ivar is a Proposal).
    class Types
      CONFIDENCE = %i[exact inferred heuristic].freeze
      RELATION_METHODS = %w[
        where not or and order reorder includes preload eager_load joins left_joins left_outer_joins limit offset
        select distinct group having all none unscoped rewhere readonly lock merge extending references in_order_of
        excluding without where_not reverse_order unscope only except strict_loading active kept with_deleted
        only_deleted
      ].freeze
      FINDER_METHODS = %w[
        find find_by find_by! first first! last last! take take! second third find_or_create_by find_or_create_by!
        find_or_initialize_by create create! new build sole find_sole_by find_signed find_signed!
        create_or_find_by create_or_find_by! find_by_token
      ].freeze
      ARRAY_METHODS = %w[to_a load records find_each].freeze
      ELEMENT_METHODS = %w[first last find detect sample min_by max_by sole].freeze
      MAX_DEPTH = 6
      NAME_STOPLIST = %w[
        message data type status value result response request record event payload error errors options config context
        file image body content key token source target action state format kind mode level scope label title text
        description details info item items entry entries parent owner object resource model node child children account
      ].to_set.freeze

      def initialize(program, dsl, factories:)
        @program = program
        @dsl = dsl
        @factories = factories
        @ivar_types = build_ivar_types
        @depth = 0
        @away = false
        @gave_up = false
        @method_memo = {}
      end

      Ctx = Struct.new(:file, :scope, :owner, :singleton, :described, :lets, :controller, keyword_init: true)

      def resolve(expr, ctx)
        return [nil, nil] if expr.nil?
        return give_up if @depth > MAX_DEPTH

        @depth += 1
        begin
          evaluate(expr, ctx)
        ensure
          @depth -= 1
        end
      end

      # Every type an expression can have; `resolve` answers with the first.
      def alternatives(expr, ctx, depth = 0)
        return [] if expr.nil? || depth > MAX_DEPTH

        found =
          case expr
          in [:either, left, right]
            # Branches sit side by side, so a long `case` isn't a deep one.
            alternatives(left, ctx, depth) + alternatives(right, ctx, depth)
          in [:call, receiver, name] unless receiver == [:self] && ctx.lets&.call(name)
            alternatives(receiver, ctx, depth + 1).flat_map { |type, confidence| returned_alternatives(type, name, confidence, depth) }
          in [:ivar, name] unless ctx.controller
            types = ivar_types(ctx, name)
            types.empty? ? [resolve(expr, ctx)] : types
          else
            [resolve(expr, ctx)]
          end
        found.select(&:first).uniq(&:first)
      end

      def returned_alternatives(type, name, confidence, depth)
        method = @program.lookup(type[1], name, singleton: type[0] == :singleton) if %i[instance singleton].include?(type[0])
        return [return_type(type, name, confidence)] unless method && !method[:rtype] && method[:file] && branches?(method[:returns])

        alternatives(method[:returns], method_ctx(method, owner: type[1]), depth + 1).map { |found, sure| [found, lower(sure, :inferred, confidence)] }
      end

      def branches?(expr) = expr.is_a?(Array) && (expr[0] == :either || expr.any? { branches?(it) })

      def return_type(type, name, confidence)
        return [nil, nil] unless type

        result = typed_return(type, name, confidence)
        result&.first ? result : named_return(type, name)
      end

      def delegate_receiver(method)
        via = method[:delegate_to]
        owner = method[:owner]
        return [[:singleton, owner], :exact] if via == "class"

        if via.match?(/\A[A-Z]/)
          qname, = @program.resolve_const(via, method[:file], method[:scope] || 0)
          return [[:singleton, qname], :exact]
        end
        return ivar(Ctx.new(file: method[:file], scope: method[:scope] || 0, owner:, singleton: false), via) if via.start_with?("@")

        target = @program.lookup(owner, via, singleton: false)
        (target && from_method(target, :exact)) || named(via, Ctx.new(file: method[:file], scope: method[:scope] || 0, owner:))
      end

      def typed_return(type, name, confidence)
        case type
        in [:singleton, qname]
          return [[:instance, qname], confidence] if name == "new"
          return [[:singleton, qname], confidence] if name == "class"

          from_method(@program.lookup_on_class(qname, name), confidence, receiver: qname) || model_query(qname, name, confidence)
        in [:instance, qname]
          return [[:singleton, qname], confidence] if name == "class"

          from_method(@program.lookup(qname, name, singleton: false), confidence, receiver: qname) || [nil, nil]
        in [:relation, qname]
          return [[:instance, qname], confidence] if ELEMENT_METHODS.include?(name) || FINDER_METHODS.include?(name)
          return [[:array, [:instance, qname]], confidence] if ARRAY_METHODS.include?(name)
          return [type, confidence] if RELATION_METHODS.include?(name)

          from_method(@program.lookup(qname, name, singleton: true), confidence) || [nil, nil]
        in [:array, element]
          return [element, confidence] if ELEMENT_METHODS.include?(name)
          return [type, confidence] if %w[select reject filter sort_by sort compact uniq reverse take drop].include?(name)

          [nil, nil]
        else
          [nil, nil]
        end
      end

      def lower(*confidences)
        confidences.compact.max_by { CONFIDENCE.index(it) }
      end

      private
      def evaluate(expr, ctx)
        case expr
        in [:self]
          return [[:instance, "ActionView::Base"], :exact] if ctx.owner == "ActionView::Base"

          [[ctx.singleton ? :singleton : :instance, ctx.owner], :exact]
        in [:const, { path:, scope: }]
          qname, known = @program.resolve_const(path, ctx.file, scope)
          return [[:singleton, qname], :exact] if @program.decls.key?(qname) || !known

          constant = @program.consts[qname]
          value = constant && constant[:value]
          return [nil, nil] unless value

          resolve(value, Ctx.new(file: constant[:file], scope: constant[:scope], owner: @program.owner_of(constant[:file], constant[:scope]), singleton: true))
        in [:new, inner]
          type, confidence = resolve(inner, ctx)
          type&.first == :singleton ? [[:instance, type[1]], confidence] : [nil, nil]
        in [:call, [:self], name] if ctx.lets && (let = ctx.lets.call(name))
          let[:returns] ? resolve(let[:returns], ctx) : [nil, nil]
        in [:call, [:self], "subject"] if ctx.described && @program.class?(ctx.described)
          [[:instance, ctx.described], :inferred]
        in [:call, receiver, name]
          type, confidence = resolve(receiver, ctx)
          result, result_confidence = return_type(type, name, confidence)
          [result, lower(result_confidence, :inferred, confidence)]
        in [:ivar, name]
          ivar(ctx, name)
        in [:lit, name]
          [[:instance, name], :exact]
        in [:elem, inner]
          type, confidence = resolve(inner, ctx)
          case type
          in [:relation, qname] then [[:instance, qname], lower(confidence, :inferred)]
          in [:array, element] then [element, lower(confidence, :inferred)]
          else [nil, nil]
          end
        in [:or | :either, left, right]
          result = evaluate(left, ctx)
          result.first ? result : evaluate(right, ctx)
        in [:named, name]
          named(name, ctx)
        in [:param, name, position, method]
          passed, sure = passed_type([ctx.owner, ctx.singleton && method != "initialize", method], position)
          return [passed, :inferred] if passed && (sure == :inferred || method == "initialize")

          own = named(name, ctx)
          own.first ? own : [passed, sure]
        in [:factory, name, list]
          qname = @factories[name]
          return [nil, nil] unless qname

          [list ? [:array, [:instance, qname]] : [:instance, qname], :inferred]
        in [:described]
          ctx.described ? [[:singleton, ctx.described], :exact] : [nil, nil]
        else
          [nil, nil]
        end
      end

      def from_method(method, confidence, receiver: nil)
        return unless method
        return [method[:rtype], lower(confidence, :exact)] if method[:rtype]

        if method[:alias_of]
          target = @program.lookup(method[:owner], method[:alias_of], singleton: method[:side] == :singleton)
          return target && !target.equal?(method) ? from_method(target, confidence) : nil
        end
        return delegated_type(method, confidence) if method[:delegate_to]
        return attribute_type(method, confidence, receiver) if method[:generated_by] == :attr
        return unless method[:returns] && method[:file]

        late_bound = receiver && receiver != method[:owner] && self_dependent?(method[:returns])
        key = late_bound ? [method.object_id, receiver] : method.object_id
        result, result_confidence = remember(key) { resolve(method[:returns], method_ctx(method, owner: late_bound ? receiver : method[:owner])) }
        result && [result, lower(confidence, result_confidence, :inferred)]
      end

      def give_up
        @gave_up = true
        [nil, nil]
      end

      # Unknown because the chain got too long isn't unknown for good: asked directly, there may be an answer.
      def remember(key)
        return @method_memo[key] if @method_memo.key?(key)

        gave_up_before = @gave_up
        @gave_up = false
        @method_memo[key] = [nil, nil]
        result = yield
        @gave_up && result.first.nil? ? @method_memo.delete(key) : @method_memo[key] = result
        @gave_up ||= gave_up_before
        result
      end

      # A tree's `delegate :root, to: :parent` leads back to itself.
      def delegated_type(method, confidence)
        @delegating ||= Set.new.compare_by_identity
        return unless @delegating.add?(method)

        begin
          via_type, via_confidence = delegate_receiver(method)
          result = via_type && return_type(via_type, method[:delegate_method], lower(confidence, via_confidence))
          result if result&.first
        ensure
          @delegating.delete(method)
        end
      end

      # `attr_reader :order` returns whatever `@order` holds, set by the class itself or by the one it was called on.
      def attribute_type(method, confidence, receiver)
        owners = [receiver, method[:owner]].compact.uniq
        types = owners.lazy.map { ivar_types(method_ctx(method, owner: it), "@#{method[:name]}").reject { |_, sure| sure == :heuristic } }.find(&:any?)
        [types.first.first, lower(confidence, *types.map(&:last), :inferred)] if types && types.map(&:first).uniq.one?
      end

      def self_dependent?(expr)
        return false unless expr.is_a?(Array)
        return true if expr == [:self]

        expr.any? { self_dependent?(it) }
      end

      def method_ctx(method, owner: method[:owner])
        Ctx.new(file: method[:file], scope: method[:scope], owner:, singleton: method[:side] == :singleton)
      end

      def model_query(qname, name, confidence)
        return [nil, nil] unless @dsl.model?(qname)
        return [[:instance, qname], confidence] if FINDER_METHODS.include?(name)
        return [[:relation, qname], confidence] if RELATION_METHODS.include?(name)

        [nil, nil]
      end

      def ivar(ctx, name)
        ctx = Ctx.new(**ctx.to_h, owner: ctx.controller, singleton: false) if ctx.controller
        results = ivar_types(ctx, name)
        return [results.first.first, lower(*results.map(&:last), :inferred)] if results.map(&:first).uniq.one?

        named(name.delete_prefix("@"), ctx)
      end

      def ivar_types(ctx, name)
        return [] unless @ivar_types.dig([ctx.owner, ctx.singleton], name)

        (@ivar_memo ||= {})[[ctx.owner, ctx.singleton, ctx.described, name, @depth, @away]] ||= assigned_types(ctx, name)
      end

      def assigned_types(ctx, name)
        (@ivar_types.dig([ctx.owner, ctx.singleton], name) || []).filter_map do |expr, file, scope|
          type, confidence = resolve(expr, Ctx.new(file:, scope:, owner: ctx.owner, singleton: ctx.singleton, described: ctx.described))
          [type, confidence] if type
        end
      end

      def named_return(type, name)
        return [nil, nil] if type[0] == :array || !@program.decls.key?(type[1])

        name = name.delete_prefix("current_")
        return [nil, nil] if NAME_STOPLIST.include?(name) || !name.match?(/\A[a-z][a-z0-9_]*\z/)

        result, confidence = named(name, Ctx.new(file: "", scope: 0, owner: "Object"), on_receiver: true)
        model = result && (result[0] == :relation || @dsl.model?(result[1]))
        model ? [result, confidence] : [nil, nil]
      end

      # What callers hand the method, when every caller whose argument is known agrees; guesses count when nothing is known.
      def passed_type(method, position)
        key = [method, position, (@depth if @away)]
        @passed_memo ||= {}
        return @passed_memo[key] if @passed_memo.key?(key)

        @passed_memo[key] = nil
        found = away_from_here { (calls_handing_over[method] || []).map { |call, ctx| resolve(call[:passed][position], ctx) } }.select(&:first)
        guesses, known = found.partition { |_, confidence| confidence == :heuristic }
        types = (known.any? ? known : guesses).map(&:first).uniq
        @passed_memo[key] = [types.first, known.any? ? :inferred : :heuristic] if types.one?
      end

      # An expression in another method isn't as deep as we are here. One that leads to yet another
      # constructor is, or a value handed from class to class would be followed through the whole app.
      def away_from_here
        return yield if @away

        depth = @depth
        @depth = 0
        @away = true
        yield
      ensure
        if depth
          @depth = depth
          @away = false
        end
      end

      # Calls by the method that gets their arguments; for `Job.new(x)`, or `Job.call(x)` when `call` is `new(...)`, that's `initialize`.
      def calls_handing_over
        @calls_handing_over ||= @program.facts.each_with_object({}) do |(file, facts), found|
          next if file.start_with?("spec/", "test/") || @program.standalone?(file)

          facts[:calls].each do |call|
            next if call[:passed].blank?

            ctx = Ctx.new(file:, scope: call[:scope], owner: @program.owner_of(file, call[:scope]), singleton: call[:singleton])
            method = receiving_method(call, ctx)
            (found[[method[:owner], method[:side] == :singleton, method[:name]]] ||= []) << [call, ctx] if method && !method[:generated_by]
          end
        end
      end

      def receiving_method(call, ctx)
        return @program.lookup(ctx.owner, call[:name], singleton: ctx.singleton) if call[:receiver] == [:self]

        qname, known = @program.resolve_const(call[:receiver][1][:path], ctx.file, call[:receiver][1][:scope])
        return unless known && @program.decls.key?(qname)
        return @program.lookup(qname, "initialize", singleton: false) if @program.class?(qname) && (call[:name] == "new" || forwards_to_new?(qname, call[:name]))

        @program.lookup(qname, call[:name], singleton: true)
      end

      def forwards_to_new?(qname, name)
        method = @program.lookup(qname, name, singleton: true)
        forwarders.include?([method[:file], method[:index]]) if method
      end

      def forwarders
        @forwarders ||= @program.facts.flat_map { |file, facts| facts[:calls].filter_map { [file, it[:method]] if it[:forwards] && it[:name] == "new" } }.to_set
      end

      # On a known receiver, another class's association of that name says nothing.
      def named(name, ctx, on_receiver: false)
        (@named_memo ||= {})[[name, ctx.file, ctx.scope, on_receiver]] ||= named_uncached(name, ctx, on_receiver)
      end

      def named_uncached(name, ctx, on_receiver)
        singular = name.singularize
        qname, known = @program.resolve_const(singular.camelize, ctx.file, ctx.scope)
        unless known && @program.class?(qname) && (@program.standalone?(ctx.file) || !@program.standalone_only?(qname))
          target = @dsl.association_target_named(name) unless on_receiver || NAME_STOPLIST.include?(name)
          return target ? [target, :heuristic] : [nil, nil]
        end

        if singular == name
          [[:instance, qname], :heuristic]
        else
          [@dsl.model?(qname) ? [:relation, qname] : [:array, [:instance, qname]], :heuristic]
        end
      end

      def build_ivar_types
        types = {}
        @program.facts.each do |file, facts|
          facts[:ivars].each do |fact|
            next unless fact[:value]

            owner = @program.owner_of(file, fact[:scope])
            ((types[[owner, fact[:singleton]]] ||= {})[fact[:name]] ||= []) << [fact[:value], file, fact[:scope]]
          end
        end
        types
      end
    end
  end
end
