# frozen_string_literal: true

require_relative "../language"

module Codegraph
  module Source
    module Languages
      class Lua < Language
        def initialize = super(:lua, prefix: "lua", extensions: %w[lua])

        def prepare(_project, facts)
          @modules = facts.keys.to_h { [it, it.sub(%r{\A(?:.*/)?(?:lua|src|lib)/}, "").delete_suffix(".lua").delete_suffix("/init").tr("/", ".")] }
          @known = @modules.values.to_set
        end

        # `function Shop:pay()` makes `Shop` a module within the file's own.
        def nested_modules? = true

        def module_of(file, _facts) = @modules[file]

        def import_module(import, _file)
          name = import[:module].tr("/", ".")
          return name if @known.include?(name)

          @known.select { it.end_with?(".#{name}") || name.end_with?(".#{it}") }.max_by(&:size)
        end
      end
    end
  end
end
