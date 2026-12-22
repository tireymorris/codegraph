require_relative "../support/source_tree"
require_relative "../../benchmark/compiler_answers"
require_relative "../../benchmark/comparison"
require_relative "../../benchmark/route_check"
require_relative "../../benchmark/tool_check"

RSpec.describe Codegraph::Benchmark do
  def answers(uses) = Codegraph::Benchmark::CompilerAnswers.new("files" => ["a.py"], "definitions" => [["pay", 0, 1, true], ["settle", 0, 3, true]], "uses" => uses)

  def result(**changes)
    { "seconds" => 4.0, "nodes" => { "method" => 10 }, "links" => { "calls exact" => 20, "calls heuristic" => 9 }, "compiler" => { "uses" => 100, "found" => 99, "exact_wrong" => 0 },
      "routes" => { "declared" => 5, "missed" => ["a.py:1 x"] }, "tools" => { "calls" => 50, "problems" => [] } }.merge(changes.transform_keys(&:to_s))
  end

  def regressions(**) = Codegraph::Benchmark::Comparison.new(result, result(**)).regressions

  it "scores links against what the compiler says" do
    graph = build_graph("a.py" => "def pay():\n    settle()\ndef settle():\n    other()\n")

    expect(answers([[1, 0, 2], [0, 0, 4]]).score(graph)).to include("uses" => 2, "found" => 1, "exact_wrong" => 0, "missed" => ["a.py:4 pay"])
  end

  it "counts an exact link the compiler sends elsewhere as wrong" do
    graph = build_graph("a.py" => "def pay():\n    settle()\ndef settle():\n    pass\n")
    graph.add_node("py:b.settle", kind: :function, name: "settle", lang: :python, file: "b.py", line: 1)
    graph.add_edge("py:a.settle", "py:b.settle", :calls, file: "a.py", line: 4, confidence: :exact)

    expect(answers([[1, 0, 4]]).score(graph)["exact_wrong"]).to eq 1
  end

  it "scores a getter that Lombok writes by its field, a constructor by its class, and nothing no one wrote" do
    graph = build_graph("Post.java" => "@Data\nclass Post {\n  private String title;\n}\nclass Page {\n  String show(Post post) {\n    return post.getTitle() + post.canEqual(new Post());\n  }\n}\n")
    definitions = [["getTitle", 0, 1, true, true], ["canEqual", 0, 1, true, true], ["Post", 0, 2, true]]
    said = Codegraph::Benchmark::CompilerAnswers.new("files" => ["Post.java"], "definitions" => definitions, "uses" => [[0, 0, 7], [1, 0, 7], [2, 0, 7]])

    expect(said.score(graph)).to include("uses" => 2, "found" => 2, "exact_wrong" => 0)
  end

  it "accepts an equal or better result" do
    expect(regressions).to be_empty
    expect(regressions(seconds: 5.9, nodes: { "method" => 11 }, compiler: { "uses" => 100, "found" => 100, "exact_wrong" => 0 }, routes: { "declared" => 5, "missed" => [] })).to be_empty
  end

  {
    "fewer items" => [{ nodes: { "method" => 9 } }, "method items: 10 → 9"],
    "fewer exact links" => [{ links: { "calls exact" => 19, "calls heuristic" => 9 } }, "calls exact links: 20 → 19"],
    "fewer uses found" => [{ compiler: { "uses" => 100, "found" => 98, "exact_wrong" => 0 } }, "uses found: 99.0% → 98.0%"],
    "a new wrong link" => [{ compiler: { "uses" => 100, "found" => 99, "exact_wrong" => 1 } }, "wrong exact links: 0 → 1"],
    "a lost route" => [{ routes: { "declared" => 5, "missed" => ["a.py:1 x", "a.py:9 y"] } }, "route no longer found: a.py:9 y"],
    "a tool problem" => [{ tools: { "calls" => 50, "problems" => ["crash: impact py:a"] } }, "crash: impact py:a"]
  }.each do |change, (result, message)|
    it "reports #{change}" do
      expect(regressions(**result)).to eq [message]
    end
  end

  it "lets name-only guesses go" do
    expect(regressions(links: { "calls exact" => 20 })).to be_empty
  end

  it "reports slow indexing apart from the rest" do
    comparison = Codegraph::Benchmark::Comparison.new(result, result(seconds: 6.5))
    expect(comparison.regressions).to be_empty
    expect(comparison.slower).to eq "indexing: 4.0s → 6.5s"
  end

  describe "what was lost" do
    let(:before) { build_graph("a.py" => "def pay():\n    settle()\ndef settle(): pass\ndef gone(): pass\n") }

    it "names the items that went" do
      after = build_graph("a.py" => "def pay():\n    settle()\ndef settle(): pass\n")

      expect(Codegraph::Benchmark::Comparison.lost(before, after)).to eq ["item py:a.gone"]
    end

    it "leaves out a link that moved to a closer function" do
      moved = Marshal.load(Marshal.dump(before))
      moved.edges.find { it[:type] == :calls }[:from] = "py:a.pay.inner"

      expect(Codegraph::Benchmark::Comparison.lost(before, moved)).to be_empty
    end
  end

  it "lists declared routes that have no route item" do
    Dir.mktmpdir do |root|
      File.write(File.join(root, "a.py"), "@app.get('/a')\ndef a(): pass\n#{"\n" * 9}@app.get('/b')\ndef b(): pass\n")
      system("git", "-C", root, "init", "-q") && system("git", "-C", root, "add", ".")
      graph = Codegraph::Graph.new
      graph.add_node("route:GET /a", kind: :route, name: "GET /a", lang: :python, file: "a.py", line: 1)

      expect(Codegraph::Benchmark::RouteCheck.new(root, "pattern" => '^@app\.get\(', "files" => [".py"]).run(graph)).to eq("declared" => 2, "missed" => ["a.py:12 @app.get('/b')"])
    end
  end

  it "finds answers that contradict each other" do
    graph = build_graph("a.py" => "def pay():\n    settle()\ndef settle(): pass\n")
    expect(Codegraph::Benchmark::ToolCheck.new(graph).run["problems"]).to be_empty

    graph.add_edge("py:a.pay", "py:a.missing", :calls, file: "a.py", line: 2)
    expect(Codegraph::Benchmark::ToolCheck.new(graph).run["problems"]).to include "link to a missing item: py:a.pay calls py:a.missing"
  end
end
