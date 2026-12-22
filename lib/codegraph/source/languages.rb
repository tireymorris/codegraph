# frozen_string_literal: true

Dir[File.join(__dir__, "languages/*.rb")].each { require it }

module Codegraph
  module Source
    LANGUAGES = [
      Languages::Python.new,
      Languages::Go.new,
      Languages::Jvm.new(:java, prefix: "java", extensions: %w[java], constructors: [:class_name]),
      Languages::Jvm.new(:kotlin, prefix: "kt", extensions: %w[kt kts], constructors: %w[constructor]),
      Languages::Jvm.new(:scala, prefix: "scala", extensions: %w[scala sc], constructors: []),
      Languages::CSharp.new,
      Languages::Php.new,
      Languages::Rust.new,
      Languages::Global.new(:swift, prefix: "swift", extensions: %w[swift], implicit_self: true, extendable: true, constructors: %w[init]),
      Languages::Dart.new,
      Languages::Elixir.new,
      Languages::Lua.new,
      Languages::C.new,
      Languages::Cpp.new,
      Languages::Typescript.new
    ].freeze

    # `.h` belongs to whichever of C and C++ the project is written in.
    def self.files_by_language(project)
      found = LANGUAGES.to_h { [it.name, it.files(project)] }
      headers = project.with_extension("h")
      found[found[:cpp].size > found[:c].size ? :cpp : :c] += headers if found[:c].any? || found[:cpp].any?
      LANGUAGES.to_h { [it, found[it.name]] }.reject { |_, files| files.empty? }
    end
  end
end
