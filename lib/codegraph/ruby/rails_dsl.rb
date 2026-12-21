# frozen_string_literal: true

require "active_support"
require "active_support/core_ext/string/inflections"
require "active_support/core_ext/object/blank"

module Codegraph
  module Ruby
    # Applies Rails/ActiveRecord/ActiveSupport class-body DSL: generates the methods those macros define
    # (associations, columns, scopes, enums, attrs, delegates, attachments) and records callback/association
    # edges. Generated methods go into the Program's method tables so ordinary lookup finds them.
    class RailsDsl
      ASSOCIATIONS = %w[belongs_to has_one has_many has_and_belongs_to_many].freeze
      CALLBACK_PATTERN = /\A(before|after|around|skip_before|skip_after|skip_around|prepend_before|prepend_after|append_before|append_after)_/
      CALLBACK_DSL = %w[validate validates validates_with validates_each rescue_from helper_method].freeze
      CONDITION_KEYS = %i[if unless with].freeze
      MODEL_ROOTS = %w[ActiveRecord::Base ApplicationRecord].freeze

      attr_reader :edges, :models, :tables

      def initialize(program, schema_tables:, schema_file:)
        @program = program
        @schema_tables = schema_tables
        @schema_file = schema_file
        @edges = []
        @models = {}
        @tables = {}
        @explicit_tables = {}
        @abstract = Set.new
        load_inflections
      end

      def apply
        dsl_by_owner.each { |owner, facts| facts.each { apply_fact(owner, it) } }
        apply_columns
        apply_structs
        self
      end

      def model?(qname) = @program.ancestors(qname).any? { MODEL_ROOTS.include?(it) }

      def table_for(qname) = @models[qname]

      private
      def load_inflections
        path = File.join(Dir.pwd, "config/initializers/inflections.rb")
        load path if File.exist?(path)
      rescue StandardError
        nil
      end

      def dsl_by_owner
        result = {}
        @program.facts.each do |file, facts|
          facts[:dsl].each do |fact|
            owner = @program.owner_of(file, fact[:scope])
            (result[owner] ||= []) << fact.merge(file:)
          end
        end
        result
      end

      def apply_fact(owner, fact)
        name = fact[:name]
        args = fact[:args]
        symbols = args.select { it.is_a?(Symbol) || it.is_a?(String) }.map(&:to_s)
        options = args.last.is_a?(Hash) ? args.last : {}
        case name
        when *ASSOCIATIONS then association(owner, fact, name, symbols.first, options)
        when "scope" then generate(owner, :singleton, symbols.first, fact, :scope, rtype: [:relation, owner]) if symbols.first
        when "enum" then enum(owner, fact, args)
        when "attr_accessor", "attr_reader", "attr_writer" then attrs(owner, fact, symbols, name, :instance)
        when "cattr_accessor", "mattr_accessor", "cattr_reader", "mattr_reader", "class_attribute", "thread_mattr_accessor"
          attrs(owner, fact, symbols, name.end_with?("reader") ? "attr_reader" : "attr_accessor", :singleton)
          attrs(owner, fact, symbols, "attr_accessor", :instance) unless options[:instance_accessor] == false || options[:instance_reader] == false
        when "attribute", "store_accessor", "attribute_method_suffix"
          attrs(owner, fact, symbols.drop(name == "store_accessor" ? 1 : 0), "attr_accessor", :instance)
        when "delegate" then delegate(owner, fact, symbols, options)
        when "def_delegators", "def_instance_delegators" then delegate(owner, fact, symbols.drop(1), { to: symbols.first&.to_sym })
        when "def_delegator" then delegate(owner, fact, [symbols[1]], { to: symbols.first&.to_sym })
        when "alias_method", "alias_attribute" then alias_method(owner, fact, symbols)
        when "define_method", "define_singleton_method"
          generate(owner, name == "define_method" && !fact[:sclass] ? :instance : :singleton, symbols.first, fact, :define_method) if symbols.first
        when "has_one_attached", "has_many_attached", "has_attached_file"
          symbols.first(1).each { attachment(owner, fact, it, name) }
        when "has_secure_token" then generate(owner, :instance, "regenerate_#{symbols.first || 'token'}", fact, :has_secure_token)
        when "has_secure_password"
          %w[authenticate password password=].each { generate(owner, :instance, it, fact, :has_secure_password) }
        when "accepts_nested_attributes_for"
          symbols.each { generate(owner, :instance, "#{it}_attributes=", fact, :nested_attributes) }
        when "private", "protected", "public" then symbols.each { set_visibility(owner, it, name.to_sym) }
        when "private_class_method" then nil
        when "table_name=", "self.table_name=" then @explicit_tables[owner] = symbols.first
        when "abstract_class=" then @abstract << owner if args.first == true
        end
        callbacks(owner, fact, symbols, options) if name.match?(CALLBACK_PATTERN) || CALLBACK_DSL.include?(name)
      end

      def association(owner, fact, macro, name, options)
        return unless name

        target = association_target(owner, fact, macro, name, options)
        plural = %w[has_many has_and_belongs_to_many].include?(macro)
        rtype = target && (plural ? [:relation, target] : [:instance, target])
        @edges << [owner, target, :association, fact, { macro:, name:, through: options[:through]&.to_s }.compact] if target
        generate(owner, :instance, name, fact, :association, rtype:, target_class: target)
        generate(owner, :instance, "#{name}=", fact, :association)
        if plural
          singular = name.singularize
          generate(owner, :instance, "#{singular}_ids", fact, :association)
          generate(owner, :instance, "#{singular}_ids=", fact, :association)
        else
          %w[build_ create_ reload_ reset_].each { generate(owner, :instance, "#{it}#{name}", fact, :association, rtype:) }
          generate(owner, :instance, "create_#{name}!", fact, :association, rtype:)
        end
      end

      def association_target(_owner, fact, macro, name, options)
        return polymorphic_host(name) if options[:polymorphic]

        class_name = options[:class_name]
        class_name = class_name[:const][:path] if class_name.is_a?(Hash) && class_name[:const]
        class_name = nil unless class_name.is_a?(String)
        class_name ||= macro.start_with?("has_many", "has_and") ? name.singularize.camelize : name.camelize
        qname, known = @program.resolve_const(class_name, fact[:file], fact[:scope])
        known ? qname : nil
      end

      # `belongs_to :changeable, polymorphic: true` is typed as the one class or concern declaring `has_many …, as: :changeable`.
      def polymorphic_host(name)
        @polymorphic_hosts ||= dsl_by_owner.each_with_object(Hash.new { |hash, key| hash[key] = Set.new }) do |(owner, facts), hosts|
          facts.each do |fact|
            as = ASSOCIATIONS.include?(fact[:name]) && fact[:args].last.is_a?(Hash) && fact[:args].last[:as]
            hosts[as.to_s] << owner if as.is_a?(Symbol) || as.is_a?(String)
          end
        end
        hosts = @polymorphic_hosts[name.to_s]
        hosts.first if hosts.one?
      end

      def enum(owner, fact, args)
        values, options =
          if args.first.is_a?(Symbol)
            [{ args.first => args[1] }, if args[2].is_a?(Hash)
                                          args[2]
                                        else
                                          (args[1].is_a?(Hash) ? args[1] : {})
                                        end]
          else
            hash = args.first.is_a?(Hash) ? args.first : {}
            [hash.reject { |key, _| key.to_s.start_with?("_") }, hash]
          end
        values.each do |attribute, mapping|
          next if attribute.to_s.start_with?("_")

          generate(owner, :singleton, attribute.to_s.pluralize, fact, :enum)
          keys = mapping.is_a?(Hash) ? mapping.keys : Array(mapping)
          keys.each do |value|
            method = enum_method_name(attribute, value, options)
            generate(owner, :instance, "#{method}?", fact, :enum)
            generate(owner, :instance, "#{method}!", fact, :enum)
            generate(owner, :singleton, method, fact, :enum, rtype: [:relation, owner]) unless options[:scopes] == false || options[:_scopes] == false
            generate(owner, :singleton, "not_#{method}", fact, :enum, rtype: [:relation, owner]) unless options[:scopes] == false
          end
        end
      end

      def enum_method_name(attribute, value, options)
        prefix = options[:prefix] || options[:_prefix]
        suffix = options[:suffix] || options[:_suffix]
        prefix = if prefix == true
                   "#{attribute}_"
                 else
                   (prefix ? "#{prefix}_" : "")
                 end
        suffix = if suffix == true
                   "_#{attribute}"
                 else
                   (suffix ? "_#{suffix}" : "")
                 end
        "#{prefix}#{value}#{suffix}"
      end

      def attrs(owner, fact, names, kind, side)
        names.each do |name|
          generate(owner, side, name, fact, :attr) unless kind == "attr_writer"
          generate(owner, side, "#{name}=", fact, :attr) unless kind == "attr_reader"
        end
      end

      def delegate(owner, fact, names, options)
        to = options[:to]
        return unless to

        prefix = if options[:prefix] == true
                   "#{to}_"
                 else
                   (options[:prefix] ? "#{options[:prefix]}_" : "")
                 end
        names.each do |name|
          generate(owner, :instance, "#{prefix}#{name}", fact, :delegate, delegate_to: to.to_s, delegate_method: name)
        end
      end

      def alias_method(owner, fact, symbols)
        new_name, old_name = symbols
        return unless new_name && old_name

        side = fact[:sclass] ? :singleton : :instance
        generate(owner, side, new_name, fact, :alias, alias_of: old_name)
      end

      def attachment(owner, fact, name, macro)
        names = [name, "#{name}="]
        names += ["#{name}?", "#{name}_file_name", "#{name}_content_type", "#{name}_url"] if macro == "has_attached_file"
        names += ["#{name}_attachment", "#{name}_blob"] if macro == "has_one_attached"
        names.each { generate(owner, :instance, it, fact, :attachment) }
      end

      def callbacks(owner, fact, symbols, options)
        targets = fact[:name] == "helper_method" ? symbols : symbols.grep(/\A[a-z_][a-zA-Z0-9_]*[?!]?\z/)
        targets = [] if %w[validates validates_with].include?(fact[:name])
        CONDITION_KEYS.each do |key|
          Array(options[key]).each { targets << it.to_s if it.is_a?(Symbol) }
        end
        validators = fact[:name] == "validates" ? options.keys.map { "#{it.to_s.camelize}Validator" } : []
        validators.select { @program.class?(it) }.each { @edges << [owner, it, :references, fact, { via: "validates" }] }
        targets.uniq.each do |target|
          @edges << [owner, [:method, target], :callback, fact, { macro: fact[:name] }]
        end
      end

      def set_visibility(owner, name, visibility)
        method = @program.methods.dig(owner, :instance, name)
        method[:visibility] = visibility if method
      end

      def apply_columns
        @program.decls.each_key do |qname|
          next unless concrete_model?(qname)

          table = @models[qname] || table_name_from_ancestors(qname)
          @models[qname] = table
          columns = @schema_tables[table]
          next unless columns

          @tables[table] = qname unless @tables.key?(table) && @program.ancestors(qname).include?(@tables[table])
          columns.columns.each do |column|
            record = { file: @schema_file, line: column.line, generated_by: :column, column: "#{table}.#{column.name}" }
            %W[#{column.name} #{column.name}= #{column.name}?].each do |name|
              @program.add_method(qname, :instance, name, record.merge(name:, owner: qname, side: :instance, visibility: :public))
            end
          end
        end
      end

      def concrete_model?(qname) = @program.class?(qname) && model?(qname) && MODEL_ROOTS.exclude?(qname) && @abstract.exclude?(qname)

      def table_name_from_ancestors(qname)
        chain = @program.ancestors(qname).select { concrete_model?(it) }
        explicit = chain.find { @explicit_tables[it] }
        return @explicit_tables[explicit] if explicit

        base = chain.last || qname
        guess = base.gsub("::", "").underscore.pluralize
        @schema_tables.key?(guess) ? guess : base.demodulize.underscore.pluralize
      end

      def apply_structs
        @program.decls.each_value do |decl|
          decl.scopes.each do |scope|
            Array(scope.fact[:struct_members]).each do |member|
              fact = { file: scope.file, line: scope.fact[:line], scope: scope.id }
              generate(decl.qname, :instance, member, fact, :struct)
              generate(decl.qname, :instance, "#{member}=", fact, :struct)
            end
          end
        end
      end

      def generate(owner, side, name, fact, generated_by, **extra)
        @program.add_method(owner, side, name, {
                              name:, owner:, side:, file: fact[:file], line: fact[:line], end_line: fact[:end_line], generated_by:,
                              visibility: :public, **extra
                            })
      end
    end
  end
end
