# frozen_string_literal: true

require_relative "../source/linker"

module Codegraph
  module JS
    # Adds what types reveal to the nodes JS::Linker made: calls on injected services, returned objects and interfaces.
    class TypedLinker < Source::Linker
      KINDS = { class: :js_class, interface: :js_type, enum: :js_type, function: :js_function, method: :js_function }.freeze
      LINES_APART = 8

      def link
        @known = Hash.new { |hash, key| hash[key] = [] }
        @graph.edges.each { |edge| @known[[edge[:to], edge[:type], edge[:file]]] << edge if edge[:file] && edge[:line] }
        @moved = []
        super
        @graph.remove_edges(@moved)
        drop_settled_guesses
        drop_aliases
        name_outside_parents
      end

      private
      # A call listed by name only is settled once types say what it calls.
      def drop_settled_guesses
        settled = Hash.new { |hash, key| hash[key] = [] }
        @graph.edges.each { |edge| settled[[edge[:file], @graph.node(edge[:to])&.fetch(:name)]] << edge[:line] if edge[:type] == :calls }
        @graph.remove_edges(@graph.edges.select do |edge|
          next unless edge[:type] == :calls_unresolved && edge[:from].start_with?("js:", "vue:")

          settled.fetch([edge[:file], @graph.node(edge[:to])&.fetch(:name)], []).any? { it.between?(edge[:line], edge[:line] + LINES_APART) }
        end)
      end

      # `const { pay } = require('./pay')` isn't what a call to `pay` reaches.
      def drop_aliases
        @graph.remove_edges(@graph.edges.select do |edge|
          next unless %i[calls references].include?(edge[:type]) && edge[:to].start_with?("js:") && edge[:to].include?("#")

          file, name = edge[:to].delete_prefix("js:").split("#", 2)
          import, target = @program.imports(file)&.[](name)
          target && import[:line] && @graph.node(edge[:to])[:locations].any? { it[:line] == import[:line] }
        end)
      end

      # `extends Controller` from a package, or a class the browser has.
      def name_outside_parents
        @graph.edges.select { it[:type] == :inherits && !@graph.node?(it[:to]) }.each do |edge|
          package, dot, name = edge[:to].delete_prefix("js:").rpartition(".")
          id = dot.empty? ? edge[:to] : "pkg:#{package}##{name}"
          @graph.add_node(id, kind: dot.empty? ? :external : :package_export, name:, lang: "js") unless @graph.node?(id)
          @graph.add_edge(edge[:from], id, :inherits, file: edge[:file], line: edge[:line])
          @graph.remove_edges([edge])
        end
      end

      def file_id(file)
        component = "vue:#{file}"
        @graph.node?(component) ? component : "js:#{file}"
      end

      def add_nodes
        @program.facts.each_key do |file|
          @graph.add_node("js:#{file}", kind: :js_module, name: File.basename(file), lang: "js", file:, line: 1) unless @graph.node?("js:#{file}")
        end
        @program.entities.each_value do |entity|
          next if @graph.node?(entity.id) || inner?(entity)

          entity.defs.each do |file, raw|
            @graph.add_node(entity.id, kind: kind_of(entity), name: entity.name, lang: "js", file:, line: raw[:line], end_line: raw[:end],
                                       visibility: raw[:visibility]&.to_sym, static: raw[:static], abstract: raw[:abstract])
          end
          holder = entity.container
          holder = holder.container while holder && !@graph.node?(holder.id)
          @graph.add_edge(holder ? holder.id : "js:#{entity.file}", entity.id, :contains, file: entity.file, line: entity.raw[:line])
        end
      end

      def kind_of(entity)
        return :js_variable if entity.fetch(:tag) == "object"

        KINDS.fetch(entity.kind, :js_variable)
      end

      # A function inside a function is only worth a node when the other linker made one.
      def inner?(entity)
        container = entity.container
        container && !entity.type? && (!container.type? || !@graph.node?(container.id))
      end

      def from(owner)
        entity = @program.entity_at(@file, owner)
        entity = entity.container while entity && !@graph.node?(entity.id)
        entity&.id || file_id(@file)
      end

      def edge(from, to, type, line, **)
        return unless @graph.node?(to)

        found = @known[[to, type, @file]].select { it[:line].between?(line - LINES_APART, line) }
        return super if found.empty?

        # The other linker credits a call in a method of a class made inside a function to that function.
        outer = found.find { from.start_with?("#{it[:from]}.") && it[:line] == line && !@moved.include?(it) } or return
        @graph.add_edge(from, to, type, file: @file, line:, **outer[:props])
        @moved << outer
      end

      def link_imports(file, data)
        return if @graph.out_edges("js:#{file}", type: :imports).any?

        super
      end

      def link_reference(ref)
        return super unless ref[:expr][0] == "id"

        import, target = @program.imports(@file)[ref[:expr][1]]
        return super unless import && target.to_s.end_with?(".svelte", ".astro") && import[:member] == "default"

        edge(from(ref[:owner]), "js:#{target}", :references, ref[:line])
      end

      def external(name) = "js:#{name}"

      def keep_unresolved(*); end
    end
  end
end
