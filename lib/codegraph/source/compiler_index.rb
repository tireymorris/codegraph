# frozen_string_literal: true

require_relative "scip"

module Codegraph
  module Source
    # Adds the uses that a compiler's own index knows and we couldn't work out. Optional: any `*.scip` file near the root.
    class CompilerIndex
      FILES = "{,*/,*/*/}*.scip"
      CALLABLE = %i[method function js_function].freeze
      TYPES = %i[class interface enum js_class js_type].freeze
      LINES_APART = 3
      IMPORT = /\A\s*(?:import|from|use|pub use|using|package|export\b.*\bfrom)\b|\bfrom\s+['"]|\A\s*[\w$]+,?\s*\z/

      def initialize(root:, **)
        @root = root
      end

      def watched_files = Dir.glob(FILES, base: @root)

      def index(_graph); end

      def link(graph)
        @graph = graph
        @settled = Set.new
        watched_files.each { |path| read(path)&.then { |scip| add(scip, path.include?("/") ? "#{File.dirname(path)}/" : "") } }
        drop_settled
      end

      private
      def read(path)
        Scip.new(File.binread(File.join(@root, path)))
      rescue ArgumentError
        warn "codegraph: skipped #{path}, which isn't a SCIP index"
      end

      def add(scip, folder)
        defined = scip.definitions.filter_map { |symbol, at| [symbol, node_at(name_of(symbol), "#{folder}#{at.file}", at.line)] }.to_h.compact
        scip.references.each { |use| defined[use.symbol] && link_use(defined[use.symbol], "#{folder}#{use.file}", use.line) }
      end

      def name_of(symbol) = symbol.sub(/(\(\+?\w*\)\.|[.#])\z/, "")[/(`[^`]*`|[\w$]+)\z/].to_s.delete("`")

      def node_at(name, file, line)
        found = @graph.nodes_in_file(file).select { |node| node[:name].to_s == name && (CALLABLE + TYPES).include?(node[:kind]) }
        found.select { |node| start_in(node, file).between?(line - LINES_APART, line) }.max_by { start_in(it, file) }
      end

      def start_in(node, file) = node[:locations].find { it[:file] == file }[:line]

      def link_use(node, file, line)
        text = lines(file)[line - 1].to_s
        # The index may be older than the file.
        return unless text.match?(/(?<![\w$])#{Regexp.escape(node[:name].to_s)}(?![\w$])/)

        @settled << [node[:name].to_s, file, line]
        return if text.match?(IMPORT) || @graph.in_edges(node[:id]).any? { it[:file] == file && it[:line]&.between?(line - LINES_APART, line + LINES_APART) }

        type = CALLABLE.include?(node[:kind]) && text.match?(/#{Regexp.escape(node[:name].to_s)}[!?]?\s*(\(|\{|<)/) ? :calls : :references
        from = holder(file, line)
        return if from == node[:id] || from.start_with?("#{node[:id]}#", "#{node[:id]}.")

        @graph.add_edge(from, node[:id], type, file:, line:, confidence: :exact, via: "compiler index")
      end

      def holder(file, line)
        around = @graph.nodes_in_file(file).select do |node|
          (CALLABLE + TYPES).include?(node[:kind]) && node[:locations].any? { it[:file] == file && line.between?(it[:line], it[:end_line] || it[:line]) }
        end
        around.max_by { start_in(it, file) }&.fetch(:id) || ["vue:#{file}", "js:#{file}"].find { @graph.node?(it) } || "file:#{file}"
      end

      def lines(file) = (@lines ||= {})[file] ||= File.exist?(File.join(@root, file)) ? File.readlines(File.join(@root, file), encoding: "UTF-8").map(&:scrub) : []

      def drop_settled
        @graph.remove_edges(@graph.edges.select { |edge| edge[:type] == :calls_unresolved && @settled.include?([edge[:to].delete_prefix("name:"), edge[:file], edge[:line]]) })
        @graph.unresolved.each { |name, sites| sites.reject! { |site| @settled.include?([name[/[^:]*\z/], site[1], site[2]]) } }
      end
    end
  end
end
