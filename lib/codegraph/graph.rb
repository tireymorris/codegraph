# frozen_string_literal: true

module Codegraph
  # In-memory property graph. Nodes are plain hashes keyed by a stable string id; edges are hashes
  # indexed in both directions. Everything is Marshal-able (no default procs).
  class Graph
    attr_reader :nodes, :edges
    attr_accessor :unresolved, :fingerprint
    attr_writer :key_literals, :word_sites

    def key_literals = @key_literals ||= []

    # Column or layout name → [file, line] of each file that spells it as a symbol or in a string.
    def word_sites = @word_sites ||= {}

    def initialize
      @nodes = {}
      @edges = []
      @out = {}
      @in = {}
      @by_name = {}
      @by_file = {}
      @unresolved = {}
    end

    def add_node(id, kind:, name:, lang:, file: nil, line: nil, end_line: nil, **props)
      kind = kind.to_sym
      lang = lang&.to_sym
      node = @nodes[id]
      unless node
        node = { id:, kind:, name:, lang:, locations: [], props: {} }
        @nodes[id] = node
        (@by_name[name.to_s.downcase] ||= []) << id
      end
      add_location(node, file, line, end_line) if file
      props.each { |key, value| node[:props][key] = value unless value.nil? }
      node
    end

    def node(id) = @nodes[id]

    def node?(id) = @nodes.key?(id)

    def add_edge(from, to, type, file: nil, line: nil, **props)
      type = type.to_sym
      edge = { from:, to:, type:, file:, line:, props: }
      @edges << edge
      (@out[from] ||= []) << edge
      (@in[to] ||= []) << edge
      (@by_file[file] ||= []) << [:edge, edge] if file
      edge
    end

    def remove_edges(gone)
      gone = Set.new.compare_by_identity.merge(gone)
      return if gone.empty?

      gone.each { |edge| [@out[edge[:from]], @in[edge[:to]]].each { |list| list&.reject! { gone.include?(it) } } }
      @by_file.each_value { |list| list.reject! { |kind, item| kind == :edge && gone.include?(item) } }
      @edges.reject! { gone.include?(it) }
    end

    def out_edges(id, type: nil) = filter(@out[id], type)

    def in_edges(id, type: nil) = filter(@in[id], type)

    def nodes_named(name) = (@by_name[name.to_s.downcase] || []).map { @nodes[it] }

    def nodes_in_file(file)
      (@by_file[file] || []).filter_map { |kind, item| @nodes[item] if kind == :node }.uniq
    end

    def edges_in_file(file)
      (@by_file[file] || []).filter_map { |kind, item| item if kind == :edge }
    end

    def files = @by_file.keys

    def stats
      {
        nodes: @nodes.size,
        edges: @edges.size,
        node_kinds: @nodes.values.group_by { it[:kind] }.transform_values(&:size).sort_by { -_2 }.to_h,
        edge_types: @edges.group_by { it[:type] }.transform_values(&:size).sort_by { -_2 }.to_h
      }
    end

    private
    def add_location(node, file, line, end_line)
      location = { file:, line:, end_line: }
      return if node[:locations].include?(location)

      node[:locations] << location
      (@by_file[file] ||= []) << [:node, node[:id]]
    end

    def filter(list, type)
      return list || [] unless type

      types = Array(type).map(&:to_sym)
      (list || []).select { types.include?(it[:type]) }
    end
  end
end
