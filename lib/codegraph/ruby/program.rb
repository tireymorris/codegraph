# frozen_string_literal: true

require "active_support/core_ext/enumerable"
require "active_support/core_ext/object/blank"
module Codegraph
  module Ruby
    # Whole-program view over per-file facts: qualified names, constant resolution (lexical scope, then
    # ancestors, then top level), ancestor chains (prepend/include/superclass, extend, concerns) and
    # method lookup in Ruby's resolution order.
    class Program
      Scope = Struct.new(:file, :id, :kind, :qname, :parent, :fact, keyword_init: true)
      Decl = Struct.new(:qname, :kind, :scopes, :superclass, :mixins, :consts, keyword_init: true)

      LOADED = %r{(\A|/)(app|lib|config|spec|test|exe|bin)/}

      # Rails defines these in a module below the ones the model includes, so an included method wins.
      ATTRIBUTE_MODULES = %i[column association].freeze

      attr_reader :facts, :decls, :methods, :consts

      def initialize(facts_by_file)
        @facts = facts_by_file
        @facts = facts_by_file.partition { |file, _| !standalone?(file) }.flatten(1).to_h
        @scopes = {}
        @decls = {}
        @consts = {}
        @methods = {}
        @ancestor_memo = {}
        @singleton_memo = {}
        build_scopes
        build_consts
        build_methods
        resolve_hierarchy
        @const_memo = {}
      end

      def scope(file, id) = @scopes[[file, id]]

      def class?(qname) = @decls[qname]&.kind == :class

      def declared?(qname) = (@lookup_decls || @decls).key?(qname) || @consts.key?(qname) || autoload_namespaces.include?(qname)

      def concern?(qname) = @decls[qname]&.mixins&.any? { it[:kind] == :extend && it[:qname] == "ActiveSupport::Concern" }

      def lexical_chain(file, scope_id)
        chain = []
        scope = scope(file, scope_id)
        while scope
          chain << scope.qname if %i[class module].include?(scope.kind)
          scope = scope.parent && scope(file, scope.parent)
        end
        chain.uniq
      end

      # => [qname, known?]
      def resolve_const(path, file, scope_id)
        return @const_memo[[path, file, scope_id]] ||= resolve_const_uncached(path, file, scope_id) if @const_memo

        resolve_const_uncached(path, file, scope_id)
      end

      def resolve_const_uncached(path, file, scope_id)
        return resolve_members(path.delete_prefix("::").split("::"), nil) if path.start_with?("::")

        first, *rest = path.split("::")
        chain = lexical_chain(file, scope_id)
        found = chain.lazy.map { "#{it}::#{first}" }.find { declared?(it) }
        found ||= chain.first && ancestor_const(chain.first, first)
        found ||= first if declared?(first)
        return [[first, *rest].join("::"), false] unless found

        resolve_members(rest, found)
      end

      def ancestors(qname)
        return @ancestor_memo[qname] if @ancestor_memo.key?(qname)
        return @ancestor_memo[qname] = [qname, *ancestors(qname[/\A[^@]+/])] if qname.include?("@")

        @ancestor_memo[qname] = [qname]
        decl = @decls[qname]
        return @ancestor_memo[qname] = [qname] unless decl

        mixins = decl.mixins.select { it[:qname] }
        superclass = decl.superclass ? superclass_ancestors(decl.superclass) : []
        prepends = mix_in(mixins.select { it[:kind] == :prepend }, [])
        includes = mix_in(mixins.select { it[:kind] == :include }, superclass)
        @ancestor_memo[qname] = (prepends + [qname] + includes + superclass).uniq
      end

      # Singleton-side lookup chain as [qname, side] pairs; side is :singleton or :instance (extended modules).
      def singleton_ancestors(qname)
        return @singleton_memo[qname] ||= [[qname, :singleton], *singleton_ancestors(qname[/\A[^@]+/])] if qname.include?("@")

        @singleton_memo[qname] ||= begin
          chain = []
          ancestors(qname).each do |ancestor|
            decl = @decls[ancestor]
            own_class = decl.nil? || decl.kind == :class || ancestor == qname
            chain << [ancestor, :singleton] if own_class || concern?(ancestor)
            if decl && own_class
              decl.mixins.select { it[:kind] == :extend && it[:qname] }.reverse_each do |mixin|
                ancestors(mixin[:qname]).each { chain << [it, :instance] }
              end
            end
            class_methods = "#{ancestor}::ClassMethods"
            ancestors(class_methods).each { chain << [it, :instance] } if @decls.key?(class_methods) && ancestor != qname
          end
          chain.uniq
        end
      end

      def lookup(qname, name, singleton:, after: nil)
        chain = singleton ? singleton_ancestors(qname) : ancestors(qname).map { [it, :instance] }
        chain = chain.drop(chain.index(after) + 1) if after && chain.index(after)
        generated = nil
        chain.each do |owner, side|
          return generated if generated && class?(owner)

          method = @methods.dig(owner, side, name)
          next unless method
          return method unless ATTRIBUTE_MODULES.include?(method[:generated_by]) && class?(owner)

          generated = method
        end
        generated
      end

      # `Current.user` reaches the instance method: CurrentAttributes forwards class calls to its instance.
      def lookup_on_class(qname, name)
        lookup(qname, name, singleton: true) ||
          (lookup(qname, name, singleton: false) if ancestors(qname).include?("ActiveSupport::CurrentAttributes"))
      end

      def add_method(owner, side, name, record)
        ((@methods[owner] ||= {})[side] ||= {})[name] ||= record
      end

      def method_id(owner, side, name) = "rb:#{owner}#{side == :singleton ? '.' : '#'}#{name}"

      def owner_of(file, scope_id)
        scope = scope(file, scope_id)
        scope = scope(file, scope.parent) while scope && %i[class module root].exclude?(scope.kind)
        qname = scope&.qname.to_s.empty? ? "Object" : scope.qname
        standalone?(file) && (qname == "Object" || !standalone_only?(qname)) ? "#{qname}@#{file}" : qname
      end

      # Scripts and migrations: a Rails app doesn't load them, so what they define or patch is theirs alone.
      def standalone?(file)
        @rails = @facts.key?("config/application.rb") if @rails.nil?
        @rails && file.present? && !file.start_with?("(") && (file.match?(%r{\A(script|scripts|db)/}) || !file.match?(LOADED))
      end

      def standalone_only?(qname) = @decls[qname].present? && @decls[qname].scopes.all? { standalone?(it.file) }

      private
      # Zeitwerk makes a module for every directory below an autoload root, declared in a file or not.
      def autoload_namespaces
        @autoload_namespaces ||= @facts.keys.filter_map { it[%r{\Aapp/[^/]+/(?:concerns/)?(.+)/[^/]+\.rb\z}, 1] }.uniq.flat_map do |directory|
          segments = directory.split("/").map(&:camelize)
          segments.each_index.map { segments.first(it + 1).join("::") }
        end.to_set
      end

      # Ruby skips a module the superclass already has, and inserts the rest right after the class.
      def mix_in(mixins, inherited)
        mixins.each_with_object([]) do |mixin, chain|
          position = 0
          ancestors(mixin[:qname]).each do |name|
            if (index = chain.index(name))
              position = index + 1
            elsif inherited.exclude?(name)
              chain.insert(position, name)
              position += 1
            end
          end
        end
      end

      # Devise controllers inherit from the app's ApplicationController (`Devise.parent_controller`).
      def superclass_ancestors(superclass)
        return ancestors(superclass) if @decls.key?(superclass) || !superclass.match?(/\ADevise::(\w+::)?\w+Controller\z/)

        [superclass, "DeviseController", *ancestors("ApplicationController")]
      end

      def build_scopes
        pending = []
        @facts.each do |file, facts|
          facts[:scopes].each do |fact|
            pending << [file, fact]
          end
        end
        3.times do
          @lookup_decls = @decls
          @decls = {}
          pending.each { |file, fact| assign_qname(file, fact) }
        end
        @lookup_decls = nil
        pending.each { |file, fact| register_decl(file, fact) }
      end

      def assign_qname(file, fact)
        parent = fact[:parent] && @scopes[[file, fact[:parent]]]
        parent_q = parent&.qname.to_s
        qname =
          case fact[:kind]
          when :root then ""
          when :class, :module then qualify(fact[:path], parent_q, file, fact[:parent])
          else parent_q
          end
        @scopes[[file, fact[:id]]] = Scope.new(file:, id: fact[:id], kind: fact[:kind], qname:, parent: fact[:parent], fact:)
        return unless %i[class module].include?(fact[:kind])

        @decls[qname] ||= Decl.new(qname:, kind: fact[:kind], scopes: [], superclass: nil, mixins: [], consts: [])
      end

      def qualify(path, parent_q, file, parent_id)
        return path.delete_prefix("::") if path.start_with?("::")
        return [parent_q, path].reject(&:empty?).join("::") unless path.include?("::")

        head, rest = path.split("::", 2)
        resolved, = resolve_const(head, file, parent_id) if @scopes.key?([file, parent_id])
        "#{resolved || head}::#{rest}"
      end

      def register_decl(file, fact)
        return unless %i[class module].include?(fact[:kind])

        scope = @scopes[[file, fact[:id]]]
        decl = @decls[scope.qname]
        decl.kind = :class if fact[:kind] == :class
        decl.scopes << scope
      end

      def build_consts
        @facts.each do |file, facts|
          facts[:consts].each do |fact|
            owner = @scopes[[file, fact[:scope]]].qname
            qname = [owner, fact[:name]].reject(&:empty?).join("::")
            qname = qualify(fact[:name], owner, file, fact[:scope]) if fact[:name].include?("::")
            @consts[qname] ||= fact.merge(file:, qname:)
          end
        end
      end

      def build_methods
        @facts.each do |file, facts|
          facts[:methods].each_with_index do |fact, index|
            next if fact[:let]

            owner = owner_of(file, fact[:scope])
            side = fact[:singleton] ? :singleton : :instance
            add_method(owner, side, fact[:name], fact.merge(file:, owner:, side:, index:))
          end
        end
      end

      def resolve_hierarchy
        @decls.each_value do |decl|
          decl.scopes.each do |scope|
            superclass = scope.fact[:superclass]
            decl.superclass = superclass_name(superclass, scope) if superclass && decl.superclass.nil?
          end
        end
        @facts.each do |file, facts|
          facts[:mixins].each do |mixin|
            owner = owner_of(file, mixin[:scope])
            decl = @decls[owner]
            next unless decl

            qname, = mixin[:const] ? resolve_const(mixin[:const][:path], file, mixin[:const][:scope]) : owner
            decl.mixins << mixin.merge(qname:, file:)
          end
        end
        @ancestor_memo.clear
      end

      def superclass_name(expr, scope)
        case expr
        in [:const, { path:, scope: ref_scope }]
          resolve_const(path, scope.file, ref_scope).first
        in [:call, [:const, { path: }], _] if path.end_with?("Migration")
          path
        else
          nil
        end
      end

      def ancestor_const(qname, name)
        ancestors(qname).drop(1).lazy.map { "#{it}::#{name}" }.find { declared?(it) }
      end

      def resolve_members(segments, base)
        known = true
        segments.each do |segment|
          candidate = base ? "#{base}::#{segment}" : segment
          unless declared?(candidate)
            inherited = base && ancestor_const(base, segment)
            known = false unless inherited
            candidate = inherited || candidate
          end
          base = candidate
        end
        [base, known]
      end
    end
  end
end
