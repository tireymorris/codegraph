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

  it "treats both copies a `module_function` makes as one method" do
    graph = build_graph("labels.rb" => <<~RUBY)
      module Labels
        module_function
        def range = nights
        def nights = 1
        def lost = 2
      end
      class Page
        def initialize = Labels.range
      end
    RUBY
    query = Codegraph::Query.new(graph)
    expect(query.unused).to include("1 with no references at all", "rb:Labels.lost")
    expect(query.references(target: "rb:Labels#range")).to include "rb:Page#initialize"
  end

  it "follows calls on a module that extends itself" do
    graph = build_graph("labels.rb" => "module Labels\n  extend self\n  def range = 1\nend\nclass Page\n  def go = Labels.range\nend\n")
    expect(graph.in_edges("rb:Labels#range", type: :calls).pluck(:from)).to eq ["rb:Page#go"]
  end

  it "follows calls on a method named to `module_function`" do
    graph = build_graph("labels.rb" => "module Labels\n  def range = nights\n  def nights = 1\n  module_function :range, :nights\nend\nclass Page\n  def go = Labels.range\nend\n")
    expect(graph.in_edges("rb:Labels.range", type: :calls).pluck(:from)).to eq ["rb:Page#go"]
    expect(graph.in_edges("rb:Labels.nights", type: :calls).pluck(:from)).to eq ["rb:Labels.range"]
  end

  it "keeps a call by name when the class guessed for its receiver has no such method" do
    graph = build_graph("a.rb" => <<~RUBY)
      class Renderer
      end
      class LiquidRenderer
        def add_bytes(count) = count
      end
      class Page
        def initialize(renderer) = @renderer = renderer
        def render = @renderer.add_bytes(2)
      end
    RUBY
    expect(Codegraph::Query.new(graph).references(target: "rb:LiquidRenderer#add_bytes", include_name_only: true)).to include "name-only  rb:Page#render"
  end

  it "doesn't call the hooks Ruby runs unused" do
    graph = build_graph("plug.rb" => "class Plug\n  def self.inherited(child) = super\n  def self.lost = 1\nend\n")
    expect(Codegraph::Query.new(graph).unused).to include("1 with no references at all", "rb:Plug.lost")
  end

  it "reads an ERB template written in a string" do
    graph = build_graph("ticket.rb" => <<~RUBY)
      class Ticket
        BODY = ERB.new <<~ERB.freeze
          <% if urgent %>
          Merchants: <%= merchants %>
          <% end %>
        ERB
        def initialize = BODY.result(binding)
        def urgent = true
        def merchants = 1
        def lost = 2
      end
    RUBY
    expect(graph.in_edges("rb:Ticket#merchants", type: :calls).pluck(:line)).to eq [4]
    expect(Codegraph::Query.new(graph).unused).to include("1 with no references at all", "rb:Ticket#lost")
  end
end
