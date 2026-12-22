# frozen_string_literal: true

require "json"
require_relative "../framework"

module Codegraph
  module Source
    module Frameworks
      # Routes that come from where a file is (Next.js, SvelteKit, Nuxt, Remix, React Router, Astro) and from route tables
      # in the browser (React Router, Vue Router, Angular, TanStack Router).
      class FileRoutes < Framework
        PAGE = "PAGE"
        SCRIPT = /\.(?:tsx?|jsx?|mjs|vue|svelte|astro|mdx?)\z/
        COMPONENT_KEYS = %w[component Component element loadComponent loadChildren lazy].freeze

        def link
          return unless language.name == :typescript

          @files = @program.facts.keys.grep_v(TEST_FILE)
          packages.each do |dir, dependencies|
            files = @files.filter_map { |file| [file, dir == "." ? file : file.delete_prefix("#{dir}/")] if dir == "." || file.start_with?("#{dir}/") }
            next_js(files) if dependencies.key?("next")
            svelte_kit(files) if dependencies.key?("@sveltejs/kit")
            nuxt(files) if dependencies.key?("nuxt")
            remix(files) if dependencies.keys.any? { it.match?(%r{\A(@remix-run/|@react-router/|remix-flat-routes)}) }
            astro(files) if dependencies.key?("astro")
          end
          tables
        end

        private
        def packages
          @project.named("package.json").filter_map do |file|
            manifest = JSON.parse(@project.read(file))
            [File.dirname(file), (manifest["dependencies"] || {}).merge(manifest["devDependencies"] || {})]
          rescue StandardError
            nil
          end
        end

        def next_js(files)
          files.each do |file, path|
            case path
            when %r{\A(?:src/)?app/(?:(.*)/)?page\.\w+\z} then page(file, segments(Regexp.last_match(1)))
            when %r{\A(?:src/)?app/(?:(.*)/)?route\.\w+\z} then exported_verbs(file, segments(Regexp.last_match(1)))
            when %r{\A(?:src/)?pages/(api/.*?)(?:/index)?\.(?:tsx?|jsx?)\z} then default_handler(file, segments(Regexp.last_match(1)))
            when %r{\A(?:src/)?pages/(?!_)(.*)\.(?:tsx?|jsx?|mdx?)\z}
              page(file, segments(Regexp.last_match(1).sub(%r{(\A|/)index\z}, ""))) if exported(file, "default")
            end
          end
        end

        def svelte_kit(files)
          files.each do |file, path|
            route, name = path.match(%r{\Asrc/routes/(?:(.*)/)?(\+[\w@.]+)\.\w+\z})&.captures
            next unless name

            route = segments(route)
            case name
            when "+server" then exported_verbs(file, route)
            when /\A\+page/ then page(file, route, "load")
            end
          end
        end

        def nuxt(files)
          files.each do |file, path|
            case path
            when %r{\A(?:app/|src/)?pages/(.*)\.vue\z} then page(file, segments(Regexp.last_match(1).sub(%r{(\A|/)index\z}, "")))
            when %r{\A(?:src/)?server/(api|routes)/(.*?)(?:\.(get|post|put|patch|delete))?\.(?:ts|js|mjs)\z}
              kind, route, verb = Regexp.last_match.captures
              route = segments(route.sub(%r{(\A|/)index\z}, ""))
              default_handler(file, kind == "api" ? "/api/#{route}" : route, verb&.upcase || ANY)
            end
          end
        end

        # `routes/orders.$id.edit.tsx` and `routes/orders/$id.tsx`; `_layout` parts and `trailing_` marks aren't in the path.
        def remix(files)
          files.each do |file, path|
            route = path[%r{\A(?:src/)?app/routes/(.*?)(?:/(?:route|index|_index))?\.(?:tsx?|jsx?)\z}, 1] or next
            parts = route.gsub("+/", "/").split(%r{[./](?![^\[]*\])}).reject { it.start_with?("_") || it == "index" }
            route = parts.map { it.delete_suffix("_").gsub(/[\[\]]/, "").sub(/\A\(\$?(.*)\)\z/, ':\1').sub(/\A\$\z/, "*").sub(/\A\$/, ":") }.join("/")
            page(file, route, "loader") if exported(file, "default")
            { "loader" => "GET", "action" => "POST|PUT|PATCH|DELETE" }.each { |name, verb| exported(file, name)&.then { verb_route(verb, route, it, file) } }
          end
        end

        def astro(files)
          files.each do |file, path|
            route = path[%r{\Asrc/pages/(.*)\.(?:astro|mdx?|ts|js)\z}, 1] or next
            route = segments(route.sub(%r{(\A|/)index\z}, ""))
            file.match?(/\.(?:ts|js)\z/) ? exported_verbs(file, route) : page(file, route)
          end
        end

        # `(shop)/orders/[id]/@modal/[...rest]` is `/orders/:id/*rest`.
        def segments(path)
          path.to_s.split("/").grep_v(/\A(\(.*\)|@.*)\z/).map { it.gsub(/\[\[?\.\.\.(\w+)\]?\]/, '*\1').gsub(/\[\[?([\w-]+)(?:=\w+)?\]?\]/, ':\1') }.join("/")
        end

        def exported(file, name) = @program.module_member(file, name)&.entity

        def page(file, path, *loaders)
          id = add_page(path, file, 1)
          target = exported(file, "default")
          to(id, target && @graph.node?(target.id) ? target.id : file_node(file), file, 1) if target || !file.match?(/\.[jt]s\z/)
          loaders.each { |name| exported(file, name)&.then { |entity| to(id, entity.id, file, entity.raw[:line]) } }
        end

        def add_page(path, file, line)
          path = clean(path)
          id = "route:#{PAGE} #{path}"
          @graph.add_node(id, kind: :route, name: "#{PAGE} #{path}", lang:, file:, line:, verb: "", path:)
          id
        end

        def exported_verbs(file, path) = HTTP_VERBS.each { |verb| exported(file, verb)&.then { verb_route(verb, path, it, file) } }

        def default_handler(file, path, verb = ANY)
          target = exported(file, "default")
          id = add_route(verb, path, file, target&.raw&.dig(:line) || 1)
          to(id, target && @graph.node?(target.id) ? target.id : file_node(file), file, 1)
        end

        def verb_route(verb, path, entity, file) = to(add_route(verb, path, file, entity.raw[:line]), entity.id, file, entity.raw[:line])

        def to(id, target, file, line)
          @graph.add_edge(id, target, :routes_to, file:, line:) if @graph.node?(target)
        end

        # `{ path: '/orders', component: Orders, children: [...] }`, and `<Route path="/orders" element={<Orders />} />`.
        def tables
          @under = {}
          @dry = true
          read_tables
          @dry = false
          @tables = nil
          read_tables
        end

        def read_tables
          @program.facts.each do |file, data|
            next if TEST_FILE.match?(file)

            [*data[:defs].map { [it[:value], it[:line]] }, *data[:calls].reject { it[:expr][1] == ["id", "<Route>"] }.flat_map { |call| Array(call[:expr][2]).map { [it, call[:line]] } }].each { |expr, line| table(expr, file, line, @under[file].to_s) }
            elements(file, data[:calls].select { it[:expr][1] == ["id", "<Route>"] })
          end
        end

        def table(expr, file, line, above)
          case expr&.first
          when "list" then expr[1].each { table(it, file, line, above) }
          when "map"
            found = expr[1].to_h { |key, value| [key&.last, value] }
            return table(found["routes"], file, line, above) if found["routes"] && found["path"].nil?

            path = text(found["path"], file)
            shown = found.values_at(*COMPONENT_KEYS).compact.first
            return unless path && (shown || found["children"])

            full = path.start_with?("/") ? path : "#{above}/#{path}"
            show(full, shown, file, line) if shown
            # Angular's `loadChildren: () => import('./orders/orders.routes')`
            lazy = found["loadChildren"] && @dry ? shown_by(found["loadChildren"], file).first : nil
            @under[@graph.node(lazy)[:locations].first[:file]] ||= full if lazy
            table(found["children"], file, line, full)
          end
        end

        def elements(file, found)
          return if (seen = (@tables ||= Set.new)).include?(file)

          seen << file
          spans = found.map { |call| [call, call[:expr][2].first[1].to_h { |key, value| [key.last, value] }, call[:expr][2][1]] }
          spans.each do |call, given, (_, first, last)|
            path = text(given["path"], file)
            shown = given.values_at(*COMPONENT_KEYS, "children").compact.first
            next unless shown && (path || given["index"])

            above = spans.select { |other, _, (_, from, to)| !other.equal?(call) && from <= first && to >= last && to > from }.map { |_, outer, _| text(outer["path"], file).to_s }
            show(path.to_s.start_with?("/") ? path : [*above, path].join("/"), shown, file, call[:line])
          end
        end

        def show(path, expr, file, line)
          return if @dry

          targets = shown_by(expr, file).uniq
          return if targets.empty?

          id = add_page(path, file, line)
          targets.each { to(id, it, file, line) }
        end

        def shown_by(expr, file)
          case expr&.first
          when "jsx" then [known(expr[1], Site.new(file, nil, nil, nil))&.last, *Array(expr[2]).flat_map { shown_by(it, file) }].compact
          when "id", "dot" then [known(expr, Site.new(file, nil, nil, nil))&.last].compact
          when "fn" then shown_by(expr[4], file)
          when "call"
            return imported_file(expr[2].first, file) if expr[1] == ["id", "import"]

            picked = picked_from_import(expr, file)
            return [picked.id] if picked

            [*shown_by(expr[1]&.first == "dot" ? expr[1][1] : nil, file), *Array(expr[2]).flat_map { shown_by(it, file) }]
          else []
          end
        end

        # `import('./orders').then(m => m.OrdersComponent)`
        def picked_from_import(expr, file)
          source, step = expr[1][1, 2]
          callback = expr[2]&.first
          return unless step == "then" && source[0] == "call" && source[1] == %w[id import] && callback&.first == "fn" && callback[4]&.first == "dot"

          target = module_at(source[2].first, file)
          target && exported(target, callback[4][2])
        end

        def module_at(expr, file) = (language.import_module({ module: expr[1] }, file) if expr&.first == "str")

        def imported_file(expr, file)
          target = module_at(expr, file)
          target ? [exported(target, "default")&.id || file_node(target)] : []
        end
      end
    end
  end
end
