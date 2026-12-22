# frozen_string_literal: true

require "active_support/core_ext/enumerable"

module Codegraph
  # Walks inheritance and containment in @graph. Ids are `<language>:<name>`; an `ancestors` prop holds bare names.
  module Lineage
    private
    def language_prefix(id) = id[/\A\w+:/].to_s

    def bare(id) = id.delete_prefix(language_prefix(id))

    def owner_id(node) = "#{language_prefix(node[:id])}#{node[:props][:owner]}"

    def ancestor_names(node) = Array(node[:props][:ancestors]).map(&:to_s)

    def superclass_chain(id)
      chain = [id]
      while (parent = @graph.out_edges(chain.last, type: :inherits).first&.dig(:to)) && !chain.include?(parent)
        chain << parent
      end
      chain
    end

    def ancestors(id)
      chain = @graph.node(id)&.dig(:props, :ancestors)
      return [id] + chain.map { "#{language_prefix(id)}#{it}" } if chain

      result = [id]
      queue = [id]
      until queue.empty?
        current = queue.shift
        @graph.out_edges(current, type: %i[prepends includes inherits]).each do |edge|
          next if result.include?(edge[:to])

          result << edge[:to]
          queue << edge[:to]
        end
      end
      result
    end

    def descendants(id)
      result = []
      queue = [id]
      until queue.empty?
        current = queue.shift
        @graph.in_edges(current, type: %i[inherits includes prepends extends]).each do |edge|
          next if result.include?(edge[:from]) || edge[:from] == id

          result << edge[:from]
          queue << edge[:from]
        end
      end
      result
    end

    def namespace?(node)
      node[:kind] == :module && @graph.out_edges(node[:id], type: :contains).any? { %i[class module].include?(@graph.node(it[:to])&.dig(:kind)) }
    end
  end
end
