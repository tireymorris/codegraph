# frozen_string_literal: true

require_relative "indexer"
require_relative "conventions"

module Codegraph
  module JS
    class Plugin
      def initialize(root:, cache_dir:)
        @root = root
        @cache_dir = cache_dir
      end

      def watched_files = Modules.new(@root).files

      def index(graph) = Indexer.new(root: @root, cache_dir: File.join(@cache_dir, "js")).index(graph)

      def link(graph); end
    end
  end
end
