# frozen_string_literal: true

require "active_support/core_ext/enumerable"
require "active_support/core_ext/object/blank"
require "digest"
require "fileutils"
require "json"
require "open3"
require_relative "linker"

module Codegraph
  module JS
    # Extracts per-file facts with extract.mjs (cached by content digest) and links them into the graph.
    class Indexer
      ROOTS = %w[app/javascript app/assets/javascripts spec/javascript stories src js lib test].freeze
      EXTENSIONS = %w[js jsx mjs ts tsx vue].freeze
      EXCLUDE = /(^|\/)(node_modules|coverage|builds?|vite-[^\/]+|dist)\//
      EXTRACTOR = File.expand_path("../../../js/extract.mjs", __dir__)
      BATCH_SIZE = 400

      attr_reader :stats

      def initialize(root:, cache_dir:)
        @root = File.expand_path(root)
        @cache_dir = File.expand_path(cache_dir, @root)
        @stats = {}
      end

      def index(graph)
        facts = load_facts
        Linker.new(root: @root, facts:, graph:).link
        graph
      end

      def files
        ROOTS.flat_map { |dir| Dir.glob("#{dir}/**/*.{#{EXTENSIONS.join(',')}}", base: @root) }
          .grep_v(EXCLUDE)
          .sort
      end

      def load_facts
        cache = read_cache
        digests = files.index_with { Digest::SHA256.file(File.join(@root, it)).hexdigest }
        stale = digests.reject { |file, sha| cache.dig(file, :sha) == sha }.keys
        extract(stale).each { |file, facts| cache[file] = { sha: digests[file], facts: } }
        cache.select! { |file, _| digests.key?(file) }
        write_cache(cache)
        @stats = { files: digests.size, extracted: stale.size }
        cache.transform_values { it[:facts] }
      end

      private
      def extract(files)
        files.each_slice(BATCH_SIZE).flat_map do |batch|
          out, err, status = Open3.capture3("node", EXTRACTOR, @root, stdin_data: batch.join("\n"))
          raise "extract.mjs failed: #{err}" unless status.success?

          out.each_line.map do |line|
            facts = JSON.parse(line, symbolize_names: true)
            [facts[:file], facts]
          end
        end
      end

      def cache_path = File.join(@cache_dir, "facts.bin")

      def extractor_digest = Digest::SHA256.file(EXTRACTOR).hexdigest

      def read_cache
        return {} unless File.exist?(cache_path)

        data = Marshal.load(File.binread(cache_path)) # rubocop:disable Security/MarshalLoad -- our own cache file
        data[:extractor] == extractor_digest ? data[:files] : {}
      rescue StandardError
        {}
      end

      def write_cache(files)
        FileUtils.mkdir_p(@cache_dir)
        File.binwrite(cache_path, Marshal.dump({ extractor: extractor_digest, files: }))
      end
    end
  end
end
