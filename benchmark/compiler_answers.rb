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
      # Lombok and C# source generators add methods that no one wrote.
      GENERATES = /\.(java|cs)\z/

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
          written = definitions.to_h { |symbol, at| [symbol, !at.file.match?(GENERATES) || (File.file?(File.join(root, at.file)) && lines[at.file][at.line - 1].to_s.match?(/(?<!\.)\b#{Regexp.escape(name_of(symbol))}\b/))] }
          numbers = numbers.reject { |symbol, _| !written[symbol] && symbol.match?(/Builder#/) }
          uses = scip.references.filter_map do |use|
            next unless numbers.key?(use.symbol) && use.file.end_with?(extension) && File.file?(File.join(root, use.file))

            [numbers[use.symbol], files[use.file], use.line] if names?(use, lines[use.file][use.line - 1].to_s)
          end
          { "definitions" => definitions.map { |symbol, at| [name_of(symbol), files[at.file], at.line, symbol.end_with?(")."), *(true unless written[symbol])] }, "uses" => uses.sort, "files" => files.keys }
        end

        private
        # A constructor also turns up wherever its class is named, and an import is not a use.
        def names?(use, text)
          return false if name_of(use.symbol) == "constructor" && !text.match?(/\bnew\s+#{Regexp.escape(use.symbol[/([\w$]+)#`?<con/, 1].to_s)}\b|super\(/)

          return text.match?(/\b#{Regexp.escape(name_of(use.symbol))}\b/) && !(constructor?(use.symbol) && !text.match?(/\bnew\b/)) if use.file.match?(GENERATES)

          !(use.file.match?(/\.[jt]sx?\z/) && text.match?(IMPORT))
        end

        def constructor?(symbol) = symbol.match?(/#`(<init>|\.ctor)`/)

        # Java and C# name a constructor after its class.
        def name_of(symbol) = constructor?(symbol) ? symbol[/([\w$]+)#`[^`]*`\([^)]*\)\.\z/, 1].to_s : symbol.sub(%r{(\(\+?\w*\)\.|[.#/:])\z}, "")[/(`[^`]*`|[\w$]+)\z/].to_s.delete("`").sub("<constructor>", "constructor").sub(/<[gs]et>/, "")
      end

      def initialize(data)
        @files = data["files"]
        @definitions = data["definitions"].map { |name, file, line, callable, generated| { name:, file: @files[file], line:, callable:, generated: } }
        @uses = data["uses"].map { |definition, file, line| [@definitions[definition], @files[file], line] }
      end

      def score(graph)
        ids = resolve(graph)
        uses = @uses.select { |definition, _| ids.key?(definition) }
        links = graph.edges.select { it[:file] && LINKS.include?(it[:type]) }.group_by { it.values_at(:file, :line) }
        missed = uses.reject { |definition, file, line| ids[definition] && links[[file, line]]&.any? { same?(it[:to], ids[definition]) } }
        wrong = wrong_links(graph, uses, ids)
        {
          "uses" => uses.size, "found" => uses.size - missed.size, "exact_wrong" => wrong.size,
          "missed" => missed.map { |definition, file, line| "#{file}:#{line} #{definition[:name]}" }.uniq, "wrong" => wrong
        }
      end

      private
      # Creating an object may be linked to its class or to the constructor it has.
      def same?(id, expected) = id == expected || (expected && id.start_with?(expected) && id == "#{expected}##{expected[/\w+\z/]}")

      def resolve(graph)
        spots = Hash.new { |hash, key| hash[key] = [] }
        graph.nodes.each_value do |node|
          node[:locations].each { spots[[it[:file], node[:name].to_s]] << [it[:line], it[:end_line] || it[:line], node] } if KINDS.include?(node[:kind]) || node[:kind] == :field
        end
        @definitions.each_with_object({}.compare_by_identity) do |definition, ids|
          node = definition[:generated] ? field_behind(spots, definition) : nearest(spots[definition.values_at(:file, :name)], definition)
          next if definition[:generated] && node.nil?

          ids[definition] = node&.dig(:id) if definition[:callable] || %i[method js_function].include?(node&.dig(:kind))
        end
      end

      def field_behind(spots, definition)
        name = definition[:name].sub(/\A(?:get|set|is)(?=[A-Z])/, "").sub(/\A[A-Z]/, &:downcase)
        spots[[definition[:file], name]].select { |_, _, node| node[:kind] == :field }.min_by { |from, _, _| [from >= definition[:line] ? 0 : 1, (from - definition[:line]).abs] }&.last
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
          "#{edge[:file]}:#{edge[:line]} #{edge[:to]}" if expected.any? && expected.none? { same?(edge[:to], ids[it]) }
        end
      end
    end
  end
end
