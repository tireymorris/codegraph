# frozen_string_literal: true

require_relative "../framework"

module Codegraph
  module Source
    module Frameworks
      # Server-rendered templates: which code renders them, which include or extend others, and the named routes they link to.
      class Templates < Framework
        EXTENSION = /\.(?:html|htm|jinja2?|j2|twig|html\.twig|blade\.php|cshtml|html\.(?:heex|eex|leex)|heex|eex|ftlh?|tmpl|gohtml|tera|hbs|handlebars|ejs|pug|mustache|jsp|leaf|scala\.html|njk|liquid)\z/
        RENDER = %w[
          render render_template render_to_string render_to_response get_template select_template view View PartialView make TemplateResponse
          HTML ExecuteTemplate Render renderView renderForm template first
        ].freeze
        INCLUDES = [
          /\{%-?\s*(?:include|extends|import|from|embed|use)\s+["']([^"']+)["']/, /@(?:include|extends|component|includeIf|includeWhen|each)\(\s*["']([^"']+)["']/,
          /\{\{-?\s*(?:template|block)\s+"([^"]+)"/, /<x-([\w.-]+)/, /th:(?:replace|insert|include)="~?\{?\s*([\w\/.-]+)/, /<partial\s+name="([^"]+)"/, /\bLayout\s*=\s*"([^"]+)"/,
          /\{\{>\s*([\w\/.-]+)/, /<%-\s*include\(\s*['"]([^'"]+)['"]/
        ].freeze
        # A type, when one is named, and the function called.
        CALLS = {
          php: [/(?<![\w$>:@\\])(?:([A-Z]\w*)::)?([a-z_]\w*)\(/],
          elixir: [/(?<![\w.:@])(?:([A-Z][\w.]*)\.)?([a-z_]\w*[?!]?)\(/, /<([A-Z][\w.]*)?\.([a-z_]\w*)/]
        }.freeze
        LINKS = [/\{%-?\s*url\s+["']([^"']+)["']/, /\b(?:route|path|url_for)\(\s*["']([^"']+)["']/].freeze
        NAMED = %w[route reverse reverse_lazy redirect redirectToRoute generateUrl url_for to_route].freeze

        def link
          index_files
          return named_links if @files.empty?

          link_templates
          link_calls
          mark_named
          sites.each { rendered(it) if RENDER.include?(it.name) }
          sites.each { twirl(it) } if language.name == :scala
          types.each { declared(it) }
          @graph.nodes.each_value.select { it[:kind] == :route && it[:props][:template] }.each do |route|
            target = template(route[:props][:template], route[:locations].first[:file])
            add(route[:id], node(target), :renders, *route[:locations].first.values_at(:file, :line)) if target
          end
          named_links
        end

        private
        def index_files
          @files = language.name == :typescript ? [] : @project.files.select { it.match?(EXTENSION) && !TEST_FILE.match?(it) && !it.match?(/(\A|\/)(node_modules|public|static|docs?|coverage)\//) }
          @by_stem = @files.group_by { stem(File.basename(it)) }
        end

        def stem(path) = path.sub(EXTENSION, "")

        # The template a name means: the one whose path ends with it, nearest first.
        def template(name, near)
          return if name.nil? || name.empty? || name.include?("*")

          wanted = stem(name.delete_prefix("~/").delete_prefix("/").delete_prefix("@").sub(/\A[!\w]*::?/, ""))
          wanted = wanted.tr(".", "/") if language.name == :php && !name.match?(EXTENSION)
          found = @by_stem.fetch(wanted.split("/").last, []).select { "/#{stem(it)}".end_with?("/#{wanted}") }
          found.max_by { |file| [file.match?(%r{(templates|views)/#{Regexp.escape(wanted)}\.[^/]*\z}) ? 1 : 0, file.split("/").zip(near.split("/")).take_while { |a, b| a == b }.size] }
        end

        def node(file)
          id = "view:#{file}"
          @graph.add_node(id, kind: :view, name: file, lang: :html, file:, line: 1) unless @graph.node?(id)
          id
        end

        # `{{ order.total }}` reads a property or calls a method that code may never name.
        def mark_named
          words = @files.flat_map { @project.read(it).scan(/(?:\.|->)(\w+)/).flatten }.to_set
          entities.each do |entity|
            next unless entity.callable? && words.include?(entity.name) && (node = @graph.node(entity.id))

            node[:props][:named_in_template] = true if node[:kind] == :method
          end
        end

        def link_templates
          @files.each do |file|
            node(file)
            @project.read(file).each_line.with_index(1) do |text, line|
              INCLUDES.each do |pattern|
                text.scan(pattern) do |(name)|
                  name = "components.#{name}" if pattern.source.start_with?("<x-")
                  target = template(name, file)
                  add(node(file), node(target), :renders, file, line) if target && target != file
                end
              end
              LINKS.each { |pattern| text.scan(pattern) { |(name)| to_route(node(file), name, file, line) } }
            end
          end
        end

        def link_calls
          patterns = CALLS[language.name] or return
          callables = entities.select(&:callable?).group_by(&:name)
          @files.each do |file|
            @project.read(file).each_line.with_index(1) do |text, line|
              patterns.flat_map { text.scan(it) }.each do |type, name|
                found = callables.fetch(name, []).select { type ? it.container&.name.to_s.end_with?(type) : it.container.nil? || language.name == :elixir }
                target = found.max_by { shared_start(it.file, file) }
                @graph.add_edge(node(file), target.id, :calls, file:, line:, confidence: :heuristic) if target
              end
            end
          end
        end

        def shared_start(left, right) = left.chars.zip(right.chars).take_while { |a, b| a == b }.size

        # Two languages may render the same templates.
        def add(from, to, type, file, line)
          @graph.add_edge(from, to, type, file:, line:) unless @graph.out_edges(from, type:).any? { it[:to] == to && it[:line] == line }
        end

        def rendered(site)
          return razor(site) if language.name == :csharp

          name = site.args.compact.first(3).lazy.filter_map { |arg| text(arg, site.file, site.owner) if arg.first == "str" }.first
          name ||= site.options.values_at(:template_name, :name, :template).filter_map { text(it, site.file, site.owner) }.first
          target = phoenix(site) || template(name, site.file) or return
          @graph.add_edge(from(site), node(target), :renders, file: site.file, line: site.line)
        end

        # Twirl: `views.html.orders.list(orders)` is `views/orders/list.scala.html`.
        def twirl(site)
          before, mark, after = "#{@program.name_of(site.receiver)}.#{site.name}".rpartition(/(?:\A|\.)html\./)
          return if mark.empty?

          # `import shop.orders.html` then `html.list(orders)`
          before = @program.imports(site.file)["html"]&.first.then { it ? it[:module].to_s.delete_suffix("html").delete_suffix(".") : "" } if before.empty?
          name = after.tr(".", "/")
          above = before.split(".").last(2).join("/").sub(%r{\A(.*/)?views\z}, "")
          target = template([above, name].reject(&:empty?).join("/"), site.file) || (template(name, site.file) if above.empty?)
          add(from(site), node(target), :renders, site.file, site.line) if target
        end

        # ASP.NET: `View()` in `OrdersController.Index` is `Views/Orders/Index.cshtml`, or one in `Views/Shared`.
        def razor(site)
          method = @program.entity_at(site.file, site.owner)
          return unless %w[View PartialView].include?(site.name) && method&.container&.type?

          name = text(site.args.first, site.file) || method.name
          target = name.include?("/") ? template(name, site.file) : template("#{method.container.name.delete_suffix('Controller')}/#{name}", site.file) || template("Shared/#{name}", site.file)
          add(from(site), node(target), :renders, site.file, site.line) if target
        end

        # `render(conn, :index)` in `OrderController` is `order_html/index.html.heex`.
        def phoenix(site)
          return unless language.name == :elixir && site.args.size > 1

          name = text(site.args[1], site.file)
          controller = File.basename(site.file, ".ex").delete_suffix("_controller")
          name && (template("#{controller}_html/#{name}", site.file) || template("#{controller}/#{name}", site.file))
        end

        # `template_name = "orders/list.html"`, and Spring controllers that return a view's name.
        def declared(type)
          given = type.members["template_name"]
          target = given && template(text(given.raw[:value], given.file), given.file)
          @graph.add_edge(type.id, node(target), :renders, file: given.file, line: given.raw[:line]) if target
          return unless %i[java kotlin].include?(language.name) && mark(type, "Controller")

          type.methods.each_value do |method|
            Array(method.raw[:returns]).each do |expr|
              view = expr&.first == "new" ? text(expr[2]&.first, method.file) : text(expr, method.file, @program.entity_at(method.file, method.raw[:parent]) && method.raw[:parent])
              found = template(view, method.file)
              @graph.add_edge(method.id, node(found), :renders, file: method.file, line: method.raw[:line]) if found
            end
          end
        end

        def from(site)
          entity = @program.entity_at(site.file, site.owner)
          entity = entity.container while entity && !@graph.node?(entity.id)
          entity&.id || file_node(site.file)
        end

        def named_links
          return if %i[typescript go rust java kotlin].include?(language.name)

          sites.each { |site| to_route(from(site), text(site.args.compact.find { it.first == "str" }, site.file), site.file, site.line) if NAMED.include?(site.name) }
        end

        def to_route(from, name, file, line)
          @routes ||= @graph.nodes.each_value.select { it[:kind] == :route && it[:props][:helper] && it[:lang] == lang }.group_by { it[:props][:helper].to_s }
          found = name && (@routes[name] || @routes[name.split(/[:.]/).last])
          add(from, found.first[:id], :uses_route, file, line) if found&.first
        end
      end
    end
  end
end
