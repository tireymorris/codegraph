# frozen_string_literal: true

require_relative "../lineage"
require_relative "framework"

module Codegraph
  module Source
    # What runtimes, test runners and frameworks reach on their own, for the languages parsed with tree-sitter.
    class Conventions
      include Lineage

      LANGUAGES = %i[python go java kotlin csharp php rust swift scala dart elixir lua c cpp].freeze
      PASSIVE_DECORATORS = /(\A|\.)(staticmethod|classmethod|property|cached_property|abstractmethod|override|overload|final|dataclass|wraps|lru_cache|cache|contextmanager|asynccontextmanager|setter|getter|deleter|Override|Deprecated|SuppressWarnings|Nullable|NonNull|NotNull|derive|allow|inline|must_use|cfg|doc|deprecated)\z/
      # Files a framework runs in full.
      RUN_BY_FRAMEWORK = %r{(\A|/)(migrations?|seeders|factories|alembic|Policies|Observers)/}
      CONSTRUCTORS = %w[__construct __init__ constructor init initState].freeze
      ACCESSOR = /\A(?:get|set|is)([A-Z]\w*)\z/
      # Methods that interfaces outside the project ask for, in languages that don't mark them.
      METHODS = {
        go: %w[init String Error ServeHTTP Render Read Write Close Scan Value Len Less Swap Unwrap Is As MarshalJSON UnmarshalJSON MarshalText UnmarshalText MarshalYAML UnmarshalYAML TableName BeforeCreate BeforeSave AfterFind AfterCreate RoundTrip],
        php: %w[
          up down definition rules authorize messages toArray toMail toDatabase via boot register handle schedule commands casts broadcastOn broadcastAs broadcastWith
          prepareForValidation withValidator configureOptions buildForm getBlockPrefix configure execute getSubscribedEvents getFunctions getFilters schema run middleware retryUntil failed
        ],
        python: %w[
          setUp tearDown setUpClass setUpTestData ready handle add_arguments save delete clean full_clean get_queryset get_context_data get_object get_success_url get_form_kwargs form_valid form_invalid
          get_serializer_class get_permissions perform_create perform_update perform_destroy has_permission has_object_permission to_representation to_internal_value validate create update get_absolute_url
          dispatch get post put patch delete head options items location lastmod run emit filter process_request process_response upgrade downgrade
        ],
        elixir: %w[init start start_link child_spec handle_call handle_cast handle_info handle_event handle_params handle_continue mount render update call terminate perform changeset join connect id up down change],
        csharp: %w[Main Configure ConfigureServices ConfigureWebHostDefaults Dispose DisposeAsync OnModelCreating InvokeAsync Invoke Up Down Validate OnGet OnPost OnGetAsync OnPostAsync],
        java: %w[main run call equals hashCode toString compareTo close], kotlin: %w[main invoke toString equals hashCode],
        swift: %w[body encode makeBody main makeUIView updateUIView makeCoordinator makeUIViewController updateUIViewController prepare revert boot],
        lua: %w[init access header_filter body_filter log init_worker rewrite certificate preread]
      }.freeze

      def initialize(graph)
        @graph = graph
      end

      def languages = LANGUAGES

      def entry_point?(node)
        name = node[:name].to_s
        return true if node[:kind] == :external || node[:props][:override] || node[:props][:named_in_template]
        return true if %w[main Main __main__].include?(name) || METHODS.fetch(node[:lang], []).include?(name)
        return true if node[:lang] == :python && name.match?(/\A(__\w+__|validate_\w+|clean_\w+|visit_\w+|test_?\w*)\z/)
        return true if node[:lang] == :cpp && name.end_with?("_Test")
        return true if node[:locations].any? && node[:locations].all? { it[:file].to_s.match?(Framework::TEST_FILE) || it[:file].to_s.match?(RUN_BY_FRAMEWORK) }
        return true if Array(node[:props][:decorators]).any? { !it.match?(PASSIVE_DECORATORS) }

        node[:kind] == :method && (constructor?(node, name) || accessor?(node, name))
      end

      def routed?(_edge) = true

      def outside_parent?(node)
        return false if node[:props][:visibility].to_s == "private"

        ancestors(owner(node)).drop(1).any? { (@graph.node(it) || { kind: :external })[:kind] == :external }
      end

      private
      def constructor?(node, name) = CONSTRUCTORS.include?(name) || name == owner(node)[/\w+\z/]

      # Templates, serializers and mappers read `getName` and `setName` by the name of the field.
      def accessor?(node, name)
        field = name[ACCESSOR, 1] or return false
        %i[java kotlin].include?(node[:lang]) && @graph.node?("#{node[:id].split('#').first}##{field[0].downcase}#{field[1..]}")
      end

      def owner(node) = node[:id].split("#").first
    end
  end
end
