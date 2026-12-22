# frozen_string_literal: true

require_relative "../language"

module Codegraph
  module Source
    module Languages
      # Swift and Dart: a type's name is enough to find it, whichever file declares it.
      class Global < Language
        def module_of(_file, _facts) = ""

        def import_module(import, _file) = (import[:star] ? nil : "")
      end

      class Dart < Global
        def initialize = super(:dart, prefix: "dart", extensions: %w[dart], implicit_self: true, constructors: [:class_name])

        def prepare(project, facts)
          @files = facts.keys.to_set
          @packages = project.named("pubspec.yaml").to_h { |file| [project.read(file)[/^name:\s*(\S+)/, 1], File.dirname(file) == "." ? "" : "#{File.dirname(file)}/"] }
        end

        def import_module(_import, _file) = ""

        def import_files(import, file)
          uri = import[:module].to_s
          path =
            if uri.start_with?("package:")
              package, rest = uri.delete_prefix("package:").split("/", 2)
              "#{@packages[package]}lib/#{rest}" if @packages.key?(package)
            elsif !uri.include?(":") then File.join("/", File.dirname(file), uri).then { File.expand_path(it) }.delete_prefix("/")
            end
          [path].select { @files.include?(it) }
        end
      end

      class C < Global
        HEADERS = %w[h hpp hh hxx].freeze

        def initialize(name = :c, prefix: "c", extensions: %w[c], **) = super

        def prepare(_project, facts)
          @by_name = facts.keys.group_by { File.basename(it) }
          @several_programs = facts.each_value.count { |data| data[:defs].any? { main?(it) } } > 1
        end

        def import_module(import, _file) = (import[:module] if import[:namespace])

        # The included file that sits nearest to the one including it.
        def import_files(import, file)
          return if import[:namespace]

          path = import[:module]
          found = (@by_name[File.basename(path)] || []).select { it == path || it.end_with?("/#{path}") || it.end_with?("/#{path.delete_prefix('../')}") }
          [found.max_by { |candidate| shared(candidate, file) }].compact
        end

        def visible_modules(file, module_name) = ["@#{file}", *enclosing_modules(module_name)]

        def private_module(raw, file) = ("@#{file}" if raw[:kind] == "function" && (raw[:visibility] == "private" || (@several_programs && main?(raw))))

        private
        def main?(raw) = raw[:kind] == "function" && raw[:name] == "main"

        def shared(left, right) = left.split("/").zip(right.split("/")).take_while { |a, b| a == b }.size
      end

      class Cpp < C
        def initialize = super(:cpp, prefix: "cpp", extensions: %w[cc cpp cxx hpp hh hxx ipp], separator: "::", implicit_self: true, nested_modules: true, constructors: [:class_name])
      end
    end
  end
end
