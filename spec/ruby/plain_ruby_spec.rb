require_relative "../support/source_tree"

RSpec.describe "Projects that aren't Rails" do
  it "reads Ruby files wherever they are" do
    graph = build_graph("shop.rb" => "class Shop\n  def pay = settle\n  def settle; end\nend\n", "tools/run.rb" => "Shop.new.pay\n", "vendor/x.rb" => "class Vendored; end\n")
    expect(graph.out_edges("rb:Shop#pay", type: :calls).pluck(:to)).to eq ["rb:Shop#settle"]
    expect(graph.in_edges("rb:Shop#pay", type: :calls).pluck(:file)).to eq ["tools/run.rb"]
    expect(graph.node?("rb:Vendored")).to be false
  end

  it "adds nothing of Rails to a project without Ruby" do
    expect(build_graph("a.py" => "def pay(): pass\n").nodes.keys).to contain_exactly("file:a.py", "py:a.pay")
  end

  it "reads a string that isn't valid UTF-8" do
    graph = build_graph("shop.rb" => "class Shop\n  def pay = settle(\"\\xff\", '\\xff')\n  def settle(*); end\nend\nputs \"A\\xffB\"\n")
    expect(graph.out_edges("rb:Shop#pay", type: :calls).pluck(:to)).to eq ["rb:Shop#settle"]
  end

  it "keeps a view's link to a stylesheet entry point" do
    graph = build_graph("config/application.rb" => "", "app/views/layouts/a.html.erb" => "<%= vite_stylesheet_tag 'admin.scss' %>\n", "app/javascript/entrypoints/admin.scss" => "", "app/javascript/entrypoints/a.js" => "")
    expect(graph.edges.reject { graph.node?(it[:to]) }).to eq []
  end

  it "follows a method sent by a name a constant lists" do
    graph = build_graph(
      "query.rb" => "class Query\n  def search = 1\n  def stats = 2\n  def other = 3\n  private\n  def hidden = 4\nend\n",
      "server.rb" => "class Server\n  TOOLS = [[\"search\", \"Find\"], [\"stats\", \"Count\"], [\"hidden\", \"No\"]]\n  def initialize = @query = Query.new\n  def call(name) = @query.public_send(name)\n  def label = \"other\"\nend\n"
    )
    expect(graph.out_edges("rb:Server#call", type: :dispatches).pluck(:to)).to contain_exactly("rb:Query#search", "rb:Query#stats")
  end

  it "doesn't call the methods a parser's visitor runs unused" do
    graph = build_graph("names.rb" => "class Names < Prism::Visitor\n  def visit_call_node(node) = super\n  def forgotten = 1\nend\nclass Plain\n  def visit_shop = 1\nend\n")
    unused = Codegraph::Query.new(graph).unused
    expect(unused).to include("Names#forgotten", "Plain#visit_shop")
    expect(unused).not_to include "visit_call_node"
  end

  it "keeps a link to an image, and a constant added to a library's class" do
    graph = build_graph(
      "config/application.rb" => "Rack::Request::PARSERS = {}.freeze\n",
      "app/helpers/logo_helper.rb" => "module LogoHelper\n  def logo = vite_asset_path('images/logo.svg')\nend\n",
      "app/javascript/images/logo.svg" => "<svg/>", "app/javascript/entrypoints/a.js" => ""
    )
    expect(graph.edges.reject { graph.node?(it[:to]) && graph.node?(it[:from]) }).to eq []
    expect(graph.out_edges("rb:LogoHelper#logo", type: :mounts).pluck(:to)).to eq ["asset:app/javascript/images/logo.svg"]
  end
end
