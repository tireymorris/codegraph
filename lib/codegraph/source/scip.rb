# frozen_string_literal: true

module Codegraph
  module Source
    # Reads a SCIP index (https://github.com/scip-code/scip), the format compiler-based indexers export.
    class Scip
      Occurrence = Struct.new(:file, :line, :symbol, :definition)
      DEFINITION = 1

      attr_reader :occurrences

      def initialize(bytes)
        @occurrences = []
        fields(bytes) { |number, value| read_document(value) if number == 2 }
      end

      def definitions = @definitions ||= occurrences.select(&:definition).reject { local?(it.symbol) }.group_by(&:symbol).transform_values(&:first)

      def references = occurrences.reject { it.definition || local?(it.symbol) }

      private
      def local?(symbol) = symbol.start_with?("local ")

      def read_document(bytes)
        file = nil
        found = []
        fields(bytes) do |number, value|
          file = value.dup.force_encoding("UTF-8") if number == 1
          found << value if number == 2
        end
        found.each { @occurrences << occurrence(it, file) }
      end

      def occurrence(bytes, file)
        line = symbol = nil
        roles = 0
        fields(bytes) do |number, value|
          case number
          when 1 then line ||= value.is_a?(String) ? varint(value, 0).first : value
          when 2 then symbol = value.dup.force_encoding("UTF-8")
          when 3 then roles = value
          when 8, 9 then fields(value) { |part, start| line = start if part == 1 }
          end
        end
        Occurrence.new(file, line.to_i + 1, symbol.to_s, roles & DEFINITION == DEFINITION)
      end

      def fields(bytes)
        position = 0
        while position < bytes.bytesize
          tag, position = varint(bytes, position)
          case tag & 7
          when 0 then value, position = varint(bytes, position)
          when 1 then value = bytes.byteslice(position, 8).tap { position += 8 }
          when 5 then value = bytes.byteslice(position, 4).tap { position += 4 }
          when 2
            size, position = varint(bytes, position)
            value = bytes.byteslice(position, size)
            position += size
          else raise ArgumentError, "Not a SCIP index."
          end
          yield tag >> 3, value
        end
      end

      def varint(bytes, position)
        value = shift = 0
        loop do
          byte = bytes.getbyte(position) or raise ArgumentError, "Not a SCIP index."
          position += 1
          value |= (byte & 127) << shift
          return [value, position] if byte < 128

          shift += 7
        end
      end
    end
  end
end
