# frozen_string_literal: true

module Codegraph
  module Source
    # Type parameters: `find(): T` on a `Repository<Order>` gives an Order.
    # A :generic value is a parameter nobody has filled in yet; its one argument is the type that bounds it.
    module Generics
      private
      def generic(name, file, owner)
        while owner && (raw = facts[file][:defs][owner])
          found = raw[:generics]&.assoc(name)
          return Value.new(:generic, name, [(typed(found[1], file, raw[:parent]) if found[1])], true) if found

          owner = raw[:parent]
        end
      end

      def bounded(value) = value&.kind == :generic ? value.args.first : value

      def filled(value, bound)
        return value if value.nil? || bound.nil? || bound.empty?

        case value.kind
        when :generic then bound[value.ref] || value
        when :record then Value.new(:record, value.ref.transform_values { |held| -> { filled(held.call, bound) } })
        when :instance
          return value unless value.args&.any?

          computed(Value.new(:instance, value.ref, value.args.map { filled(it, bound) }, value.sure))
        else value
        end
      end

      # `InstanceType<typeof Order>` and `ReturnType<typeof setup>`.
      def computed(value)
        of = value.args&.first
        return value if value.entity || of.nil?
        return returned(of) || value if value.ref == "InstanceType" && of.kind == :class
        return returned(of) || value if value.ref == "ReturnType" && of.kind == :function

        value
      end

      def parameters_of(entity) = entity.fetch(:generics)&.map(&:first)

      # What `owner`'s type parameters are, seen from an instance of one of its subtypes.
      def bound_on(value, owner)
        return unless value.entity&.type? && owner&.type? && parameters_of(owner)

        climb(value.entity, parameters_of(value.entity).to_a.zip(value.args || []).to_h.compact, owner)
      end

      def climb(type, bound, owner)
        return bound if type.equal?(owner)

        type.defs.each do |file, raw|
          Array(raw[:bases]).each do |base|
            name, *args = Array(base)
            above = type_named(name, file)&.entity
            next unless above&.type? && !above.equal?(type) && lineage(above).include?(owner)

            given = args.map { filled(typed(it, file, index_of(file, raw)), bound) }
            return climb(above, parameters_of(above).to_a.zip(given).to_h.compact, owner)
          end
        end
        nil
      end

      # Type arguments written at a call, or told by the arguments it's given.
      def inferred(names, params, call, given, file, owner, line)
        bound = names.zip(Array(given).map { typed(it, file, owner) }).to_h.compact
        Array(params).each_with_index do |param, index|
          break if bound.size == names.size

          next unless param[:type] && call[index]

          value = evaluate(call[index], file, owner, line)
          type = param[:type]
          # `first(a, b)` fills `T...` one item at a time, and `first(all)` hands over a whole array.
          type = type.last if param[:rest] && !(value&.kind == :instance && value.ref == "[]")
          match(type, value, names, bound)
        end
        bound
      end

      def match(type, value, names, bound)
        return if value.nil?
        return names.include?(type) && (bound[type] ||= value) unless type.is_a?(Array)

        args = type.drop(1)
        return args.each { |arg| bound[arg] ||= returned(value) if names.include?(arg) } if value.kind == :class

        args.zip(value.args || []).each { |arg, held| match(arg, held, names, bound) } if value.kind == :instance
      end

      def made(value, args, given, file, owner, line)
        names = value&.entity&.type? && value.args.to_a.empty? && parameters_of(value.entity)
        return value unless names

        bound = inferred(names, constructor_of(value.entity)&.fetch(:params) || value.entity.fetch(:params), args || [], given, file, owner, line)
        bound.empty? ? value : Value.new(:instance, value.entity, names.map { bound[it] }, value.sure)
      end
    end
  end
end
