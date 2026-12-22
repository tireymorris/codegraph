# frozen_string_literal: true

require "open3"
require_relative "../lib/codegraph/source/framework"

module Codegraph
  module Benchmark
    # Looks for route declarations as plain text, and lists the ones the graph has no route for.
    class RouteCheck
      COMMENT = %r{^\s*(//|#(?!\[)|\*)}
      NEARBY = 6

      def initialize(root, options)
        @root = root
        @pattern = Regexp.new(options["pattern"])
        @files = options["files"]
      end

      def run(graph)
        lines = known_lines(graph)
        declared = sources.flat_map { |file| declarations(file) }
        missed = declared.reject { |file, line, _| lines[file]&.any? { (it - line).abs <= NEARBY } }
        { "declared" => declared.size, "missed" => missed.map { |file, line, text| "#{file}:#{line} #{text}" } }
      end

      private
      def known_lines(graph)
        routes = graph.nodes.each_value.select { it[:kind] == :route }.flat_map { it[:locations] }
        (routes + graph.edges.select { it[:type] == :routes_to && it[:line] }).group_by { it[:file] }.transform_values { |found| found.pluck(:line) }
      end

      def sources
        out, = Open3.capture2("git", "-C", @root, "ls-files", "-z")
        out.split("\0").select { it.end_with?(*@files) && !it.match?(Source::Framework::TEST_FILE) }.sort
      end

      def declarations(file)
        File.readlines(File.join(@root, file)).each.with_index(1).filter_map do |text, line|
          text = text.scrub
          [file, line, text.strip[0, 100]] if text.match?(@pattern) && !text.match?(COMMENT)
        end
      end
    end
  end
end
