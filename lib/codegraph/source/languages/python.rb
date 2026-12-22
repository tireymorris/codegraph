# frozen_string_literal: true

require_relative "../language"

module Codegraph
  module Source
    module Languages
      class Python < Language
        PROJECT_FILES = %w[pyproject.toml setup.py setup.cfg manage.py requirements.txt Pipfile].freeze

        def initialize = super(:python, prefix: "py", extensions: %w[py pyi], constructors: %w[__init__])

        def reexports? = true

        def prepare(project, facts)
          roots = project.named(*PROJECT_FILES).map { File.dirname(it) }.uniq.reject { it != "." && project.file?("#{it}/__init__.py") }.map { it == "." ? "" : "#{it}/" }
          roots += facts.keys.filter_map { it[%r{\A(?:.*/)?src/}] }.uniq
          @roots = roots.sort_by { -it.size }
          @modules = facts.keys.to_h { [it, dotted(it)] }
          clashes = @modules.group_by(&:last).select { |_, files| files.size > 1 }
          clashes.each_value { |files| files.map(&:first).each { @modules[it] = whole_path(it) } }
          @known = @modules.values.to_set
          @by_suffix = @modules.values.group_by { it.split(".").last }
          @files = @modules.invert
        end

        def module_of(file, _facts) = @modules[file]

        def import_module(import, file)
          name = import[:module]
          return relative(name, file) if name.start_with?(".")

          name = import[:loads] if import[:loads] && !import[:member] && !known?(name)
          resolve(name, file)
        end

        private
        def dotted(file)
          root = @roots.find { file.start_with?(it) }.to_s
          whole_path(file.delete_prefix(root))
        end

        def whole_path(file) = file.sub(/\.pyi?\z/, "").delete_suffix("/__init__").tr("/", ".")

        def resolve(name, file)
          return name if known?(name)

          sibling = [File.dirname(file).tr("/", "."), name].join(".")
          found = [sibling, *candidates(name)].find { known?(it) || @known.include?(it) }
          found || (name if package?(name))
        end

        # `polar.kit` written in a project whose root we took to be one level up or down.
        def candidates(name) = (@by_suffix[name.split(".").last] || []).select { it.end_with?(".#{name}") }.sort_by(&:size).first(1)

        def known?(name) = @known.include?(name)

        def package?(name)
          (@packages ||= @known.flat_map do |mod|
            parts = mod.split(".")
            (1..parts.size).map { parts.first(it).join(".") }
          end.to_set).include?(name)
        end

        def relative(name, file)
          dots = name[/\A\.+/].size
          base = @modules[file].split(".")
          base = base[0...-1] unless file.end_with?("__init__.py")
          base = base[0, [base.size - (dots - 1), 0].max]
          [*base, *name.delete_prefix("." * dots).split(".")].join(".")
        end
      end
    end
  end
end
