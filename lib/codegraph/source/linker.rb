# frozen_string_literal: true

require_relative "program"

module Codegraph
  module Source
    # Turns a Program into nodes and edges.
    class Linker
      def initialize(program, graph)
        @program = program
        @graph = graph
      end

      def link
        add_nodes
        @program.types.each { link_type(it) }
        satisfy_interfaces if @program.language.structural?
        @program.types.each { link_overrides(it) }
        @program.facts.each { |file, data| link_file(file, data) }
      end

      private
      def language = @program.language

      def file_id(file) = "file:#{file}"

      def add_nodes
        @program.entities.each_value do |entity|
          entity.defs.each { |file, raw| add_node(entity, file, raw) }
        end
        @program.facts.each_key { |file| @graph.add_node(file_id(file), kind: :file, name: file, lang: language.name, file:, line: 1) }
      end

      def add_node(entity, file, raw)
        owner = entity.container
        @graph.add_node(
          entity.id, kind: entity.kind, name: entity.name, lang: language.name, file:, line: raw[:line], end_line: raw[:end],
                     owner: (owner.qname if owner&.type?), visibility: raw[:visibility]&.to_sym, abstract: raw[:abstract], static: raw[:static],
                     decorators: Array(raw[:decorators]).filter_map { @program.name_of(it) }.presence, override: raw[:override], exported: raw[:exported], extends: raw[:extends]&.then { Array(it).first }
        )
        @graph.add_edge(owner.id, entity.id, :contains) if owner && raw.equal?(entity.raw)
      end

      def link_type(entity)
        entity.bases.each do |base|
          target = base.is_a?(Entity) ? base.id : external(base)
          file, line = entity.raw.dig(:base_lines, base.is_a?(Entity) ? base.id : base) || [entity.file, entity.raw[:line]]
          @graph.add_edge(entity.id, target, :inherits, file:, line:)
        end
      end

      # A type belongs to an interface when it has every method the interface asks for.
      def satisfy_interfaces
        interfaces = @program.types.select { it.kind == :interface }.map { |interface| [interface, required(interface)] }.reject { |_, names| names.nil? || names.empty? }
        holders = Hash.new { |hash, name| hash[name] = [] }
        @program.types.each { |type| methods_of(type).each { holders[it] << type } unless type.kind == :interface }
        interfaces.each do |interface, names|
          names.map { holders.fetch(it, []) }.reduce(:&).each do |type|
            next if type.bases.include?(interface)

            type.bases += [interface]
            @graph.add_edge(type.id, interface.id, :inherits, file: type.file, line: type.raw[:line], confidence: :inferred)
          end
        end
        @program.instance_variable_set(:@lineage, {})
      end

      def required(interface)
        return if interface.bases.any?(String)

        methods_of(interface)
      end

      def methods_of(type) = @program.lineage(type).flat_map { |each| each.members.values.select(&:callable?).map(&:name) }.uniq

      def link_overrides(type)
        type.members.each_value do |method|
          next unless method.callable?

          above = @program.lineage(type).drop(1).filter_map { it.methods[method.name] }
          above.each do |base|
            @graph.add_edge(method.id, base.id, :overrides)
            @graph.add_edge(base.id, method.id, :implemented_by, file: method.file, line: method.raw[:line]) if base.abstract?
          end
        end
        inherited_implementations(type)
      end

      # `class Store(Base, Finder)`: Base's method answers for Finder's.
      def inherited_implementations(type)
        return if type.kind == :interface

        @program.lineage(type).drop(1).select { it.kind == :interface }.each do |interface|
          interface.members.each_value do |wanted|
            next if !wanted.callable? || type.methods.key?(wanted.name)

            found = @program.method_named(type, wanted.name)
            @graph.add_edge(wanted.id, found.id, :implemented_by, file: found.file, line: found.raw[:line]) if found&.callable? && !found.abstract? && !implemented?(wanted, found)
          end
        end
      end

      def implemented?(wanted, found) = @graph.out_edges(wanted.id, type: :implemented_by).any? { it[:to] == found.id }

      def link_file(file, data)
        @file = file
        @seen = Set.new
        link_imports(file, data)
        data[:calls].each { link_call(it) }
        data[:refs].each { link_reference(it) }
        data[:defs].each_with_index { |raw, index| link_decorators(raw, index) }
      end

      def link_imports(file, data)
        data[:imports].each do |import|
          if (files = language.import_files(import, file))
            files.each { edge(file_id(file), file_id(it), :imports, import[:line]) unless it == file }
            next
          end
          target = language.import_module(import, file)
          files = target ? @program.files_defining(target, import[:member]) : []
          if files.size > 1 && import[:member].nil?
            # Swift files share one nameless module, so an import there names something outside.
            edge(file_id(file), package(target), :imports, import[:line]) unless target.empty?
          else
            files.each { edge(file_id(file), file_id(it), :imports, import[:line]) unless it == file }
          end
          next unless import[:member] && target && (value = @program.lookup(import[:name], file)) && value.entity

          edge(file_id(file), value.entity.id, :imports, import[:line])
        end
      end

      def from(owner) = @program.entity_at(@file, owner)&.id || file_id(@file)

      def edge(from, to, type, line, **)
        return if from == to && type == :references
        return unless @seen.add?([from, to, type, line])

        @graph.add_edge(from, to, type, file: @file, line:, **)
      end

      def link_call(call)
        expr = call[:expr]
        line = call[:line]
        source = from(call[:owner])
        return construct(source, @program.typed(expr[1], @file, call[:owner]), line) if expr[0] == "new"

        fn = expr[1]
        callee = @program.callee_of(expr, @file, call[:owner], line)
        case callee&.kind
        when :function then edge(source, callee.entity.id, :calls, line, confidence: confidence(fn, callee, call), receiver: receiver_of(fn, call))
        when :class then construct(source, callee, line)
        when :external then edge(source, external(callee.ref), :calls, line, confidence: :exact)
        when :constant then edge(source, callee.entity.id, :references, line)
        when nil then keep_unresolved(source, fn, call, line)
        end
      end

      def construct(source, value, line)
        return unless value
        return unless value.entity

        edge(source, value.entity.id, :instantiates, line)
        constructor = @program.constructor_of(value.entity)
        edge(source, constructor.id, :calls, line, confidence: :exact) if constructor
      end

      def confidence(callee, _found, call)
        return :exact if callee[0] != "dot" || %w[self super].include?(callee[1]&.first)

        receiver = @program.evaluate(callee[1], @file, call[:owner], call[:line])
        return :inferred unless receiver

        receiver.kind != :instance || (receiver.sure && callee[1][0] == "id") ? :exact : :inferred
      end

      def receiver_of(callee, call)
        return unless callee[0] == "dot"

        receiver = @program.evaluate(callee[1], @file, call[:owner], call[:line])
        receiver.entity.qname if receiver&.entity&.type?
      end

      # A call whose receiver can't be typed is kept under its name: one definition with that name is usually a coincidence.
      def keep_unresolved(source, callee, call, line)
        return unnamed_receiver(source, callee[1], line) if callee&.first == "id" && language.implicit_self?
        return unless callee&.first == "dot" && (name = callee[2])

        receiver = @program.evaluate(callee[1], @file, call[:owner], line)
        return if receiver.nil? && @program.undefined?(callee[1], @file, call[:owner], line)
        return if outside?(receiver) && !@program.extension?(name)

        type = receiver&.entity if receiver&.entity&.type?
        return if type && @program.member(type, name)

        # A method the project's own classes lack means the type is wrong; an outside parent may well have it.
        owner = type.qname if type && @program.external_bases(type).any?
        unresolved(name, source, line, owner)
      end

      # A library's own value, unless the name it goes by is one the file gives to something else.
      def outside?(receiver)
        return false if receiver.nil? || !receiver.external? || receiver.kind == :constant || receiver.ref.nil?

        @program.lookup(receiver.ref.to_s, @file)&.entity.nil?
      end

      # `login { tapLogin() }`: the block may run on an object whose methods it calls directly.
      def unnamed_receiver(source, name, line)
        @method_names ||= @program.callables.select { it.container&.type? }.to_set(&:name)
        unresolved(name, source, line, nil) if @method_names.include?(name)
      end

      def unresolved(name, source, line, owner)
        (@graph.unresolved["#{language.prefix}:#{name}"] ||= []) << [source, @file, line, owner, nil]
      end

      def link_reference(ref)
        expr = ref[:expr]
        source = from(ref[:owner])
        if expr[0] == "path"
          named = @program[expr[1]]
          return named && edge(source, named.id, :references, ref[:line], via: "string")
        end
        value = expr[0] == "type" ? @program.type_named(expr[1], @file, ref[:owner]) : reference_value(expr, ref)
        return unless value

        target = if value.entity
                   value.entity.id
                 else
                   (value.kind == :external && value.ref.to_s != "" && imported?(expr) ? external(value.ref) : nil)
                 end
        return unless target
        return if source == target || (value.entity&.container&.id == source && value.entity.kind == :field)

        edge(source, target, :references, ref[:line])
      end

      def imported?(expr)
        head = expr
        head = head[1] while head && head[0] == "dot"
        head && @program.imports(@file).key?(head[1].to_s.split(language.separator).first)
      end

      # The definition a chain names, not the value it holds.
      def reference_value(expr, ref)
        if expr[0] == "id"
          return if @program.local?(expr[1], @file, ref[:owner])

          return @program.own_member(expr[1], @file, ref[:owner]) || @program.lookup(expr[1], @file, ref[:owner])
        end
        return unless expr[0] == "dot"

        receiver = @program.evaluate(expr[1], @file, ref[:owner], ref[:line])
        found = receiver && @program.inside(receiver, expr[2])
        link_reference(ref.merge(expr: expr[1])) if expr[1] && expr[1][0] != "self"
        found
      end

      def link_decorators(raw, index)
        Array(raw[:decorators]).each do |decorator|
          name = @program.name_of(decorator) or next
          value = decorator[0] == "call" ? @program.callee_of(decorator, @file, raw[:parent], raw[:line]) : reference_value(decorator, { owner: raw[:parent], line: raw[:line] })
          value ||= @program.lookup(name, @file, raw[:parent])
          source = @program.entity_at(@file, index)&.id or next
          edge(source, value.entity ? value.entity.id : external(value.ref), :references, raw[:line], decorator: true) if value && value.kind != :module
        end
      end

      def package(name)
        id = "#{language.prefix}:#{name}"
        return id if @graph.node?(id)

        @graph.add_node(id, kind: :package, name:, lang: language.name)
        @program.files_defining(name).each { @graph.add_edge(id, file_id(it), :contains) }
        id
      end

      def external(name)
        name = name.to_s
        id = "#{language.prefix}:#{name}"
        @graph.add_node(id, kind: :external, name:, lang: language.name) unless @graph.node?(id)
        id
      end
    end
  end
end
