require "json"
require "open3"
require_relative "support/source_tree"

RSpec.describe "exe/codegraph" do
  subject { run(*arguments) }

  let(:root) { Dir.mktmpdir }
  let(:input) { "" }

  before { write_sources(root, "shop.rb" => "class Shop\n  def pay = settle\n  def again = settle\n  def settle = 1\nend\n") }

  after { FileUtils.remove_entry(root) }

  def run(*)
    out, err, status = Open3.capture3({ "CODEGRAPH_ROOT" => root }, File.expand_path("../exe/codegraph", __dir__), *, stdin_data: input)
    { out:, err:, status: status.exitstatus }
  end

  context "with index" do
    let(:arguments) { %w[index] }

    it "writes the graph to the project's cache" do
      expect(subject).to include(status: 0, err: /indexed in/)
      expect(File.file?(File.join(root, "tmp/codegraph/graph.bin"))).to be true
    end
  end

  context "with stats" do
    let(:arguments) { %w[stats] }

    it { is_expected.to include(status: 0, out: /method/) }
  end

  context "with a query" do
    let(:arguments) { %w[query references target=rb:Shop#settle types=calls,references include_name_only=true limit=1] }

    it "turns key=value pairs into the tool's lists, flags and numbers" do
      expect(subject).to include(status: 0, out: include("(limit 1)", "name-only"))
    end
  end

  context "with mcp" do
    let(:arguments) { %w[mcp] }
    let(:input) { "#{JSON.generate(jsonrpc: '2.0', id: 1, method: 'ping')}\n" }

    it "serves requests from standard input until it closes" do
      expect(subject).to include(status: 0, out: "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n")
    end
  end

  context "with an unknown command" do
    let(:arguments) { %w[explode] }

    it { is_expected.to include(status: 1, err: /\Ausage: codegraph/) }
  end
end
