# frozen_string_literal: true

require "active_support/core_ext/object/blank"
require "json"
require "open3"
require_relative "../fact_cache"
require_relative "frameworks"
require_relative "languages"
require_relative "linker"
require_relative "../js/typed_linker"
require_relative "project"

module Codegraph
  module Source
    # Every language parsed with tree-sitter: one Program per language, then the framework packs that apply.
    class Plugin
      EXTRACTOR = File.expand_path("../../../js/extract_tree.mjs", __dir__)
      BATCH_SIZE = 300
      WORKERS = 4

      def initialize(root:, cache_dir:)
        @root = root
        @cache = FactCache.new(File.join(cache_dir, "source_facts.bin"))
      end

      def watched_files = Source.files_by_language(Project.new(@root)).values.flatten

      def index(graph)
        @project = Project.new(@root)
        languages = Source.files_by_language(@project)
        return if languages.empty?

        facts = read(languages)
        languages.each do |language, files|
          program = Program.new(language, @project, facts.slice(*files))
          language.linker.new(program, graph).link
          FRAMEWORKS.each { it.new(program, @project, graph).link }
        end
      end

      def link(_graph); end

      private
      def read(languages)
        requests = languages.flat_map { |language, files| files.map { [it, [language.name, it, *language.parser_for(it)].join("\t")] } }.to_h
        @cache.fetch(requests.keys.to_h { [it, @project.read(it)] }) { |stale| extract(requests.values_at(*stale.keys)) }
      end

      def extract(requests)
        queue = Queue.new(requests.each_slice(BATCH_SIZE).to_a).close
        Array.new(WORKERS) { Thread.new { [].tap { |done| while (batch = queue.pop) do done.concat(run(batch)) end } } }.flat_map(&:value).to_h
      end

      def run(batch)
        out, err, status = Open3.capture3("node", EXTRACTOR, File.expand_path(@root), stdin_data: batch.join("\n"), chdir: __dir__)
        raise "extract_tree.mjs failed: #{err}" unless status.success?

        out.each_line.map { |line| JSON.parse(line, symbolize_names: true, max_nesting: false).then { [it[:file], it] } }
      end
    end
  end
end
