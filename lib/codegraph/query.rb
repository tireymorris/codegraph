# frozen_string_literal: true

require "active_support/core_ext/enumerable"
require "active_support/core_ext/object/blank"
require "active_support/core_ext/string/inflections"

module Codegraph
  # Read-only questions over the graph, rendered as compact text for an LLM caller.
  class Query
    USAGE_EDGES = %i[
      calls dispatches callback routes_to delegates_to alias_of super references instantiates renders mounts
      uses_route uses_factory writes_column reads_column maps_to_column imports exports listens emits commits maps_getter fetches resolves_to translates tests builds
      association includes extends prepends inherits uses_flag backed_by implemented_by
    ].freeze
    IMPACT_EDGES = (USAGE_EDGES - %i[association exports]).freeze
    EDGE_TYPES = (USAGE_EDGES + %i[contains calls_unresolved overrides]).uniq.freeze
    NODE_KINDS = %i[
      class module method constant spec factory flag view route route_helper table column i18n_key external
      vue_component vue_tag vue_event js_module js_function js_variable js_class package package_export asset url name file
      vuex_module vuex_state vuex_getter vuex_mutation vuex_action
    ].freeze
    # Keys Rails and common gems look up by convention rather than through a `t` call.
    CONVENTIONAL_I18N = /\A(activerecord|activemodel|errors|date|time|datetime|number|helpers|support|i18n|devise|views\.pagination|[a-z_]+_mailer\.[a-z_]+\.subject)(\.|\z)/
    LIVE_ENTRY_KINDS = %i[route spec view file].freeze
    VUE_HOOKS = %w[
      data setup render mounted created beforeCreate beforeMount beforeUpdate updated beforeDestroy destroyed
      beforeUnmount unmounted activated deactivated errorCaptured serverPrefetch
      beforeRouteEnter beforeRouteUpdate beforeRouteLeave
    ].freeze
    REACT_HOOKS = %w[
      componentDidMount componentDidUpdate componentWillUnmount shouldComponentUpdate componentDidCatch
      getSnapshotBeforeUpdate getDerivedStateFromProps getDerivedStateFromError
    ].freeze
    # Nothing declares these in the code we index, so one that nobody uses can't be seen.
    USE_ONLY_KINDS = %i[flag external name package package_export route_helper url vue_event vue_tag].freeze
    # Nothing points at these directly, only at what they hold.
    CONTAINER_KINDS = %i[vuex_module file].freeze
    # Nothing points at these by construction, so "no incoming usage" says nothing about them.
    # Methods Rails and Devise call by name on app classes.
    FRAMEWORK_METHODS = %w[
      table_name_prefix to_param to_partial_path to_key cache_key user_for_paper_trail default_url_options
      search_data should_index? flipper_id
      after_sign_in_path_for after_sign_out_path_for after_sign_up_path_for after_inactive_sign_up_path_for
    ].freeze
    # Columns that Rails, an association or an attachment fills in without naming them.
    MANAGED_COLUMN = /\A(id|type|created_at|updated_at|lock_version|\w+_(id|count|file_name|file_size|content_type))\z/
    # Classes the framework finds by naming convention or directory scan, never by constant reference.
    DISCOVERED_ANCESTORS = %w[
      ActionMailbox::Base ActionMailer::Preview ActionCable::Connection::Base ActionCable::Channel::Base Administrate::BaseDashboard
      Rails::Generators::Base Rails::Generators::NamedBase
    ].freeze
    # Overrides of templates that gems render.
    GEM_VIEW_DIRS = %w[devise/ doorkeeper/ kaminari/ exception_notifier/ fields/ admin/application/ active_storage/ layouts/action_text/ layouts/turbo_rails/].freeze
    FRAMEWORK_MEMBERS = {
      "ActionCable::Connection::Base" => %w[connect disconnect],
      "Administrate::BaseDashboard" => %w[ATTRIBUTE_TYPES COLLECTION_ATTRIBUTES SHOW_PAGE_ATTRIBUTES FORM_ATTRIBUTES COLLECTION_FILTERS display_resource],
      "ActiveModel::EachValidator" => %w[validate_each check_validity!],
      "ActiveModel::Validator" => %w[validate]
    }.freeze

    class NotFound < StandardError; end

    def initialize(graph)
      @graph = graph
    end

    def search(query:, kind: nil, limit: nil)
      needle = query.to_s.strip.downcase
      raise ArgumentError, "Give a name or id fragment to search for." if needle.empty?

      kinds = known_kinds(kind)
      hits = @graph.nodes.values.filter_map do |node|
        next if kinds.any? && kinds.exclude?(node[:kind])

        score = match_score(node, needle)
        [node, score] if score
      end
      lines = limited(hits.sort_by { |node, score| [-score, node[:id].size] }.map { |node, _| node_line(node) }, limit)
      lines.empty? ? "No match for #{query.inspect}." : lines.join("\n")
    end

    def describe(target:)
      node = resolve(target)
      out = [node_line(node)]
      node[:locations].each { out << "  at #{it[:file]}:#{it[:line]}#{"-#{it[:end_line]}" if it[:end_line]}" }
      props = node[:props].reject { |_, value| value.nil? || value == [] || value == {} }
      out << "  props: #{props.map { |key, value| "#{key}=#{value.inspect}" }.join(' ')}" unless props.empty?
      if %i[class module].include?(node[:kind])
        out << "  ancestors: #{ancestors(node[:id]).join(' < ')}"
        out << "  descendants: #{descendants(node[:id]).size}"
      end
      out << "  out: #{edge_counts(@graph.out_edges(node[:id]))}"
      out << "  in:  #{edge_counts(@graph.in_edges(node[:id]))}"
      unresolved = name_only_sites(node)
      out << "  name-only candidate call sites (receiver type unknown): #{unresolved.size}" if unresolved.any?
      out.join("\n")
    end

    def references(target:, types: nil, include_name_only: false, limit: nil)
      node = resolve(target)
      types = known_types(types)
      edges = (CONTAINER_KINDS.include?(node[:kind]) ? usages_with_parts(node) : incoming_usages(node)).select { types.nil? || types.include?(it[:type]) }
      header = "#{edges.size} reference(s) to #{node[:id]}"
      if (subclass = inherited_owner(target, node))
        receivers = descendants_of(subclass) << subclass
        edges = edges.select { it[:props][:receiver].nil? || receivers.include?(it[:props][:receiver]) }
        header = "#{edges.size} reference(s) to #{node[:id]} with receiver #{subclass} or a subclass"
      end
      lines = limited(edges.map { edge_line(it, :from) }, limit)
      if include_name_only
        sites = name_only_sites(node)
        lines += limited(sites.map { |from, file, line, receiver, _| "name-only  #{from}  #{file}:#{line}#{" (receiver #{receiver})" if receiver}" }, limit)
        header += " + #{sites.size} name-only candidate site(s)"
      end
      ([header] + lines).join("\n")
    end

    def outgoing(target:, types: nil, limit: nil)
      node = resolve(target)
      types = known_types(types)
      edges = @graph.out_edges(node[:id]).select { types.nil? || types.include?(it[:type]) }
      (["#{edges.size} outgoing edge(s) from #{node[:id]}"] + limited(edges.map { edge_line(it, :to) }, limit)).join("\n")
    end

    def hierarchy(target:, direction: "both")
      check_direction(direction, %w[up down both])
      node = resolve(target)
      return method_hierarchy(node, direction) if node[:kind] == :method
      return containment(node, direction) unless %i[class module external].include?(node[:kind])

      out = []
      if %w[both up].include?(direction)
        out << "superclasses: #{superclass_chain(node[:id]).join(' < ')}"
        out << "method lookup order: #{ancestors(node[:id]).join(' → ')}"
      end
      if %w[both down].include?(direction)
        tree = descendants(node[:id])
        out << "descendants (#{tree.size}):"
        tree.each { out << "  #{it}" }
      end
      out.join("\n")
    end

    def method_hierarchy(node, direction)
      above = @graph.out_edges(node[:id], type: :overrides).pluck(:to).uniq
      below = @graph.in_edges(node[:id], type: :overrides).pluck(:from).uniq
      relatives(node, direction, "overrides:" => above, "overridden by (#{below.size}):" => below)
    end

    def containment(node, direction)
      holders = @graph.in_edges(node[:id], type: :contains).pluck(:from).uniq
      held = children(node).pluck(:id)
      relatives(node, direction, "inside:" => holders, "contains (#{held.size}):" => held)
    end

    def children(node)
      node[:kind] == :file ? parts(node) : @graph.out_edges(node[:id], type: :contains).filter_map { @graph.node(it[:to]) }
    end

    def relatives(node, direction, groups)
      wanted = { "up" => groups.first(1), "down" => groups.drop(1), "both" => groups.to_a }.fetch(direction).reject { |_, ids| ids.empty? }
      return "#{node[:id]} has nothing above or below it." if wanted.empty?

      wanted.flat_map { |label, ids| [label, *ids.sort.map { "  #{it}#{location(@graph.node(it))}" }] }.join("\n")
    end

    def members(target:, inherited: false, include_generated: true)
      node = resolve(target)
      owners = inherited ? ancestors(node[:id]) : [node[:id]]
      out = []
      owners.each do |owner|
        held = @graph.node?(owner) ? children(@graph.node(owner)) : []
        held = held.reject { it[:props][:generated_by] } unless include_generated
        next if held.empty?

        out << "#{owner}:"
        held.sort_by { [it[:kind].to_s, it[:id]] }.each do |child|
          tag = [child[:props][:visibility], child[:props][:generated_by] && "generated:#{child[:props][:generated_by]}"].compact.join(" ")
          out << "  #{child[:kind]} #{child[:id]}#{" [#{tag}]" unless tag.empty?}#{location(child)}"
        end
      end
      out.empty? ? "#{node[:id]} has no members." : out.join("\n")
    end

    def traverse(start:, types: nil, direction: "out", depth: 3, limit: nil)
      check_direction(direction, %w[out in])
      limit = row_limit(limit)
      node = resolve(start)
      types = known_types(types)
      seen = { node[:id] => true }
      children = Hash.new { |hash, key| hash[key] = [] }
      frontier = [node[:id]]
      count = 0
      depth.to_i.times do |level|
        next_frontier = []
        frontier.each do |id|
          step_edges(id, direction, types, start: level.zero?).each do |edge|
            other = direction == "in" ? edge[:from] : edge[:to]
            next if seen[other]

            seen[other] = true
            count += 1
            next_frontier << other
            children[id] << [edge, other] if limit.nil? || count <= limit
          end
        end
        frontier = next_frontier
      end
      return "Nothing reachable from #{node[:id]}." if count.zero?

      lines = [node[:id]]
      render_tree(children, node[:id], 1, lines)
      lines << "… #{count - limit} more (limit #{limit})" if limit && count > limit
      lines.join("\n")
    end

    def path(from:, to:, types: nil, max_depth: 8)
      source = resolve(from)
      target = resolve(to)
      return "#{source[:id]} and #{target[:id]} are the same node." if source[:id] == target[:id]

      types = known_types(types)
      parents = { source[:id] => nil }
      frontier = [source[:id]]
      max_depth.to_i.times do |level|
        next_frontier = []
        frontier.each do |id|
          step_edges(id, "out", types, start: level.zero?, goal: target[:id]).each do |edge|
            next if parents.key?(edge[:to])

            parents[edge[:to]] = edge
            return render_path(parents, target[:id]) if edge[:to] == target[:id]

            next_frontier << edge[:to]
          end
        end
        frontier = next_frontier
      end
      "No path from #{source[:id]} to #{target[:id]} within #{max_depth} hops."
    end

    def impact(target:, depth: 4, limit: nil)
      node = resolve(target)
      seen = { node[:id] => 0 }
      frontier = impact_seeds(node)
      frontier.each { seen[it] ||= 0 }
      depth.to_i.times do |level|
        next_frontier = []
        frontier.each do |id|
          @graph.in_edges(id).each do |edge|
            next unless (IMPACT_EDGES.include?(edge[:type]) || edge[:to].start_with?("name:")) && !seen.key?(edge[:from])

            seen[edge[:from]] = level + 1
            next_frontier << edge[:from]
          end
        end
        frontier = next_frontier
      end
      affected = seen.keys - own_members(node) - [node[:id]]
      grouped = affected.map { @graph.node(it) }.compact.group_by { it[:kind] }
      out = ["Impact of #{node[:id]}: #{affected.size} dependent node(s) within #{depth} hops"]
      (%i[spec route view vue_component js_module class module method js_function] | grouped.keys).each do |kind|
        list = grouped[kind]
        next unless list

        out << "#{kind} (#{list.size}):"
        out.concat(limited(list.sort_by { seen[it[:id]] }.map { "  [#{seen[it[:id]]}] #{it[:id]}#{location(it)}" }, limit))
      end
      sites = name_only_sites(node)
      out << "note: #{sites.size} name-only call site(s) with unknown receiver may also reach it (see references include_name_only)" if sites.any?
      out.join("\n")
    end

    def unused(kind: "method", path_prefix: nil, limit: nil)
      kinds = known_kinds(kind)
      return dangling_routes(path_prefix, limit) if kinds == [:route]

      raise ArgumentError, "Nothing in the code uses a spec: the test runner finds and runs them all." if kinds.include?(:spec)

      candidates = @graph.nodes.values.select do |node|
        kinds.include?(node[:kind]) && !node[:props][:generated_by] && in_prefix?(node, path_prefix) && !entry_point?(node)
      end
      usages = candidates.index_with { |node| outside_usages(node) }
      dead = candidates.select { usages[it].empty? }
      tested = candidates.select { |node| usages[node].any? && usages[node].all? { test_file?(it[:file]) } && node[:locations].none? { test_file?(it[:file]) } && !dynamically_sent?(node) }
      dynamic, dead = dead.partition { dynamically_sent?(it) }
      vouched = tested.index_with { |node| all_name_only_sites(node).reject { test_file?(it[1]) } }.reject { |_, found| found.empty? }
      tested -= vouched.keys
      dead += vouched.keys
      sites = dead.index_with { |node| vouched[node] || all_name_only_sites(node) }
      definite, name_matched = dead.partition { sites[it].empty? }
      out = ["#{definite.size} with no references at all; #{name_matched.size} more referenced only by name-matching calls on unknown receivers#{"; #{dynamic.size} more on classes that receive send/public_send with a computed name" if dynamic.any?}#{"; #{tested.size} more used only by specs" if tested.any?}"]
      out.concat(limited(definite.sort_by { it[:id] }.map { "  #{it[:id]}#{location(it)}" }, limit))
      unless name_matched.empty?
        out << "name-only:"
        out.concat(limited(name_matched.sort_by { it[:id] }.map { "  #{it[:id]} (#{sites[it].size} name-only sites)#{location(it)}" }, limit))
      end
      if tested.any?
        out << "spec-only:"
        out.concat(limited(tested.sort_by { it[:id] }.map { "  #{it[:id]}#{location(it)}" }, limit))
      end
      if dynamic.any?
        out << "dynamic send:"
        out.concat(limited(dynamic.sort_by { it[:id] }.map { "  #{it[:id]}#{location(it)}" }, limit))
      end
      use_only = kinds & USE_ONLY_KINDS
      out << "#{use_only.join(', ')} nodes are only known from their uses, so one that nothing uses can't be listed." if use_only.any?
      out.join("\n")
    end

    def outline(file:)
      file = indexed_file(file)
      nodes = @graph.nodes_in_file(file).reject { it[:kind] == :file }
      return "Nothing indexed for #{file}." if nodes.empty?

      nodes.sort_by { location_in(it, file)&.dig(:line) || 0 }.map do |node|
        loc = location_in(node, file)
        "#{loc && loc[:line]}#{"-#{loc[:end_line]}" if loc&.dig(:end_line)}  #{node[:kind]} #{node[:id]}"
      end.join("\n")
    end

    def stats
      stats = @graph.stats
      ["nodes: #{stats[:nodes]}, edges: #{stats[:edges]}, unresolved call sites: #{@graph.unresolved.values.sum(&:size)}",
       "node kinds: #{stats[:node_kinds].map { |key, value| "#{key}=#{value}" }.join(' ')}",
       "edge types: #{stats[:edge_types].map { |key, value| "#{key}=#{value}" }.join(' ')}",
       "call confidence: #{@graph.edges.select { it[:type] == :calls }.group_by { it[:props][:confidence] }.map { |key, list| "#{key}=#{list.size}" }.join(' ')}"].join("\n")
    end

    def resolve(target)
      target = target.to_s.strip
      return @graph.node(target) if @graph.node?(target)

      %w[rb: js: vue: route: view: spec: db: factory: flag: i18n: vuex: url: pkg: file:].each do |prefix|
        return @graph.node("#{prefix}#{target}") if @graph.node?("#{prefix}#{target}")
      end
      route = @graph.node("route:#{target.delete_prefix('route:')}(.:format)")
      return route if route

      inherited = inherited_method(target)
      return inherited if inherited

      matches = @graph.nodes_named(target)
      matches = @graph.nodes_named(target.split(/[#.]/).last).select { it[:id].end_with?(target) } if matches.empty?
      raise NotFound, "No node matches #{target.inspect}. Try the search tool." if matches.empty?
      return matches.first if matches.size == 1

      preferred = matches.reject { it[:kind] == :external }
      return preferred.first if preferred.size == 1

      raise NotFound, "Ambiguous #{target.inspect} (#{matches.size} matches); use an id:\n#{matches.map { node_line(it) }.join("\n")}"
    end

    private
    def known_kinds(kind)
      kinds = Array(kind).map(&:to_sym)
      check_known("kind", kinds, NODE_KINDS)
    end

    def known_types(types) = types && check_known("edge type", Array(types).map(&:to_sym), EDGE_TYPES)

    def check_known(label, given, known)
      unknown = given - known
      raise ArgumentError, "Unknown #{label} #{unknown.join(', ')}; use one of #{known.join(', ')}." if unknown.any?

      given
    end

    def check_direction(direction, known)
      raise ArgumentError, "Unknown direction #{direction}; use #{known.join(', ')}." unless known.include?(direction)
    end

    def row_limit(limit)
      return if limit.nil?

      count = Integer(limit, exception: false)
      raise ArgumentError, "limit must be a whole number, 0 or more; got #{limit.inspect}." unless count && count >= 0

      count
    end

    def indexed_file(file)
      return file if @graph.files.include?(file)

      path = File.expand_path(file.to_s)
      @graph.files.compact.select { path.end_with?("/#{it}") }.max_by(&:size) || file
    end

    def limited(lines, limit)
      limit = row_limit(limit)
      return lines if limit.nil? || lines.size <= limit

      lines.first(limit) << "… #{lines.size - limit} more (limit #{limit})"
    end

    # `rb:Sub#perform` where Sub only inherits #perform resolves to the nearest ancestor's definition.
    def inherited_method(target)
      owner, separator, name = target.delete_prefix("rb:").rpartition(/[#.]/)
      return nil if owner.empty?

      klass = @graph.node("rb:#{owner}")
      ancestors = klass && Array(klass[:props][:ancestors])
      ancestors&.each do |ancestor|
        found = @graph.node("rb:#{ancestor}#{separator}#{name}")
        return found if found
      end
      nil
    end

    def inherited_owner(target, node)
      owner = target.to_s.delete_prefix("rb:").rpartition(/[#.]/).first
      owner if node[:kind] == :method && owner.present? && @graph.node?("rb:#{owner}") && !node[:id].start_with?("rb:#{owner}#", "rb:#{owner}.")
    end

    def descendants_of(qname)
      found = []
      queue = ["rb:#{qname}"]
      while (id = queue.shift)
        @graph.in_edges(id, type: :inherits).each do |edge|
          next if found.include?(edge[:from].delete_prefix("rb:"))

          found << edge[:from].delete_prefix("rb:")
          queue << edge[:from]
        end
      end
      found
    end

    def match_score(node, needle)
      id = node[:id].downcase
      name = node[:name].to_s.downcase
      return 100 if name == needle || id.end_with?(":#{needle}")
      return 80 if id.end_with?(needle)
      return 60 if name.start_with?(needle)
      return 40 if name.include?(needle)

      20 if id.include?(needle)
    end

    def incoming_usages(node)
      return @graph.in_edges(node[:id]) if node[:kind] == :name

      edges = @graph.in_edges(node[:id]).select { USAGE_EDGES.include?(it[:type]) && it[:from] != node[:id] }
      edges += @graph.in_edges(node[:id].sub(/\Avue:/, "js:"), type: :imports) if node[:kind] == :vue_component
      # A component's module exporting it isn't a use; importing that module is.
      edges.reject! { it[:type] == :exports && it[:from] == node[:id].sub(/\Avue:/, "js:") } if node[:kind] == :vue_component
      edges += container_usages(node) if node[:kind] == :js_variable
      if node[:kind] == :method && node[:props][:owner]
        owner_chain = ancestors("rb:#{node[:props][:owner]}").map { it.delete_prefix("rb:") }
        @graph.out_edges(node[:id], type: :overrides).each do |edge|
          virtual = @graph.in_edges(edge[:to]).select do |usage|
            next false unless %i[calls dispatches].include?(usage[:type]) && usage[:props][:confidence] != :heuristic

            receiver = usage[:props][:receiver]
            receiver.nil? || owner_chain.include?(receiver)
          end
          edges += virtual.map { it.merge(props: it[:props].merge(via_override: edge[:to])) }
        end
      end
      edges
    end

    # Nodes whose uses count as uses of this one.
    def parts(node)
      case node[:kind]
      when :column then @graph.in_edges(node[:id], type: :maps_to_column).filter_map { @graph.node(it[:from]) }
      when :vuex_module then @graph.out_edges(node[:id], type: :contains).filter_map { @graph.node(it[:to]) }
      when :vuex_action, :vuex_getter, :vuex_mutation, :vuex_state then same_store_entry(node)
      when :class, :module then @graph.out_edges(node[:id], type: :contains).filter_map { @graph.node(it[:to]) }.select { it[:kind] == :constant }
      when :file
        held = @graph.nodes_in_file(node[:name]).reject { it[:kind] == :file }
        held.reject { |outer| namespace?(outer) && held.none? { %i[method constant].include?(it[:kind]) && it[:id].match?(/\A#{Regexp.escape(outer[:id])}(\.|#|::)[^:.#]+\z/) } }
      else []
      end
    end

    def usages_with_parts(node)
      own = incoming_usages(node).reject { it[:type] == :maps_to_column }
      edges = (own + parts(node).flat_map { incoming_usages(it) }).uniq
      node[:kind] == :file ? edges.reject { it[:file] == node[:name] } : edges
    end

    # An unused class's methods can't keep its file alive, so only what the file defines at the top counts.
    def outside_usages(node)
      return usages_with_parts(node).reject { inside?(node, it[:from]) } unless node[:kind] == :file

      definitions(node).flat_map { |held| outside_usages(held) }.reject { it[:file] == node[:name] }
    end

    def definitions(file) = parts(file).select { %i[class module constant view].include?(it[:kind]) }

    # One store definition gets a node per namespace it's mounted under.
    def same_store_entry(node)
      spots = node[:locations].map { it.values_at(:file, :line) }
      spots.flat_map { |file, _| @graph.nodes_in_file(file) }.uniq.select do |other|
        other[:kind] == node[:kind] && other[:id] != node[:id] && File.basename(other[:name]) == File.basename(node[:name]) && other[:locations].any? { spots.include?(it.values_at(:file, :line)) }
      end
    end

    def namespace?(node)
      node[:kind] == :module && @graph.out_edges(node[:id], type: :contains).any? { %i[class module].include?(@graph.node(it[:to])&.dig(:kind)) }
    end

    # A class referring to itself doesn't keep it alive.
    def inside?(node, id) = %i[class module].include?(node[:kind]) && id.start_with?("#{node[:id]}#", "#{node[:id]}.", "#{node[:id]}::")

    def test_file?(file) = file.to_s.match?(%r{\A(?:spec|test)/|\.(?:spec|test)\.\w+\z})

    # `RULES[country]` references RULES, not the entry it picks.
    def container_usages(node)
      @graph.in_edges(node[:id], type: :contains).filter_map { @graph.node(it[:from]) }
        .select { it[:kind] == :js_variable && it[:id] != node[:id] }
        .flat_map { incoming_usages(it) }
    end

    def all_name_only_sites(node) = [node, *(node[:kind] == :file ? definitions(node) : parts(node))].flat_map { name_only_sites(it) }

    def name_only_sites(node)
      return word_sites(node[:name].split(".").last) if node[:kind] == :column
      return word_sites(File.basename(node[:name])[/\A\w+/]) if node[:kind] == :view && node[:id].start_with?("view:app/views/layouts/")
      return js_name_only_sites(node) if node[:lang] != :ruby && %i[js_function js_variable].include?(node[:kind])
      return [] unless node[:kind] == :method && node[:lang] == :ruby

      owner = node[:props][:owner]
      related = owner ? (ancestors("rb:#{owner}") + descendants("rb:#{owner}")).map { it.delete_prefix("rb:") } : []
      (@graph.unresolved[node[:name]] || []).select { |_, _, _, receiver, _| receiver.nil? || related.include?(receiver) }
    end

    def word_sites(word)
      (@graph.word_sites[word] || []).map { |file, line| ["file:#{file}", file, line, nil, nil] }
    end

    def js_name_only_sites(node)
      @graph.in_edges("name:#{node[:name]}", type: :calls_unresolved).map { [it[:from], it[:file], it[:line], it[:props][:receiver], nil] }
    end

    def dynamically_sent?(node)
      return false unless node[:kind] == :method && node[:props][:owner]

      @dynamic_send_owners ||= @graph.nodes.values.select { it[:props][:dynamic_send] }.each_with_object({}) do |klass, owners|
        [klass[:name], *klass[:props][:ancestors], *descendants_of(klass[:name].to_s)].each { owners[it.to_s] = [owners[it.to_s], klass[:props][:dynamic_send]].compact.min_by { it == :any ? 0 : 1 } }
      end
      reach = @dynamic_send_owners[node[:props][:owner].to_s]
      reach == :any || (reach == :public && node[:props][:visibility] == :public)
    end

    def entry_point?(node)
      props = node[:props]
      name = node[:name].to_s
      return true if node[:kind] == :method && props[:visibility] == :public && props[:owner].to_s.end_with?("Controller", "Mailer", "Job", "Worker", "Tool", "Serializer", "Channel", "Preview")
      return true if %w[initialize perform call method_missing respond_to_missing? to_s as_json inspect].include?(name)
      return true if node[:lang] == :ruby && framework_entry_point?(node)
      return true if node[:lang] != :ruby && node[:locations].any? && node[:locations].all? { it[:file].to_s.match?(/\.stories\.\w+\z/) }
      return true if node[:kind] == :js_variable && vuex_section?(node)
      return true if node[:lang] != :ruby && node[:id].include?(".props.")
      return true if node[:lang] != :ruby && %w[constructor toJSON toString].include?(name)
      return true if node[:lang] != :ruby && (VUE_HOOKS.include?(name) || REACT_HOOKS.include?(name) || name.start_with?("watch:") || props[:section] == "watch")
      return true if node[:kind] == :module && name.end_with?("::ClassMethods")
      return true if node[:kind] == :table && name.match?(/\A(active_storage|action_text|action_mailbox)_/)
      return true if node[:kind] == :view && node[:name].to_s.start_with?(*GEM_VIEW_DIRS)
      return i18n_entry_point?(node) if node[:kind] == :i18n_key
      return managed_column?(node) if node[:kind] == :column
      return @graph.out_edges(node[:id]).any? || (held = definitions(node)).empty? || held.any? { entry_point?(it) } if node[:kind] == :file
      return false if USE_ONLY_KINDS.include?(node[:kind])
      return true if %i[factory table].exclude?(node[:kind]) && node[:locations].all? { it[:file].to_s.start_with?("spec/", "test/", "db/", "config/", "bin/", "(") }

      @graph.out_edges(node[:id], type: :overrides).any?
    end

    def managed_column?(node)
      name = node[:name].to_s.split(".").last
      return true if name.match?(MANAGED_COLUMN) || parts(node).empty?

      { "type" => "id", "updated_at" => "file_name", "processing" => "file_name" }.any? do |suffix, sibling|
        name.end_with?("_#{suffix}") && @graph.node?("#{node[:id].delete_suffix(suffix)}#{sibling}")
      end
    end

    def framework_entry_point?(node)
      case node[:kind]
      when :method then FRAMEWORK_METHODS.include?(node[:name]) || framework_member?(node[:props][:owner], node[:name])
      when :constant then framework_member?(*node[:name].to_s.rpartition("::").values_at(0, 2))
      when :class then ancestor_names(node).intersect?(DISCOVERED_ANCESTORS) || enumerated?(node) || constantized?(node)
      when :module then namespace?(node)
      end
    end

    def framework_member?(owner, name)
      klass = @graph.node("rb:#{owner}")
      klass && FRAMEWORK_MEMBERS.any? { |ancestor, members| members.include?(name) && ancestor_names(klass).include?(ancestor) }
    end

    # `Base.descendants` reaches every subclass.
    def enumerated?(node) = ancestor_names(node).any? { @graph.node("rb:#{it}")&.dig(:props, :enumerated) }

    # `"Rules::#{name}".constantize` reaches the classes directly under Rules.
    def constantized?(node)
      @class_patterns ||= @graph.nodes.each_value.flat_map { Array(it[:props][:class_patterns]) }.uniq.map { /\A#{Regexp.escape(it).gsub('\*', '\w+')}\z/ }
      @class_patterns.any? { node[:name].to_s.match?(it) }
    end

    def ancestor_names(node) = Array(node[:props][:ancestors]).map(&:to_s)

    # The `getters: { ... }` object itself; its entries are reported as vuex_* nodes.
    def vuex_section?(node)
      %w[state getters mutations actions].include?(node[:name].to_s) &&
        @graph.in_edges(node[:id], type: :contains).any? { |edge| @graph.in_edges(edge[:from], type: :implemented_by).any? }
    end

    def i18n_entry_point?(node)
      return true if node[:props][:subtree] || node[:props][:dynamic] || node[:props][:gem] || node[:name].match?(CONVENTIONAL_I18N)

      segments = node[:name].split(".")
      return true if (1...segments.size).any? { @graph.in_edges("i18n:#{segments.first(it).join('.')}", type: :translates).any? }

      @i18n_patterns ||= @graph.nodes.each_value.filter_map do |other|
        next unless other[:kind] == :i18n_key && other[:props][:dynamic] && other[:name].split(".").any? { it.match?(/\A[\w-]+\z/) }

        /\A#{Regexp.escape(other[:name]).gsub('\*', '[^.]*')}(\.|\z)/
      end
      @i18n_patterns.any? { node[:name].match?(it) }
    end

    def own_members(node)
      return parts(node).pluck(:id) if CONTAINER_KINDS.include?(node[:kind])
      return [] unless %i[class module vue_component js_module].include?(node[:kind])

      @graph.out_edges(node[:id], type: :contains).pluck(:to)
    end

    def impact_seeds(node)
      seeds = [node[:id]]
      seeds += own_members(node)
      seeds += @graph.in_edges(node[:id], type: :alias_of).pluck(:from)
      seeds
    end

    # Containment isn't flow: walking class → member would fake paths through every method of a referenced
    # class, so it is only followed from the start node unless asked for.
    def step_edges(id, direction, types, start: false, goal: nil)
      edges = direction == "in" ? @graph.in_edges(id) : @graph.out_edges(id)
      return edges.select { types.include?(it[:type]) } if types

      edges.reject { (it[:type] == :calls_unresolved && it[:to] != goal) || (it[:type] == :contains && !start) }
    end

    def render_tree(children, id, level, lines)
      children[id].each do |edge, other|
        lines << "#{'  ' * level}#{edge[:type]} #{other}#{" (#{edge[:file]}:#{edge[:line]})" if edge[:file]}"
        render_tree(children, other, level + 1, lines)
      end
    end

    def render_path(parents, target)
      steps = []
      edge = parents[target]
      while edge
        steps.unshift(edge)
        edge = parents[edge[:from]]
      end
      ([steps.first[:from]] + steps.map { "  -#{it[:type]}-> #{it[:to]}#{" (#{it[:file]}:#{it[:line]})" if it[:file]}" }).join("\n")
    end

    # Routes to an action the controller neither defines (in its own hierarchy) nor renders implicitly from a template.
    def dangling_routes(path_prefix, limit)
      templates = @graph.nodes.each_key.filter_map { it.delete_prefix("view:app/views/").sub(/\..*\z/, "") if it.start_with?("view:app/views/") }.to_set
      dangling = @graph.edges.select do |edge|
        next false unless edge[:type] == :routes_to

        controller, action = edge[:to].delete_prefix("rb:").split("#", 2)
        node = @graph.node("rb:#{controller}")
        next false unless node && node[:locations].any? && in_prefix?(node, path_prefix)
        next false if superclass_chain(node[:id]).drop(1).any? { !@graph.node(it)&.dig(:locations)&.any? && !it.start_with?("rb:ActionController::") }
        next false if ancestors(node[:id]).any? { @graph.node("#{it}##{action}")&.dig(:locations)&.any? }

        !templates.include?("#{controller.delete_suffix('Controller').underscore}/#{action}")
      end
      out = ["#{dangling.size} route(s) to actions with no method and no template"]
      out.concat(limited(dangling.map { "  #{it[:from]} → #{it[:to]}  (#{it[:file]}:#{it[:line]})" }, limit))
      unlinked = unlinked_routes(path_prefix) - dangling.pluck(:from)
      if unlinked.any?
        out << "#{unlinked.size} more that no code in the app links to (they may still be reached from outside, such as webhooks and emails):"
        out.concat(limited(unlinked.map { "  #{it}#{location(@graph.node(it))}" }, limit))
      end
      out.join("\n")
    end

    # One path serves several verbs, and a path helper doesn't say which it means.
    def unlinked_routes(path_prefix)
      routes = @graph.nodes.values.select { it[:kind] == :route }
      linked = routes.select { incoming_usages(it).any? }.to_set { it[:props][:path] }
      routes.reject { linked.include?(it[:props][:path]) }.select { |route| in_prefix?(route, path_prefix) || route_handlers(route).any? { in_prefix?(it, path_prefix) } }.pluck(:id)
    end

    def route_handlers(route)
      @graph.out_edges(route[:id], type: %i[routes_to references]).filter_map { @graph.node(it[:to]) }
    end

    def superclass_chain(id)
      chain = [id]
      while (parent = @graph.out_edges(chain.last, type: :inherits).first&.dig(:to)) && !chain.include?(parent)
        chain << parent
      end
      chain
    end

    def ancestors(id)
      chain = @graph.node(id)&.dig(:props, :ancestors)
      return [id] + chain.map { "rb:#{it}" } if chain

      result = [id]
      queue = [id]
      until queue.empty?
        current = queue.shift
        @graph.out_edges(current, type: %i[prepends includes inherits]).each do |edge|
          next if result.include?(edge[:to])

          result << edge[:to]
          queue << edge[:to]
        end
      end
      result
    end

    def descendants(id)
      result = []
      queue = [id]
      until queue.empty?
        current = queue.shift
        @graph.in_edges(current, type: %i[inherits includes prepends extends]).each do |edge|
          next if result.include?(edge[:from]) || edge[:from] == id

          result << edge[:from]
          queue << edge[:from]
        end
      end
      result
    end

    def edge_counts(edges) = edges.group_by { it[:type] }.map { |key, list| "#{key}=#{list.size}" }.join(" ").then { it.empty? ? "none" : it }

    def node_line(node) = "#{node[:kind]} #{node[:id]}#{location(node)}"

    def edge_line(edge, side)
      confidence = edge[:props][:confidence]
      extra = edge[:props].except(:confidence).compact.map { |key, value| "#{key}=#{value}" }.join(" ")
      "#{edge[:type]}  #{edge[side]}#{"  #{edge[:file]}:#{edge[:line]}" if edge[:file]}#{" [#{confidence}]" if confidence}#{" #{extra}" unless extra.empty?}"
    end

    def location(node)
      loc = node[:locations].first
      loc ? "  (#{loc[:file]}:#{loc[:line]})" : ""
    end

    def location_in(node, file) = node[:locations].find { it[:file] == file }

    def in_prefix?(node, prefix) = prefix.nil? || node[:locations].any? { it[:file].to_s.start_with?(prefix) }
  end
end
