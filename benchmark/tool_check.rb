# frozen_string_literal: true

require "digest"
require_relative "../lib/codegraph/query"

module Codegraph
  module Benchmark
    # Asks every tool about the same few items of each kind, and reports crashes and answers that disagree.
    class ToolCheck
      PER_KIND = 8
      UNLISTED = %i[file js_module spec vue_component external name].freeze

      def initialize(graph)
        @graph = graph
        @query = Query.new(graph)
        @problems = []
        @calls = 0
      end

      def run
        @graph.edges.each { |edge| [edge[:from], edge[:to]].each { missing(edge) unless @graph.node?(it) } }
        @graph.nodes.each_value.group_by { it[:kind] }.each do |kind, nodes|
          sample(nodes) { it[:id] }.first(PER_KIND).each { check(it) }
          ask(:unused, kind: kind.to_s, limit: 3) unless kind == :spec
        end
        ask(:stats)
        { "calls" => @calls, "problems" => @problems.uniq.sort }
      end

      private
      # The same items every time, whatever else is in the graph.
      def sample(items, &) = items.sort_by { Digest::MD5.hexdigest(yield(it)) }

      def missing(edge) = @problems << "link to a missing item: #{edge[:from]} #{edge[:type]} #{edge[:to]}"

      def ask(tool, **arguments)
        @calls += 1
        @query.public_send(tool, **arguments)
      rescue StandardError => e
        @problems << "crash: #{tool} #{arguments.values.first} #{e.class}"
        ""
      end

      def check(node)
        id = node[:id]
        %i[describe outgoing hierarchy members].each { ask(it, target: id) }
        ask(:members, target: id, inherited: true)
        %w[in out].each { ask(:traverse, start: id, direction: it, depth: 2, limit: 30) }
        check_impact(node)
        check_path(id)
        found = ask(:search, query: node[:name].to_s, limit: 500)
        @problems << "search doesn't find #{id}" unless found.include?(id) || found.match?(/more \(limit/)
        check_outline(node)
      end

      def check_impact(node)
        ask(:references, target: node[:id], include_name_only: true)
        impact = ask(:impact, target: node[:id], limit: 20)
        used = @graph.in_edges(node[:id], type: %i[calls instantiates routes_to]).any? { it[:from] != node[:id] }
        @problems << "used, but no impact: #{node[:id]}" if used && impact.include?(": 0 dependent")
      end

      def check_path(id)
        edges = @graph.out_edges(id).reject { %i[contains calls_unresolved].include?(it[:type]) || it[:to] == id }
        edge = sample(edges) { it[:to] }.first or return
        @problems << "no path along a link: #{id} -> #{edge[:to]}" if ask(:path, from: id, to: edge[:to]).start_with?("No path")
      end

      def check_outline(node)
        file = node[:locations].first&.dig(:file)
        return if file.nil? || UNLISTED.include?(node[:kind])

        @problems << "outline of #{file} lacks #{node[:id]}" unless ask(:outline, file:).include?(node[:id])
      end
    end
  end
end
