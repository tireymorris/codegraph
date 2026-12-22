# frozen_string_literal: true

require_relative "../framework"

module Codegraph
  module Source
    module Frameworks
      # Routes written as nested expressions or in files of their own: Actix's scopes, Play's `conf/routes`, Flutter's GoRoute.
      class NestedRoutes < Framework
        PLAY_ROUTE = /\A(#{HTTP_VERBS.join('|')})\s+(\S+)\s+([\w.@]+)\s*(?:\(|\z)/
        SCOPES = %w[scope resource].freeze

        def link
          case language.name
          when :rust then actix if uses?(/\Aactix_web\b/)
          when :scala, :java then play
          when :dart then flutter
          end
        end

        private
        def actix
          @seen = Set.new
          sites.select { %w[service route].include?(it.name) }.sort_by { -it.expr.flatten.size }.each { walk(it.expr, "", it) }
        end

        def walk(expr, above, site)
          steps = []
          while expr&.first == "call"
            step = Site.new(site.file, site.owner, expr[4] || site.line, expr)
            steps.unshift(step)
            expr = step.receiver
          end
          base = steps.first
          path = SCOPES.include?(base&.name.to_s.split("::").last) ? "#{above}/#{text(base.args.first, site.file, site.owner)}" : above
          steps.each do |step|
            step.args.compact.each { walk(it, path, step) } if step.name == "service"
            route(step, path) if step.name == "route"
          end
        end

        # `.route("/orders", get().to(list))`
        def route(step, path)
          target = step.args.last
          return unless @seen.add?([step.file, step.line, target])

          own = text(step.args.first, step.file, step.owner) if step.args.size > 1
          handler = nil
          verb = nil
          while target&.first == "call"
            part = Site.new(step.file, step.owner, step.line, target)
            handler ||= part.args.first if part.name == "to"
            verb ||= HTTP_VERBS.find { it.downcase == part.name.to_s.split("::").last }
            target = part.receiver
          end
          handle(add_route(verb || ANY, "#{path}/#{own}", step.file, step.line), handler, step) if handler
        end

        def play
          @project.files.grep(%r{(\A|/)conf/(.*\.)?routes\z}).each do |file|
            @project.read(file).each_line.with_index(1) do |text, line|
              verb, path, action = text.match(PLAY_ROUTE)&.captures
              next unless verb

              owner, method = action.delete("@").match(/(.+)\.(\w+)\z/)&.captures
              found = owner && nearest(owner, file)&.then { @program.method_named(it, method) }
              next unless found

              @graph.add_edge(add_route(verb, path.gsub(/\$(\w+)<[^>]*>/, ':\1'), file, line), found.id, :routes_to, file:, line:)
            end
          end
        end

        # A repository of samples may hold many `controllers.HomeController`.
        def nearest(name, file)
          @named ||= types.group_by(&:qname)
          entity = @named[name]&.first or return
          app = file.sub(%r{(\A|/)conf/.*\z}, "")
          entity.defs.any? { |defined, _| defined.start_with?(app) } ? entity : nil
        end

        def go_route?(site)
          type = @program.type_named(site.name, site.file)&.entity
          type && @program.external_bases(type).any? { it.end_with?("GoRoute") }
        end

        def flutter
          sites.select { it.name == "GoRoute" || (it.name.to_s.end_with?("Route") && go_route?(it)) }.each do |site|
            path = text(site.options[:path] || site.args.first, site.file, site.owner) or next
            builder = site.options[:builder] || site.options[:pageBuilder] || site.args.find { it&.first == "fn" } or next
            id = "route:PAGE #{clean(path)}"
            @graph.add_node(id, kind: :route, name: "PAGE #{clean(path)}", lang:, file: site.file, line: site.line, verb: "", path: clean(path))
            handle(id, builder, site)
          end
        end
      end
    end
  end
end
