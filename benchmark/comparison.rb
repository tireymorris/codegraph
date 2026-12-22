# frozen_string_literal: true

module Codegraph
  module Benchmark
    # What got worse between two results of the same project.
    class Comparison
      SLOWER = 1.5
      NOISE = 1.0

      # Items of one graph that another lacks, and links between the ones it kept. A link that now starts at a closer function has only moved.
      def self.lost(before, after)
        links = after.edges.to_set { it.values_at(:to, :type, :file, :line) }
        contained = after.edges.to_set { it.values_at(:from, :to, :type) }
        gone = before.edges.reject do |edge|
          next true if edge[:props][:confidence] == :heuristic || !after.node?(edge[:to]) || !after.node?(edge[:from])

          (edge[:file] ? links.include?(edge.values_at(:to, :type, :file, :line)) : contained.include?(edge.values_at(:from, :to, :type)))
        end
        (before.nodes.keys - after.nodes.keys).map { "item #{it}" } + gone.map { "link #{it[:from]} #{it[:type]} #{it[:to]} (#{it[:file]}:#{it[:line]})" }
      end

      def initialize(before, after)
        @before = before
        @after = after
      end

      def regressions = fewer("nodes", "items") + fewer("links", "links") + compiler + routes + tools

      def slower
        before, after = [@before, @after].map { it["seconds"] }
        "indexing: #{before}s → #{after}s" if after > before * SLOWER && after > before + NOISE
      end

      private
      def fewer(part, label)
        @before[part].filter_map do |kind, count|
          now = @after[part][kind].to_i
          "#{kind} #{label}: #{count} → #{now}" if now < count && !kind.end_with?(" heuristic")
        end
      end

      def compiler
        return [] unless @before["compiler"] && @after["compiler"]

        before, after = [@before, @after].map { it["compiler"] }
        shares = [before, after].map { (100.0 * it["found"] / it["uses"]).round(2) }
        out = []
        out << "uses found: #{shares[0]}% → #{shares[1]}%" if shares[1] < shares[0]
        out << "wrong exact links: #{before['exact_wrong']} → #{after['exact_wrong']}" if after["exact_wrong"] > before["exact_wrong"]
        out
      end

      def routes = (@after.dig("routes", "missed").to_a - @before.dig("routes", "missed").to_a).map { "route no longer found: #{it}" }

      def tools = @after["tools"]["problems"] - @before["tools"]["problems"]
    end
  end
end
