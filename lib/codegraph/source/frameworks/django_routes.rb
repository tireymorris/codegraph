# frozen_string_literal: true

require_relative "../framework"

module Codegraph
  module Source
    module Frameworks
      # Django's `urlpatterns`, with `include` and Django REST framework's routers.
      class DjangoRoutes < Framework
        PATHS = %w[path re_path url].freeze
        ACTIONS = { "list" => ["GET", ""], "create" => ["POST", ""], "retrieve" => ["GET", "/:pk"], "update" => ["PUT", "/:pk"], "partial_update" => ["PATCH", "/:pk"], "destroy" => ["DELETE", "/:pk"] }.freeze
        # What each of REST framework's own classes answers without the project writing a method.
        GIVEN = {
          "ModelViewSet" => ACTIONS.keys, "ReadOnlyModelViewSet" => %w[list retrieve],
          "ListModelMixin" => %w[list], "CreateModelMixin" => %w[create], "RetrieveModelMixin" => %w[retrieve],
          "UpdateModelMixin" => %w[update partial_update], "DestroyModelMixin" => %w[destroy]
        }.freeze

        def link
          return unless language.name == :python && uses?(/\A(django|rest_framework)\b/)

          @patterns = sites.select { PATHS.include?(it.name) && it.args.size > 1 && text(it.args.first, it.file, it.owner) }.group_by(&:file)
          @included = included
          @patterns.each_value { |found| found.each { route(it) } }
          sites.select { it.name.to_s.end_with?("path") && it.options.keys.any? { |key| HTTP_VERBS.include?(key.to_s) } }.each { by_verb(it) }
          sites.select { it.name == "register" && it.args.size > 1 && it.receiver }.each { register(it) }
        end

        private
        # Which files, or lists of patterns, each `include(…)` brings in, and from where.
        def included
          @patterns.values.flatten.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |site, index|
            call = included_by(site) or next
            target = call[2].first
            target = target[1].first if target&.first == "list"
            list = named(target, site.file, site.owner) unless target&.first == "str"
            key = list || (target&.first == "str" ? @program.files_of(target[1]).first : module_file(target, site))
            index[key] << site if key && key != site.file
          end
        end

        def included_by(site)
          expr = site.args[1]
          expr if expr&.first == "call" && @program.name_of(expr[1]).to_s.split(".").last == "include"
        end

        def module_file(expr, site)
          value = expr && @program.evaluate(expr, site.file, site.owner, site.line)
          @program.files_of(value.ref).first if value&.kind == :module
        end

        def prefixes(site, seen = [])
          key = @included.keys.find { |list| list.is_a?(Entity) && list.file == site.file && site.line.between?(list.raw[:line], list.raw[:end]) } || site.file
          return [""] if seen.include?(key) || !@included.key?(key)

          @included[key].flat_map { |above| prefixes(above, seen + [key]).map { "#{it}/#{tail(above)}" } }.uniq.first(4)
        end

        def tail(site) = text(site.args.first, site.file, site.owner)

        def route(site)
          return if included_by(site)

          prefixes(site).each do |prefix|
            found = view_methods(site)
            id = add_route(found ? found.map(&:first).join("|") : ANY, "#{prefix}/#{tail(site)}", site.file, site.line, helper: text(site.options[:name], site.file))
            template = text(site.args[1]&.dig(3, :template_name), site.file) if site.args[1]&.first == "call"
            @graph.nodes[id][:props][:template] = template if template
            next handle(id, site.args[1], site) unless found

            found.map(&:last).each { |method| @graph.add_edge(id, method.id, :routes_to, file: site.file, line: site.line) }
            handle(id, site.args[1], site)
          end
        end

        # A project's own `rest_path("orders", GET=list, POST=make)`.
        def by_verb(site)
          path = text(site.args.first, site.file, site.owner) or return
          site.options.each do |verb, view|
            next unless HTTP_VERBS.include?(verb.to_s)

            view = view[1].first if view&.first == "list"
            prefixes(site).each { handle(add_route(verb.to_s, "#{it}/#{path}", site.file, site.line), view, site) }
          end
        end

        # A class-based view answers the verbs it has methods for.
        def view_methods(site)
          expr = site.args[1]
          return unless expr&.first == "call" && expr[1]&.first == "dot" && expr[1][2] == "as_view"

          type = named(expr[1][1], site.file, site.owner, site.line)
          mapped = expr[2]&.first
          pairs = if mapped&.first == "map" then mapped[1].map { |verb, action| [verb[1], action[1]] }
                  else HTTP_VERBS.map { [it, it.downcase] }
                  end
          found = type&.type? ? pairs.filter_map { |verb, name| @program.method_named(type, name)&.then { [verb.upcase, it] } } : []
          found if found.any?
        end

        def register(site)
          path = text(site.args.first, site.file, site.owner)
          type = named(site.args[1], site.file, site.owner)
          return unless path && type&.type?

          given = library_actions(type)
          prefixes(site).each do |prefix|
            ACTIONS.each do |action, (verb, suffix)|
              method = @program.method_named(type, action)
              next unless method || given.include?(action)

              @graph.add_edge(add_route(verb, "#{prefix}/#{path}#{suffix}", site.file, site.line), method&.id || type.id, :routes_to, file: site.file, line: site.line)
            end
            @program.lineage(type).flat_map { it.methods.values }.each { extra_action(it, "#{prefix}/#{path}", site) }
          end
        end

        def library_actions(type) = @program.external_bases(type).flat_map { GIVEN.fetch(it.split(".").last, []) }

        def extra_action(method, base, site)
          _, _, options = mark(method, "action")
          return unless options

          verbs = texts(options[:methods], method.file).map(&:upcase)
          detail = options[:detail] == ["bool", true] ? "/:pk" : ""
          path = text(options[:url_path], method.file) || method.name
          @graph.add_edge(add_route(verbs.any? ? verbs.join("|") : "GET", "#{base}#{detail}/#{path}", method.file, method.raw[:line]), method.id, :routes_to, file: site.file, line: site.line)
        end
      end
    end
  end
end
