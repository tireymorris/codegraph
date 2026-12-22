# frozen_string_literal: true

require_relative "../language"

module Codegraph
  module Source
    module Languages
      class Go < Language
        def initialize = super(:go, prefix: "go", extensions: %w[go], structural: true)

        def prepare(project, _facts)
          roots = project.named("go.mod").filter_map do |file|
            path = project.read(file)[/^module\s+"?([^\s"]+)/, 1]
            [path, File.dirname(file) == "." ? "" : File.dirname(file)] if path
          end
          @roots = roots.sort_by { |path, _| -path.size }
        end

        def module_of(file, _facts) = directory(file)

        def import_module(import, _file)
          path, dir = @roots.find { |root, _| import[:module] == root || import[:module].start_with?("#{root}/") }
          [dir, import[:module].delete_prefix(path).delete_prefix("/")].reject(&:empty?).join("/") if path
        end

        private
        def directory(file) = File.dirname(file).then { it == "." ? "" : it }
      end
    end
  end
end
