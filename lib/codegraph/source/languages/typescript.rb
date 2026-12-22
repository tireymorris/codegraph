# frozen_string_literal: true

require_relative "../language"
require_relative "../../js/modules"

module Codegraph
  module Source
    module Languages
      # JavaScript and TypeScript, whose modules are files. Nodes share their ids with the ones JS::Linker makes.
      class Typescript < Language
        COMPONENTS = %w[.vue .svelte .astro].freeze

        def initialize = super(:typescript, prefix: "js", extensions: JS::Modules::EXTENSIONS, constructors: %w[constructor])

        def reexports? = true

        def files(project) = JS::Modules.new(project.root).files

        def linker = JS::TypedLinker

        def parser_for(file)
          extension = File.extname(file)
          next_grammar = COMPONENTS.include?(extension) ? "component" : "tsx"
          %w[.ts .mts .cts].include?(extension) ? "typescript" : next_grammar
        end

        def prepare(project, _facts)
          @resolver = JS::Modules.new(project.root)
        end

        def module_of(file, _facts) = file

        def import_module(import, file) = @resolver.resolve(file, import[:module])

        def qualify(scope, name, parent, **) = parent ? "#{parent.qname}.#{name}" : "#{scope}##{name}"
      end
    end
  end
end
