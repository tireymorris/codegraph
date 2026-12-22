# frozen_string_literal: true

require_relative "entity"
require_relative "generics"

module Codegraph
  module Source
    # Every file of one language as a program: names, inheritance and the types of expressions.
    class Program
      include Generics

      # Types that stand for what they hold when a member isn't their own.
      WRAPPERS = %w[
        c_array Promise Task ValueTask Future CompletableFuture Deferred Awaitable Coroutine Mono Lazy Provider ObjectProvider Supplier Optional Option
        Result Arc Rc Box Mutex RwLock RefCell Cell Ref MutexGuard Pin Cow Weak unique_ptr shared_ptr weak_ptr optional ActionResult
        ResponseEntity Awaited Partial Required Readonly Pick Omit NonNullable Mocked MockedObject Mapped Annotated Type type Class ClassVar Final State StateFlow MutableState Observable Signal WritableSignal Data Produced
      ].freeze
      SAME_COLLECTION = %w[
        stream filter sorted limit skip distinct iter into_iter iter_mut values reversed slice where Where orderBy order_by OrderBy take Take toList
        ToList ToListAsync collect clone cloned as_ref as_mut copy toSet toArray AsNoTracking Include sort sortBy concat lock read write await
        borrow borrow_mut to_owned asSequence takeIf takeUnless all exclude select_related prefetch_related
      ].freeze
      NOT_AN_ELEMENT = %w[
        len length size count contains includes isEmpty is_empty isPresent is_some is_none is_ok is_err indexOf containsKey keySet keys map flatMap
        fold reduce join toString hashCode equals Count Any Contains Select has push append extend insert remove clear add put set exists
        pluck sum values_list delete update
      ].freeze
      # Calls that hand back their first argument.
      PASS_THROUGH = %w[verify spy requireNonNull checkNotNull move Some Ok Arc::new Rc::new Box::new Mutex::new RwLock::new].freeze
      # Methods that hand back the object they're called on, when it doesn't define them itself.
      SAME_OBJECT = %w[Received DidNotReceive ConfigureAwait apply also takeIf takeUnless copy unwrap expect unwrap_or_default clone cloned to_owned as_ref as_mut borrow borrow_mut lock].freeze
      # Calls given a class that return several of it: `items.OfType<Order>()`.
      MANY_OF = %w[OfType Cast Set getBeansOfType].freeze
      ANYTHING = /\A(?:[A-Z]|object|Object|Any)\z/
      MAX_DEPTH = 24

      attr_reader :language, :facts, :entities, :modules

      def initialize(language, project, facts)
        @language = language
        @facts = facts
        @entities = {}
        @modules = Hash.new { |hash, name| hash[name] = {} }
        @module_of = {}
        @scopes = {}
        @imports = {}
        @stars = {}
        @by_def = {}
        @depth = 0
        language.prepare(project, facts)
        @module_of.update(facts.to_h { |file, data| [file, language.module_of(file, data).to_s] })
        facts.each { |file, data| declare(file, data) }
        attach_detached_methods
        @module_prefixes = nil # Lua's methods make modules of their own.
        index_imports
        index_locals
        entities.each_value { it.bases = resolve_bases(it) if it.type? }
        attach_implementations
        index_extensions
      end

      def module_of(file) = @module_of[file]

      def entity_at(file, index) = index && @by_def[[file, index]]

      # Entity ids are names within the program; the node id adds the language prefix.
      def [](qname) = @entities[qname]

      def types = entities.each_value.select(&:type?)

      def callables = entities.each_value.select(&:callable?)

      def extension?(name) = @extensions.key?(name)

      def files_defining(mod, member = nil)
        found = member && module_member(mod, member)
        return [found.entity.file] if found&.entity
        return files_of(found.ref) if found&.kind == :module
        return [] if member && !language.reexports?

        files_of(mod)
      end

      def local?(name, file, owner) = !local_value(name, file, owner, nil).nil?

      # A field or method of the enclosing class that code names without `this`.
      def own_member(name, file, owner)
        return unless language.implicit_self? && (type = enclosing_type(file, owner))

        found = member(type, name)
        as_value(found) if found && !found.type?
      end

      # Lombok writes the getter an interface asks for, so only its field is in the source.
      def implemented(entity, found)
        return found unless found && found.container&.kind == :interface && (field = language.accessor_field(found.name))

        written = member(entity, field)
        written&.kind == :field && written.file.end_with?(".java") ? written : found
      end

      # The class, then its bases, nearest first.
      def lineage(entity)
        @lineage ||= {}
        @lineage[entity.id] ||= begin
          found = [entity]
          index = 0
          while (current = found[index])
            current.bases.each { found << it if it.is_a?(Entity) && !found.include?(it) }
            index += 1
          end
          found
        end
      end

      # Names of bases outside the project, anywhere up the hierarchy.
      def external_bases(entity) = lineage(entity).flat_map { |type| type.bases.grep(String) }.uniq

      def descends_from?(entity, *names) = external_bases(entity).any? { |base| names.any? { base == it || base.end_with?(".#{it}", "::#{it}", "\\#{it}") } }

      def member(entity, name, above: false)
        lineage(entity).drop(above ? 1 : 0).each { |type| return type.members[name] if type.members.key?(name) }
        nil
      end

      def method_named(entity, name, above: false)
        lineage(entity).drop(above ? 1 : 0).each { |type| return type.methods[name] if type.methods.key?(name) }
        nil
      end

      def enclosing_type(file, owner)
        while owner
          entity = entity_at(file, owner)
          return entity if entity&.type?

          raw = facts[file][:defs][owner]
          return type_named(Array(raw[:extends]).first, file)&.entity if raw[:receiver]
          return entity.container if entity&.container&.type?

          owner = facts[file][:defs][owner][:parent]
        end
      end

      # The module or namespace code belongs to, which can change within a file.
      def scope_of(file, owner) = (owner && (@scopes[[file, owner]] || entity_at(file, owner)&.scope)) || module_of(file)

      # What a bare name means where it's written.
      def lookup(name, file, owner = nil)
        return if name.nil?

        name = language.expand(name, scope_of(file, owner))
        head, *rest = name.split(language.separator)
        return if head.nil?

        found = rest.reduce(lookup_head(head, file, owner)) { |value, part| value && inside(value, part) }
        return found if found && !(rest.any? && found.kind == :external && known?(name))

        absolute(name)
      end

      # Whether a chain starts from a name nothing in the project defines, such as a library's class.
      def undefined?(expr, file, owner, line)
        expr = expr[1] while %w[dot call item try].include?(expr&.first)
        return false unless expr&.first == "id"
        return false if local?(expr[1], file, owner) || imports(file).key?(expr[1].split(language.separator).first)
        return false if (type = enclosing_type(file, owner)) && expr[1].match?(/\A[a-z_]/) && external_bases(type).any?

        callable_named(expr[1], file, owner, line).nil?
      end

      def known?(name) = @entities.key?(name) || @modules.key?(name)

      def type_named(name, file, owner = nil)
        [owner, nil].uniq.each do |from|
          value = lookup(name, file, from)
          return value if [:class, :external].include?(value&.kind)
        end
        nil
      end

      # The value a type annotation describes.
      def typed(type, file, owner = nil)
        return if type.nil? || @depth > MAX_DEPTH

        guarded do
          name, *args = Array(type)
          next Value.new(:record, args.to_h { |key, held| [key, -> { typed(held, file, owner) }] }) if name == "{}"
          next settle(lookup(args.first, file, owner)) if name == "typeof"

          unfilled = generic(name, file, owner)
          next unfilled if unfilled

          found = type_named(name, file, owner)
          target = found&.entity&.fetch(:alias)
          next aliased(found.entity, target) if target && target != name

          computed(Value.new(:instance, found ? found.ref : name, args.map { typed(it, file, owner) }, true))
        end
      end

      def evaluate(expr, file, owner, line = nil)
        return if expr.nil? || @depth > MAX_DEPTH

        known = (@evaluated ||= {}.compare_by_identity)[expr] ||= {}
        return known[[owner, line]] if known.key?([owner, line])

        known[[owner, line]] = nil
        known[[owner, line]] = guarded { evaluate_node(expr, file, owner, line) }
      end

      # The value of `receiver.name`, whatever the receiver is.
      def inside(value, name)
        case value.kind
        when :module then module_member(value.ref, name)
        when :external then Value.new(:external, language.join(value.ref, name))
        when :class then class_member(value, name)
        when :instance then instance_member(value, name)
        when :record then value.ref[name]&.call
        when :generic then bounded(value)&.then { inside(it, name) }
        when :super then as_value(member(value.entity, name, above: true))
        end
      end

      def returned(value, name = nil)
        case value&.kind
        when :class then Value.new(:instance, value.ref, value.args || [], value.sure)
        when :function then filled(return_value(value.entity), value.bound)
        when :collection then name && element_call(value, name)
        when :external then value.args && Value.new(:instance, "Produced", value.args)
        when :same then value.args.first
        when :constant
          return property_value(value.entity) if name && name != value.entity.name

          value.entity.container&.type? && value.entity.fetch(:static) ? Value.new(:instance, value.entity.container, [], true) : nil
        end
      end

      def element(value)
        value = bounded(value)
        return if value.nil?

        inner = unwrap(value)
        return inner if inner.entity && !inner.equal?(value)

        value = inner
        return value.args.compact.last if value.entity.nil? && value.args&.any?
        return unless value.entity

        generic = value.args&.compact&.last || held_by(value)&.args&.compact&.last
        generic || lineage(value.entity).filter_map { |type| Array(type.fetch(:bases)).filter_map { |base| Array(base)[1] && typed(Array(base)[1], type.file) }.first }.first
      end

      def unwrap(value)
        value = value.args.compact.first while value.kind == :instance && value.entity.nil? && WRAPPERS.include?(short(value.ref)) && value.args&.compact&.any?
        value
      end

      def short(name) = name.to_s.split(/[.\\]|::/).last.to_s

      def imports(file) = @imports[file]

      def name_of(expr)
        case expr&.first
        when "id" then expr[1]
        when "self" then "self"
        when "dot" then [name_of(expr[1]), expr[2]].compact.join(".")
        when "call" then name_of(expr[1])
        when "new", "type" then Array(expr[1]).first
        end
      end

      private
      # `type Orders []Order` keeps its own methods and still holds what the other type holds.
      def aliased(entity, target)
        meaning = typed(target, entity.file)
        return meaning if meaning && entity.members.empty?

        Value.new(:instance, entity, meaning&.args || [], true)
      end

      def guarded
        @depth += 1
        yield
      ensure
        @depth -= 1
      end

      def declare(file, data)
        data[:defs].each_with_index do |raw, index|
          scope = (raw[:parent] && @scopes[[file, raw[:parent]]]) || module_of(file)
          next @scopes[[file, index]] = language.join(scope, raw[:name]).tap { @modules[it] } if raw[:kind] == "module"

          parent = raw[:parent] && @by_def[[file, raw[:parent]]]
          @scopes[[file, index]] = parent ? parent.scope : scope
          @by_def[[file, index]] = define(raw, scope, parent, file) unless raw[:of]
        end
      end

      def define(raw, scope, parent, file)
        kind = raw[:kind].to_sym
        hidden = parent.nil? && language.private_module(raw, file)
        qname = hidden ? "#{raw[:name]}#{hidden}" : qualified_name(raw, kind, scope, parent)
        entity = @entities[qname]
        if entity && clash?(entity, kind)
          return entity if kind == :constant

          suffix = kind == :field ? "@field" : "()"
          qname += suffix
          entity = @entities[qname]
        end
        entity ||= @entities[qname] = Entity.new(id: "#{language.prefix}:#{qname}", kind:, name: raw[:name], qname:, language:, container: parent)
        entity.scope ||= scope
        entity.defs << [file, raw]
        siblings = parent ? parent.members : @modules[hidden || scope]
        siblings[raw[:name]] ||= entity
        siblings["#{raw[:name]}#{suffix}"] ||= entity unless siblings[raw[:name]].equal?(entity)
        parent.methods[raw[:name]] ||= entity if parent && entity.callable?
        entity
      end

      # `store` the field and `store()` the method are different things.
      def clash?(entity, kind)
        shape = lambda { |each|
          if Entity::TYPES.include?(each)
            :type
          else
            (%i[method function].include?(each) ? :callable : :value)
          end
        }
        shape[entity.kind] != shape[kind]
      end

      def qualified_name(raw, kind, scope, parent) = language.qualify(scope, raw[:name], parent, member: %i[method field].include?(kind))

      # Methods written outside their type: Go receivers, C++ definitions, Rust impls, extensions.
      def attach_detached_methods
        facts.each do |file, data|
          data[:defs].each_with_index do |raw, index|
            next unless raw[:of]

            owner = detached_owner(raw, file, index)
            parent = raw[:parent] && @by_def[[file, raw[:parent]]]
            @by_def[[file, index]] =
              if owner then define(raw, owner.scope, owner, file)
              else
                define(raw.merge(kind: "function", extends: (raw[:of] if language.extendable?)), language.join(@scopes[[file, index]], Array(raw[:of]).first), parent, file)
              end
          end
        end
      end

      def detached_owner(raw, file, index)
        found = lookup(Array(raw[:of]).first, file, index)
        found.entity if found&.entity&.type?
      end

      # `impl Finder for Store` and `extension Store: Finder` add bases away from the type itself.
      def attach_implementations
        facts.each do |file, data|
          Array(data[:meta][:impls]).each do |target, trait, line, owner|
            type = type_named(target, file, owner)&.entity or next
            base = type_named(trait, file, owner)&.ref || trait
            type.bases |= [base] unless base.equal?(type)
            (type.raw[:base_lines] ||= {})[base.is_a?(Entity) ? base.id : base] = [file, line]
          end
        end
      end

      def index_extensions
        @extensions = {}
        entities.each_value do |entity|
          if entity.callable? && entity.fetch(:extends) then (@extensions[entity.name] ||= []) << entity
          elsif entity.type? && entity.fetch(:extends) then entity.members.each { |name, member| (@extensions[name] ||= []) << member }
          end
        end
      end

      def index_imports
        facts.each_key { imports_ready(it) }
      end

      def imported_names(file)
        stars = []
        names = facts[file][:imports].each_with_object({}) do |import, index|
          import[:scope] = scope_of(file, import[:owner])
          target = language.import_module(import, file)
          if import[:star]
            stars << target if target
          else
            local = import[:name] || short(import[:module].tr("/", "."))
            index[local] = [import, target]
          end
        end
        @stars[file] = stars
        names
      end

      def index_locals
        @locals = {}
        facts.each { |file, data| data[:vars].each { ((@locals[[file, it[:owner]]] ||= {})[it[:name]] ||= []) << it } }
      end

      def resolve_bases(entity) = types_named_in(entity, :bases)

      def types_named_in(entity, part)
        entity.defs.flat_map { |file, raw| Array(raw[part]).map { |base| [file, base] } }.filter_map do |file, base|
          name = Array(base).first
          found = type_named(name, file, entity.defs.first[1][:parent])
          found = nil if found&.entity.equal?(entity)
          found ? found.ref : name
        end.uniq
      end

      def lookup_head(name, file, owner)
        body = owner && entity_at(file, owner)
        return as_value(body.members[name]) if body&.type? && body.members.key?(name)

        type = enclosing_type(file, owner)
        return Value.new(:class, type, [], true) if type && Language::SELF_NAMES.include?(name)
        return Value.new(:module, module_of(file), nil, true) if name == facts[file][:meta][:table]

        while type
          return Value.new(:class, type, [], true) if type.name == name && type.type?

          nested = lineage_ready? ? member(type, name) : type.members[name]
          return as_value(nested) if nested&.type?

          type = type.container
        end
        scope = owner && entity_at(file, owner)
        while scope
          return as_value(scope.members[name]) if !scope.type? && scope.members.key?(name)

          scope = scope.container
        end
        if (import, target = imports_ready(file)[name])
          return imported(import, target)
        end

        visible = language.visible_modules(file, scope_of(file, owner))
        visible.each { |mod| return as_value(@modules[mod][name]) if @modules.key?(mod) && @modules[mod].key?(name) }
        @stars[file].each { |mod| found = module_member(mod, name) and return found }
        return unless language.nested_modules?

        nested = visible.map { language.join(it, name) }.find { module_prefix?(it) }
        Value.new(:module, nested, nil, true) if nested
      end

      def lineage_ready? = !@locals.nil?

      def imports_ready(file)
        @imports[file] ||= imported_names(file)
      end

      def imported(import, target)
        if import[:whole] && target
          found = passed_on(target, "default") || module_member(target, "default")
          return found if found && found.kind != :external
        end
        unless import[:member]
          return Value.new(:external, import[:module]) unless target

          entity = @entities[target]
          return as_value(entity) if entity && !@modules.key?(target)

          return module?(target) ? Value.new(:module, target, nil, true) : Value.new(:external, import[:module])
        end
        found = target && module_member(target, import[:member])
        return Value.new(:module, target, nil, true) if found.nil? && target && import[:member] == "default" && module?(target)

        found || Value.new(:external, language.join(import[:module], import[:member]))
      end

      def absolute(name)
        entity = @entities[name]
        @absolute_hit = entity ? as_value(entity) : (Value.new(:module, name, nil, true) if @modules.key?(name))
      end

      def module?(name) = @modules.key?(name) || files_of(name).any? || module_prefix?(name)

      def module_prefix?(name)
        @module_prefixes ||= @modules.keys.each_with_object(Set.new) do |mod, set|
          parts = mod.split(language.separator)
          parts.size.times { |size| set << parts.first(size + 1).join(language.separator) }
        end
        @module_prefixes.include?(name)
      end

      def find_member(mod, name, seen)
        entity = @modules[mod][name] if @modules.key?(mod)
        return as_value(entity) if entity
        return as_value(member(@entities[mod], name)) if @entities[mod]&.type? && lineage_ready?
        return as_value(@entities[mod].members[name]) if @entities[mod]&.type?

        nested = language.join(mod, name)
        passed_on(mod, name) || (reexported(mod, name, seen + [mod]) if language.reexports?) || (Value.new(:module, nested, nil, true) if @modules.key?(nested) || module_prefix?(nested))
      end

      def passed_on(mod, name)
        @passing_on ||= facts.select { |_, data| data[:meta][:exports] }.keys.group_by { module_of(it) }
        @passing_on.fetch(mod, []).each do |file|
          expr = facts[file][:meta][:exports][name.to_sym]
          found = expr && guarded { @depth < MAX_DEPTH && definition(expr, file) }
          return found if found
        end
        nil
      end

      def definition(expr, file)
        return lookup(expr[1], file) if expr[0] == "id"

        receiver = expr[0] == "dot" && evaluate(expr[1], file, nil)
        receiver && inside(receiver, expr[2])
      end

      # A name a module only passes on from another.
      def reexported(mod, name, seen)
        files_of(mod).each do |file|
          import, target = imports_ready(file)[name]
          if import
            return target && import[:member] ? module_member(target, import[:member], seen) || Value.new(:external, language.join(import[:module], import[:member])) : imported(import, target)
          end

          @stars[file].each { |star| found = module_member(star, name, seen) and return found }
        end
        nil
      end

      def files_of(mod)
        @files_of ||= @module_of.group_by(&:last).transform_values { |pairs| pairs.map(&:first) }
        @files_of.fetch(mod, [])
      end
      public :files_of

      def as_value(entity)
        return if entity.nil?
        return Value.new(:class, entity, [], true) if entity.type?
        return Value.new(:function, entity, [], true) if entity.callable?

        Value.new(:constant, entity, [], true)
      end

      def evaluate_node(expr, file, owner, line)
        case expr.first
        when "id" then identifier(expr[1], file, owner, line)
        when "self" then enclosing_type(file, owner)&.then { Value.new(:instance, it, [], true) }
        when "super" then enclosing_type(file, owner)&.then { Value.new(:super, it, [], true) }
        when "dot" then settle(member_of(expr, file, owner, line))
        when "call" then required(expr, file) || call_value(expr, file, owner, line)
        when "new" then made(typed(expr[1], file, owner), expr[2], nil, file, owner, line)
        when "type" then typed(expr[1], file, owner)
        when "item" then element(evaluate(expr[1], file, owner, line))
        when "try" then evaluate(expr[1], file, owner, line)&.then { it.kind == :instance ? unwrap(it) : it }
        when "map" then Value.new(:record, expr[1].filter_map { |key, held| [key[1], -> { evaluate(held, file, owner, line) }] if key&.first == "str" }.to_h)
        when "list" then (typed(expr[2], file, owner) if Array(expr[2]).size > 1) || Value.new(:instance, "list", [evaluate(expr[1].compact.first, file, owner, line)], false)
        when "str" then Value.new(:instance, "str", [], true)
        end
      end

      # `require("./pay").charge()` uses a module without giving it a name.
      def required(expr, file)
        return unless expr[1] == %w[id require] && expr[2]&.first&.first == "str"

        import, target = imports(file)["require@#{expr[2].first[1]}"]
        import && imported(import, target)
      end

      def call_value(expr, file, owner, line)
        fn = expr[1]
        return if fn.nil?

        callee = callee_of(expr, file, owner, line)
        found = overload_value(callee, expr[3]) if callee&.kind == :function
        found ||= callee && returned(callee, fn[0] == "dot" ? fn[2] : (fn[1] if fn[0] == "id" && language.accessor_field(fn[1])))
        given = fn[0] == "id" ? fn[2] : (fn[3] if fn[0] == "dot")
        found = made(found, expr[2], given, file, owner, line) if callee&.kind == :class
        names = callee&.kind == :function && parameters_of(callee.entity)
        found = filled(found, inferred(names, callee.entity.fetch(:params), expr[2] || [], given, file, owner, line)) if names && found
        return found if found && found.kind != :generic && !(found.kind == :instance && found.entity.nil? && ANYTHING.match?(short(found.ref)))

        asked_for(expr, file, owner) || passed_through(expr, file, owner, line)
      end

      # Of several functions sharing a name, the one that takes every argument the call names.
      def overload_value(callee, named)
        return if named.blank? || callee.entity.defs.one?

        fitting = callee.entity.defs.select { |_, raw| (named.keys.map(&:to_s) - Array(raw[:params]).pluck(:name)).empty? }
        file, raw = fitting.first
        typed(raw[:type], file, index_of(file, raw)) if fitting.one? && raw[:type]
      end

      # `app(Orders::class)` and `GetRequiredService<Orders>()` return the class they name.
      def asked_for(expr, file, owner)
        fn = expr[1]
        return unless %w[id dot].include?(fn[0])

        name, types = fn[0] == "id" ? fn[1..] : fn[2..]
        # Kotlin makes an object without `new`, so `Callbacks<Service>()` is a Callbacks.
        return Value.new(:instance, name, types.map { typed(it, file, owner) }) if types && language.name == :kotlin && name.match?(/\A[A-Z]/)

        type = types&.one? ? types.first : class_argument(expr[2]&.first)
        made = type && typed(type, file, owner)
        made && MANY_OF.include?(name) ? Value.new(:instance, "list", [made]) : made
      end

      def class_argument(expr)
        expr = expr[1] if expr&.first == "dot" && %w[java self].include?(expr[2])
        case expr&.first
        when "type" then expr[1]
        when "id" then expr[1] if expr[1].match?(/\A[A-Z]\w*[a-z]/)
        end
      end

      def passed_through(expr, file, owner, line)
        fn = expr[1]
        return unless %w[id dot].include?(fn[0])

        name = fn[0] == "id" ? fn[1].delete_prefix("std::") : fn[2]
        evaluate(expr[2]&.first, file, owner, line) if PASS_THROUGH.include?(name)
      end

      public

      def module_member(mod, name, seen = [])
        return if seen.include?(mod)
        return find_member(mod, name, seen) unless seen.empty? && lineage_ready?

        @found_members ||= {}
        @found_members.fetch([mod, name]) { @found_members[[mod, name]] = find_member(mod, name, seen) }
      end

      # The callee or attribute of a dotted expression, before a field is read or a function called.
      def member_of(expr, file, owner, line)
        receiver = evaluate(expr[1], file, owner, line)
        receiver && inside(receiver, expr[2])
      end

      # What a call's function expression names: a :function, a :class, an :external or nil.
      def callee_of(expr, file, owner, line)
        fn = expr[1]
        case fn&.first
        when "id" then callable_named(fn[1], file, owner, line)
        when "dot"
          receiver = bounded(evaluate(fn[1], file, owner, line))
          return lone_extension(fn[2], file) if receiver.nil?

          method = receiver.entity&.type? && implemented(receiver.entity, method_named(receiver.entity, fn[2], above: receiver.kind == :super))
          return as_value(method).tap { it.bound = bound_on(receiver, method.container) } if method

          found = inside(receiver, fn[2]) || extension_below(receiver, fn[2])
          return closest_extension(found, fn[2], file, owner) if found
          return Value.new(:same, nil, [receiver]) if receiver.kind == :instance && receiver.entity && SAME_OBJECT.include?(fn[2])
          return Value.new(:same, nil, [Value.new(:instance, receiver.entity, [], false)]) if receiver.kind == :class && receiver.entity&.type?

          receiver = held_by(receiver) || receiver
          collection = receiver.kind == :instance && receiver.entity.nil? && receiver.args&.any?
          collection ? Value.new(:collection, receiver.ref, receiver.args) : nil
        when "super"
          type = enclosing_type(file, owner)
          type && language_constructor(type, above: true)
        when "call", "item", "fn" then settle_callable(evaluate(fn, file, owner, line))
        when "self" then enclosing_type(file, owner)&.then { Value.new(:class, it, [], true) }
        end
      end

      CONTAINER = /(Map|Set|Array|List|Dictionary|Collection|Deque|Queue|Dict|Vec|dict|list|set|deque)\z/

      # `class Modules extends Map<string, Module>` holds what a plain Map would.
      def held_by(value)
        return unless value.kind == :instance && value.entity&.type?

        lineage(value.entity).each do |type|
          name, *given = Array(type.fetch(:bases)).find { it.is_a?(Array) && it.size > 1 && it[0].to_s.match?(CONTAINER) }
          return Value.new(:instance, name, given.map { typed(it, type.file) }, true) if name
        end
        nil
      end

      def constructor_of(entity) = lineage(entity).each { |type| type.members.each_value { return it if it.callable? && language.constructor?(it.name, type.name) } } && nil

      private
      def language_constructor(type, above: false)
        lineage(type).drop(above ? 1 : 0).each { |base| base.members.each_value { return as_value(it) if it.callable? && language.constructor?(it.name, base.name) } }
        nil
      end

      def settle_callable(value) = (value if %i[function class external].include?(value&.kind))

      def callable_named(name, file, owner, line)
        local = local_value(name, file, owner, line, hoisted: false)
        return local if local && local != :unknown && local.kind != :instance
        return if local

        types = surrounding_types(file, owner)
        types.each do |type|
          found = method_named(type, name)
          return as_value(implemented(type, found)) if found
        end
        lookup(name, file, owner) || types.lazy.filter_map { generated_accessor(it, name) }.first
      end

      def identifier(name, file, owner, line)
        local = local_value(name, file, owner, line)
        return if local == :unknown
        return local if local

        surrounding_types(file, owner).each do |type|
          found = member(type, name)
          return settle(as_value(found)) if found && !found.type? && !language.constructor?(name, type.name)
        end
        settle(lookup(name, file, owner)) || provided(name, file, owner)
      end

      # What a library's base class offers under a name, when its type is one the project passed in.
      def provided(name, file, owner)
        return unless (role = language.provided_role(name)) && (type = enclosing_type(file, owner))

        given = Array(type.fetch(:bases)).grep(Array).flat_map { |_, *args| args.filter_map { typed(it, type.file) } }
        given.find { |value| value.entity && external_bases(value.entity).any? { short(it).end_with?(role) } }
      end

      # The types whose members code can name on their own, nearest first. An extension written inside a class sees both.
      def surrounding_types(file, owner)
        return [] unless language.implicit_self?

        [enclosing_type(file, owner), entity_at(file, owner)&.container].uniq.flat_map do |type|
          types = []
          while type
            types.push(type, *promised_types(type))
            type = type.container
          end
          types
        end
      end

      def promised_types(type)
        @promised_types ||= {}
        @promised_types[type.id] ||= type.type? ? types_named_in(type, :promised).grep(Entity) : []
      end

      # Reading a constant, field or property gives its value; anything else is itself.
      def settle(value)
        entity = value&.entity
        return Value.new(:instance, "Produced", value.args) if value&.kind == :external && value.args
        return value if entity.nil? || value.kind == :instance || value.kind == :class
        return filled(property_value(entity), value.bound) if entity.callable? && entity.fetch(:property)

        entity.callable? ? value : filled(property_value(entity), value.bound)
      end

      def property_value(entity)
        @property_values ||= {}
        return @property_values[entity.id] if @property_values.key?(entity.id)

        @property_values[entity.id] = nil
        @property_values[entity.id] = entity.callable? ? return_value(entity) : declared_value(entity)
      end

      def declared_value(entity)
        found = nil
        entity.defs.each do |file, raw|
          index = raw[:from] || raw[:parent]
          found ||= raw[:type] ? typed(raw[:type], file, raw[:parent]) : evaluate(raw[:value], file, index, raw[:line])
        end
        found
      end

      # :unknown when the name is a local whose type can't be told, so that it hides outer names.
      def local_value(name, file, owner, line, hoisted: true)
        while owner
          raw = facts[file][:defs][owner]
          break if raw.nil?

          found = @locals.dig([file, owner], name)
          before = found&.select { line.nil? || it[:line] <= line }
          # `let total = total()` calls the outer one.
          before = before&.reject { it[:line] == line && called_by_name(it[:value]) == name } unless hoisted
          variable = before&.last
          param = raw[:params]&.find { it[:name] == name }
          variable ||= found&.first if hoisted && !param
          return variable_value(variable, file, owner) || :unknown if variable
          return (raw[:of] || raw[:parent] ? detached_self(file, owner) : nil) || :unknown if raw[:self] == name
          return (param[:type] ? typed(param[:type], file, owner) : evaluate(param[:value], file, owner, raw[:line])) || :unknown if param

          owner = raw[:parent]
          break if owner && Entity::TYPES.include?(facts[file][:defs][owner][:kind].to_sym)
        end
        found = @locals.dig([file, nil], name)
        variable = found&.last
        variable && (variable_value(variable, file, nil) || :unknown)
      end

      def called_by_name(expr)
        expr = expr[1] while %w[try item].include?(expr&.first)
        expr[1][1] if expr&.first == "call" && expr[1]&.first == "id"
      end

      def detached_self(file, owner)
        type = entity_at(file, owner)&.container
        type&.type? ? Value.new(:instance, type, [], true) : nil
      end

      def variable_value(variable, file, owner)
        @variables ||= {}.compare_by_identity
        return @variables[variable] if @variables.key?(variable)

        @variables[variable] = nil
        # `{ one = new Item() }` tells what `one` is when the object doesn't.
        @variables[variable] = compute_variable(variable, file, owner) || evaluate(variable[:fallback], file, owner, variable[:line])
      end

      def compute_variable(variable, file, owner)
        return typed(variable[:type], file, owner) if variable[:type]

        if variable[:each]
          over = evaluate(variable[:each], file, owner, variable[:line])
          return over && !(variable[:indexed] && variable[:part]&.zero?) ? each_part(over, variable) : nil
        end
        # `x = x.next()` reads the x before it.
        if variable[:part]
          parts = result_types(variable[:value], file, owner, variable[:line])
          return parts[variable[:part]] if parts
        end
        value = evaluate(variable[:value], file, owner, variable[:line] - 1) || evaluate(variable[:value], file, owner, variable[:line])
        return entered(value) if variable[:entered]
        return value unless variable[:part]

        value&.args&.[](variable[:part]) if value&.entity.nil?
      end

      def entered(value)
        return value unless value&.entity

        enter = member(value.entity, "__enter__") || member(value.entity, "__aenter__")
        enter ? return_value(enter) || value : value
      end

      def each_part(over, variable)
        return element(over) if variable[:part].nil? || variable[:indexed]

        over = unwrap(over)
        over.args&.[](variable[:part]) if over.entity.nil? && over.args&.size.to_i > 1
      end

      def result_types(expr, file, owner, line)
        return unless expr&.first == "call"

        callee = callee_of(expr, file, owner, line)&.entity
        types = callee&.fetch(:types) or return
        types.map { typed(it, callee.file, callee.raw[:parent]) }
      end

      def return_value(entity)
        @returns ||= {}
        return @returns[entity.id] if @returns.key?(entity.id)

        @returns[entity.id] = nil
        @returns[entity.id] = compute_return(entity)
      end

      def compute_return(entity)
        return Value.new(:instance, entity.container, [], true) if entity.container&.type? && language.constructor?(entity.name, entity.container.name)

        entity.defs.each do |file, raw|
          type = raw[:type] || raw[:types]&.first
          return self_type?(type) ? Value.new(:instance, entity.container, [], true) : typed(type, file, index_of(file, raw)) if type

          Array(raw[:returns]).each do |expr|
            value = evaluate(expr, file, index_of(file, raw), raw[:end])
            return value.dup.tap { it.sure = false } if value
          end
        end
        nil
      end

      def self_type?(type) = %w[Self self static this $this].include?(Array(type).first)

      def index_of(file, raw)
        @def_index ||= {}.compare_by_identity
        (@def_index[facts[file]] ||= facts[file][:defs].each_with_index.to_h.compare_by_identity)[raw] || facts[file][:defs].index { it.equal?(raw) }
      end

      def class_member(value, name)
        return unless value.entity
        return Value.new(:instance, value.entity, [], true) if name == "prototype"

        found = member(value.entity, name)
        found = found ? as_value(implemented(value.entity, found)) : generated_accessor(value.entity, name)
        return found if found

        beneath = @entities[language.join(value.entity.qname, name)] || @entities["#{value.entity.qname}##{name}"]
        return as_value(beneath) if beneath

        outside = external_bases(value.entity).first
        Value.new(:external, language.join(outside, name), [Value.new(:instance, value.entity, [], false)]) if outside
      end

      def instance_member(value, name)
        unless value.entity
          found = extension(value, name) and return found
          value = unwrap(value)
        end
        return inside(value, name) if value.kind == :record
        return extension(value, name) unless value.entity

        found = implemented(value.entity, member(value.entity, name))
        return as_value(found).tap { it.bound = bound_on(value, found.container) } if found

        generated_accessor(value.entity, name) || extension(value, name)
      end

      def generated_accessor(entity, name)
        field = language.accessor_field(name)
        found = field && member(entity, field)
        as_value(found) if found&.kind == :field
      end

      def extension(value, name)
        return unless @extensions&.key?(name)

        names = value.entity ? lineage(value.entity).map(&:name) + external_bases(value.entity) : [short(value.ref)]
        # An `ImmutableList` is also a `List` and a `Collection`.
        collection = names.first[/(List|Set)\z/] if value.entity.nil?
        names += [collection, "Collection", "Iterable"] if collection
        as_value(@extensions[name].find { extended(it).intersect?(names) } || @extensions[name].find { |method| extended(method).any? { ANYTHING.match?(it) } })
      end

      # Projects kept side by side can extend the same type under the same name: the one the file imports wins.
      def closest_extension(found, name, file, owner)
        return found unless found.entity && @extensions&.fetch(name, nil)&.include?(found.entity)

        rivals = @extensions[name].select { extended(it).intersect?(extended(found.entity)) }
        return found if rivals.one?

        import, target = imports_ready(file)[name]
        named = import && imported(import, target)
        return named if named&.entity && rivals.include?(named.entity)

        visible = @stars[file].to_a + language.visible_modules(file, scope_of(file, owner))
        rivals = rivals.select { visible.include?(module_of(it.file)) }.presence || rivals
        rivals.include?(found.entity) ? found : as_value(rivals.first)
      end

      # `if (request is Fillable) request.toItem()`: the extension is on a subtype the code has checked for.
      def extension_below(value, name)
        return unless value.entity&.type? && @extensions&.key?(name)

        below = @extensions[name].select { |method| (type = type_named(Array(method.fetch(:extends)).first, method.file)&.entity) && lineage(type).include?(value.entity) }
        as_value(below.first) if below.one?
      end

      # One name can extend several types: `fun String.asText()` beside `fun Int.asText()`.
      def extended(method)
        types = method.defs.filter_map { |_, raw| raw[:extends] }
        types << method.container.fetch(:extends) if types.empty?
        types.map { short(Array(it).first) }
      end

      # An extension's name says enough when nothing else in the project shares it.
      # Projects kept side by side often each have their own, so the nearest one wins.
      def lone_extension(name, file)
        found = @extensions&.fetch(name, nil)
        @callable_names ||= callables.map(&:name).tally
        return unless found && @callable_names[name] == found.size

        here = file.split("/")
        nearness = found.group_by { |method| method.file.split("/").zip(here).take_while { |a, b| a == b }.size }
        nearest = nearness.max_by(&:first).last
        as_value(nearest.first) if nearest.one? && (found.one? || nearness.keys.max.positive?)
      end

      def element_call(value, name)
        return if NOT_AN_ELEMENT.include?(name)
        return Value.new(:instance, value.ref, value.args, false) if SAME_COLLECTION.include?(name)

        value.args.compact.last&.dup&.tap { it.sure = false }
      end
    end
  end
end
