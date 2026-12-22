# frozen_string_literal: true

module Codegraph
  module Source
    # A definition the project makes. `defs` pairs each file with its raw facts, since classes can be reopened.
    class Entity
      TYPES = %i[class interface enum].freeze

      attr_reader :id, :kind, :name, :qname, :language, :defs, :members, :methods, :container
      attr_accessor :bases, :scope

      def initialize(id:, kind:, name:, qname:, language:, container: nil)
        @id = id
        @kind = kind
        @name = name
        @qname = qname
        @language = language
        @container = container
        @defs = []
        @members = {}
        @methods = {}
        @bases = []
      end

      def type? = TYPES.include?(kind)

      def callable? = %i[method function].include?(kind)

      def abstract? = kind == :interface || defs.all? { |_, raw| raw[:abstract] }

      def file = defs.first[0]

      def raw = defs.first[1]

      def fetch(key) = defs.lazy.filter_map { |_, raw| raw[key] }.first

      def inspect = "#<#{kind} #{id}>"
    end

    # What an expression is: an :instance of a type, or a :class, :function or :module itself. `ref` is an Entity, a
    # module name, or a String naming something outside the project. `args` are type arguments,
    # and `bound` what the type parameters of a member's class are.
    Value = Struct.new(:kind, :ref, :args, :sure, :bound) do
      def entity = (ref if ref.is_a?(Entity))

      def external? = !ref.is_a?(Entity) && kind != :module
    end
  end
end
