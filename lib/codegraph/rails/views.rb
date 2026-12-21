# frozen_string_literal: true

require "action_view"

module Codegraph
  module Rails
    # ERB templates: compiled to Ruby with Rails' own Erubi handler (line numbers preserved) and given a view
    # context — all app/helpers modules, the owning controller's ivars/helper methods, lazy i18n prefix.
    class Views
      VIEW_OWNER = "ActionView::Base"
      CONTEXT_FILE = "(view_context)"
      EXTENSIONS = %w[.html.erb .text.erb .js.erb .json.jbuilder .turbo_stream.erb .xml.builder .erb].freeze
      PACK_EXTENSIONS = %w[.js .ts .mjs .vue .jsx .tsx].freeze

      def initialize(root:)
        @root = root
      end

      def files = Dir.chdir(@root) { Dir["app/views/**/*.erb"] }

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

      def template_for(logical)
        EXTENSIONS.lazy.map { "app/views/#{logical}#{it}" }.find { File.exist?(File.join(@root, it)) }
      end

      def partial_for(name, from_file)
        dir, base = name.include?("/") ? [File.dirname(name), File.basename(name)] : [File.dirname(logical_path(from_file)), name]
        template_for("#{dir}/_#{base}")
      end

      def pack_for(name)
        candidates = ["app/javascript/#{name}", "app/javascript/packs/#{name}"]
        candidates.each do |base|
          return base if File.file?(File.join(@root, base))

          PACK_EXTENSIONS.each { |ext| return "#{base}#{ext}" if File.file?(File.join(@root, "#{base}#{ext}")) }
        end
        nil
      end
    end
  end
end
