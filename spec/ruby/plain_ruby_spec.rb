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
end
