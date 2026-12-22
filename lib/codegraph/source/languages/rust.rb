# frozen_string_literal: true

require_relative "../language"

module Codegraph
  module Source
    module Languages
      class Rust < Language
        def initialize = super(:rust, prefix: "rs", extensions: %w[rs], separator: "::", nested_modules: true)

        def reexports? = true

        def prepare(project, facts)
          crates = project.named("Cargo.toml").filter_map do |file|
            name = project.read(file)[/^\[package\].*?^name\s*=\s*"([^"]+)"/m, 1]
            [File.dirname(file) == "." ? "" : "#{File.dirname(file)}/", name.tr("-", "_")] if name
          end
          @crates = crates.sort_by { |dir, _| -dir.size }
          @names = @crates.to_set(&:last)
          @modules = facts.keys.to_h { [it, path_of(it)] }
          @known = @modules.values.to_set
        end

        def module_of(file, _facts) = @modules[file]

        def import_module(import, file)
          path = expand(import[:module], import[:scope] || @modules[file])
          return path if @names.include?(path.split(separator).first)

          relative = join(@modules[file], path)
          return relative if @known.include?(relative) || @known.any? { it.start_with?("#{relative}::") }

          nil
        end

        def expand(name, module_name)
          head, *rest = name.split(separator)
          case head
          when "crate" then join(module_name.split(separator).first, *rest)
          when "self" then join(module_name, *rest)
          when "super" then expand(join("self", *rest), module_name.split(separator)[0...-1].join(separator))
          else name
          end
        end

        private
        def path_of(file)
          dir, crate = @crates.find { |root, _| file.start_with?(root) }
          path = file.delete_prefix(dir.to_s).delete_suffix(".rs").delete_prefix("src/")
          parts = path.split("/")
          parts.pop if %w[mod lib main].include?(parts.last)
          join(crate.to_s, *parts)
        end
      end
    end
  end
end
