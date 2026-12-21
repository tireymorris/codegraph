# frozen_string_literal: true

require "active_support/core_ext/enumerable"
require "active_support/core_ext/object/blank"
require "digest"
require "fileutils"
require_relative "graph"
require_relative "ruby/extractor"
require_relative "ruby/linker"
require_relative "rails/schema"
require_relative "rails/routes"
require_relative "rails/views"
require_relative "rails/config_files"
require_relative "rails/locales"
require_relative "js/indexer"
require_relative "cross_stack"

module Codegraph
  # Builds the whole graph. Per-file facts are cached by content digest, so a rebuild only re-parses changed
  # files; linking is whole-program (a few seconds) because one edit can change resolution anywhere.
  class Indexer
    RUBY_GLOB = "{app,lib,config,spec,test,exe,bin}/**/*.{rb,rake,jbuilder}"
    WATCH_GLOBS = [RUBY_GLOB, "app/views/**/*.{erb,builder,js,html}", "db/schema.rb", "app/javascript/**/*.{js,jsx,mjs,ts,tsx,vue}", "app/assets/javascripts/**/*.js",
                   "{spec,src,js,lib,test}/**/*.{js,jsx,mjs,ts,tsx,vue}", Rails::Locales::GLOB, Rails::ConfigFiles::YAML_GLOB].freeze
    CACHE_VERSION = Digest::SHA256.hexdigest(Dir[File.join(__dir__, "**/*.{rb,mjs}"), File.join(__dir__, "../../js/*.mjs")].sort.map { File.read(it) }.join)

    def initialize(root:, cache_dir: File.join(root, "tmp/codegraph"), log: $stderr)
      @root = root
      @cache_dir = cache_dir
      @log = log
      FileUtils.mkdir_p(@cache_dir)
    end

    def graph_path = File.join(@cache_dir, "graph.bin")

    def load_or_build
      cached = load_graph
      return cached if cached && cached.fingerprint == fingerprint

      build
    end

    def build
      started = monotonic
      fingerprint = self.fingerprint
      graph = Graph.new
      Dir.chdir(@root) do
        facts = ruby_facts
        views = Rails::Views.new(root: @root)
        Ruby::Linker.new(facts, graph:, schema: Rails::Schema.new(root: @root), routes: Rails::Routes.new(root: @root).routes, views:).link
        JS::Indexer.new(root: @root, cache_dir: File.join(@cache_dir, "js")).index(graph)
        CrossStack.new(graph).link
        Rails::Locales.new(root: @root).link(graph)
        Rails::ConfigFiles.new(root: @root).link(graph)
      end
      graph.fingerprint = fingerprint
      write_atomically(graph_path, Marshal.dump(graph))
      @log&.puts("codegraph: indexed in #{(monotonic - started).round(1)}s (#{graph.nodes.size} nodes, #{graph.edges.size} edges)")
      graph
    end

    def fingerprint
      Dir.chdir(@root) do
        stats = [*WATCH_GLOBS.flat_map { Dir[it] }, *ruby_executables].sort.map { |path| [path, File.mtime(path).to_f, File.size(path)] }
        Digest::SHA256.hexdigest(Marshal.dump([CACHE_VERSION, stats]))
      end
    end

    private
    def ruby_executables = Dir["{exe,bin}/*"].select { File.file?(it) && File.extname(it).empty? && File.open(it, &:gets).to_s.match?(/\A#!.*ruby/) }

    # A server and a CLI run can index the same project at once.
    def write_atomically(path, data)
      temporary = "#{path}.#{Process.pid}"
      File.binwrite(temporary, data)
      File.rename(temporary, path)
    end

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def load_graph
      Marshal.load(File.binread(graph_path)) if File.exist?(graph_path) # rubocop:disable Security/MarshalLoad -- our own cache file
    rescue StandardError
      nil
    end

    def ruby_facts
      cache_path = File.join(@cache_dir, "ruby_facts.bin")
      cache = if File.exist?(cache_path)
                begin
                  Marshal.load(File.binread(cache_path)) # rubocop:disable Security/MarshalLoad -- our own cache file
                rescue
                  {}
                end
              else
                {}
              end
      cache = {} unless cache[:version] == CACHE_VERSION
      entries = cache[:entries] || {}
      views = Rails::Views.new(root: @root)
      helpers = Dir["app/helpers/**/*.rb"].map { it.delete_prefix("app/helpers/").delete_suffix(".rb").camelize }
      sources = [*Dir[RUBY_GLOB], *ruby_executables].index_with { |file| -> { File.read(file) } }
      views.files.each { |file| sources[file] = -> { views.to_ruby(File.read(file)) } }
      sources[Rails::Views::CONTEXT_FILE] = -> { views.context_source(helpers) }
      fresh = {}
      facts = sources.to_h do |file, read|
        source = read.call
        digest = Digest::SHA256.hexdigest(source)
        entry = entries[file]
        entry = { digest:, facts: Ruby::Extractor.extract(source, file:, view: file.start_with?("app/views/")) } unless entry && entry[:digest] == digest
        fresh[file] = entry
        [file, entry[:facts]]
      end
      write_atomically(cache_path, Marshal.dump({ version: CACHE_VERSION, entries: fresh }))
      facts
    end
  end
end
