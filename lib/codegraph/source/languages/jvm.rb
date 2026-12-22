# frozen_string_literal: true

require_relative "../language"

module Codegraph
  module Source
    module Languages
      # Java, Kotlin and Scala: a file names its package and sees everything in it.
      class Jvm < Language
        def initialize(name, prefix:, extensions:, constructors:)
          super(name, prefix:, extensions:, constructors:, implicit_self: true)
        end

        def accessor_field(name) = name[/\A(?:get|set|is)([A-Z]\w*)\z/, 1]&.then { it[0].downcase + it[1..] }
      end
    end
  end
end
