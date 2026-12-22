# frozen_string_literal: true

require "prism"

module Codegraph
  module Rails
    # Tables and columns from db/schema.rb.
    class Schema
      Table = Struct.new(:name, :line, :columns, keyword_init: true)
      Column = Struct.new(:name, :type, :line, :null, keyword_init: true)

      def initialize(root:)
        @path = File.join(root, "db/schema.rb")
      end

      def file = "db/schema.rb"

      def tables = @tables ||= parse_tables

      def parse_tables
        return {} unless File.exist?(@path)

        tables = {}
        Prism.parse_file(@path).value.breadth_first_search do |node|
          next false unless node.is_a?(Prism::CallNode) && node.name == :create_table

          table = table_from(node)
          tables[table.name] = table if table
          false
        end
        tables
      end

      private
      def table_from(node)
        name = node.arguments&.arguments&.first
        return unless name.is_a?(Prism::StringNode)

        options = node.arguments.arguments[1]
        columns = []
        columns << Column.new(name: "id", type: "primary_key", line: node.location.start_line, null: false) unless id_false?(options)
        statements = node.block&.body&.body || []
        statements.each do |call|
          next unless call.is_a?(Prism::CallNode) && call.receiver

          if call.name == :timestamps
            %w[created_at updated_at].each { columns << Column.new(name: it, type: "datetime", line: call.location.start_line, null: false) }
            next
          end
          next unless call.arguments

          column = call.arguments.arguments.first
          next unless column.is_a?(Prism::StringNode)
          next if %i[index check_constraint].include?(call.name)

          columns << Column.new(name: column.unescaped, type: call.name.to_s, line: call.location.start_line, null: !null_false?(call))
        end
        Table.new(name: name.unescaped, line: node.location.start_line, columns:)
      end

      def id_false?(options)
        option(options, :id).is_a?(Prism::FalseNode)
      end

      def null_false?(call) = option(call.arguments.arguments.last, :null).is_a?(Prism::FalseNode)

      def option(hash, key)
        return unless hash.is_a?(Prism::KeywordHashNode) || hash.is_a?(Prism::HashNode)

        hash.elements.find { it.is_a?(Prism::AssocNode) && it.key.is_a?(Prism::SymbolNode) && it.key.unescaped == key.to_s }&.value
      end
    end
  end
end
