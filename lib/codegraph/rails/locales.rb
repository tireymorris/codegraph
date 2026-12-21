require "psych"

module Codegraph
  module Rails
    # Gives `i18n:<key>` nodes their definitions from config/locales, so keys can be checked for
    # unused (defined, never translated) and missing (translated, never defined).
    class Locales
      GLOB = "{config/locales/**/*.{yml,yaml},app/javascript/**/locales/**/*.json}".freeze
      LOCALE = /\A[a-z]{2,3}([-_][A-Za-z]{2,4})?\z/

      def initialize(root:)
        @root = root
      end

      def link(graph)
        definitions.each do |key, sites|
          id = "i18n:#{key}"
          graph.add_node(id, kind: :i18n_key, name: key, lang: :yaml) unless graph.node?(id)
          sites.each { |file, line, _| graph.add_node(id, kind: :i18n_key, name: key, lang: :yaml, file:, line:) }
          graph.node(id)[:props][:locales] = sites.map(&:last).uniq.sort
          graph.node(id)[:props][:subtree] = true if subtrees.include?(key)
          graph.node(id)[:props][:gem] = true if gem_namespaces.include?(key.split(".").first)
        end
        graph.key_literals.each do |from, key, file, line|
          id = "i18n:#{key}"
          next unless definitions.key?(key)
          next if graph.out_edges(from, type: :translates).any? { it[:to] == id && it[:line] == line }

          graph.add_edge(from, id, :translates, file:, line:, confidence: :heuristic, via: "literal")
        end
        graph.key_literals = nil
        graph.nodes.each_value do |node|
          node[:props][:defined] = node[:locations].any? if node[:kind] == :i18n_key
        end
      end

      def subtrees = @subtrees ||= Set.new

      # Gems look up their own namespace (`devise.*`, `doorkeeper.*`), so those keys aren't app usages.
      def gem_namespaces
        @gem_namespaces ||= begin
          lock = File.join(@root, "Gemfile.lock")
          names = File.exist?(lock) ? File.read(lock).scan(/^    ([\w.-]+) \(/).flatten : []
          names.flat_map { [it, it.tr("-", "_"), it.split(/[-_]/).first] }.to_set
        end
      end

      def definitions = @definitions ||= load_definitions

      def load_definitions
        Dir.chdir(@root) { Dir[GLOB].sort_by { [it.end_with?(".json") ? 1 : 0, it] } }.each_with_object({}) do |file, keys|
          document = Psych.parse(File.read(File.join(@root, file)))&.root
          next unless document.is_a?(Psych::Nodes::Mapping)

          tops = pairs(document)
          if tops.all? { |key, _| key.value.match?(LOCALE) }
            tops.each { |locale_node, tree| walk(tree, [], file, locale_node.value, keys) }
          else
            walk(document, [], file, File.basename(file, ".*"), keys)
          end
        rescue Psych::Exception
          next
        end
      end

      private
      def pairs(mapping) = mapping.children.each_slice(2).select { |key, _| key.is_a?(Psych::Nodes::Scalar) }

      def walk(node, path, file, locale, keys)
        (keys[path.join(".")] ||= []) << [file, node.start_line + 1, locale] if path.any?
        return unless node.is_a?(Psych::Nodes::Mapping)

        subtrees << path.join(".") if path.any?
        pairs(node).each { |key, value| walk(value, path + [key.value], file, locale, keys) }
      end
    end
  end
end
