# frozen_string_literal: true

require_relative "../language"

module Codegraph
  module Source
    module Languages
      class CSharp < Language
        def initialize = super(:csharp, prefix: "cs", extensions: %w[cs], implicit_self: true, nested_modules: true, constructors: [:class_name])

        def prepare(_project, facts)
          @global = facts.each_value.flat_map { |data| data[:imports].select { it[:global] }.map { it[:module] } }.uniq
        end

        def parser_for(_file) = "c_sharp"

        def visible_modules(_file, module_name) = enclosing_modules(module_name) + @global
      end
    end
  end
end
