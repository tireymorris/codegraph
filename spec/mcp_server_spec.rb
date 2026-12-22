require "codegraph/mcp_server"
require_relative "support/source_tree"

RSpec.describe Codegraph::McpServer do
  let(:root) { Dir.mktmpdir }
  let(:server) { described_class.new(root:) }

  before do
    allow($stderr).to receive_messages(puts: nil, write: nil)
    write_sources(root, "shop.rb" => "class Shop\n  def pay = settle\n  def settle = 1\nend\n")
  end

  after { FileUtils.remove_entry(root) }

  def request(method, params = {}) = { "jsonrpc" => "2.0", "id" => 7, "method" => method, "params" => params }

  def call(tool, **arguments) = server.handle(request("tools/call", "name" => tool, "arguments" => arguments.transform_keys(&:to_s)))[:result]

  def text(result) = result[:content].sole[:text]

  describe "#run" do
    subject { output.string.lines.map { JSON.parse(it) } }

    let(:server) { described_class.new(root:, input: StringIO.new(input), output:) }
    let(:output) { StringIO.new }
    let(:input) { "#{JSON.generate(request('ping'))}\n" }

    before { server.run }

    it { is_expected.to eq [{ "jsonrpc" => "2.0", "id" => 7, "result" => {} }] }

    context "with a line that isn't JSON" do
      let(:input) { "{oops\n#{super()}" }

      it "reports a parse error and answers the next request" do
        expect(subject).to match [{ "jsonrpc" => "2.0", "id" => nil, "error" => { "code" => -32_700, "message" => /oops/ } }, include("id" => 7, "result" => {})]
      end
    end

    context "with a message that isn't an object" do
      let(:input) { "[]\n#{super()}" }

      it "rejects it and answers the next request" do
        expect(subject).to match [{ "jsonrpc" => "2.0", "id" => nil, "error" => { "code" => -32_600, "message" => "A request must be an object" } }, include("id" => 7, "result" => {})]
      end
    end

    context "with params that aren't an object" do
      let(:input) { "#{JSON.generate(request('tools/call', ['stats']))}\n#{super()}" }

      it "rejects them and answers the next request" do
        expect(subject).to match [{ "jsonrpc" => "2.0", "id" => 7, "error" => { "code" => -32_602, "message" => "params must be an object" } }, include("id" => 7, "result" => {})]
      end
    end

    context "with a tool that breaks on its arguments" do
      let(:input) { "#{JSON.generate(request('tools/call', 'name' => 'describe', 'arguments' => ['Shop']))}\n#{super()}" }

      it "reports an internal error and answers the next request" do
        expect(subject).to match [{ "jsonrpc" => "2.0", "id" => 7, "error" => include("code" => -32_603) }, include("id" => 7, "result" => {})]
      end
    end

    context "with blank lines and notifications" do
      let(:input) { "\n#{JSON.generate('jsonrpc' => '2.0', 'method' => 'notifications/initialized')}\n" }

      it { is_expected.to be_empty }
    end
  end

  describe "#handle" do
    it "agrees to the protocol version the client asks for" do
      result = server.handle(request("initialize", "protocolVersion" => "2024-11-05"))[:result]

      expect(result).to include(protocolVersion: "2024-11-05", capabilities: { tools: {} }, serverInfo: include(name: "codegraph"))
    end

    it "offers its own protocol version to a client that names none" do
      expect(server.handle(request("initialize"))[:result]).to include(protocolVersion: "2025-06-18")
    end

    it "rejects a method it doesn't know" do
      expect(server.handle(request("resources/list"))).to eq(jsonrpc: "2.0", id: 7, error: { code: -32_601, message: "Unknown method resources/list" })
    end

    it "lists every tool as read-only, with the arguments it requires" do
      tools = server.handle(request("tools/list"))[:result][:tools]

      expect(tools.pluck(:name)).to contain_exactly("search", "describe", "references", "outgoing", "hierarchy", "members", "traverse", "path", "impact", "unused", "outline", "stats", "reindex")
      expect(tools).to all include(annotations: { readOnlyHint: true })
      expect(tools.find { it[:name] == "path" }[:inputSchema]).to include(type: "object", required: %w[from to])
    end

    it "accepts every argument its tools advertise" do
      examples = { query: "Shop", kind: "class", target: "rb:Shop", start: "rb:Shop", from: "rb:Shop#pay", to: "rb:Shop#settle", types: ["calls"], limit: 5, depth: 2, max_depth: 2, file: "shop.rb", path_prefix: "shop",
                   include_name_only: true, include_generated: true, inherited: true }
      tools = server.handle(request("tools/list"))[:result][:tools]
      failed = tools.select do |tool|
        arguments = tool[:inputSchema][:properties].to_h { |name, schema| [name, schema[:enum]&.first || examples.fetch(name)] }
        call(tool[:name], **arguments)[:isError]
      end

      expect(failed.pluck(:name)).to eq []
    end
  end

  describe "tool calls" do
    it "answers with the text of the query" do
      result = call("references", target: "rb:Shop#settle")

      expect(text(result)).to include("rb:Shop#pay", "shop.rb:2")
      expect(result).not_to have_key(:isError)
    end

    {
      "a tool that doesn't exist" => ["drop", {}, "Unknown tool drop"],
      "a target that isn't in the graph" => ["describe", { target: "rb:Missing" }, /rb:Missing/],
      "a missing argument" => ["path", { from: "rb:Shop" }, /missing keyword: :to/]
    }.each do |problem, (tool, arguments, message)|
      it "reports #{problem} as a tool error" do
        expect(call(tool, **arguments)).to match(content: [{ type: "text", text: message }], isError: true)
      end
    end
  end

  describe "keeping up with the code" do
    let(:clock) { { now: 100.0 } }

    before do
      allow(Process).to receive(:clock_gettime) { clock[:now] }
      call("stats")
      write_sources(root, "refund.rb" => "class Refund\nend\n")
    end

    it "rebuilds and says so once the check is due" do
      clock[:now] += 5

      expect(text(call("search", query: "Refund"))).to start_with("(graph rebuilt: watched files changed)").and include("rb:Refund")
    end

    it "keeps answering from the graph it has until then" do
      clock[:now] += 4.9

      expect(text(call("search", query: "Refund"))).not_to include("rb:Refund")
    end

    it "rebuilds at once when asked to" do
      expect(text(call("reindex"))).to start_with "Reindexed."
      expect(text(call("search", query: "Refund"))).to include("rb:Refund")
    end

    context "when nothing has changed" do
      before { FileUtils.rm(File.join(root, "refund.rb")) }

      it "keeps the graph" do
        clock[:now] += 5

        expect(text(call("search", query: "Shop"))).not_to include("rebuilt")
      end
    end
  end
end
