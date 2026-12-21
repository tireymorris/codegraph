# frozen_string_literal: true

module Codegraph
  # Links JS fetch URL patterns (url:<VERB> <path>) to Rails routes, segment by segment, treating
  # `:param` on either side as a wildcard and preferring the most literal match.
  class CrossStack
    def initialize(graph)
      @graph = graph
    end

    def link
      routes = @graph.nodes.values.select { it[:kind] == :route && it[:props][:verb].to_s != "" }.map do |route|
        [route, segments(route[:props][:path])]
      end
      helpers = routes.each_with_object({}) { |(route, _), index| index[route[:props][:helper]] ||= route[:id] if route[:props][:helper] }
      @graph.nodes.values.select { it[:kind] == :route_helper }.each do |helper|
        target = helpers[helper[:name].to_s.sub(/_(path|url)\z/, "")]
        @graph.add_edge(helper[:id], target, :resolves_to) if target
      end
      @graph.nodes.values.select { it[:kind] == :url }.each do |url|
        verb, path = url[:name].split(" ", 2)
        target = best_match(routes, verb, segments(path.to_s.split("?").first.to_s))
        @graph.add_edge(url[:id], target[:id], :resolves_to) if target
      end
    end

    private
    def segments(path)
      path.gsub(/\([^)]*\)/, "").split("/").reject(&:empty?)
    end

    def best_match(routes, verb, url_segments)
      return if url_segments.empty?

      candidates = routes.filter_map do |route, route_segments|
        next unless route_segments.size == url_segments.size
        next unless route[:props][:verb].split("|").include?(verb)

        score = 0
        matched = route_segments.zip(url_segments).all? do |route_segment, url_segment|
          if route_segment == url_segment
            score += 2
          elsif route_segment.start_with?(":", "*") || url_segment.start_with?(":")
            true
          end
        end
        [route, score] if matched
      end
      candidates.max_by(&:last)&.first
    end
  end
end
