# frozen_string_literal: true

require "json"
require "zlib"
require_relative "../lib/codegraph/graph"
require_relative "../lib/codegraph/source/scip"

module Codegraph
  module Benchmark
    # Where a compiler says each of a project's own functions is used, boiled down from its SCIP index.
    class CompilerAnswers
      KINDS = %i[method function class interface enum js_function js_class js_variable].freeze
      LINKS = %i[calls references instantiates imports].freeze
      FUNCTION = %r{(\((\+\d+)?\)|#[\w`]+|(js|ts|tsx)`/[\w`]+)\.\z}
      IMPORT = /^\s*(import\b|export\b.*\bfrom\b|[\w ]+,?\s*$|\} from)/
      # TypeScript puts an overloaded function's definition on its first signature, above the body.
      OVERLOADS = 30

      class << self
        def read(path) = new(JSON.parse(Zlib.gunzip(File.binread(path))))

        def write(path, data)
          File.binwrite(path, Zlib.gzip(JSON.generate(data), level: 9))
        end

        def from_scip(path, root, prefix: "", extension: "")
          scip = Source::Scip.new(File.binread(path))
          scip.occurrences.each { it.file = File.expand_path(prefix + it.file, "/")[1..] unless it.file.start_with?(prefix) } unless prefix.empty?
          files = Hash.new { |hash, file| hash[file] = hash.size }
          definitions = scip.definitions.select { |symbol, _| symbol.match?(FUNCTION) }
          numbers = definitions.keys.each_with_index.to_h
          lines = Hash.new { |hash, file| hash[file] = File.readlines(File.join(root, file)).map(&:scrub) }
          uses = scip.references.filter_map do |use|
            next unless numbers.key?(use.symbol) && use.file.end_with?(extension) && File.file?(File.join(root, use.file))

            [numbers[use.symbol], files[use.file], use.line] if names?(use, lines[use.file][use.line - 1].to_s)
          end
          { "definitions" => definitions.map { |symbol, at| [name_of(symbol), files[at.file], at.line, symbol.end_with?(").")] }, "uses" => uses.sort, "files" => files.keys }
        end

        private
        # A constructor also turns up wherever its class is named, and an import is not a use.
        def names?(use, text)
          return false if name_of(use.symbol) == "constructor" && !text.match?(/\bnew\s+#{Regexp.escape(use.symbol[/([\w$]+)#`?<con/, 1].to_s)}\b|super\(/)

          !(use.file.match?(/\.[jt]sx?\z/) && text.match?(IMPORT))
        end

        def name_of(symbol) = symbol.sub(%r{(\(\+?\w*\)\.|[.#/:])\z}, "")[/(`[^`]*`|[\w$]+)\z/].to_s.delete("`").sub("<constructor>", "constructor").sub(/<[gs]et>/, "")
      end

      def initialize(data)
        @files = data["files"]
        @definitions = data["definitions"].map { |name, file, line, callable| { name:, file: @files[file], line:, callable: } }
        @uses = data["uses"].map { |definition, file, line| [@definitions[definition], @files[file], line] }
      end

      def score(graph)
        ids = resolve(graph)
        uses = @uses.select { |definition, _| ids.key?(definition) }
        links = graph.edges.select { it[:file] && LINKS.include?(it[:type]) }.group_by { it.values_at(:file, :line) }
        missed = uses.reject { |definition, file, line| ids[definition] && links[[file, line]]&.any? { it[:to] == ids[definition] } }
        wrong = wrong_links(graph, uses, ids)
        {
          "uses" => uses.size, "found" => uses.size - missed.size, "exact_wrong" => wrong.size,
          "missed" => missed.map { |definition, file, line| "#{file}:#{line} #{definition[:name]}" }.uniq, "wrong" => wrong
        }
      end

      private
      def resolve(graph)
        spots = Hash.new { |hash, key| hash[key] = [] }
        graph.nodes.each_value do |node|
          node[:locations].each { spots[[it[:file], node[:name].to_s]] << [it[:line], it[:end_line] || it[:line], node] } if KINDS.include?(node[:kind])
        end
        @definitions.each_with_object({}.compare_by_identity) do |definition, ids|
          node = nearest(spots[definition.values_at(:file, :name)], definition)
          ids[definition] = node&.dig(:id) if definition[:callable] || %i[method js_function].include?(node&.dig(:kind))
        end
      end

      def nearest(spots, definition)
        line = definition[:line]
        spot = spots.select { |from, to, _| line.between?(from, to) }.max_by(&:first)
        spot ||= spots.select { |from, _, _| from.between?(line, line + OVERLOADS) }.min_by(&:first) if definition[:file].match?(/\.tsx?\z/)
        spot&.last
      end

      def wrong_links(graph, uses, ids)
        truth = uses.group_by { |_, file, line| [file, line] }
        graph.edges.filter_map do |edge|
          next unless edge[:type] == :calls && edge[:file] && edge[:props][:confidence] == :exact && graph.node(edge[:to])&.dig(:kind) != :external

          name = graph.node(edge[:to])&.dig(:name).to_s
          expected = (truth[edge.values_at(:file, :line)] || []).map(&:first).select { it[:name] == name }
          "#{edge[:file]}:#{edge[:line]} #{edge[:to]}" if expected.any? && expected.none? { ids[it] == edge[:to] }
        end
      end
    end
  end
end
