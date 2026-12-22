# frozen_string_literal: true

require_relative "languages"

module Codegraph
  module Source
    # What a framework connects without code naming it. A pack reads one language's Program and adds nodes and edges.
    class Framework
      Site = Struct.new(:file, :owner, :line, :expr) do
        def name = expr[1] && (expr[1][0] == "dot" ? expr[1][2] : (expr[1][1] if expr[1][0] == "id"))

        def receiver = (expr[1][1] if expr[1]&.first == "dot")

        def args = expr[2] || []

        def options = expr[3] || {}
      end

      HANDLER_KINDS = %i[function method js_function].freeze
      SERVED_BY = %w[ServeHTTP __invoke __call__ handle].freeze
      TEST_FILE = %r{(\A|/)(tests?|specs?|__tests__|testing|fixtures?|e2e|examples?|docs?_src)/|\.(test|spec)\.\w+\z|(\A|/)(test_\w+|conftest)\.py\z|_test\.(py|go|exs)\z|(Tests?|Spec)\.(java|kt|cs|scala|swift|php)\z}
      HTTP_VERBS = %w[GET POST PUT PATCH DELETE OPTIONS HEAD].freeze
      ANY = "GET|POST|PUT|PATCH|DELETE"

      def initialize(program, project, graph)
        @program = program
        @project = project
        @graph = graph
      end

      private
      def language = @program.language

      def lang = language.name == :typescript ? :js : language.name

      # Every call outside tests, as Sites.
      def sites
        @sites ||= @program.facts.flat_map do |file, data|
          next [] if TEST_FILE.match?(file)

          data[:calls].filter_map { Site.new(file, it[:owner], it[:line], it[:expr]) if it[:expr]&.first == "call" }
        end
      end

      def uses?(pattern) = @program.facts.each_value.any? { |data| data[:imports].any? { it[:module]&.match?(pattern) } }

      def files_using(pattern)
        @program.facts.select { |_, data| data[:imports].any? { it[:module]&.match?(pattern) } }.keys.to_set
      end

      def entities = @program.entities.each_value

      def types = @types ||= entities.select { it.type? && !TEST_FILE.match?(it.file) }

      # [name, arguments, options, line] of each decorator, attribute or annotation.
      def marks(entity) = entity.defs.flat_map { |_, raw| marks_on(raw) }

      def marks_on(raw)
        Array(raw[:decorators]).filter_map do |expr|
          called = expr.first == "call"
          name = @program.name_of(called ? expr[1] : expr) or next
          [name.split(/[.\\]|::/).last.delete_suffix("Attribute"), (called && expr[2]) || [], (called && expr[3]) || {}, (called && expr[4]) || raw[:line]]
        end
      end

      def mark(entity, *names) = marks(entity).find { names.include?(it[0]) }

      # The text of a string, or of a constant that holds one.
      def text(expr, file, owner = nil, depth = 0)
        return if depth > 6

        case expr&.first
        when "str" then expr[1]
        when "join" then expr[1].map { text(it, file, owner, depth + 1) || "*" }.join
        when "list" then text(expr[1].first, file, owner, depth + 1)
        when "id", "dot"
          entity = named(expr, file, owner)
          entity ||= named(["dot", ["self"], expr[1]], file, owner) if expr[0] == "id" && language.implicit_self?
          entity && !entity.callable? && !entity.type? ? text(entity.raw[:value], entity.file, entity.raw[:parent], depth + 1) : nil
        end
      end

      def texts(expr, file, owner = nil) = (expr&.first == "list" ? expr[1] : [expr]).filter_map { text(it, file, owner) }

      # The definition a name or dotted name stands for, before its value is read.
      def named(expr, file, owner = nil, line = nil)
        case expr&.first
        when "id" then @program.lookup(expr[1], file, owner)&.entity
        when "dot" then @program.member_of(expr, file, owner, line)&.entity
        when "type" then @program.type_named(Array(expr[1]).first, file, owner)&.entity
        end
      end

      def add_route(verb, path, file, line, **)
        path = clean(path)
        label = verb == ANY ? "ANY" : verb
        id = "route:#{label} #{path}"
        @graph.add_node(id, kind: :route, name: "#{label} #{path}", lang:, file:, line:, verb:, path:, **)
        id
      end

      def clean(path)
        path = path.sub(/(?<!\()\?<.*\z/, "").gsub(/\(\?P?<(\w+)>[^)]*\)+/, ':\1').gsub(/\{\*{0,2}(\w+)[^{}]*(?:\{[^}]*\}[^}]*)*\}/, ':\1').gsub(/<(?:[^<>:]+:)?(\w+)>/, ':\1').gsub(/[\^$]|\\[AZz]/, "")
        "/#{path}".squeeze("/").sub(%r{(?<=.)/\z}, "")
      end

      # Points a route at what handles it. Code written in place counts as the route's own.
      def handle(route, expr, site)
        kind, *found = handler(expr, site)
        return false unless kind
        return link_inline(route, site, *found) if kind == :inline

        found.each { @graph.add_edge(route, it, :routes_to, file: site.file, line: site.line) }
        true
      end

      def handler(expr, site, depth = 0)
        return if expr.nil? || depth > 4

        case expr.first
        when "fn" then [:inline, expr[1], expr[2]]
        when "map" then expr[1].each { |key, value| return handler(value, site, depth + 1) if %w[handler uses].include?(key&.last) } && nil
        when "list" then listed(expr[1], site)
        when "str" then written(expr[1], site)
        when "call" then called(expr, site, depth)
        when "ref" then known(["dot", *expr.drop(1)], site)
        when "id", "dot", "type", "new" then known(expr, site)
        end
      end

      def known(expr, site)
        entity = named(expr, site.file, site.owner, site.line)
        entity = @program.evaluate(expr, site.file, site.owner, site.line)&.entity if entity.nil? || (!entity.callable? && !entity.type?)
        entity ||= named(expr, site.file, site.owner, site.line) or return outside(expr, site)
        [:known, (entity.type? && served(entity)) || entity.id].then { it if @graph.node?(it.last) }
      end

      def outside(expr, site)
        value = @program.evaluate(expr, site.file, site.owner, site.line)
        id = "#{language.prefix}:#{value.ref}" if value&.kind == :external
        [:known, id] if id && @graph.node?(id)
      end

      def served(type) = SERVED_BY.lazy.filter_map { @program.method_named(type, it)&.id }.first

      def called(expr, site, depth)
        name = Site.new(nil, nil, nil, expr).name
        return known(expr[1][1], site) if name == "as_view" && expr[1][0] == "dot"

        # `can(orders.delete, "orders:manage")` wraps the handler with something else.
        given = expr[2].to_a.compact.reverse
        view = given.find { it.first == "call" && it[1]&.first == "dot" && it[1][2] == "as_view" }
        return handler(view, site, depth + 1) if view

        found = given.filter_map { handler(it, site, depth + 1) }
        best = found.find { it[0] == :inline || HANDLER_KINDS.include?(@graph.node(it.last)&.fetch(:kind)) } || found.find { !%i[constant field].include?(@graph.node(it.last)&.fetch(:kind)) }
        return best if best

        entity = @program.callee_of(expr, site.file, site.owner, site.line)&.entity
        [:known, entity.id] if entity&.callable? && @graph.node?(entity.id)
      end

      # `[OrderController::class, 'show']`
      def listed(parts, site)
        return handler(parts.last, site) unless parts.size == 2 && parts[1]&.first == "str"

        type = named(parts[0], site.file, site.owner)
        found = type&.type? && @program.method_named(type, parts[1][1])
        found ? [:known, found.id] : (type && [:known, type.id])
      end

      def namespaces(_site) = []

      def shared_controller(_site) = nil

      # `'OrderController@show'`. A name several classes share is left alone.
      def written(name, site)
        type, method = name.split("@", 2)
        unless method
          method = type
          type = shared_controller(site)
        end
        return unless type && method

        found = types.select { "\\#{it.qname}".end_with?("\\#{type}") }
        given = [*namespaces(site), type].join("\\")
        exact = found.find { it.qname == given } || (found.first if found.one?)
        return ([:known] if found.any?) unless exact

        listed([["type", exact.qname], ["str", method]], site)
      end

      def link_inline(route, site, first, last)
        entity = @program.entity_at(site.file, site.owner)
        holder = entity && @graph.node?(entity.id) ? entity.id : file_node(site.file)
        @graph.add_edge(route, holder, :references, file: site.file, line: first, via: "inline handler")
        @graph.edges_in_file(site.file).select { it[:from] == holder && it[:line]&.between?(first, last) && %i[calls instantiates references].include?(it[:type]) && !it[:props][:via] }.each do |edge|
          @graph.add_edge(route, edge[:to], edge[:type], file: edge[:file], line: edge[:line], **edge[:props])
        end
      end

      def file_node(file) = ["vue:#{file}", "js:#{file}", "file:#{file}"].find { @graph.node?(it) } || "file:#{file}"
    end
  end
end
