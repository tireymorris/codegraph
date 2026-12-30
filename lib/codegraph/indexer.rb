# frozen_string_literal: true

require "active_support/core_ext/object/blank"
require "digest"
require "fileutils"
require_relative "graph"
require_relative "fact_cache"
require_relative "plugins"
require_relative "cross_stack"

module Codegraph
  # Builds the whole graph. Per-file facts are cached by content digest, so a rebuild only re-parses changed
  # files; linking is whole-program (a few seconds) because one edit can change resolution anywhere.
  class Indexer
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
        plugins.each { it.index(graph) }
        CrossStack.new(graph).link
        plugins.each { it.link(graph) }
      end
      graph.fingerprint = fingerprint
      FactCache.write_atomically(graph_path, Marshal.dump(graph))
      @log&.puts("codegraph: indexed in #{(monotonic - started).round(1)}s (#{graph.nodes.size} nodes, #{graph.edges.size} edges)")
      graph
    end

    def fingerprint
      Dir.chdir(@root) do
        stats = [*plugins.flat_map(&:watched_files), *Dir[Source::Project::IGNORE_FILE]].sort.map { |path| [path, File.mtime(path).to_f, File.size(path)] }
        Digest::SHA256.hexdigest(Marshal.dump([FactCache::VERSION, stats]))
      end
    end

    private
    def plugins = @plugins ||= PLUGINS.map { it.new(root: @root, cache_dir: @cache_dir) }

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def load_graph
      Marshal.load(File.binread(graph_path)) if File.exist?(graph_path) # rubocop:disable Security/MarshalLoad -- our own cache file
    rescue StandardError
      nil
    end
  end
end
