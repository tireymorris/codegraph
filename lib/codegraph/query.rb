# frozen_string_literal: true

require "active_support/core_ext/enumerable"
require "active_support/core_ext/object/blank"
require_relative "conventions"
require_relative "lineage"

module Codegraph
  # Read-only questions over the graph, rendered as compact text for an LLM caller.
  class Query
    include Lineage

    USAGE_EDGES = %i[
      calls dispatches callback routes_to delegates_to alias_of super references instantiates renders mounts
      uses_route uses_factory writes_column reads_column maps_to_column imports exports listens emits commits maps_getter fetches resolves_to translates tests builds
      association includes extends prepends inherits uses_flag backed_by implemented_by
    ].freeze
    IMPACT_EDGES = (USAGE_EDGES - %i[association exports]).freeze
    EDGE_TYPES = (USAGE_EDGES + %i[contains calls_unresolved overrides]).uniq.freeze
    NODE_KINDS = %i[
      class module method constant spec factory flag view route route_helper table column i18n_key external
      vue_component vue_tag vue_event js_module js_function js_variable js_class js_type package package_export asset url name file
      vuex_module vuex_state vuex_getter vuex_mutation vuex_action
      function interface enum field
    ].freeze
    TYPE_KINDS = %i[class module interface enum js_class js_type].freeze
    # Nothing declares these in the code we index, so one that nobody uses can't be seen.
    USE_ONLY_KINDS = %i[flag external name package package_export route_helper url vue_event vue_tag].freeze
    # Nothing points at these directly, only at what they hold.
    CONTAINER_KINDS = %i[vuex_module file].freeze
    TEST_FILE = %r{\A(?:spec|test)/|\.(?:spec|test)\.\w+\z|(?:\A|/)(?:tests?|__tests__|testing)/|(?:\A|/)(?:test_\w+|conftest)\.py\z|_test\.(?:py|go|dart|exs?)\z|(?:Tests?|IT|Spec)\.(?:java|kt|cs|scala|swift|php)\z}
    ID_PREFIXES = %w[rb: js: vue: py: go: java: kt: cs: php: rs: swift: scala: dart: ex: lua: c: cpp: route: view: spec: db: factory: flag: i18n: vuex: url: pkg: file:].freeze

    class NotFound < StandardError; end

    def initialize(graph)
      @graph = graph
      @conventions = CONVENTIONS.map { it.new(graph) }.flat_map { |rules| rules.languages.map { |language| [language, rules] } }.to_h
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
      if TYPE_KINDS.include?(node[:kind])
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
        receivers = descendants_of("#{language_prefix(node[:id])}#{subclass}") << subclass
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
      return containment(node, direction) unless [*TYPE_KINDS, :external].include?(node[:kind]) || descendants(node[:id]).any?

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
      start = [source[:id], owner_of(source[:id])]
      parents = { start => nil }
      frontier = [start]
      max_depth.to_i.times do |level|
        next_frontier = []
        frontier.each do |step|
          id, owner = step
          (step_edges(id, "out", types, start: level.zero?, goal: target[:id]) + overriding(id, owner, types)).each do |edge|
            reached = [edge[:to], class_reached(edge, owner)]
            next if parents.key?(reached) || parents.key?([edge[:to], nil])

            parents[reached] = [edge, step]
            return render_path(parents, reached) if edge[:to] == target[:id]

            next_frontier << reached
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
      frontier = frontier.map { [it, owner_of(it)] }
      visited = frontier.to_set
      related = Hash.new { |known, owner| known[owner] = [owner, *ancestors(owner), *descendants(owner)].to_set { bare(it) } }
      depth.to_i.times do |level|
        next_frontier = []
        frontier.each do |id, owner|
          dependents(id).each do |edge|
            next if other_subclass?(edge, owner_of(id), owner, related)

            step = [edge[:from], class_after(edge, owner)]
            next unless visited.add?(step)

            seen[edge[:from]] ||= level + 1
            next_frontier << step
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
        kinds.include?(node[:kind]) && !node[:props][:generated_by] && node[:props][:module_function] != :copy && in_prefix?(node, path_prefix) && !entry_point?(node)
      end
      usages = candidates.index_with { |node| outside_usages(node) }
      dead = candidates.select { usages[it].empty? }
      tested = candidates.select { |node| usages[node].any? && usages[node].all? { test_file?(it[:file]) } && node[:locations].none? { test_file?(it[:file]) } && !dynamically_sent?(node) }
      dynamic, dead = dead.partition { dynamically_sent?(it) }
      vouched = tested.index_with { |node| all_name_only_sites(node).reject { test_file?(it[1]) } }.reject { |_, found| found.empty? }
      tested -= vouched.keys
      scripted = candidates.select { |node| usages[node].any? { script_file?(it[:file]) } && usages[node].all? { script_file?(it[:file]) || test_file?(it[:file]) } && !dynamically_sent?(node) }
      dead += vouched.keys
      sites = dead.index_with { |node| vouched[node] || all_name_only_sites(node) }
      definite, name_matched = dead.partition { sites[it].empty? }
      inherited, definite = definite.partition { outside_parent?(it) }
      out = ["#{definite.size} with no references at all; #{name_matched.size} more referenced only by name-matching calls on unknown receivers#{"; #{dynamic.size} more on classes that receive send/public_send with a computed name" if dynamic.any?}#{"; #{tested.size} more used only by specs" if tested.any?}#{"; #{scripted.size} more used only by scripts and migrations" if scripted.any?}#{"; #{inherited.size} more on classes whose parent is outside this code, which may call them" if inherited.any?}"]
      out.concat(limited(definite.sort_by { it[:id] }.map { "  #{it[:id]}#{location(it)}" }, limit))
      unless name_matched.empty?
        out << "name-only:"
        out.concat(limited(name_matched.sort_by { it[:id] }.map { "  #{it[:id]} (#{sites[it].size} name-only sites)#{location(it)}" }, limit))
      end
      if tested.any?
        out << "spec-only:"
        out.concat(limited(tested.sort_by { it[:id] }.map { "  #{it[:id]}#{location(it)}" }, limit))
      end
      if scripted.any?
        out << "script-only:"
        out.concat(limited(scripted.sort_by { it[:id] }.map { "  #{it[:id]}#{location(it)}" }, limit))
      end
      if dynamic.any?
        out << "dynamic send:"
        out.concat(limited(dynamic.sort_by { it[:id] }.map { "  #{it[:id]}#{location(it)}" }, limit))
      end
      if inherited.any?
        out << "outside parent:"
        out.concat(limited(inherited.sort_by { it[:id] }.map { "  #{it[:id]}#{location(it)}" }, limit))
      end
      others = other_callables(kinds)
      out << "Not covered by kind #{kinds.join(', ')}: #{others.map { |other, count| "#{count} #{other}" }.join(', ')}. Ask again with that kind." if others.any?
      use_only = kinds & USE_ONLY_KINDS
      out << "#{use_only.join(', ')} nodes are only known from their uses, so one that nothing uses can't be listed." if use_only.any?
      out.join("\n")
    end

    def outline(file:)
      file = indexed_file(file)
      nodes = @graph.nodes_in_file(file).reject { it[:kind] == :file }
      return "Nothing indexed for #{file}." if nodes.empty?

      nodes.flat_map { |node| node[:locations].select { it[:file] == file }.map { [it, node] } }.sort_by { |spot, _| spot[:line] || 0 }.map do |spot, node|
        "#{spot[:line]}#{"-#{spot[:end_line]}" if spot[:end_line]}  #{node[:kind]} #{node[:id]}"
      end.join("\n")
    end

    def stats
      stats = @graph.stats
      ["nodes: #{stats[:nodes]}, edges: #{stats[:edges]}, unresolved call sites: #{@graph.unresolved.values.sum(&:size)}",
       *unresolved_kinds,
       "node kinds: #{stats[:node_kinds].map { |key, value| "#{key}=#{value}" }.join(' ')}",
       "edge types: #{stats[:edge_types].map { |key, value| "#{key}=#{value}" }.join(' ')}",
       "call confidence: #{@graph.edges.select { it[:type] == :calls }.group_by { it[:props][:confidence] }.map { |key, list| "#{key}=#{list.size}" }.join(' ')}"].join("\n")
    end

    def resolve(target)
      target = target.to_s.strip
      return @graph.node(target) if @graph.node?(target)

      ID_PREFIXES.each do |prefix|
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
    # Most unresolved calls go to a framework; only the last kind can hide a use of the project's own code.
    def unresolved_kinds
      kinds = @graph.unresolved.flat_map do |key, sites|
        language, name = key.include?(":") ? key.split(":", 2) : ["rb", key]
        ours = @graph.nodes_named(name).any? { %i[method function].include?(it[:kind]) && it[:name] == name && it[:id].start_with?("#{language}:") && !it[:id].include?("@") }
        sites.map { |site| unresolved_kind(ours, site[3]) }
      end.tally
      return [] if kinds.empty?

      ["of those: #{kinds.fetch(:not_ours, 0)} call a name the project doesn't define, #{kinds.fetch(:other_class, 0)} are on a known class that doesn't define it, " \
        "#{kinds.fetch(:unknown, 0)} share a name with the project's code on an unknown receiver"]
    end

    def unresolved_kind(ours, receiver)
      return :not_ours unless ours

      receiver ? :other_class : :unknown
    end

    def known_kinds(kind)
      kinds = Array(kind).map(&:to_sym)
      check_known("kind", kinds, NODE_KINDS)
    end

    # Languages differ in what they call a function, and someone asking about methods likely means those too.
    def other_callables(kinds)
      return {} unless kinds == [:method]

      @graph.nodes.each_value.pluck(:kind).tally.slice(:function, :js_function)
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
      owner, separator, name = target.rpartition(/[#.]/)
      klass = class_named(owner)
      if klass && klass[:props][:ancestors]
        ancestors(klass[:id]).drop(1).each do |ancestor|
          found = @graph.node("#{ancestor}#{separator}#{name}")
          return found if found
        end
      end
      nil
    end

    def class_named(name)
      return if name.empty?

      [name, *ID_PREFIXES.map { "#{it}#{name}" }].each { return @graph.node(it) if TYPE_KINDS.include?(@graph.node(it)&.dig(:kind)) }
      nil
    end

    def inherited_owner(target, node)
      return unless node[:kind] == :method && (klass = class_named(target.to_s.rpartition(/[#.]/).first))

      bare(klass[:id]) unless node[:id].start_with?("#{klass[:id]}#", "#{klass[:id]}.")
    end

    def descendants_of(id)
      found = []
      queue = [id]
      while (current = queue.shift)
        @graph.in_edges(current, type: :inherits).each do |edge|
          next if found.include?(bare(edge[:from]))

          found << bare(edge[:from])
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

      ids = module_function_ids(node)
      edges = ids.flat_map { @graph.in_edges(it) }.select { USAGE_EDGES.include?(it[:type]) && ids.exclude?(it[:from]) }
      edges += @graph.in_edges(node[:id].sub(/\Avue:/, "js:"), type: :imports) if node[:kind] == :vue_component
      # A component's module exporting it isn't a use; importing that module is.
      edges.reject! { it[:type] == :exports && it[:from] == node[:id].sub(/\Avue:/, "js:") } if node[:kind] == :vue_component
      edges += container_usages(node) if node[:kind] == :js_variable
      edges += indexed_usages(node) if node[:kind] == :js_function
      if node[:kind] == :method && node[:props][:owner]
        owner_chain = ancestors(owner_id(node)).map { bare(it) }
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

    # `module_function` defines a method twice: once on the module, once for classes that include it.
    def module_function_ids(node)
      return [node[:id]] unless node[:props][:module_function]

      %w[. #].map { "#{owner_id(node)}#{it}#{node[:name]}" }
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

    def dependents(id)
      node = @graph.node(id)
      found = @graph.in_edges(id).select { IMPACT_EDGES.include?(it[:type]) || edge_to_name?(it) }
      node ? found | incoming_usages(node).select { IMPACT_EDGES.include?(it[:type]) } : found
    end

    def owner_of(id)
      node = @graph.node(id)
      owner_id(node) if node && node[:props][:owner]
    end

    # A base class's method is called on all its subclasses; calls on ones unrelated to `owner` don't matter.
    def other_subclass?(edge, base, owner, related)
      return false if base.nil? || base == owner

      receiver = edge[:type] == :super ? owner_of(edge[:from])&.then { bare(it) } : edge[:props][:receiver]
      receiver.present? && related[base].include?(receiver) && related[owner].exclude?(receiver)
    end

    # A base method calling its own method still runs on the subclass the walk came from.
    def class_after(edge, owner)
      caller_owner = owner_of(edge[:from])
      on_self = caller_owner && edge[:props][:receiver] == bare(caller_owner)
      on_self && owner && ancestors(owner).include?(caller_owner) ? owner : caller_owner
    end

    def edge_to_name?(edge) = edge[:to].start_with?("name:")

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

    def definitions(file) = parts(file).select { %i[class module constant view interface enum function].include?(it[:kind]) }

    # One store definition gets a node per namespace it's mounted under.
    def same_store_entry(node)
      spots = node[:locations].map { it.values_at(:file, :line) }
      spots.flat_map { |file, _| @graph.nodes_in_file(file) }.uniq.select do |other|
        other[:kind] == node[:kind] && other[:id] != node[:id] && File.basename(other[:name]) == File.basename(node[:name]) && other[:locations].any? { spots.include?(it.values_at(:file, :line)) }
      end
    end

    # A class referring to itself doesn't keep it alive.
    def inside?(node, id) = TYPE_KINDS.include?(node[:kind]) && id.start_with?("#{node[:id]}#", "#{node[:id]}.", "#{node[:id]}::")

    def test_file?(file) = file.to_s.match?(TEST_FILE)

    # `RULES[country]` references RULES, not the entry it picks.
    def container_usages(node)
      @graph.in_edges(node[:id], type: :contains).filter_map { @graph.node(it[:from]) }
        .select { it[:kind] == :js_variable && it[:id] != node[:id] }
        .flat_map { incoming_usages(it) }
    end

    # `RULES[country].check()` may call the `check` of any entry.
    def indexed_usages(node)
      holder = node
      seen = [node]
      while (holder = @graph.in_edges(holder[:id], type: :contains).filter_map { @graph.node(it[:from]) }.find { it[:kind] == :js_variable && seen.exclude?(it) })
        seen << holder
        return @graph.in_edges(holder[:id]).select { USAGE_EDGES.include?(it[:type]) } if holder[:props][:indexed]
      end
      []
    end

    def all_name_only_sites(node) = [node, *(node[:kind] == :file ? definitions(node) : parts(node))].flat_map { name_only_sites(it) }

    def name_only_sites(node)
      return word_sites(node[:name].split(".").last) if node[:kind] == :column
      return word_sites(File.basename(node[:name])[/\A\w+/]) if node[:kind] == :view && node[:id].start_with?("view:app/views/layouts/")
      return js_name_only_sites(node) if node[:lang] != :ruby && %i[js_function js_variable].include?(node[:kind])
      return source_name_only_sites(node) if %i[method function].include?(node[:kind]) && node[:lang] != :ruby
      return [] unless node[:kind] == :method

      owner = node[:props][:owner]
      related = owner ? (ancestors(owner_id(node)) + descendants(owner_id(node))).map { bare(it) } : []
      (@graph.unresolved[node[:name]] || []).select { |_, _, _, receiver, _| receiver.nil? || related.include?(receiver) }
    end

    def source_name_only_sites(node)
      return [] unless node[:kind] == :method || node[:props][:extends]

      related = node[:props][:owner] ? (ancestors(owner_id(node)) + descendants(owner_id(node))).map { bare(it) } : []
      (@graph.unresolved["#{language_prefix(node[:id])}#{node[:name]}"] || []).select { |_, _, _, receiver, _| receiver.nil? || related.include?(receiver) }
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
        [klass[:name], *klass[:props][:ancestors], *descendants_of(klass[:id])].each { owners[it.to_s] = [owners[it.to_s], klass[:props][:dynamic_send]].compact.min_by { it == :any ? 0 : 1 } }
      end
      reach = @dynamic_send_owners[node[:props][:owner].to_s]
      reach == :any || (reach == :public && node[:props][:visibility] == :public)
    end

    # A library may call a method its base class declares; only some languages make you mark those.
    def outside_parent?(node)
      return false unless node[:kind] == :method && @conventions[node[:lang]].respond_to?(:outside_parent?)

      @conventions[node[:lang]].outside_parent?(node)
    end

    # Run by hand or once, so being used there doesn't keep code alive.
    def script_file?(file) = file.to_s.match?(%r{\A(scripts?|db)/})

    def entry_point?(node)
      return true if @conventions[node[:lang]]&.entry_point?(node)
      return false if (USE_ONLY_KINDS + %i[i18n_key column]).include?(node[:kind])
      return @graph.out_edges(node[:id]).any? || (held = definitions(node)).empty? || held.any? { entry_point?(it) } if node[:kind] == :file
      return true if %i[factory table].exclude?(node[:kind]) && node[:locations].all? { it[:file].to_s.start_with?("spec/", "test/", "config/", "bin/", "dev/", "(") || script_file?(it[:file]) }

      @graph.out_edges(node[:id], type: :overrides).any?
    end

    def own_members(node)
      return parts(node).pluck(:id) if CONTAINER_KINDS.include?(node[:kind])
      return [] unless [*TYPE_KINDS, :vue_component, :js_module].include?(node[:kind])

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

    # The class a call runs on. A base method calling its own method stays on the subclass the path came through.
    def class_reached(edge, owner)
      return owner_of(edge[:to]) if edge[:type] == :overridden_by
      return owner || owner_of(edge[:from]) if %i[overrides super].include?(edge[:type])

      receiver = edge[:props][:receiver] or return
      caller_owner = owner_of(edge[:from])
      on_self = owner && caller_owner && receiver == bare(caller_owner) && ancestors(owner).include?(caller_owner)
      on_self ? owner : "#{language_prefix(edge[:to])}#{receiver}"
    end

    # A call to a base class's method runs the version of the class it was made on, or any subclass's when that's unknown.
    def overriding(id, owner, types)
      return [] unless types.nil? || types.include?(:calls)

      edges = @graph.in_edges(id, type: :overrides)
      edges = edges.select { related_classes(owner).include?(owner_of(it[:from])) } if owner && edges.any?
      edges.map do |edge|
        spot = @graph.node(edge[:from])&.dig(:locations, 0) || {}
        { from: id, to: edge[:from], type: :overridden_by, file: spot[:file], line: spot[:line], props: {} }
      end
    end

    def related_classes(owner) = (@related_classes ||= {})[owner] ||= [owner, *ancestors(owner), *descendants(owner)].to_set

    def render_path(parents, target)
      steps = []
      while (edge, target = parents[target])
        steps.unshift(edge)
      end
      ([steps.first[:from]] + steps.map { "  -#{it[:type]}-> #{it[:to]}#{" (#{it[:file]}:#{it[:line]})" if it[:file]}" }).join("\n")
    end

    def dangling_routes(path_prefix, limit)
      dangling = @graph.edges.select do |edge|
        next false unless edge[:type] == :routes_to

        handler = @graph.node(edge[:to].split("#").first)
        handler && in_prefix?(handler, path_prefix) && !@conventions[handler[:lang]]&.routed?(edge)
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

    def in_prefix?(node, prefix) = prefix.nil? || node[:locations].any? { it[:file].to_s.start_with?(prefix) }
  end
end
