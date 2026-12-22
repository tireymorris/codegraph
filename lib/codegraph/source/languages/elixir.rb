# frozen_string_literal: true

require_relative "../language"

module Codegraph
  module Source
    module Languages
      class Elixir < Language
        def initialize = super(:elixir, prefix: "ex", extensions: %w[ex exs], implicit_self: true)

        def module_of(_file, _facts) = ""
      end
    end
  end
end
