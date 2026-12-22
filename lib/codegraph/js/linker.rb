# frozen_string_literal: true

require "active_support/core_ext/enumerable"
require "active_support/core_ext/object/blank"
require "pathname"
module Codegraph
  module JS
    # Turns per-file facts from extract.mjs into graph nodes and cross-file edges.
    class Linker
      HTTP_PACKAGES = %w[axios ky ofetch redaxios superagent].freeze
      HTTP_VERBS = %w[get post put patch delete _delete].freeze

      LANG = "js"
      SPROCKETS_ROOT = "app/assets/javascripts/"
      RESOLVE_EXTENSIONS = %w[.js .mjs .ts .tsx .jsx .vue .json].freeze
      DECL_KINDS = {
        "function" => "js_function", "method" => "js_function", "computed" => "js_function",
        "class" => "js_class", "type" => "js_type"
      }.freeze
      VUEX_KINDS = { action: "vuex_action", mutation: "vuex_mutation", getter: "vuex_getter", state: "vuex_state" }.freeze
      VUEX_SECTIONS = { actions: :action, mutations: :mutation, getters: :getter }.freeze
      VUEX_EDGES = { action: "dispatches", mutation: "commits", getter: "maps_getter", state: "references" }.freeze
      IGNORED_GLOBAL_CALLS = %w[
        setTimeout clearTimeout setInterval clearInterval parseInt parseFloat Number String Boolean Array Object
        Date Promise Error TypeError isNaN isFinite encodeURIComponent decodeURIComponent requestAnimationFrame
        Symbol Map Set WeakMap WeakSet RegExp URL URLSearchParams FormData Blob File FileReader alert confirm
        structuredClone queueMicrotask describe it test expect beforeEach afterEach beforeAll afterAll vi
      ].to_set.freeze

      def initialize(root:, facts:, graph:)
        @root = root
        @facts = facts
        @graph = graph
        @aliases = vite_aliases
        @modules = Modules.new(root)
        @import_cache = {}
        @export_cache = {}
      end

      def link
        @facts.each_value { declare_file(it) }
        @facts.each_value { contain_decls(it) } # rubocop:disable Style/CombinableLoops -- every file must be declared first
        @global_components = global_components
        @vuex = VuexLinker.new(self, @facts)
        @facts.each_value { link_file(it) }
        @vuex.link
        link_view_scripts
      end

      attr_reader :graph

      def module_id(file) = "js:#{file}"

      def component_id(file) = "vue:#{file}"

      def vue?(file) = file.end_with?(".vue")

      def decl_id(file, key)
        return component_id(file) if vue?(file) && key.to_s == "default" && component_default?(file)

        "js:#{file}##{key}"
      end

      def source_id(file, from)
        return vue?(file) ? component_id(file) : module_id(file) if from.nil? || from == "#template"

        decl_id(file, from)
      end

      def ensure_node(id, kind, name, lang: LANG, **props)
        @graph.add_node(id, kind:, name:, lang:, **props) unless @graph.node?(id)
        id
      end

      def resolve_target(file, target)
        return nil unless target

        if target[:decl]
          id = decl_id(file, target[:decl])
          return id if @graph.node?(id)

          parent = target[:decl].to_s.split(".").first
          return decl_id(file, parent) if @graph.node?(decl_id(file, parent))
        end
        return resolve_import(file, target[:import], target[:member]) if target[:import]
        return resolve_dynamic_import(file, target[:dynamic_import]) if target[:dynamic_import]

        nil
      end

      def resolve_specifier(from_file, spec)
        @import_cache[[from_file, spec]] ||= begin
          path = specifier_path(from_file, spec)
          (path && file_for(path)) || @modules.resolve(from_file, spec)
        end
      end

      def resolve_string(file, named, field)
        return named[field].to_s if named[field]

        ref = named[:"#{field}_ref"]
        id = ref && resolve_target(file, ref)
        value = id && @graph.node(id)&.dig(:props, :value)
        value&.to_s
      end

      def package_name(spec)
        spec.start_with?("@") ? spec.split("/").first(2).join("/") : spec.split("/").first
      end

      private
      def component_default?(file)
        facts = @facts[file]
        facts && (facts[:component] || facts[:exports].any? { it[:component] })
      end

      def declare_file(facts)
        file = facts[:file]
        lines = begin
          File.foreach(File.join(@root, file)).count
        rescue
          nil
        end
        @graph.add_node(module_id(file), kind: "js_module", name: File.basename(file), lang: LANG, file:, line: 1, end_line: lines,
                                         errors: facts[:errors].empty? ? nil : facts[:errors])
        declare_component(facts, lines) if facts[:component]
        facts[:decls].each { declare_decl(facts, it) }
      end

      def declare_component(facts, lines)
        file = facts[:file]
        component = facts[:component]
        @graph.add_node(component_id(file), kind: "vue_component", name: component[:name] || pascal(File.basename(file, ".vue")),
                                            lang: "vue", file:, line: 1, end_line: lines,
                                            props: component[:props].pluck(:name).uniq,
                                            emits: (component[:emits] + component[:emitted]).pluck(:name).uniq,
                                            script_setup: component[:setup])
        @graph.add_edge(module_id(file), component_id(file), "contains", file:, line: 1)
      end

      def declare_decl(facts, decl)
        file = facts[:file]
        return if vue?(file) && decl[:key] == "default" && decl[:kind] == "component"
        return if shadowed_option_keys(facts).include?(decl[:key])

        id = decl_id(file, decl[:key])
        kind = DECL_KINDS.fetch(decl[:kind], "js_variable")
        @graph.add_node(id, kind:, name: decl[:name], lang: LANG, file:, line: decl[:line], end_line: decl[:end_line],
                            section: decl[:section], static: decl[:static], mapped: decl[:vuex], value: decl[:value],
                            action_object: decl[:action_object], root: decl[:root])
      end

      def shadowed_option_keys(facts)
        (@shadowed ||= {})[facts[:file]] ||= facts[:decls].filter_map do |decl|
          next unless decl[:section] && decl[:parent]

          "#{decl[:parent]}.#{decl[:section]}.#{decl[:name]}"
        end.to_set
      end

      def contain_decls(facts)
        file = facts[:file]
        facts[:decls].each do |decl|
          next if shadowed_option_keys(facts).include?(decl[:key])

          id = decl_id(file, decl[:key])
          next if id == component_id(file)

          @graph.add_edge(container_of(file, decl[:parent]), id, "contains", file:, line: decl[:line])
        end
      end

      def container_of(file, parent)
        segments = parent.to_s.split(".")
        until segments.empty?
          id = decl_id(file, segments.join("."))
          return id if @graph.node?(id)

          segments.pop
        end
        source_id(file, nil)
      end

      def link_file(facts)
        file = facts[:file]
        link_imports(facts)
        link_sprockets(file)
        link_exports(facts)
        facts[:refs].each { link_ref(file, it) }
        facts[:indexed].each { mark_indexed(file, it) }
        link_component(facts) if facts[:component]
        link_options(facts)
        facts[:fetches].each { link_fetch(file, it) }
        (facts[:routes] || []).each { link_route_helper(file, it) }
        facts[:i18n].each { link_i18n(file, it) }
        (facts[:key_literals] || []).each { @graph.key_literals << [source_id(file, it[:from]), it[:key], file, it[:line]] }
        (facts[:i18n_candidates] || []).each do |candidate|
          wrapper = (facts[:i18n_wrappers] || []).find { it[:name] == candidate[:fn] } || i18n_wrappers[candidate[:fn]]
          link_i18n(file, candidate.merge(key: "#{wrapper[:prefix]}#{candidate[:key]}#{wrapper[:suffix]}")) if wrapper
        end
      end

      def link_imports(facts)
        file = facts[:file]
        facts[:imports].each do |imp|
          target = import_module_node(file, imp[:source])
          @graph.add_edge(module_id(file), target, "imports", file:, line: imp[:line],
                                                              names: imp[:specifiers].map { it[:imported] }, dynamic: imp[:dynamic],
                                                              type_only: imp[:type_only] || nil)
        end
      end

      # Sprockets manifests: `//= require menu`, `//= require_tree ./widgets`.
      def link_sprockets(file)
        return unless file.start_with?(SPROCKETS_ROOT)

        File.foreach(File.join(@root, file)).with_index(1) do |text, line|
          directive, argument = text.match(/\A\s*(?:\/\/|\*|#)=\s*(require|require_tree|require_directory)\s+["']?([^\s"']+)/)&.captures
          next unless directive

          sprockets_files(file, directive, argument).each do |required|
            @graph.add_edge(module_id(file), module_id(required), "imports", file:, line:, names: [], via: directive) if required != file
          end
        end
      end

      def sprockets_files(file, directive, argument)
        base = argument.start_with?(".") ? File.dirname(file) : SPROCKETS_ROOT
        path = Pathname(base).join(argument).cleanpath.to_s
        case directive
        when "require" then [path, "#{path}.js"].select { @facts.key?(it) }.first(1)
        when "require_tree" then @facts.keys.select { it.start_with?("#{path}/") }
        else @facts.keys.select { File.dirname(it) == path }
        end
      end

      def link_exports(facts)
        file = facts[:file]
        facts[:exports].each do |exp|
          next if exp[:star]

          target = export_target(file, exp[:name])
          @graph.add_edge(module_id(file), target, "exports", file:, line: exp[:line], name: exp[:name]) if target
        end
      end

      def import_module_node(file, spec)
        resolved = resolve_specifier(file, spec)
        return module_or_asset(resolved) if resolved

        path = specifier_path(file, spec)
        return ensure_node("asset:#{path}", "asset", File.basename(path), missing: true) if path

        ensure_node("pkg:#{package_name(spec)}", "package", package_name(spec))
      end

      def module_or_asset(resolved)
        return module_id(resolved) if @facts.key?(resolved)

        ensure_node("asset:#{resolved}", "asset", File.basename(resolved), file: resolved)
      end

      def mark_indexed(file, target)
        node = (id = resolve_target(file, target)) && @graph.node(id)
        node[:props][:indexed] = true if node
      end

      def link_ref(file, ref)
        from = source_id(file, ref[:from])
        target = ref[:target]
        line = ref[:line]
        if target[:this_member]
          resolved = resolve_this_member(file, target[:options], target[:this_member])
          overridden = emit_mixin_uses(from, file, target[:options], target[:this_member], ref[:kind], line)
          return add_ref_edge(from, resolved, ref[:kind], file, line) if resolved
          return if overridden.any?
          return unresolved_call(from, target[:this_member], file, line, receiver: "this") if ref[:kind] == "call"

          return
        end
        if target[:global]
          return if IGNORED_GLOBAL_CALLS.include?(target[:global])

          return unresolved_call(from, target[:global], file, line, receiver: "global")
        end
        return unresolved_call(from, target[:unresolved], file, line) if target[:unresolved]

        resolved = resolve_target(file, target)
        add_ref_edge(from, resolved, ref[:kind], file, line) if resolved && resolved != from
        owner = target[:decl] && (@facts[file][:options] || []).find { |options| options[:members].value?(target[:decl]) }
        emit_mixin_uses(from, file, owner[:key], owner[:members].key(target[:decl]).to_s, ref[:kind], line) if owner
      end

      # `this.x` in a mixin reaches the x of each component that includes it.
      def emit_mixin_uses(from, file, options_key, name, kind, line)
        mixin_users([file, options_key.to_s]).filter_map do |user_file, user_key|
          options = @facts[user_file][:options].find { it[:key].to_s == user_key }
          member = options && options[:members][name.to_sym]
          next unless member

          type = kind == "call" ? "calls" : "references"
          @graph.add_edge(from, decl_id(user_file, member), type, file:, line:, confidence: :inferred, via: "mixin")
        end
      end

      def mixin_users(owner, seen = [])
        @mixin_users ||= @facts.each_value.with_object({}) do |facts, users|
          file = facts[:file]
          included = facts[:options].flat_map { |options| options[:mixins].map { [options[:key].to_s, it] } }
          included += (facts.dig(:component, :mixins) || []).map { ["default", it] }
          included.uniq.each do |key, mixin|
            target = owner_of(resolve_target(file, mixin))
            (users[target.map(&:to_s)] ||= []) << [file, key] if target
          end
        end
        direct = (@mixin_users[owner] || []).uniq - seen
        direct + direct.flat_map { mixin_users(it, seen + direct) }
      end

      # Inline scripts and in-DOM Vue templates in ERB call globals by name.
      def link_view_scripts
        known = @graph.nodes.each_value.select { it[:kind] == :js_function }.to_set { it[:name].to_s }
        Dir.glob("app/views/**/*.erb", base: @root).each do |file|
          source = File.read(File.join(@root, file)).gsub(/<%.*?%>/m) { it.gsub(/[^\n]/, " ") }
          source.each_line.with_index(1) do |text, line|
            names = text.scan(/\.(\w+)\(|[@:][\w:.-]+="(\w+)(?:\([^"]*\))?"/).flatten.compact.uniq
            names.select { known.include?(it) }.each do |name|
              ensure_node("view:#{file}", "view", file, lang: "erb", file:, line: 1)
              unresolved_call("view:#{file}", name, file, line, receiver: "view script")
            end
          end
        end
      end

      def add_ref_edge(from, to, kind, file, line)
        type = { "call" => "calls", "new" => "instantiates" }.fetch(kind, "references")
        props = type == "calls" ? { confidence: :exact } : {}
        @graph.add_edge(from, to, type, file:, line:, **props)
      end

      def unresolved_call(from, name, file, line, receiver: nil)
        to = ensure_node("name:#{name}", "name", name, lang: nil)
        @graph.add_edge(from, to, "calls_unresolved", file:, line:, receiver:)
      end

      def resolve_import(file, local, member = nil)
        facts = @facts[file]
        spec, imported = facts[:imports].each do |imp|
          found = imp[:specifiers].find { it[:local] == local }
          break [imp[:source], found[:imported]] if found
        end
        return nil unless spec.is_a?(String)

        target_file = resolve_specifier(file, spec)
        unless target_file && @facts.key?(target_file)
          return module_or_asset(target_file) if target_file

          path = specifier_path(file, spec)
          return ensure_node("asset:#{path}", "asset", File.basename(path), missing: true) if path

          return package_member(spec, imported, member)
        end
        base = imported == "*" ? module_id(target_file) : export_target(target_file, imported)
        base ||= module_id(target_file)
        return base unless member

        member_of(target_file, base, member) || base
      end

      def package_member(spec, imported, member)
        name = package_name(spec)
        pkg = ensure_node("pkg:#{name}", "package", name)
        export = ["*", "default"].include?(imported) ? member : imported
        return pkg unless export

        id = ensure_node("pkg:#{name}##{export}", "package_export", export.to_s)
        @graph.add_edge(pkg, id, "contains") unless @package_exports&.include?(id)
        (@package_exports ||= Set.new) << id
        id
      end

      def member_of(file, base_id, member)
        return export_target(file, member) if base_id == module_id(file)

        candidate = "#{base_id}.#{member}"
        @graph.node?(candidate) ? candidate : nil
      end

      def resolve_dynamic_import(file, spec)
        target_file = resolve_specifier(file, spec)
        return nil unless target_file && @facts.key?(target_file)

        export_target(target_file, "default") || module_id(target_file)
      end

      def export_target(file, name, seen = Set.new)
        key = [file, name]
        return @export_cache[key] if @export_cache.key?(key)
        return nil if seen.include?(key)

        seen << key
        @export_cache[key] = compute_export_target(file, name, seen)
      end

      def compute_export_target(file, name, seen)
        facts = @facts[file]
        return nil unless facts

        name = name.to_s
        return component_id(file) if name == "default" && vue?(file) && @graph.node?(component_id(file))

        exp = facts[:exports].find { it[:name].to_s == name && !it[:star] }
        if exp
          return component_id(file) if exp[:component]
          return local_export(file, exp[:local].to_s) if exp[:local]

          target_file = resolve_specifier(file, exp[:source])
          return nil unless target_file && @facts.key?(target_file)
          return module_id(target_file) if exp[:imported] == "*"

          return export_target(target_file, exp[:imported], seen)
        end
        facts[:exports].select { it[:star] }.each do |star|
          target_file = resolve_specifier(file, star[:source])
          next unless target_file && @facts.key?(target_file)
          return module_id(target_file) if star[:as].to_s == name

          found = star[:as] ? nil : export_target(target_file, name, seen)
          return found if found
        end
        nil
      end

      def local_export(file, local)
        id = decl_id(file, local)
        return id if @graph.node?(id)

        resolve_import(file, local)
      end

      def resolve_this_member(file, options_key, name, seen = Set.new)
        return nil if seen.include?([file, options_key])

        seen << [file, options_key]
        options = (@facts.dig(file, :options) || []).find { it[:key].to_s == options_key.to_s }
        mixins = options ? options[:mixins] : []
        mixins += @facts.dig(file, :component, :mixins) || [] if options_key.to_s == "default" && vue?(file)
        if options && (member = options[:members][name.to_sym])
          return decl_id(file, member)
        end

        mixins.uniq.each do |mixin|
          mixin_id = resolve_target(file, mixin)
          owner = owner_of(mixin_id)
          next unless owner

          found = resolve_this_member(owner[0], owner[1], name, seen)
          return found if found
        end
        nil
      end

      def owner_of(id)
        return nil unless id
        return [id.delete_prefix("vue:"), "default"] if id.start_with?("vue:")

        file, key = id.delete_prefix("js:").split("#", 2)
        [file, key || "default"]
      end

      def link_ref_calls(facts, refs)
        file = facts[:file]
        (facts[:ref_calls] || []).each do |call|
          child = refs[call[:ref]]
          member = child && resolve_this_member(child.delete_prefix("vue:"), "default", call[:method])
          next unless member

          @graph.add_edge(source_id(file, call[:from]), member, "calls", file:, line: call[:line], confidence: :inferred, via: "$refs.#{call[:ref]}")
        end
      end

      def link_component(facts)
        file = facts[:file]
        component = facts[:component]
        vue = component_id(file)
        registry = component[:components].index_by { normalize_tag(it[:tag]) }
        refs = {}
        component[:tags].each do |usage|
          target = resolve_tag(file, registry, usage)
          refs[usage[:ref]] = target if usage[:ref] && target.to_s.start_with?("vue:")
          @graph.add_edge(vue, target, "renders", file:, line: usage[:line], tag: usage[:tag], props: usage[:props].uniq,
                                                  events: usage[:events].map { it[:name] }.uniq)
          usage[:events].each do |event|
            @graph.add_edge(vue, target, "listens", file:, line: usage[:line], event: event[:name], handler: event[:handler],
                                                    via: event[:via], native: event[:native] || nil)
          end
        end
        link_ref_calls(facts, refs)
        declared = component[:emits].to_set { it[:name] }
        (component[:emits] + component[:emitted]).each do |emit|
          event = ensure_node("vue_event:#{emit[:name]}", "vue_event", emit[:name], lang: "vue")
          @graph.add_edge(source_id(file, emit[:from]), event, "emits", file:, line: emit[:line], declared: declared.include?(emit[:name]))
        end
        component[:mixins].each do |mixin|
          target = resolve_target(file, mixin)
          @graph.add_edge(vue, target, "includes", file:, line: 1) if target
        end
        extended = component[:extends] && resolve_target(file, component[:extends])
        @graph.add_edge(vue, extended, "inherits", file:, line: 1) if extended
      end

      def link_options(facts)
        file = facts[:file]
        facts[:options].each do |options|
          next if options[:component]

          owner = decl_id(file, options[:key])
          options[:mixins].each do |mixin|
            target = resolve_target(file, mixin)
            @graph.add_edge(owner, target, "includes", file:) if target && @graph.node?(owner)
          end
        end
      end

      def resolve_tag(file, registry, usage)
        tag = usage[:tag]
        registered = registry[normalize_tag(tag)]
        target = registered && resolve_target(file, registered[:target])
        target ||= resolve_import(file, tag) if usage[:dynamic_is]
        target ||= @global_components[normalize_tag(tag)]
        target || ensure_node("vue_tag:#{tag}", "vue_tag", tag, lang: "vue")
      end

      def global_components
        @facts.each_value.with_object({}) do |facts, registry|
          facts[:globals].each do |global|
            target = resolve_target(facts[:file], global[:target])
            registry[normalize_tag(global[:tag])] ||= target if target
          end
        end
      end

      def normalize_tag(tag) = tag.to_s.delete("-").downcase

      def pascal(name) = name.split(/[-_]/).map(&:capitalize).join

      # Imported verbs count as HTTP calls only when the module exports at least two HTTP verbs (so lodash's
      # `get` doesn't), or comes from a known HTTP package. `this.$api.post(...)` globals need a literal path.
      def http_client?(file, fetch)
        client = fetch[:client]
        return true unless client
        return fetch[:helper].present? || fetch[:url].to_s.start_with?("/") if client.start_with?("$")
        return true if HTTP_PACKAGES.include?(client.split("/").first)

        target = resolve_specifier(file, client)
        exports = target && @facts.dig(target, :exports)
        exports.present? && exports.count { HTTP_VERBS.include?(it[:name].to_s) } >= 2
      end

      def link_fetch(file, fetch)
        return unless http_client?(file, fetch)

        from = source_id(file, fetch[:from])
        if fetch[:helper]
          id = route_helper_node(fetch[:helper])
          return @graph.add_edge(from, id, "fetches", file:, line: fetch[:line], http_method: fetch[:method])
        end
        return unless fetch[:url]

        id = "url:#{fetch[:method]} #{fetch[:url]}"
        ensure_node(id, "url", "#{fetch[:method]} #{fetch[:url]}", lang: nil, http_method: fetch[:method], path: fetch[:url])
        @graph.add_edge(from, id, "fetches", file:, line: fetch[:line], http_method: fetch[:method])
      end

      def link_route_helper(file, usage)
        @graph.add_edge(source_id(file, usage[:from]), route_helper_node(usage[:helper]), "uses_route", file:, line: usage[:line])
      end

      def route_helper_node(helper) = ensure_node("route_helper:#{helper}", "route_helper", helper, lang: nil)

      def i18n_wrappers
        @i18n_wrappers ||= @facts.values.flat_map { it[:i18n_wrappers] || [] }.reverse.index_by { it[:name] }
      end

      def link_i18n(file, usage)
        id = "i18n:#{usage[:key]}"
        ensure_node(id, "i18n_key", usage[:key], lang: nil, dynamic: usage[:dynamic] || nil)
        @graph.add_edge(source_id(file, usage[:from]), id, "translates", file:, line: usage[:line], dynamic: usage[:dynamic] || nil)
      end

      def specifier_path(from_file, spec)
        return nil if spec.blank?

        if spec.start_with?("./", "../") || spec == "." || spec == ".."
          File.expand_path(spec, File.join(@root, File.dirname(from_file))).delete_prefix("#{@root}/")
        elsif spec.start_with?("@/", "~/")
          "app/javascript/#{spec[2..]}"
        elsif (match = @aliases.keys.sort_by { -it.size }.find { spec == it || spec.start_with?("#{it}/") })
          target = @aliases[match]
          target && "#{target}#{spec.delete_prefix(match)}"
        elsif spec.start_with?("/")
          spec.delete_prefix("/")
        elsif @facts.key?(file_for("app/javascript/#{spec}"))
          "app/javascript/#{spec}"
        end
      end

      def file_for(path)
        clean = path.sub(/\?.*\z/, "")
        candidates = [clean] + RESOLVE_EXTENSIONS.map { "#{clean}#{it}" } + RESOLVE_EXTENSIONS.map { "#{clean}/index#{it}" }
        candidates.find { @facts.key?(it) } || candidates.find { File.file?(File.join(@root, it)) }
      end

      def vite_aliases
        config = File.join(@root, "vite.config.ts")
        return {} unless File.exist?(config)

        File.read(config).scan(/^\s*"?([@\w.\/-]+)"?\s*:\s*"((?:app|node_modules|vendor|lib)\/[^"]+)"/).to_h.tap do |aliases|
          aliases.delete("vue")
        end
      end
    end

    # Places Vuex module definitions at their registered namespaces and links dispatch/commit/getter/state usages.
    class VuexLinker
      def initialize(linker, facts)
        @linker = linker
        @facts = facts
        @graph = linker.graph
      end

      def link
        @modules = @facts.each_value.flat_map { |facts| facts[:vuex][:modules].map { [module_ref(facts[:file], it[:key]), [facts[:file], it]] } }.to_h
        @placements = Hash.new { |h, k| h[k] = [] }
        @impl_placements = {}
        place_modules
        declare_definitions
        @facts.each_value { |facts| link_usages(facts) }
        link_mapped_members
      end

      private
      def module_ref(file, key) = "js:#{file}##{key}"

      def place_modules
        children = Set.new
        roots = []
        @modules.each_value do |(file, mod)|
          mod[:modules].each do |child|
            target = @linker.resolve_target(file, child[:target])
            children << target if target
          end
        end
        @facts.each_value do |facts|
          facts[:vuex][:registrations].each do |registration|
            target = @linker.resolve_target(facts[:file], registration[:target])
            name = @linker.resolve_string(facts[:file], registration, :name)
            next unless target && name && @modules.key?(target)

            children << target
            roots << [target, [name]]
          end
        end
        @modules.each_key { |id| roots << [id, []] unless children.include?(id) }
        roots.uniq.each { |id, path| place(id, path, Set.new) }
      end

      def place(id, path, seen)
        return if seen.include?(id)

        file, mod = @modules[id]
        return unless mod

        seen += [id]
        namespace = namespace_for(path, mod)
        @placements[id] << { path:, namespace: }
        mod[:modules].each do |child|
          target = @linker.resolve_target(file, child[:target])
          name = @linker.resolve_string(file, child, :name)
          next unless target && name && @modules.key?(target)

          place(target, path + [name], seen)
        end
      end

      def namespace_for(path, mod)
        prefix = path[0...-1]
        parent = @placements.values.flatten.find { it[:path] == prefix }
        base = parent ? parent[:namespace] : ""
        mod[:namespaced] && path.any? ? "#{base}#{path.last}/" : base
      end

      def declare_definitions
        @placements.each do |id, placements|
          file, mod = @modules[id]
          placements.each do |placement|
            namespace_id = "vuex:#{placement[:path].join('/')}"
            @graph.add_node(namespace_id, kind: "vuex_module", name: placement[:path].last || "(root)", lang: "js",
                                          file:, line: mod[:line], namespaced: mod[:namespaced], namespace: placement[:namespace])
            @graph.add_edge(namespace_id, id, "implemented_by", file:, line: mod[:line]) if @graph.node?(id)
            Linker::VUEX_SECTIONS.each do |section, kind|
              mod[section].each { define(kind, "#{placement[:namespace] unless it[:root]}#{it[:name]}", file, it, namespace_id, placement) }
            end
            mod[:state].each { define(:state, (placement[:path] + [it[:name]]).join("/"), file, it, namespace_id, placement) }
            (mod[:section_refs] || []).each { define_from_ref(file, it, placement, namespace_id) }
          end
        end
      end

      def define(kind, key, file, entry, namespace_id, placement, impl: nil)
        id = vuex_id(kind, key)
        @graph.add_node(id, kind: Linker::VUEX_KINDS[kind], name: key, lang: "js", file:, line: entry[:line], defined: true)
        @graph.add_edge(namespace_id, id, "contains", file:, line: entry[:line])
        impl ||= entry[:decl] && @linker.decl_id(file, entry[:decl])
        return unless kind != :state && impl && @graph.node?(impl)

        @graph.add_edge(id, impl, "implemented_by", file:, line: entry[:line])
        (@impl_placements[impl] ||= []) << placement
      end

      def define_from_ref(file, ref, placement, namespace_id)
        kind = ref[:section] == "state" ? :state : Linker::VUEX_SECTIONS[ref[:section].to_sym]
        source = @linker.resolve_target(file, ref[:target])
        return unless kind && source

        entries = if source.start_with?("js:") && source.exclude?("#")
                    @graph.out_edges(source, type: "exports").map { [it[:props][:name].to_s, it[:to]] }
                  else
                    @graph.out_edges(source, type: "contains").map { [@graph.node(it[:to])[:name], it[:to]] }
                  end
        entries.each do |name, impl|
          node = @graph.node(impl)
          next unless node

          root = node[:props][:root]
          impl = "#{impl}.handler" if node[:props][:action_object]
          next if kind != :state && @graph.node(impl)&.dig(:kind) != :js_function

          location = node[:locations].first || {}
          key = kind == :state ? (placement[:path] + [name]).join("/") : "#{placement[:namespace] unless root}#{name}"
          define(kind, key, location[:file] || file, { line: location[:line] }, namespace_id, placement, impl:)
        end
      end

      def vuex_id(kind, key) = "vuex:#{kind}:#{key}"

      def link_usages(facts)
        file = facts[:file]
        facts[:vuex][:usages].each do |usage|
          kind = usage[:kind].to_sym
          keys = usage[:suffix] ? suffix_keys(kind, usage[:suffix]) : usage_keys(file, usage, kind)
          from = @linker.source_id(file, usage[:from])
          keys.each do |key|
            id = vuex_id(kind, key)
            @graph.node(id) || @graph.add_node(id, kind: Linker::VUEX_KINDS[kind], name: key, lang: "js", defined: false)
            via = if usage[:suffix]
                    "dynamic_namespace"
                  else
                    (usage[:alias] ? "map_helper" : nil)
                  end
            @graph.add_edge(from, id, Linker::VUEX_EDGES[kind], file:, line: usage[:line], via:, write: usage[:write],
                                                                confidence: usage[:suffix] ? :heuristic : nil)
          end
        end
      end

      def suffix_keys(kind, suffix)
        @defined_keys ||= {}
        keys = @defined_keys[kind] ||= @graph.nodes.values.filter_map do |node|
          node[:name] if node[:kind] == Linker::VUEX_KINDS[kind].to_sym && node[:props][:defined] != false
        end
        keys.select { it.end_with?("/#{suffix}") }
      end

      def usage_keys(file, usage, kind)
        return state_keys(file, usage) if kind == :state

        key = @linker.resolve_string(file, usage, :key)
        return [] unless key

        namespace = @linker.resolve_string(file, usage, :namespace)&.delete_suffix("/")
        key = "#{namespace}/#{key}" if namespace.present?
        local = local_placements(file, usage)
        return local.map { "#{it[:namespace]}#{key}" } if local&.any?
        return suffix_keys(kind, key) + [key] if usage[:contextual] && kind == :getter
        return [] if usage[:contextual]

        [key]
      end

      def local_placements(file, usage)
        return @placements[module_ref(file, usage[:local_module])] if usage[:local_module]
        return nil unless usage[:contextual] && usage[:from]

        @impl_placements[@linker.decl_id(file, usage[:from])]&.uniq
      end

      def state_keys(file, usage)
        path = (usage[:path] || [usage[:key]]).compact.map(&:to_s)
        placements = local_placements(file, usage)
        return placements.map { (it[:path] + path.first(1)).join("/") } if placements&.any? && path.any?
        return [] if usage[:contextual]

        namespace = @linker.resolve_string(file, usage, :namespace)
        path = namespace.split("/").reject(&:empty?) + path if namespace
        return [] if path.empty?

        module_paths = @placements.values.flatten.pluck(:path).uniq
        best = module_paths.select { |mp| mp.size < path.size && path.first(mp.size) == mp }.max_by(&:size) || []
        [(best + [path[best.size]]).join("/")]
      end

      def link_mapped_members
        @facts.each_value do |facts|
          file = facts[:file]
          facts[:decls].each do |decl|
            next unless decl[:kind] == "mapped" && decl[:vuex]

            vuex = decl[:vuex]
            kind = vuex[:kind].to_sym
            keys = usage_keys(file, vuex, kind)
            keys.each do |key|
              id = vuex_id(kind, key)
              @graph.node(id) || @graph.add_node(id, kind: Linker::VUEX_KINDS[kind], name: key, lang: "js", defined: false)
              @graph.add_edge(@linker.decl_id(file, decl[:key]), id, "alias_of", file:, line: decl[:line])
            end
          end
        end
      end
    end
  end
end
