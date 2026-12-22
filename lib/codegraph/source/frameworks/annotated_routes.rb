# frozen_string_literal: true

require_relative "../framework"

module Codegraph
  module Source
    module Frameworks
      # Routes marked on controllers and their methods: Spring, JAX-RS, Micronaut, NestJS, ASP.NET, Symfony, Actix and Rocket.
      class AnnotatedRoutes < Framework
        CONTROLLERS = %w[Controller RestController RequestMapping Path Route RoutePrefix JsonController Resource].freeze
        CLIENTS = %w[FeignClient RegisterRestClient Client HttpExchange].freeze
        METHODS = HTTP_VERBS.flat_map { |verb| ["#{verb.capitalize}Mapping", "Http#{verb.capitalize}", verb.capitalize, verb].map { [it, verb] } }.to_h.merge("All" => ANY, "Sse" => "GET").freeze
        PATH_OPTIONS = %i[value path uri Template name].freeze
        BASES = /(\A|[.\\])(Controller|ControllerBase|AbstractController)\z/

        def link
          case language.name
          when :java, :kotlin, :scala, :csharp, :php, :typescript then types.each { controller(it) }
          when :rust then entities.select(&:callable?).each { bare(it) }
          end
        end

        private
        def controller(type)
          return if mark(type, *CLIENTS)

          outer = @program.lineage(type).flat_map { |each| marks(each).select { CONTROLLERS.include?(it[0]) } }.max_by { paths(it, type.file).size }
          return if outer.nil? && type.bases.grep(String).none? { it.match?(BASES) } && language.name != :php

          bases = outer ? paths(outer, type.file) : [""]
          bases = [""] if bases.empty?
          methods = @program.lineage(type).flat_map { it.methods.values }.uniq(&:name)
          methods.reject { language.constructor?(it.name, type.name) }.each { |method| method.defs.each { |file, raw| action(type, method, file, raw, bases) } }
        end

        def action(type, method, file, raw, bases)
          found = marks_on(raw).select { METHODS.key?(it[0]) || %w[RequestMapping Route Path].include?(it[0]) }
          # JAX-RS splits the verb and the path; so does ASP.NET at times.
          verb = found.filter_map { METHODS[it[0]] }.first
          pathed = found.select { paths(it, file).any? }
          return conventional(type, method, verb, file, raw) if found.empty? || (language.name == :csharp && pathed.empty? && bases == [""])
          return if language.name == :typescript && verb.nil?

          entries = pathed.empty? ? [[verb || verbs(found.first, file), "", found.first]] : pathed.flat_map { |each| paths(each, file).map { |path| [METHODS[each[0]] || verb || verbs(each, file), path, each] } }
          entries.each do |each_verb, path, marked|
            (path.start_with?("/", "~/") && language.name == :csharp ? [""] : bases).each do |base|
              full = "#{global_prefix}/#{base}/#{path.delete_prefix('~')}".gsub("[controller]", type.name.delete_suffix("Controller")).gsub("[action]", method.name)
              add(each_verb, full, method, file, marked[3], helper: route_name(type, found, file))
            end
          end
        end

        # ASP.NET's default `{controller}/{action}`.
        def conventional(type, method, verb, file, raw)
          return unless language.name == :csharp && type.name.end_with?("Controller") && mark(type, "ApiController").nil? && raw[:visibility].to_s == "public" && !raw[:static] && !mark(method, "NonAction")
          return if mark(type, "Route") || @program.lineage(type).none? { |each| each.bases.include?("Controller") || each.bases.grep(String).any? { it.end_with?(".Controller") } }

          add(verb || "GET", "/#{type.name.delete_suffix('Controller')}/#{method.name}", method, file, raw[:line])
        end

        def bare(function)
          return if function.defs.any? { |_, raw| Array(raw[:decorators]).any? { @program.name_of(it[1]).to_s.match?(/\Acase\b/) } }

          marks(function).each do |name, args, options, line|
            next documented(function, args, options, line) if name == "path" && options[:path]

            verb = METHODS[name.capitalize] or next
            path = text(args.first, function.file) or next
            add(verb, path, function, function.file, line)
          end
        end

        # utoipa: `#[utoipa::path(get, path = "/orders")]`
        def documented(function, args, options, line)
          verb = args.filter_map { @program.name_of(it)&.upcase }.find { HTTP_VERBS.include?(it) }
          add(verb || "GET", text(options[:path], function.file).to_s, function, function.file, line)
        end

        def route_name(type, found, file)
          given = found.filter_map { text(it[2][:name], file) }.first if language.name == :php
          given && "#{text(mark(type, 'Route')&.dig(2, :name), type.file)}#{given}"
        end

        def add(verb, path, method, file, line, **)
          @graph.add_edge(add_route(verb, path, file, line, **), method.id, :routes_to, file:, line:)
        end

        def paths((_, args, options), file)
          given = args.first || PATH_OPTIONS.filter_map { options[it] }.first
          given = PATH_OPTIONS.filter_map { |key| given[1].filter_map { |name, value| value if name&.last == key.to_s }.first }.first if given&.first == "map"
          texts(given, file)
        end

        def verbs((_, _, options), file)
          given = options[:method] || options[:methods]
          named = (given&.first == "list" ? given[1] : [given]).filter_map { |expr| (expr&.first == "dot" ? expr[2] : text(expr, file) || @program.name_of(expr))&.upcase&.split(".")&.last }
          named.any? ? named.join("|") : ANY
        end

        # NestJS: `app.setGlobalPrefix('api')`
        def global_prefix
          @global_prefix ||= if language.name == :typescript
                               sites.find { it.name == "setGlobalPrefix" }.then { it ? text(it.args.first, it.file, it.owner).to_s : "" }
                             else
                               ""
                             end
        end
      end
    end
  end
end
