# frozen_string_literal: true

require "active_support/core_ext/enumerable"
require "active_support/core_ext/object/blank"
require_relative "../fact_cache"
require_relative "../ruby/extractor"
require_relative "../ruby/linker"
require_relative "schema"
require_relative "routes"
require_relative "views"
require_relative "config_files"
require_relative "locales"
require_relative "conventions"

module Codegraph
  module Rails
    class Plugin
      RUBY_GLOB = "{app,lib,config,spec,test,exe,bin}/**/*.{rb,rake,jbuilder}"
      IGNORED = %r{(\A|/)(vendor|node_modules|tmp|coverage|\.\w[^/]*)/}
      WATCH_GLOBS = ["app/views/**/*.{erb,builder,js,html}", "db/schema.rb", Locales::GLOB, ConfigFiles::YAML_GLOB].freeze

      def initialize(root:, cache_dir:)
        @root = root
        @cache = FactCache.new(File.join(cache_dir, "ruby_facts.bin"))
      end

      def watched_files = [*ruby_files, *WATCH_GLOBS.flat_map { Dir[it] }, *executables]

      def index(graph)
        facts = self.facts
        return if facts.empty?

        views = Views.new(root: @root)
        Ruby::Linker.new(facts, graph:, schema: Schema.new(root: @root), routes: Routes.new(root: @root).routes, views:).link
      end

      def link(graph)
        Locales.new(root: @root).link(graph)
        ConfigFiles.new(root: @root).link(graph)
      end

      private
      def ruby_files = File.exist?("config/application.rb") ? Dir[RUBY_GLOB] : Dir["**/*.{rb,rake,jbuilder}"].grep_v(IGNORED)

      def executables = Dir["{exe,bin}/*"].select { File.file?(it) && File.extname(it).empty? && File.open(it, &:gets).to_s.match?(/\A#!.*ruby/) }

      def facts
        views = Views.new(root: @root)
        helpers = Dir["app/helpers/**/*.rb"].map { it.delete_prefix("app/helpers/").delete_suffix(".rb").camelize }
        sources = [*ruby_files, *executables].index_with { |file| -> { File.read(file) } }
        views.files.each { |file| sources[file] = -> { views.to_ruby(File.read(file)) } }
        sources[Views::CONTEXT_FILE] = -> { views.context_source(helpers) } if sources.any?
        @cache.fetch(sources.transform_values(&:call)) do |stale|
          stale.to_h { |file, source| [file, Ruby::Extractor.extract(source, file:, view: file.start_with?("app/views/"))] }
        end
      end
    end
  end
end
