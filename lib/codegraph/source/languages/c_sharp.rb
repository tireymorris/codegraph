# frozen_string_literal: true

require_relative "../language"

module Codegraph
  module Source
    module Languages
      class CSharp < Language
        def initialize = super(:csharp, prefix: "cs", extensions: %w[cs], implicit_self: true, nested_modules: true, constructors: [:class_name])

        # A `global using` reaches the files of its own project.
        def prepare(project, facts)
          @projects = project.with_extension("csproj").map { File.dirname(it) }.sort_by { -it.size }
          @global = facts.group_by { |file, _| project_of(file) }.transform_values { |files| files.flat_map { |_, data| data[:imports].select { it[:global] }.map { it[:module] } }.uniq }
        end

        def parser_for(_file) = "c_sharp"

        def visible_modules(file, module_name) = enclosing_modules(module_name) + @global.fetch(project_of(file), [])

        def provided_role(name) = ("Mapper" if name == "Map")

        private
        def project_of(file) = @projects.find { it == "." || file.start_with?("#{it}/") }
      end
    end
  end
end
