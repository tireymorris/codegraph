# frozen_string_literal: true

require_relative "rails/plugin"
require_relative "js/plugin"
require_relative "source/plugin"
require_relative "source/compiler_index"

module Codegraph
  # Each plugin lists the files it reads, `index`es them, then may `link` what needs every other plugin's nodes.
  PLUGINS = [Rails::Plugin, JS::Plugin, Source::Plugin, Source::CompilerIndex].freeze
end
