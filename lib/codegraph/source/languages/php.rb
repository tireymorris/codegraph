# frozen_string_literal: true

require_relative "../language"

module Codegraph
  module Source
    module Languages
      class Php < Language
        def initialize = super(:php, prefix: "php", extensions: %w[php], separator: "\\", nested_modules: true, constructors: %w[__construct])

        def expand(name, _module_name) = name.delete_prefix("\\")

        def visible_modules(_file, module_name) = [module_name, ""].uniq
      end
    end
  end
end
