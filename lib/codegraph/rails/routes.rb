# frozen_string_literal: true

require "prism"
require "active_support/core_ext/string/inflections"

module Codegraph
  module Rails
    # Static port of ActionDispatch::Routing::Mapper: evaluates config/routes.rb with Prism instead of booting the app.
    class Routes
      DEFAULT = Object.new.freeze
      POISON = Object.new.freeze
      Opaque = Struct.new(:source)
      Callable = Struct.new(:source)

      VALID_ON_OPTIONS = %i[new collection member].freeze
      RESOURCE_OPTIONS = %i[as controller path only except param concerns].freeze
      CANONICAL_ACTIONS = %w[index create new show update destroy].freeze
      URL_OPTIONS = %i[protocol subdomain domain host port].freeze
      OPTIONAL_FORMAT_REGEX = /(?:\(\.:format\)+|\.:format|\/)\Z/
      HTTP_VERBS = %i[get post put patch delete].freeze

      def initialize(root:)
        @root = root
      end

      def routes
        @routes ||= begin
          load_inflections
          @mapper = Mapper.new(self)
          evaluate_file("config/routes.rb")
          @mapper.routes
        end
      end

      def evaluate_file(relative_path)
        path = File.join(@root, relative_path)
        return unless File.exist?(path)

        source = File.read(path)
        Evaluator.new(@mapper, relative_path).run(Prism.parse(source).value)
      end

      def draw_path(name) = File.join("config/routes", "#{name}.rb")

      def devise_modules(resource)
        model_file = File.join(@root, "app/models", "#{resource.to_s.singularize}.rb")
        return [[], []] unless File.exist?(model_file)

        visitor = DeviseModules.new.tap { it.visit(Prism.parse(File.read(model_file)).value) }
        [visitor.modules, visitor.providers]
      end

      private
      def load_inflections
        path = File.join(@root, "config/initializers/inflections.rb")
        load(path) if File.exist?(path)
      end

      class DeviseModules < Prism::Visitor
        attr_reader :modules, :providers

        def initialize
          @modules = []
          @providers = []
          super
        end

        def visit_call_node(node)
          node.arguments&.arguments&.each { collect(it) } if node.receiver.nil? && node.name == :devise
          super
        end

        private
        def collect(arg)
          case arg
          when Prism::SymbolNode then @modules << arg.unescaped.to_sym
          when Prism::KeywordHashNode
            providers = arg.elements.find { it.key.is_a?(Prism::SymbolNode) && it.key.unescaped == "omniauth_providers" }
            @providers.concat(providers.value.elements.map { it.unescaped.to_sym }) if providers&.value.is_a?(Prism::ArrayNode)
          end
        end
      end

      class Scope
        include Enumerable

        OPTIONS = %i[path shallow_path as shallow_prefix module controller action path_names constraints
                     shallow blocks defaults via format options to].freeze
        RESOURCE_SCOPES = %i[resource resources].freeze
        RESOURCE_METHOD_SCOPES = %i[collection member new].freeze

        attr_reader :parent, :scope_level, :frame

        def initialize(hash, parent = nil, scope_level = nil)
          @parent = parent
          @frame = parent ? parent.frame.merge(hash) : hash
          @scope_level = scope_level
        end

        def nested? = scope_level == :nested

        def resources? = scope_level == :resources

        def resource_method_scope? = RESOURCE_METHOD_SCOPES.include?(scope_level)

        def resource_scope? = RESOURCE_SCOPES.include?(scope_level)

        def action_name(name_prefix, prefix, collection_name, member_name)
          case scope_level
          when :nested then [name_prefix, prefix]
          when :collection then [prefix, name_prefix, collection_name]
          when :new then [prefix, :new, name_prefix, member_name]
          when :member then [prefix, name_prefix, member_name]
          when :root then [name_prefix, collection_name, prefix]
          else [name_prefix, member_name, prefix]
          end
        end

        def new(hash) = self.class.new(hash, self, scope_level)

        def new_level(level) = self.class.new(frame, self, level)

        delegate :[], to: :frame

        def each
          node = self
          while node
            yield node
            node = node.parent
          end
        end
      end

      class Resource
        attr_reader :controller, :path, :param

        def self.default_actions = %i[index create new show update destroy edit]

        def initialize(entities, shallow, only: nil, except: nil, **options)
          @name = entities.to_s
          @path = (options[:path] || @name).to_s
          @controller = (options[:controller] || @name).to_s
          @as = options[:as]
          @param = (options[:param] || :id).to_sym
          @shallow = shallow
          @only = only
          @except = except
        end

        def actions
          return available_actions - Array(@except).map(&:to_sym) if @except

          available_actions
        end

        def available_actions = @only ? Array(@only).map(&:to_sym) : self.class.default_actions

        def name = @as || @name

        def plural = name.to_s

        def singular = name.to_s.singularize

        def member_name = singular

        def collection_name = singular == plural ? "#{plural}_index" : plural

        def resource_scope = controller

        def collection_scope = path

        def member_scope = "#{path}/:#{param}"

        def new_scope(new_path) = "#{path}/#{new_path}"

        def nested_param = :"#{singular}_#{param}"

        def nested_scope = "#{path}/:#{nested_param}"

        def shallow? = @shallow

        def singleton? = false
      end

      class SingletonResource < Resource
        def self.default_actions = %i[show create update destroy new edit]

        def initialize(entities, shallow, **options)
          super
          @plural = entities.to_s.pluralize
          @controller = (options[:controller] || @plural).to_s
        end

        attr_reader :plural

        def singular = name.to_s

        def member_name = singular

        def collection_name = singular

        def member_scope = path

        def nested_scope = path

        def singleton? = true
      end

      class Mapper
        attr_reader :routes

        def initialize(loader)
          @loader = loader
          @scope = Scope.new({ path_names: { new: "new", edit: "edit" } })
          @concerns = {}
          @names = {}
          @routes = []
          @lines = []
        end

        def at(file, line)
          @lines.push([file, line])
          yield
        ensure
          @lines.pop
        end

        def call_dsl(name, args, opts, block)
          case name
          when *HTTP_VERBS then match(*args, **opts, via: name, &block)
          when :match then match(*args, **opts, &block)
          when :root then root(*args, **opts)
          when :scope then scope(*args, **opts, &block)
          when :namespace then namespace(*args, **opts, &block)
          when :controller then controller(args.first, &block)
          when :constraints then constraints(args.first || opts, &block)
          when :defaults then defaults(args.first || opts, &block)
          when :resources then resources(*args, **opts, &block)
          when :resource then resource(*args, **opts, &block)
          when :collection, :member, :new, :nested then send(name, &block)
          when :shallow then shallow(&block)
          when :concern then @concerns[args.first] = block
          when :concerns then concerns(*args, **opts)
          when :draw then @loader.evaluate_file(@loader.draw_path(args.first))
          when :mount then mount(*args, **opts)
          when :resources_path_names then @scope[:path_names].merge!(args.first || opts)
          when :devise_for then devise_for(*args, **opts)
          when :use_doorkeeper then Doorkeeper.new(self, opts).draw
          when :devise_scope, :as, :authenticate, :authenticated, :unauthenticated then block&.call
          when :direct, :resolve then nil
          end
        end

        def match(*path_or_actions, as: DEFAULT, via: nil, to: nil, controller: nil, action: nil, on: nil,
                  defaults: nil, format: nil, path: nil, **mapping)
          if path_or_actions.none? && mapping.any?
            hash_path, hash_to = mapping.find { |key, _| key.is_a?(String) }
            return unless hash_path

            mapping.delete(hash_path)
            path_or_actions.push(hash_path)
            case hash_to
            when Symbol then action ||= hash_to
            when String then hash_to.include?("#") ? (to ||= hash_to) : (controller ||= hash_to)
            else to ||= hash_to
            end
          end

          path_or_actions.flatten.each do |path_or_action|
            options = { as:, via:, to:, controller:, action:, on:, format:, path: }
            if defaults
              defaults(defaults) { map_match(path_or_action, **options) }
            else
              map_match(path_or_action, **options)
            end
          end
        end

        def root(path = nil, **options)
          options[:to] = path if path.is_a?(String)
          if @scope.resources?
            with_scope_level(:root) { path_scope(parent_resource.path) { match_root_route(options) } }
          else
            match_root_route(options)
          end
        end

        def scope(*args, only: nil, except: nil, **options)
          scope = {}
          options[:path] = args.flatten.join("/") if args.any?
          options[:constraints] ||= {}

          unless nested_scope?
            options[:shallow_path] ||= options[:path] if options.key?(:path)
            options[:shallow_prefix] ||= options[:as] if options.key?(:as)
          end

          block = nil
          unless options[:constraints].is_a?(Hash)
            block = options[:constraints]
            options[:constraints] = {}
          end

          scope[:action_options] = { only:, except: } if only || except

          Scope::OPTIONS.each do |option|
            value =
              case option
              when :blocks then block
              when :options then options
              else options.delete(option) { POISON }
              end
            scope[option] = send(:"merge_#{option}_scope", @scope[option], value) unless value.equal?(POISON)
          end

          @scope = @scope.new(scope)
          yield if block_given?
        ensure
          @scope = @scope.parent
        end

        def controller(controller)
          @scope = @scope.new(controller:)
          yield if block_given?
        ensure
          @scope = @scope.parent
        end

        def namespace(name, as: DEFAULT, path: DEFAULT, shallow_path: DEFAULT, shallow_prefix: DEFAULT, **options, &)
          return nested { namespace(name, as:, path:, shallow_path:, shallow_prefix:, **options, &) } if resource_scope?

          name = name.to_s
          options[:module] ||= name
          as = name if as.equal?(DEFAULT)
          path = name if path.equal?(DEFAULT)
          shallow_path = path if shallow_path.equal?(DEFAULT)
          shallow_prefix = as if shallow_prefix.equal?(DEFAULT)

          path_scope(path) { scope(**options, as:, shallow_path:, shallow_prefix:, &) }
        end

        def constraints(constraints = {}, &)
          scope(constraints:, &)
        end

        def defaults(defaults = {})
          @scope = @scope.new(defaults: (@scope[:defaults] || {}).merge(defaults.is_a?(Hash) ? defaults : {}))
          yield if block_given?
        ensure
          @scope = @scope.parent
        end

        def resource(*resources, concerns: nil, **options, &)
          return if common_behavior_applied?(:resource, resources, concerns:, **options, &)

          with_scope_level(:resource) do
            options = apply_action_options(:resource, options)
            resource_scope(SingletonResource.new(resources.pop, @scope[:shallow], **options)) do
              yield if block_given?
              concerns(*concerns) if concerns
              new { match(:new, via: :get) } if parent_resource.actions.include?(:new)
              set_member_mappings_for_resource
              collection { match(:create, via: :post) } if parent_resource.actions.include?(:create)
            end
          end
        end

        def resources(*resources, concerns: nil, **options, &)
          return if common_behavior_applied?(:resources, resources, concerns:, **options, &)

          with_scope_level(:resources) do
            options = apply_action_options(:resources, options)
            resource_scope(Resource.new(resources.pop, @scope[:shallow], **options)) do
              yield if block_given?
              concerns(*concerns) if concerns
              collection do
                match(:index, via: :get) if parent_resource.actions.include?(:index)
                match(:create, via: :post) if parent_resource.actions.include?(:create)
              end
              new { match(:new, via: :get) } if parent_resource.actions.include?(:new)
              set_member_mappings_for_resource
            end
          end
        end

        def collection(&)
          return unless resource_scope?

          with_scope_level(:collection) { path_scope(parent_resource.collection_scope, &) }
        end

        def member(&)
          return unless resource_scope?

          with_scope_level(:member) do
            if shallow?
              shallow_scope { path_scope(parent_resource.member_scope, &) }
            else
              path_scope(parent_resource.member_scope, &)
            end
          end
        end

        def new(&)
          return unless resource_scope?

          with_scope_level(:new) { path_scope(parent_resource.new_scope(action_path(:new)), &) }
        end

        def nested(&)
          return unless resource_scope?

          with_scope_level(:nested) do
            if shallow? && shallow_nesting_depth >= 1
              shallow_scope { path_scope(parent_resource.nested_scope) { scope(**nested_options, &) } }
            else
              path_scope(parent_resource.nested_scope) { scope(**nested_options, &) }
            end
          end
        end

        def shallow
          @scope = @scope.new(shallow: true)
          yield if block_given?
        ensure
          @scope = @scope.parent
        end

        def concerns(*names, **)
          names.flatten.each { @concerns[it]&.call }
        end

        def mount(app = nil, as: DEFAULT, **options)
          path_key = options.keys.find { !it.is_a?(Symbol) }
          app, path = path_key ? [path_key, options[path_key]] : [app, options[:at]]
          return unless path.is_a?(String)

          as = mount_name(app) if as.equal?(DEFAULT)
          @mounting = app_source(app)
          match(path, to: Callable.new(@mounting), as:, via: :all, format: false)
        ensure
          @mounting = nil
        end

        def scope_module = @scope[:module].presence

        def devise_for(*resources, **options)
          resources.each { DeviseRoutes.new(self, @loader, it, options).draw }
        end

        def devise_exclusive_scope(path:, as:, module:)
          @scope = @scope.new(path: Mapper.normalize_path("#{@scope[:path]}/#{path}"), as:, module:)
          yield
        ensure
          @scope = @scope.parent
        end

        def without_path
          @scope = @scope.new(path: nil)
          yield
        ensure
          @scope = @scope.parent
        end

        def shallow? = !parent_resource.singleton? && @scope[:shallow]

        def self.normalize_path(path)
          path = "/#{path}".squeeze("/")
          path = path.delete_suffix("/") unless path == "/"
          path = path.gsub(/\/(\(+)\/?/, '\1/')
          path = path.sub(/^(\(+)\//, '/\1') if /^(\(+[^)]+\))(\(+\/:[^)]+\))*$/.match?(path)
          path
        end

        def self.normalize_name(name) = normalize_path(name)[1..].tr("/", "_")

        private
        def app_source(app) = app.respond_to?(:source) ? app.source : app.to_s

        def mount_name(app)
          source = app_source(app)
          return unless source.match?(/\A[A-Z][\w:]*\z/)

          source.delete_suffix("::Engine").underscore.tr("/", "_")
        end

        def merge_path_scope(parent, child) = Mapper.normalize_path("#{parent}/#{child}")

        def merge_shallow_path_scope(parent, child) = Mapper.normalize_path("#{parent}/#{child}")

        def merge_as_scope(parent, child) = parent ? "#{parent}_#{child}" : child

        def merge_shallow_prefix_scope(parent, child) = parent ? "#{parent}_#{child}" : child

        def merge_module_scope(parent, child) = parent ? "#{parent}/#{child}" : child

        def merge_controller_scope(_parent, child) = child

        def merge_action_scope(_parent, child) = child

        def merge_via_scope(_parent, child) = child

        def merge_format_scope(_parent, child) = child

        def merge_to_scope(_parent, child) = child

        def merge_path_names_scope(parent, child) = merge_options_scope(parent, child)

        def merge_constraints_scope(parent, child) = merge_options_scope(parent, child)

        def merge_defaults_scope(parent, child) = merge_options_scope(parent, child)

        def merge_options_scope(parent, child) = (parent || {}).merge(child.is_a?(Hash) ? child : {})

        def merge_shallow_scope(_parent, child) = child ? true : false # rubocop:disable Naming/PredicateMethod

        def merge_blocks_scope(parent, child)
          merged = parent ? parent.dup : []
          merged << child if child
          merged
        end

        def parent_resource = @scope[:scope_level_resource]

        def common_behavior_applied?(method, resources, shallow: nil, **options, &)
          if resources.length > 1
            resources.each { |r| send(method, r, shallow:, **options, &) }
            return true
          end

          if shallow
            self.shallow { send(method, resources.pop, **options, &) }
            return true
          end

          if resource_scope?
            nested { send(method, resources.pop, shallow:, **options, &) }
            return true
          end

          patterns = options.select { |_, value| value.is_a?(Regexp) }
          options = options.except(*patterns.keys).merge(constraints: (options[:constraints] || {}).merge(patterns)) if patterns.any?

          scope_options = options.except(*RESOURCE_OPTIONS)
          options.slice!(*RESOURCE_OPTIONS)
          scope_options[:shallow] = shallow unless shallow.nil?
          return false if scope_options.empty?

          scope(**scope_options) { send(method, resources.pop, **options, &) }
          true
        end

        def apply_action_options(method, options)
          return options if options[:only] || options[:except]
          return options unless @scope[:action_options]

          actions = method == :resource ? SingletonResource.default_actions : Resource.default_actions
          scoped = @scope[:action_options].dup
          scoped[:only] = Array(scoped[:only]) & actions if scoped[:only]
          scoped[:except] = Array(scoped[:except]) & actions if scoped[:except]
          options.merge(scoped.compact)
        end

        def resource_scope? = @scope.resource_scope?

        def nested_scope? = @scope.nested?

        def with_scope_level(kind)
          @scope = @scope.new_level(kind)
          yield
        ensure
          @scope = @scope.parent
        end

        def resource_scope(resource, &)
          @scope = @scope.new(scope_level_resource: resource)
          controller(resource.resource_scope, &)
        ensure
          @scope = @scope.parent
        end

        def nested_options = { as: parent_resource.member_name }

        def shallow_nesting_depth
          count { |node| node.frame[:scope_level_resource]&.shallow? }
        end

        def count(&) = @scope.count(&)

        def canonical_action?(action) = @scope.resource_method_scope? && CANONICAL_ACTIONS.include?(action.to_s)

        def shallow_scope
          @scope = @scope.new(as: @scope[:shallow_prefix], path: @scope[:shallow_path])
          yield
        ensure
          @scope = @scope.parent
        end

        def path_for_action(action, path)
          return "#{@scope[:path]}/#{path}" if path
          return @scope[:path].to_s if canonical_action?(action)

          "#{@scope[:path]}/#{action_path(action)}"
        end

        def action_path(name) = @scope[:path_names][name.to_sym] || name

        def prefix_name_for_action(as, action)
          prefix =
            if as && !as.equal?(DEFAULT)
              as
            elsif !canonical_action?(action)
              action
            end
          Mapper.normalize_name(prefix.to_s.tr("-", "_")) if prefix && prefix != "/" && !prefix.to_s.empty?
        end

        def name_for_action(as, action)
          prefix = prefix_name_for_action(as, action)
          name_prefix = @scope[:as]

          if parent_resource
            return nil unless !as.equal?(DEFAULT) || action

            collection_name = parent_resource.collection_name
            member_name = parent_resource.member_name
          end

          candidate = @scope.action_name(name_prefix, prefix, collection_name, member_name)
            .reject { it.nil? || it.to_s.empty? }.join("_")
          return if candidate.empty?
          return candidate unless as.equal?(DEFAULT)

          candidate if candidate.match?(/\A[_a-z]/i) && !@names.key?(candidate)
        end

        def set_member_mappings_for_resource
          member do
            match(:edit, via: :get) if parent_resource.actions.include?(:edit)
            match(:show, via: :get) if parent_resource.actions.include?(:show)
            if parent_resource.actions.include?(:update)
              match(:update, via: :patch)
              match(:update, via: :put)
            end
            match(:destroy, via: :delete) if parent_resource.actions.include?(:destroy)
          end
        end

        def path_scope(path)
          @scope = @scope.new(path: merge_path_scope(@scope[:path], path))
          yield
        ensure
          @scope = @scope.parent
        end

        def map_match(path_or_action, as:, via:, to:, controller:, action:, on:, format:, path:)
          to ||= @scope[:to] if @scope[:to]
          to ||= "#{@scope[:controller]}##{@scope[:action]}" if @scope[:controller] && @scope[:action]
          controller ||= @scope[:controller]
          via = Array(via || @scope[:via])
          format = @scope[:format] if format.nil?
          case path_or_action
          when String
            to = get_to_from_path(path_or_action, to, action)
            decomposed_match(path_or_action, controller, as, action, path_or_action, to, via, format, on)
          when Symbol
            decomposed_match(path_or_action, controller, as, action, path, to, via, format, on)
          end
        end

        def get_to_from_path(path, to, action)
          return to if to || action

          path_without_format = path.sub(/\(\.:format\)$/, "")
          return unless /^\/?[-\w]+\/[-\w\/]+$/.match?(path_without_format)

          path_without_format.delete_prefix("/").sub(/\/([^\/]*)$/, '#\1').tr("-", "_")
        end

        def decomposed_match(path, controller, as, action, path_option, to, via, format, on = nil)
          args = [path, controller, as, action, path_option, to, via, format]
          if on && VALID_ON_OPTIONS.include?(on)
            send(on) { decomposed_match(*args) }
          else
            case @scope.scope_level
            when :resources then nested { decomposed_match(*args) }
            when :resource then member { decomposed_match(*args) }
            else add_route(*args)
            end
          end
        end

        def add_route(action, controller, as, options_action, path_option, to, via, format)
          path = path_for_action(action, path_option)
          action = action.to_s
          default_action = options_action || @scope[:action]

          if /^[\w\-\/]+$/.match?(action)
            default_action ||= action.tr("-", "_") unless action.include?("/")
          else
            action = nil
          end

          as = name_for_action(as, action) if as
          as = nil if as.equal?(DEFAULT)
          path = Mapper.normalize_path(path)
          path = "#{path}.:format" if format == true
          path = "#{path}(.:format)" if format != true && format != false && !path.match?(OPTIONAL_FORMAT_REGEX)

          route_controller, route_action = resolve_endpoint(to, controller, default_action)
          record(verb: via.map { it.to_s.upcase }.join("|").sub("ALL", ""), path:, helper: as&.to_s,
                 controller: route_controller, action: route_action)
        end

        def resolve_endpoint(to, controller, action)
          return [nil, nil] if to.is_a?(Callable) || to.is_a?(Opaque)

          if to.is_a?(String)
            if to.include?("#")
              controller, action = to.split("#")
            else
              action = to
            end
          end
          [add_controller_module(controller&.to_s, @scope[:module]), action&.to_s]
        end

        def add_controller_module(controller, modyoule)
          return controller unless modyoule
          return controller[1..] if controller&.start_with?("/")

          [modyoule, controller].compact.join("/")
        end

        def match_root_route(options)
          match("/", as: :root, via: :get, **options)
        end

        def record(helper:, **route)
          @names[helper] = true if helper
          file, line = @lines.last
          route[:mount] = @mounting if @mounting
          @routes << { verb: route[:verb], path: route[:path], helper:, controller: route[:controller],
                       action: route[:action], file:, line:, **route.slice(:mount) }
        end
      end

      class DeviseRoutes
        MODULE_ROUTES = {
          database_authenticatable: %i[session], omniauthable: %i[omniauth_callback], recoverable: %i[password],
          registerable: %i[registration], confirmable: %i[confirmation], lockable: %i[unlock],
          authy_authenticatable: %i[authy], password_expirable: %i[password_expired],
          paranoid_verification: %i[verification_code], masqueradable: %i[masquerade],
          magic_link_authenticatable: %i[magic_link session]
        }.freeze

        def initialize(mapper, loader, resource, options)
          @mapper = mapper
          @options = options
          @modules, @providers = loader.devise_modules(resource)
          @name = resource.to_s.singularize
          @path = (options[:path] || resource).to_s
          @path_names = Hash.new { |h, k| h[k] = k.to_s }
          @path_names.merge!(registration: "", request_sms: "request-sms", request_phone_call: "request-phone-call")
          @path_names.merge!(options[:path_names] || {})
          modyoule = (options[:module] || mapper.scope_module || "devise").to_s
          @controllers = Hash.new { |h, k| h[k] = "#{modyoule}/#{k}" }
          @controllers[:passwords] = "devise_authy/passwords" if @modules.include?(:authy_authenticatable)
          @controllers.merge!((options[:controllers] || {}).transform_keys(&:to_sym))
        end

        def draw
          routes = MODULE_ROUTES.values_at(*@modules).compact.flatten.uniq
          routes -= Array(@options[:skip]).map { it.to_s.singularize.to_sym }
          @mapper.devise_exclusive_scope(path: @path, as: @name, module: nil) do
            routes.each { send(it) }
          end
        end

        private
        def session
          @mapper.resource(:session, only: [], controller: @controllers[:sessions], path: "") do
            @mapper.match(:new, via: :get, path: @path_names[:sign_in], as: "new")
            @mapper.match(:create, via: :post, path: @path_names[:sign_in])
            @mapper.match(:destroy, via: :delete, path: @path_names[:sign_out], as: "destroy")
          end
        end

        def password
          @mapper.resource(:password, only: %i[new create edit update], path: @path_names[:password],
                                      controller: @controllers[:passwords])
        end

        def confirmation
          @mapper.resource(:confirmation, only: %i[new create show], path: @path_names[:confirmation],
                                          controller: @controllers[:confirmations])
        end

        def unlock
          @mapper.resource(:unlock, only: %i[new create show], path: @path_names[:unlock],
                                    controller: @controllers[:unlocks])
        end

        def registration
          path_names = { new: @path_names[:sign_up], edit: @path_names[:edit], cancel: @path_names[:cancel] }
          @mapper.resource(:registration, only: %i[new create edit update destroy], path: @path_names[:registration],
                                          path_names:, controller: @controllers[:registrations]) do
            @mapper.match(:cancel, via: :get)
          end
        end

        def omniauth_callback
          prefix = "/#{@path}/auth".squeeze("/")
          ctrl = @controllers[:omniauth_callbacks]
          @mapper.without_path do
            @providers.each do |provider|
              @mapper.match("#{prefix}/#{provider}", to: "#{ctrl}#passthru", as: "#{provider}_omniauth_authorize", via: :post)
              @mapper.match("#{prefix}/#{provider}/callback", to: "#{ctrl}##{provider}", as: "#{provider}_omniauth_callback",
                                                              via: %i[get post])
            end
          end
        end

        def authy
          ctrl = @controllers[:devise_authy]
          [
            [:verify_authy, :GET_verify_authy, :verify_authy, :get], [:verify_authy, :POST_verify_authy, nil, :post],
            [:enable_authy, :GET_enable_authy, :enable_authy, :get], [:enable_authy, :POST_enable_authy, nil, :post],
            [:disable_authy, :POST_disable_authy, :disable_authy, :post],
            [:verify_authy_installation, :GET_verify_authy_installation, :verify_authy_installation, :get],
            [:verify_authy_installation, :POST_verify_authy_installation, nil, :post],
            [:authy_onetouch_status, :GET_authy_onetouch_status, :authy_onetouch_status, :get],
            [:request_sms, :request_sms, :request_sms, :post], [:request_phone_call, :request_phone_call, :request_phone_call, :post]
          ].each do |key, action, as, via|
            @mapper.match("/#{@path_names[key]}", controller: ctrl, action:, as:, via:)
          end
        end

        def password_expired
          @mapper.resource(:password_expired, only: %i[show update], path: @path_names[:password_expired],
                                              controller: @controllers[:password_expired])
        end

        def verification_code
          @mapper.resource(:paranoid_verification_code, only: %i[show update], path: @path_names[:verification_code],
                                                        controller: @controllers[:paranoid_verification_code])
        end

        def masquerade
          @mapper.resources(:masquerade, path: @path_names[:masquerade], controller: @controllers[:masquerades], only: []) do
            @mapper.collection do
              @mapper.match(:show, via: :get)
              @mapper.match(:back, via: :get)
            end
          end
        end

        def magic_link
          @mapper.resource(:magic_link, only: [:show], path: @path_names[:magic_link], controller: @controllers[:magic_links])
        end
      end

      class Doorkeeper
        def initialize(mapper, options)
          @mapper = mapper
          @options = options
        end

        def draw
          @mapper.scope(@options[:scope] || "oauth", as: "oauth") do
            @mapper.resource(:authorization, path: "authorize", only: %i[create destroy], as: :authorization,
                                             controller: "doorkeeper/authorizations") do
              @mapper.match("/native", via: :get, action: :show, on: :member)
              @mapper.match("/", via: :get, action: :new, on: :member)
            end
            @mapper.resource(:token, path: "token", only: [:create], as: :token, controller: "doorkeeper/tokens")
            @mapper.match("revoke", via: :post, controller: "doorkeeper/tokens", action: :revoke)
            @mapper.match("introspect", via: :post, controller: "doorkeeper/tokens", action: :introspect)
            @mapper.resources(:doorkeeper_applications, controller: "doorkeeper/applications", as: :applications,
                                                        path: "applications")
            @mapper.resources(:authorized_applications, only: %i[index destroy],
                                                        controller: "doorkeeper/authorized_applications")
            @mapper.resource(:token_info, path: "token/info", only: [:show], as: :token_info, controller: "doorkeeper/token_info")
          end
        end
      end

      class Evaluator
        def initialize(mapper, file)
          @mapper = mapper
          @file = file
          @locals = [{}]
          @shared = [{}]
        end

        def run(node) = statement(node)

        private
        def statement(node)
          case node
          when Prism::ProgramNode then statement(node.statements)
          when Prism::StatementsNode then node.body.each { statement(it) }
          when Prism::CallNode then call(node)
          when Prism::LocalVariableWriteNode then @locals.last[node.name] = value(node.value)
          when Prism::IfNode, Prism::UnlessNode
            statement(node.statements) if node.statements
            statement(node.subsequent) if node.respond_to?(:subsequent) && node.subsequent
          when Prism::ElseNode, Prism::BeginNode then statement(node.statements) if node.statements
          when Prism::ParenthesesNode then statement(node.body) if node.body
          end
        end

        def call(node)
          return each_call(node) if node.name == :each && node.block.is_a?(Prism::BlockNode) && node.receiver
          return block_body(node.block) if node.name == :draw && node.receiver

          return if node.receiver

          args, opts = arguments(node)
          opts = @shared.last.merge(opts)
          return with_options(node.block, opts) if node.name == :with_options

          block = node.block.is_a?(Prism::BlockNode) ? -> { block_body(node.block) } : nil
          @mapper.at(@file, node.location.start_line) { @mapper.call_dsl(node.name, args, opts, block) }
        end

        def with_options(block, opts)
          @shared.push(opts)
          block_body(block)
        ensure
          @shared.pop
        end

        def each_call(node)
          collection = value(node.receiver)
          return unless collection.is_a?(Array)

          param = node.block.parameters&.parameters&.requireds&.first&.name
          collection.each do |item|
            @locals.push(@locals.last.merge(param => item))
            block_body(node.block)
          ensure
            @locals.pop
          end
        end

        def block_body(block)
          statement(block.body) if block.body
        end

        def arguments(node)
          list = node.arguments&.arguments || []
          opts = {}
          args = []
          list.each do |arg|
            if arg.is_a?(Prism::KeywordHashNode)
              opts.merge!(value(arg))
            else
              args << value(arg)
            end
          end
          [args, opts]
        end

        def value(node)
          case node
          when Prism::SymbolNode then node.unescaped.to_sym
          when Prism::StringNode then node.unescaped
          when Prism::InterpolatedStringNode then interpolate(node)
          when Prism::InterpolatedSymbolNode then interpolate(node).to_sym
          when Prism::IntegerNode then node.value
          when Prism::TrueNode then true
          when Prism::FalseNode then false
          when Prism::NilNode then nil
          when Prism::ArrayNode then node.elements.map { value(it) }
          when Prism::HashNode, Prism::KeywordHashNode then hash(node)
          when Prism::RegularExpressionNode then regexp(node)
          when Prism::LocalVariableReadNode then @locals.last.fetch(node.name) { Opaque.new(node.slice) }
          when Prism::LambdaNode then Callable.new(node.slice)
          when Prism::ParenthesesNode then node.body ? value(node.body.body.last) : nil
          when Prism::CallNode then node.receiver.nil? && node.name == :redirect ? Callable.new(node.slice) : Opaque.new(node.slice)
          else Opaque.new(node&.slice)
          end
        end

        def interpolate(node)
          node.parts.map do |part|
            part.is_a?(Prism::EmbeddedStatementsNode) ? value(part.statements&.body&.last).to_s : value(part).to_s
          end.join
        end

        def hash(node)
          node.elements.each_with_object({}) do |element, hash|
            if element.is_a?(Prism::AssocNode)
              hash[value(element.key)] = value(element.value)
            elsif element.is_a?(Prism::AssocSplatNode)
              splat = value(element.value)
              hash.merge!(splat) if splat.is_a?(Hash)
            end
          end
        end

        def regexp(node)
          Regexp.new(node.unescaped)
        rescue RegexpError
          Opaque.new(node.slice)
        end
      end
    end
  end
end
