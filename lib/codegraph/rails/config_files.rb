# frozen_string_literal: true

require "prism"
require "psych"

module Codegraph
  module Rails
    # References that live only in config: job classes in schedule files, and JavaScript pinned by importmap.
    class ConfigFiles
      YAML_GLOB = "config/**/*.{yml,yaml}"
      IMPORTMAP = "config/importmap.rb"
      CLASS_KEYS = %w[class class_name].freeze

      def initialize(root:)
        @root = root
      end

      def link(graph)
        class_names.each { |file, name, line| reference(graph, file, "rb:#{name.delete_prefix('::')}", :references, line) }
        pinned_paths.each { |path, line| reference(graph, IMPORTMAP, "js:#{path}", :imports, line) }
      end

      private
      def reference(graph, file, target, type, line)
        return unless graph.node?(target)

        graph.add_node("file:#{file}", kind: :file, name: file, lang: nil, file:, line: 1) unless graph.node?("file:#{file}")
        graph.add_edge("file:#{file}", target, type, file:, line:)
      end

      def class_names
        Source::Project.new(@root).glob(YAML_GLOB).grep_v(%r{\Aconfig/locales/}).sort.flat_map do |file|
          scalar_pairs(Psych.parse(File.read(File.join(@root, file)))).filter_map do |key, value|
            [file, value.value, value.start_line + 1] if CLASS_KEYS.include?(key.value)
          end
        rescue Psych::Exception
          []
        end
      end

      def scalar_pairs(document)
        return [] unless document

        document.grep(Psych::Nodes::Mapping).flat_map { it.children.each_slice(2).to_a }.select { |pair| pair.all?(Psych::Nodes::Scalar) }
      end

      # Being pinned doesn't use a module, but Stimulus loads every controller by name.
      def pinned_paths
        path = File.join(@root, IMPORTMAP)
        return [] unless File.exist?(path)

        calls = Prism.parse_file(path).value.statements.body.grep(Prism::CallNode)
        calls.flat_map do |call|
          name, options = call.arguments&.arguments
          next [] unless name.is_a?(Prism::StringNode)

          files = call.name == :pin ? [pin_target(name.unescaped, options)] : controllers(name.unescaped)
          files.map { [it, call.location.start_line] }
        end
      end

      def pin_target(name, options)
        to = options&.elements&.find { it.is_a?(Prism::AssocNode) && it.key.is_a?(Prism::SymbolNode) && it.key.unescaped == "to" }&.value if options.is_a?(Prism::KeywordHashNode)
        "app/javascript/#{to.is_a?(Prism::StringNode) ? to.unescaped : "#{name}.js"}"
      end

      def controllers(directory) = directory.end_with?("/controllers") ? Dir.glob("#{directory}/**/*.js", base: @root) : []
    end
  end
end
