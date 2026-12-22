require_relative "../support/source_tree"

RSpec.describe "Impact" do
  it "includes calls made through a parent's method" do
    graph = build_graph("shop.py" => "class Base:\n    def send(self): pass\nclass Mail(Base):\n    def send(self): pass\ndef notify(to: Base):\n    to.send()\ndef run(m: Base):\n    notify(m)\n")
    impact = Codegraph::Query.new(graph).impact(target: "py:shop.Mail#send")
    expect(impact).to include("[1] py:shop.notify", "[2] py:shop.run")
  end
end
