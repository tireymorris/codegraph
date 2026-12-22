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
        @method_memo = {}
      end

      Ctx = Struct.new(:file, :scope, :owner, :singleton, :described, :lets, :controller, keyword_init: true)

      def resolve(expr, ctx)
        return [nil, nil] if expr.nil? || @depth > MAX_DEPTH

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
            alternatives(left, ctx, depth + 1) + alternatives(right, ctx, depth + 1)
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
          result = resolve(left, ctx)
          result.first ? result : resolve(right, ctx)
        in [:named, name]
          named(name, ctx)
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
        if method[:delegate_to]
          via_type, via_confidence = delegate_receiver(method)
          result = via_type && return_type(via_type, method[:delegate_method], lower(confidence, via_confidence))
          return result&.first ? result : nil
        end
        return unless method[:returns] && method[:file]

        late_bound = receiver && receiver != method[:owner] && self_dependent?(method[:returns])
        key = late_bound ? [method.object_id, receiver] : method.object_id
        unless @method_memo.key?(key)
          @method_memo[key] = [nil, nil]
          @method_memo[key] = resolve(method[:returns], method_ctx(method, owner: late_bound ? receiver : method[:owner]))
        end
        result, result_confidence = @method_memo[key]
        result && [result, lower(confidence, result_confidence, :inferred)]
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

        (@ivar_memo ||= {})[[ctx.owner, ctx.singleton, ctx.described, name, @depth]] ||= assigned_types(ctx, name)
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

        result, confidence = named(name, Ctx.new(file: "", scope: 0, owner: "Object"))
        model = result && (result[0] == :relation || @dsl.model?(result[1]))
        model ? [result, confidence] : [nil, nil]
      end

      def named(name, ctx)
        (@named_memo ||= {})[[name, ctx.file, ctx.scope]] ||= named_uncached(name, ctx)
      end

      def named_uncached(name, ctx)
        singular = name.singularize
        qname, known = @program.resolve_const(singular.camelize, ctx.file, ctx.scope)
        return [nil, nil] unless known && @program.class?(qname)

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
