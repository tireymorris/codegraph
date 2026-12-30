# frozen_string_literal: true

require "json"
require_relative "indexer"
require_relative "query"

module Codegraph
  # Minimal MCP (JSON-RPC 2.0 over newline-delimited stdio) exposing Query as read-only tools. The graph
  # is rebuilt lazily when watched files change (checked at most every STALE_CHECK seconds).
  class McpServer
    PROTOCOL_VERSION = "2025-06-18"
    STALE_CHECK = 5
    TYPES_DOC = "Edge types to follow (e.g. calls, references, routes_to, renders, imports, dispatches, callback, " \
      "association, inherits, includes, fetches, resolves_to, mounts, emits, listens). Omit for all."
    TARGET_DOC = "Node id (rb:Foo::Bar, rb:Foo#bar, rb:Foo.bar, js:<path>, js:<path>#name, vue:<path>, py:pkg.mod.Class#method, " \
      "java:com.app.Class#method, go:pkg.Type#Method, route:GET /path, view:<path>, db:table, factory:name, i18n:key) or a name to resolve. " \
      "Other languages work the same way: kt, scala, cs, php, rs, swift, dart, ex, lua, c, cpp."

    LIMIT = { type: "integer", description: "Cap on listed rows (per section). Omit for all; a capped list says how many it left out." }.freeze

    TOOLS = [
      ["search", "Find symbols (classes, methods, components, routes, tables, …) by name or id fragment.",
       { query: { type: "string" }, kind: { type: "string", description: "Optional node kind filter (class, module, interface, method, function, route, vue_component, js_function, table, …)" }, limit: LIMIT }, %w[query]],
      ["describe", "Show a node: locations, props, ancestors (classes), edge counts in/out.",
       { target: { type: "string", description: TARGET_DOC } }, %w[target]],
      ["references", "Who uses this node (callers, referrers, routes, renders, importers…); for a file or Vuex module, who uses what it defines. Gives file:line and confidence (exact/inferred/heuristic). include_name_only adds call sites whose receiver type couldn't be inferred but whose method name matches.",
       { target: { type: "string", description: TARGET_DOC }, types: { type: "array", items: { type: "string" }, description: TYPES_DOC }, include_name_only: { type: "boolean" }, limit: LIMIT }, %w[target]],
      ["outgoing", "What this node uses (callees, referenced constants, rendered views, imports…).",
       { target: { type: "string", description: TARGET_DOC }, types: { type: "array", items: { type: "string" }, description: TYPES_DOC }, limit: LIMIT }, %w[target]],
      ["hierarchy", "What is above and below a node: ancestors (method resolution order) and descendants/includers of a class or module, overrides of a method, and for anything else what contains it and what it contains.",
       { target: { type: "string", description: TARGET_DOC }, direction: { type: "string", enum: %w[up down both] } }, %w[target]],
      ["members", "Methods/constants/nested classes of a class or module (or the columns of a table, the entries of a Vuex module, the definitions in a file), including ones Rails generates (associations, columns, scopes, enums, delegates). inherited=true walks the ancestor chain.",
       { target: { type: "string", description: TARGET_DOC }, inherited: { type: "boolean" }, include_generated: { type: "boolean" } }, %w[target]],
      ["traverse", "Breadth-first walk from a node along chosen edge types (direction out or in), e.g. transitive callees, or route → action → view → pack → components.",
       { start: { type: "string", description: TARGET_DOC }, types: { type: "array", items: { type: "string" }, description: TYPES_DOC }, direction: { type: "string", enum: %w[out in] }, depth: { type: "integer" }, limit: LIMIT }, %w[start]],
      ["path", "Shortest path between two nodes following outgoing edges (e.g. does controller action X ever reach service Y?).",
       { from: { type: "string" }, to: { type: "string" }, types: { type: "array", items: { type: "string" }, description: TYPES_DOC }, max_depth: { type: "integer" } }, %w[from to]],
      ["impact", "Change impact: everything that transitively depends on a node (callers, routes, views, specs, components), grouped by kind with hop distance.",
       { target: { type: "string", description: TARGET_DOC }, depth: { type: "integer" }, limit: LIMIT }, %w[target]],
      ["unused", "Dead-code candidates: definitions with no incoming usage edges (entry points like controller actions, jobs, overrides excluded), split into truly unreferenced, name-matched only (same name called on an unknown receiver, or a column or layout whose name code spells as a symbol or string), used only by specs, used only by scripts and migrations, and methods a parent class outside the code may call. Languages differ in what a function is: also ask for kind function or js_function.",
       { kind: { type: "string", description: "method (default), function, class, module, interface, js_function, vue_component, constant, factory, i18n_key, vuex_getter, table (no model), column, file, view, flag…; \"route\" lists routes to controller actions that have no method or template, then routes no code links to" }, path_prefix: { type: "string" }, limit: LIMIT }, []],
      ["outline", "Every indexed definition in a file with line ranges.",
       { file: { type: "string", description: "Repo-relative path" } }, %w[file]],
      ["stats", "Graph size, node kinds, edge types and call-resolution confidence breakdown.", {}, []],
      ["reindex", "Force a rebuild of the graph now.", {}, []]
    ].freeze

    def initialize(root:, input: $stdin, output: $stdout)
      @root = root
      @input = input
      @output = output
      @indexer = Indexer.new(root:)
      @checked_at = 0.0
    end

    def run
      @output.sync = true
      @input.each_line do |line|
        next if line.strip.empty?

        message = JSON.parse(line)
        response = handle(message)
        @output.puts(JSON.generate(response)) if response
      rescue JSON::ParserError => e
        @output.puts(JSON.generate(failure(nil, -32_700, e.message)))
      end
    end

    def handle(message)
      return failure(nil, -32_600, "A request must be an object") unless message.is_a?(Hash)

      id = message["id"]
      return nil if id.nil?

      params = message["params"] || {}
      return failure(id, -32_602, "params must be an object") unless params.is_a?(Hash)

      result =
        case message["method"]
        when "initialize"
          { protocolVersion: params["protocolVersion"] || PROTOCOL_VERSION, capabilities: { tools: {} },
            serverInfo: { name: "codegraph", version: "1.0.0" } }
        when "ping" then {}
        when "tools/list" then { tools: TOOLS.map { |name, description, properties, required| tool_schema(name, description, properties, required) } }
        when "tools/call" then call_tool(params["name"], params["arguments"] || {})
        else return failure(id, -32_601, "Unknown method #{message['method']}")
        end
      { jsonrpc: "2.0", id:, result: }
    rescue StandardError => e
      warn e.full_message
      failure(id, -32_603, "#{e.class}: #{e.message}")
    end

    private
    def failure(id, code, message) = { jsonrpc: "2.0", id:, error: { code:, message: } }

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def tool_schema(name, description, properties, required)
      { name:, description:, inputSchema: { type: "object", properties:, required: }, annotations: { readOnlyHint: true } }
    end

    def call_tool(name, arguments)
      note = refresh(force: name == "reindex")
      text =
        case name
        when "reindex" then "Reindexed.\n#{query.stats}"
        when "stats" then query.stats
        else
          raise Query::NotFound, "Unknown tool #{name}" unless TOOLS.any? { it.first == name }

          query.public_send(name, **arguments.transform_keys(&:to_sym))
        end
      { content: [{ type: "text", text: [note, text].compact.join("\n") }] }
    rescue Query::NotFound, ArgumentError => e
      { content: [{ type: "text", text: e.message }], isError: true }
    end

    def refresh(force: false)
      if force
        build_note(@indexer.build)
        return nil
      end

      if @graph.nil?
        @graph = @indexer.load_or_build
        @query = nil
        @checked_at = monotonic
        return nil
      end
      return nil if monotonic - @checked_at < STALE_CHECK

      @checked_at = monotonic
      return nil if @graph.fingerprint == @indexer.fingerprint

      build_note(@indexer.build)
    end

    def build_note(graph)
      @graph = graph
      @query = nil
      "(graph rebuilt: watched files changed)"
    end

    def query = @query ||= Query.new(@graph)
  end
end
