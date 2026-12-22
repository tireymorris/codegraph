require_relative "../support/source_tree"

RSpec.describe "Unused code outside Rails" do
  def unused(kind: "method", **sources) = Codegraph::Query.new(build_graph(sources)).unused(kind:)

  it "leaves out what the language or a framework calls" do
    found = unused(
      "shop.py" => "import flask\nclass Order:\n    def __repr__(self): pass\n    @app.task\n    def sync(self): pass\n    def stale(self): pass\n",
      "lib.rs" => "struct Order;\nimpl Display for Order {\n  fn fmt(&self) {}\n}\nimpl Order {\n  fn lost(&self) {}\n}\n"
    )
    expect(found).to include("2 with no references at all", "py:shop.Order#stale", "Order#lost")
  end

  it "sets apart methods that a parent class outside the code may call" do
    found = unused("shop.py" => "from lib import Base\nclass Order(Base):\n    def refresh(self): pass\n")
    expect(found).to include("0 with no references at all", "outside parent:\n  py:shop.Order#refresh")
  end

  it "says when the language's functions were not looked at" do
    sources = { "shop.go" => "package shop\nfunc lost() {}\n" }
    expect(unused(**sources)).to include("1 function")
    expect(unused(kind: "function", **sources)).to include("go:lost")
  end
end
