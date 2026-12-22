# frozen_string_literal: true

module Codegraph
  module Source
    # How a language names things. `prefix` starts its node ids and `separator` joins a module to what it defines.
    class Language
      SELF_NAMES = %w[Self __MODULE__].freeze

      attr_reader :name, :prefix, :extensions, :separator

      def initialize(name, prefix:, extensions:, separator: ".", implicit_self: false, structural: false, nested_modules: false, extendable: false, constructors: [])
        @name = name
        @prefix = prefix
        @extensions = extensions
        @separator = separator
        @implicit_self = implicit_self
        @structural = structural
        @nested_modules = nested_modules
        @extendable = extendable
        @constructors = constructors
      end

      # Whether `save()` inside a class can mean `this.save()`.
      def implicit_self? = @implicit_self

      # Whether a type satisfies an interface just by having its methods.
      def structural? = @structural

      # Whether methods can be added to a type the project doesn't define.
      def extendable? = @extendable

      # Whether a module passes on the names it imports.
      def reexports? = false

      # The field a generated method such as `getPrice` reads.
      def accessor_field(_name) = nil

      # How the class behind a name that a library's base class provides ends, such as `Mapper` for FastEndpoints' `Map`.
      def provided_role(_name) = nil

      # Whether `store::Finder` can start from a module inside the current one.
      def nested_modules? = @nested_modules

      def constructor?(name, class_name) = @constructors.include?(name) || (@constructors.include?(:class_name) && name == class_name)

      def join(*parts) = parts.compact.reject(&:empty?).join(separator)

      def parser_for(_file) = nil

      def files(project) = project.with_extension(*extensions)

      def linker = Linker

      # A definition's name in the whole program.
      def qualify(scope, name, parent, member: false)
        if parent
          "#{parent.qname}#{member ? '#' : separator}#{name}"
        else
          join(scope, name)
        end
      end

      # Called once with every file's facts, before anything is resolved.
      def prepare(project, facts); end

      # The module a file's definitions belong to.
      def module_of(_file, facts) = facts[:module].to_s

      # Where an import's `module` leads: a module name, or nil when it's outside the project.
      def import_module(import, _file) = import[:module]

      # The files an import reads when it names files rather than modules.
      def import_files(_import, _file) = nil

      # Modules whose names are visible in a file without importing them, nearest first.
      def visible_modules(_file, module_name) = [module_name]

      # A name as written, with any language-specific start such as `crate::` spelled out.
      def expand(name, _module_name) = name

      # Where a definition only its own file can see is filed; nil when it's an ordinary one.
      def private_module(_raw, _file) = nil

      private
      def enclosing_modules(module_name)
        parts = module_name.split(separator)
        parts.size.downto(0).map { parts.first(it).join(separator) }
      end
    end
  end
end
