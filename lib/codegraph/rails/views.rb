# frozen_string_literal: true

require "action_view"

module Codegraph
  module Rails
    # ERB templates: compiled to Ruby with Rails' own Erubi handler (line numbers preserved) and given a view
    # context — all app/helpers modules, the owning controller's ivars/helper methods, lazy i18n prefix.
    class Views
      VIEW_OWNER = "ActionView::Base"
      CONTEXT_FILE = "(view_context)"
      EXTENSIONS = %w[.html.erb .text.erb .js.erb .json.erb .xml.erb .json.jbuilder .turbo_stream.erb .xml.builder .erb].freeze
      PACK_EXTENSIONS = %w[.js .ts .mjs .vue .jsx .tsx].freeze

      def initialize(root:)
        @root = root
      end

      def files = Source::Project.new(@root).glob("app/views/**/*.erb")

      def template_files = Source::Project.new(@root).glob("app/views/**/*.{erb,jbuilder,builder,js,html}")

      def to_ruby(source) = ActionView::Template::Handlers::ERB::Erubi.new(source, trim: true).src

      def context_source(helper_modules)
        "class #{VIEW_OWNER}\n#{helper_modules.map { "  include #{it}\n" }.join}end\n"
      end

      def context(file, controllers)
        logical = logical_path(file)
        dir = File.dirname(logical)
        controller = controllers.find { it == "#{dir.camelize}Controller" } || controllers.find { it == "#{dir.camelize}Mailer" }
        { owner: VIEW_OWNER, controller:, i18n_prefix: "#{dir.tr('/', '.')}.#{File.basename(logical).delete_prefix('_')}" }
      end

      def logical_path(file)
        path = file.delete_prefix("app/views/")
        EXTENSIONS.each { |ext| return path.delete_suffix(ext) if path.end_with?(ext) }
        path.sub(/\..*\z/, "")
      end

      def template_for(logical) = templates_for(logical).first

      # Every format of a template; `*` in the name matches one path segment.
      def templates_for(logical)
        @templates ||= template_files.group_by { logical_path(it) }.transform_values { |paths| paths.sort_by { |path| EXTENSIONS.index { path.end_with?(it) } || EXTENSIONS.size } }
        return @templates[logical] || [] unless logical.include?("*")
        return [] unless logical.match?(%r{\A[^*]+/})

        pattern = /\A#{Regexp.escape(logical).gsub('\*', '[^/]*')}\z/
        @templates.select { |name, _| name.match?(pattern) }.values.flatten
      end

      def partials_for(name, from_file, prefixes: [])
        return templates_for("#{File.dirname(name)}/_#{File.basename(name)}") if name.include?("/")

        own = [File.dirname(logical_path(from_file))] if from_file.start_with?("app/views/")
        found = [*own, *prefixes].uniq.lazy.map { templates_for("#{it}/_#{name}") }.find(&:any?)
        found || (name.include?("*") ? [] : partials_named(name))
      end

      def partials_named(name)
        @partials ||= template_files.group_by { File.basename(logical_path(it)) }
        @partials["_#{name}"] || []
      end

      def sprockets_for(name)
        name = name.delete_prefix("/").delete_suffix(".js")
        ["app/assets/javascripts/#{name}.js", "app/javascript/#{name}.js"].find { File.file?(File.join(@root, it)) }
      end

      # A string that names a pack, e.g. one held in a variable and passed to vite_javascript_tag later.
      def pack_literal(name)
        @pack_dirs ||= Dir.children(File.join(@root, "app/javascript")).to_set
        return unless @pack_dirs.include?(name.split("/").first)

        base = "app/javascript/#{name}"
        ["", *PACK_EXTENSIONS].map { "#{base}#{it}" }.find { File.file?(File.join(@root, it)) }
      rescue Errno::ENOENT
        nil
      end

      def pack_for(name)
        candidates = ["app/javascript/#{name}", "app/javascript/packs/#{name}", "app/javascript/entrypoints/#{name}"]
        candidates.each do |base|
          return base if File.file?(File.join(@root, base))

          PACK_EXTENSIONS.each { |ext| return "#{base}#{ext}" if File.file?(File.join(@root, "#{base}#{ext}")) }
        end
        nil
      end
    end
  end
end
