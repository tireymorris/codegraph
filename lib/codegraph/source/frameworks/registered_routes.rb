# frozen_string_literal: true

require_relative "../framework"

module Codegraph
  module Source
    module Frameworks
      # Routes registered by a call or a decorator on a router: Express, Fastify, Koa, Hono, FastAPI, Flask, Laravel, Slim,
      # Gin, Echo, Chi, Fiber, net/http, Axum, minimal APIs, Ktor, Phoenix, Vapor and Scalatra.
      class RegisteredRoutes < Framework
        LIBRARIES = {
          typescript: /\A(express|fastify|koa-router|@koa\/router|hono|polka|restify|find-my-way|@hapi\/hapi|itty-router|@hono\/)/,
          python: /\A(fastapi|flask|starlette|sanic|bottle|quart|aiohttp|litestar|falcon|robyn|flask_\w+|apiflask)\b/,
          go: /gin-gonic|labstack\/echo|go-chi|gofiber|gorilla\/mux|net\/http|julienschmidt\/httprouter|zerodha\/fastglue|fasthttp|gitea|macaron/,
          rust: /\A(axum|actix_web|poem|salvo|warp|utoipa_axum)\b/,
          kotlin: /\Aio\.ktor/,
          swift: /\A(Vapor|Hummingbird)\b/,
          scala: /scalatra/i,
          java: /springframework\.web\.(reactive\.)?function|springdoc\.webflux|io\.javalin|spark\.Spark/,
          php: nil, csharp: nil, elixir: nil
        }.freeze
        VERBS = {
          **HTTP_VERBS.flat_map { |verb| [verb, verb.downcase, verb.capitalize, "Map#{verb.capitalize}", "Http#{verb.capitalize}"].map { [it, verb] } }.to_h,
          "del" => "DELETE", "all" => ANY, "any" => ANY, "Any" => ANY, "All" => ANY, "live" => "GET"
        }.freeze
        # Any verb unless an option, an argument or a later `.Methods("POST")` says which.
        GENERIC = {
          python: %w[route Route api_route websocket WebSocketRoute add_url_rule add_api_route add_route], go: %w[HandleFunc Handle Match],
          php: %w[match map], csharp: %w[Map MapMethods]
        }.freeze
        GROUPS = %w[group Group grouped MapGroup route Route nest scope prefix basePath resource PathPrefix pathPrefix Combo].freeze
        MOUNTS = %w[use include_router register_blueprint register Mount mount nest nest_service merge route Use].freeze
        PREFIX_OPTIONS = %i[prefix url_prefix basePath path].freeze
        RESOURCE = { "index" => ["GET", ""], "create" => ["GET", "/create"], "store" => ["POST", ""], "show" => ["GET", "/:id"], "edit" => ["GET", "/:id/edit"], "update" => ["PUT|PATCH", "/:id"], "destroy" => ["DELETE", "/:id"] }.freeze
        PHOENIX_RESOURCE = RESOURCE.except("store").merge("new" => ["GET", "/new"], "create" => ["POST", ""], "update" => ["PUT|PATCH", "/:id"], "delete" => ["DELETE", "/:id"]).except("destroy").freeze

        def link
          name = language.name
          return unless LIBRARIES.key?(name) && (LIBRARIES[name].nil? || uses?(LIBRARIES[name]))

          collect_mounts
          sites.each { register(it) }
          entities.select(&:callable?).each { decorated(it) }
        end

        private
        def register(site)
          return class_resource(site) if language.name == :python && site.name.to_s.match?(/\Aadd_(\w+_)?resource\z/)
          return resources(site) if %w[resource apiResource resources apiResources].include?(site.name)

          args = site.args
          closure = site.expr[2]&.any? { it&.first == "fn" }
          # `get("/x") { … }` calls what `get("/x")` returned.
          if site.expr[1]&.first == "call"
            return unless closure || language.name == :scala

            outer = site
            site = Site.new(site.file, site.owner, site.line, site.expr[1])
            args = site.args + outer.args
            return if site.name.nil? || !bare_words?
          end
          return register_methods(site) if language.name == :rust && site.name == "route"
          return fast_endpoint(site) if language.name == :csharp && site.receiver.nil? && VERBS.key?(site.name)
          return described(site) if language.name == :typescript && site.name == "route" && args.first&.first == "map"

          verb = verb_of(site) or return
          return unless registers?(site, args)

          paths = args.take_while { it&.first == "str" || text(it, site.file, site.owner) }.map { text(it, site.file, site.owner) }
          paths = paths.first(1) unless language.name == :swift
          handlers = args.drop(paths.size) + site.options.values_at(:use, :view_func, :endpoint, :handler).compact
          chained = in_group?(site.receiver)
          return if handlers.compact.empty? || (paths.empty? && !chained && language.name != :swift)

          path = paths.join("/")
          verb, path = path.split(" ", 2) if path.match?(/\A[A-Z]+ /)
          target = phoenix_handler(handlers, site) || (language.name == :java ? handlers.first : handlers.compact.last)
          return unless target.is_a?(String) || handler(target, site)

          prefixes_of(site).each do |prefix|
            route = add_route(verb, "#{prefix}/#{path}", site.file, site.line, helper: route_name(site))
            target.is_a?(String) ? @graph.add_edge(route, target, :routes_to, file: site.file, line: site.line) : handle(route, target, site)
          end
        end

        # Flask-RESTful: `api.add_resource(OrderResource, "/orders/<id>")`
        def class_resource(site)
          type = named(site.args.first, site.file, site.owner)
          return unless type&.type?

          paths = site.args.drop(1).filter_map { text(it, site.file, site.owner) }.select { it.start_with?("/") }
          HTTP_VERBS.each do |verb|
            method = @program.method_named(type, verb.downcase) or next
            paths.product(prefixes_of(site)).each { |path, prefix| @graph.add_edge(add_route(verb, "#{prefix}/#{path}", site.file, site.line), method.id, :routes_to, file: site.file, line: site.line) }
          end
        end

        def verb_of(site) = VERBS[site.name] || (generic_verb(site) if GENERIC.fetch(language.name, []).include?(site.name))

        # Fastify and Hapi: `server.route({ method: 'GET', url: '/orders', handler })`
        def described(site)
          given = site.args.first[1].to_h { |key, value| [key&.last, value] }
          path = text(given["url"] || given["path"], site.file, site.owner) or return
          verbs = texts(given["method"], site.file, site.owner).map(&:upcase) & HTTP_VERBS
          prefixes_of(site).each { handle(add_route(verbs.any? ? verbs.join("|") : ANY, "#{it}/#{path}", site.file, site.line), given["handler"], site) }
        end

        # `router.route('/orders').get(list).post(make)`
        def in_group?(expr)
          return false unless expr&.first == "call"

          step = Site.new(nil, nil, nil, expr)
          GROUPS.include?(step.name) || in_group?(step.receiver)
        end

        def bare_words? = %i[kotlin scala elixir].include?(language.name)

        def registers?(site, args)
          return bare_words? && (language.name != :elixir || router_module?(site)) if site.receiver.nil?
          return false if bare_words? && site.receiver
          return false if language.name == :csharp && !site.name.start_with?("Map")

          case language.name
          when :php then @program.name_of(site.receiver).to_s.match?(/\A(\\?Route|.*Facades\\Route|\$?(app|router|group|r|route|this|this\.(app|router)))\z/) || site.receiver.first == "call"
          when :typescript
            path = text(args.first, site.file, site.owner)
            (path.nil? ? args.any? : path.match?(%r{\A(/|\*|:|\z)})) && !mocked?(site)
          when :python, :rust then text(args.first, site.file, site.owner).to_s.start_with?("/")
          when :java then site.name.match?(/\A[A-Z]+\z/) || args[1]&.first == "fn" || args[1]&.first == "ref"
          else true
          end
        end

        # FastEndpoints: a class that calls `Get("/orders")` in `Configure`.
        def fast_endpoint(site)
          entity = @program.entity_at(site.file, site.owner)
          return unless entity&.name == "Configure" && entity.container&.type?

          method = %w[HandleAsync ExecuteAsync].lazy.filter_map { @program.method_named(entity.container, it) }.first or return
          texts(site.args.first, site.file, site.owner).each do |path|
            @graph.add_edge(add_route(verb_of(site), path, site.file, site.line), method.id, :routes_to, file: site.file, line: site.line)
          end
        end

        def mocked?(site)
          name = @program.name_of(site.receiver).to_s.split(".").first
          @program.imports(site.file)[name]&.first&.dig(:module).to_s.match?(/msw|nock|axios|supertest/)
        end

        def router_module?(site) = @program.entity_at(site.file, site.owner)&.name.to_s.match?(/Router/)

        def generic_verb(site)
          given = site.options.values_at(:methods, :method).compact.first || (site.args.first if %w[match MapMethods].include?(site.name)) || (site.args[2] if site.name == "Handle" && site.args.size > 2)
          named = texts(given, site.file, site.owner).map(&:upcase) & HTTP_VERBS
          named.any? ? named.join("|") : ANY
        end

        def route_name(site)
          text(site.options[:name] || site.options[:as], site.file) || (@names ||= sites.select { it.name == "name" && it.receiver }.to_h { [it.receiver, text(it.args.first, it.file)] }.compare_by_identity)[site.expr]
        end

        # Axum: `.route("/orders", get(list).post(create))`
        def register_methods(site)
          path = text(site.args.first, site.file, site.owner) or return
          chain = site.args[1]
          while chain&.first == "call"
            step = Site.new(site.file, site.owner, chain[4] || site.line, chain)
            verb = VERBS[step.name.to_s.split("::").last]
            prefixes_of(site).each { handle(add_route(verb, "#{it}/#{path}", site.file, step.line), step.args.last, step) } if verb && step.args.any?
            chain = step.receiver
          end
        end

        def decorated(entity)
          entity.defs.each_with_index do |(file, raw), _|
            next if TEST_FILE.match?(file)

            Array(raw[:decorators]).each do |expr|
              next unless expr.first == "call" && expr[1]&.first == "dot"
              # `#[case::get("/x")]` names a test case.
              next if language.name == :rust && !%w[rocket actix_web].include?(@program.name_of(expr[1][1]))

              site = Site.new(file, raw[:parent], raw[:line], expr)
              verb = verb_of(site) or next
              given = site.args.first || site.options[:path] || site.options[:rule]
              path = text(given, file, raw[:parent]) || (text(given[2]&.first, file, raw[:parent]) if given&.first == "call") or next
              next unless path.empty? || path.start_with?("/")

              verb = "GET" if verb == ANY && site.name == "route"
              prefixes_of(site).each { |prefix| @graph.add_edge(add_route(verb, "#{prefix}/#{path}", file, expr[4], helper: entity.name), entity.id, :routes_to, file:, line: expr[4]) }
            end
          end
        end

        def resources(site)
          return if site.receiver.nil? && language.name != :elixir

          pairs = site.args.first&.first == "map" ? site.args.first[1].map { |key, value| [key[1], value] } : [[text(site.args[0], site.file), site.args[1]]]
          actions = language.name == :elixir ? PHOENIX_RESOURCE : RESOURCE
          actions = actions.except("create", "edit") if site.name.start_with?("api")
          only = texts(site.options[:only], site.file)
          only = actions.keys - texts(site.options[:except], site.file) if site.options[:except]
          pairs.each do |path, controller|
            type = phoenix_type(controller, site) || named(controller, site.file, site.owner)
            next unless path && type&.type?

            path = path.gsub(".", "/:id/") if language.name == :php

            actions.each do |action, (verb, suffix)|
              method = @program.method_named(type, action)
              next if method.nil? || (only.any? && !only.include?(action))

              prefixes_of(site).each { @graph.add_edge(add_route(verb, "#{it}/#{path}#{suffix}", site.file, site.line), method.id, :routes_to, file: site.file, line: site.line) }
            end
          end
        end

        # `get "/orders", OrderController, :index` inside `scope "/", ShopWeb`.
        def phoenix_handler(handlers, site)
          return unless language.name == :elixir

          type = phoenix_type(handlers.first, site) or return
          action = text(handlers[1], site.file)
          ((action && @program.method_named(type, action)) || type).id
        end

        def phoenix_type(expr, site)
          return unless language.name == :elixir && expr

          name = @program.name_of(expr) or return
          spaces = blocks(site).filter_map { |block| scope_module(block) }
          spaces.size.downto(0).filter_map { @program.type_named([*spaces.first(it), name].join("."), site.file, site.owner)&.entity }.first
        end

        def scope_module(block)
          given = block.args.find { it&.first == "id" } || block.options[:alias]
          given && @program.name_of(given)
        end

        # Where routers go: `app.use('/api', router)`.
        def collect_mounts
          @mounts = Hash.new { |hash, key| hash[key] = [] }
          sites.each do |site|
            next unless MOUNTS.include?(site.name) || (site.name == "group" && language.name == :php)

            path = text(site.args.first, site.file, site.owner) if site.args.first&.first != "call"
            path ||= PREFIX_OPTIONS.filter_map { text(site.options[it], site.file, site.owner) }.first
            path ||= site.args.filter_map { |arg| arg[1].filter_map { |key, value| text(value, site.file) if key&.last == "prefix" }.first if arg&.first == "map" }.first
            site.args.compact.each { |arg| mounted(arg, site).each { |key| @mounts[key] << [site, path.to_s] } }
          end
        end

        def mounted(arg, site)
          return [[:file, arg[1]]] if arg.first == "str" && arg[1].end_with?(".php")
          return mounted(arg[2].first, site) if arg.first == "call" && arg[1] == ["id", "base_path"] && arg[2]&.first
          return [] if %w[str fn map].include?(arg.first)

          [identity(arg, site.file, site.owner, site.line)].compact
        end

        def identity(expr, file, owner, line)
          case expr&.first
          when "id"
            holder = owner
            while holder && (raw = @program.facts[file][:defs][holder])
              return [:local, file, holder, expr[1]] if @program.facts[file][:vars].any? { it[:owner] == holder && it[:name] == expr[1] }
              return [:param, file, holder, expr[1]] if raw[:params]&.any? { it[:name] == expr[1] }

              holder = raw[:parent]
            end
            named(expr, file, owner)&.then { [:entity, it.id] }
          when "dot" then named(expr, file, owner, line)&.then { [:entity, it.id] }
          when "call"
            return @program.evaluate(expr, file, owner, line)&.entity&.then { [:entity, it.id] } if expr[1] == ["id", "require"]

            entity = @program.callee_of(expr, file, owner, line)&.entity
            entity ? [:entity, entity.id] : (identity(expr[1][1], file, owner, line) if expr[1]&.first == "dot")
          end
        end

        def prefixes_of(site)
          around = blocks(site)
          inner = own_path(site.receiver, site.file, site.owner)
          paths = if around.any?
                    first, *rest = around
                    nested = rest.map { own_path(it.expr, it.file, it.owner) }.join("/")
                    prefixes(first.expr, first.file, first.owner, first.line).map { [it, nested, inner].join("/") }
                  else
                    prefixes(site.receiver, site.file, site.owner, site.line)
                  end
          above = above_file(site.file) + above_function(site)
          above = [""] if above.empty?
          above.product(paths).map { it.join("/") }.uniq
        end

        def above_file(file)
          return ["/api"] if file.end_with?("routes/api.php") && @mounts.keys.none? { it[0] == :file && file.end_with?(it[1]) }

          @mounts.select { |key, _| key[0] == :file && file.end_with?(key[1]) }.values.flatten(1).flat_map { |site, path| prefixes_of(site).map { "#{it}/#{path unless path.end_with?('.php')}" } }
        end

        # Routes made in a function whose result, or which itself, is mounted.
        def above_function(site)
          entity = @program.entity_at(site.file, site.owner)
          key = entity && [:entity, entity.id]
          key && @mounts.key?(key) ? through(key) : []
        end

        def through(key)
          @through ||= {}
          return @through[key] if @through.key?(key)

          @through[key] = [""]
          @through[key] = @mounts.fetch(key, []).flat_map { |site, path| prefixes_of(site).map { "#{it}/#{path}" } }.uniq
        end

        # The groups written around a line, outermost first.
        def blocks(site)
          @blocks ||= sites.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |outer, index|
            closure = outer.args.reverse.find { it&.first == "fn" } or next
            index[outer.file] << [closure[1], closure[2], outer] if (closure[2] > closure[1] && own_path(outer.expr, outer.file, outer.owner) != "") || scope_module_given?(outer) || namespace_of(outer.expr) || controller_of(outer)
          end
          @blocks.fetch(site.file, []).select { |first, last, outer| site.line.between?(first, last) && !outer.expr.equal?(site.expr) && site.line > first }.sort_by { |first, last, _| [first, -last] }.map(&:last)
        end

        # Laravel: `Route::group(['namespace' => 'Admin'], …)` and `Route::namespace('Admin')->group(…)`.
        def namespaces(site) = blocks(site).filter_map { namespace_of(it.expr) }.reduce([]) { |above, given| given.start_with?("\\") ? [given.delete_prefix("\\")] : [*above, given] }

        # `Route::controller(OrderController::class)->group(…)`, whose routes name only a method.
        def shared_controller(site) = blocks(site).reverse.lazy.filter_map { controller_of(it) }.first&.qname

        def controller_of(site)
          return unless language.name == :php

          step = site
          step = Site.new(site.file, site.owner, site.line, step.receiver) while step.name != "controller" && step.receiver&.first == "call"
          named(step.args.first, site.file, site.owner) if step.name == "controller"
        end

        def namespace_of(expr)
          return unless language.name == :php && expr&.first == "call"

          site = Site.new(nil, nil, nil, expr)
          return site.args.first[1] if site.name == "namespace" && site.args.first&.first == "str"

          option = site.args.first[1].find { |key, value| key&.last == "namespace" && value&.first == "str" } if site.args.first&.first == "map"
          option ? option[1][1] : namespace_of(site.receiver)
        end

        def scope_module_given?(site) = language.name == :elixir && site.name == "scope" && site.args.any? { it&.first == "fn" }

        # The path a chain of calls spells out itself: `Route::prefix('admin')->middleware('auth')`.
        def own_path(expr, file, owner)
          return "" unless expr&.first == "call"

          site = Site.new(file, owner, nil, expr)
          above = own_path(site.expr[1]&.first == "call" ? site.expr[1] : site.receiver, file, owner)
          own = PREFIX_OPTIONS.filter_map { text(site.options[it], file, owner) }.first
          own ||= site.args.take_while { it&.first == "str" }.map { it[1] }.join("/").presence if GROUPS.include?(site.name) && !(language.name == :rust && site.name == "route")
          own ||= site.args.filter_map { |arg| arg[1].filter_map { |key, value| text(value, file) if %w[prefix basePath].include?(key&.last) }.first if arg&.first == "map" }.first
          own.to_s.empty? ? above : "#{above}/#{own}"
        end

        def prefixes(expr, file, owner, line)
          own = own_path(expr, file, owner)
          root = expr
          root = root[1]&.first == "dot" ? root[1][1] : root[1] while root&.first == "call"
          key = identity(root, file, owner, line)
          (key ? above_router(key) : [""]).map { "#{it}/#{own}" }
        end

        def above_router(key)
          @above ||= {}
          return @above[key] if @above.key?(key)

          @above[key] = [""]
          @above[key] = compute_above(key)
        end

        def compute_above(key)
          mounts = through(key)
          mounts = [""] if mounts.empty?
          kind, file, owner, name = key
          made = case kind
                 when :local
                   variable = @program.facts[file][:vars].find { it[:owner] == owner && it[:name] == name }
                   prefixes(variable[:value], file, owner, variable[:line])
                 when :param then passed(file, owner, name)
                 else
                   entity = @graph.node(file) && entities_by_id[file]
                   entity && !entity.callable? && !entity.type? ? prefixes(entity.raw[:value], entity.file, entity.raw[:parent], entity.raw[:line]) : [""]
                 end
          mounts.product(made).map { it.join("/") }.uniq.first(6)
        end

        def entities_by_id = @entities_by_id ||= entities.to_h { [it.id, it] }

        # The routers a function is given where it's called: `registerOrders(api)`.
        def passed(file, owner, name)
          function = @program.entity_at(file, owner) or return [""]
          index = function.raw[:params]&.index { it[:name] == name } or return [""]
          @by_name ||= sites.group_by(&:name)
          found = @by_name.fetch(function.name, []).select { it.args[index] && @program.callee_of(it.expr, it.file, it.owner, it.line)&.entity.equal?(function) }
          found.empty? ? [""] : found.flat_map { prefixes(it.args[index], it.file, it.owner, it.line) }.uniq
        end
      end
    end
  end
end
