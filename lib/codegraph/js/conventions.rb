# frozen_string_literal: true

module Codegraph
  module JS
    # What browsers, Vue, React and Storybook call without any code naming it.
    class Conventions
      LANGUAGES = %i[js ts vue].freeze
      METHODS = %w[constructor toJSON toString initialize perform call inspect].freeze
      VUE_HOOKS = %w[
        data setup render mounted created beforeCreate beforeMount beforeUpdate updated beforeDestroy destroyed
        beforeUnmount unmounted activated deactivated errorCaptured serverPrefetch
        beforeRouteEnter beforeRouteUpdate beforeRouteLeave
      ].freeze
      REACT_HOOKS = %w[
        componentDidMount componentDidUpdate componentWillUnmount shouldComponentUpdate componentDidCatch
        getSnapshotBeforeUpdate getDerivedStateFromProps getDerivedStateFromError
      ].freeze
      CALLED_BY_NAME = [*METHODS, *VUE_HOOKS, *REACT_HOOKS].freeze
      STORE_SECTIONS = %w[state getters mutations actions].freeze

      def initialize(graph)
        @graph = graph
      end

      def languages = LANGUAGES

      WINDOW_EVENT = /\.window#on(error|load|unload|beforeunload|popstate|hashchange|message|resize|scroll|focus|blur|online|offline|storage|pageshow|pagehide|unhandledrejection)\z/

      def entry_point?(node)
        name = node[:name].to_s
        return true if CALLED_BY_NAME.include?(name) || name.start_with?("watch:") || node[:props][:section] == "watch"
        return true if node[:id].include?(".props.") || node[:id].match?(WINDOW_EVENT)
        return true if node[:locations].any? && node[:locations].all? { it[:file].to_s.match?(/\.stories\.\w+\z/) }

        node[:kind] == :js_variable && store_section?(node)
      end

      def routed?(_edge) = true

      private
      # The `getters: { ... }` object itself; its entries are reported as vuex_* nodes.
      def store_section?(node)
        STORE_SECTIONS.include?(node[:name].to_s) &&
          @graph.in_edges(node[:id], type: :contains).any? { |edge| @graph.in_edges(edge[:from], type: :implemented_by).any? }
      end
    end
  end
end
