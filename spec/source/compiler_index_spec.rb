require_relative "../support/source_tree"

RSpec.describe "A compiler's SCIP index" do
  subject(:graph) { build_graph("shop.py" => source, "index.scip" => index) }

  let(:source) { "class Order:\n    def pay(self): pass\n\ndef checkout(order):\n    order.pay()\n" }
  let(:index) { field(2, field(1, "shop.py") + occurrence(1, "shop 1 shop/Order#pay().", definition: true) + occurrence(call_line, "shop 1 shop/Order#pay().")) }
  let(:call_line) { 4 }

  def field(number, value) = value.is_a?(Integer) ? [number << 3, value].pack("C*") : [(number << 3) | 2, value.bytesize].pack("C*") + value.b

  def occurrence(line, symbol, definition: false) = field(2, field(1, [line, 0, 3].pack("C*")) + field(2, symbol) + field(3, definition ? 1 : 0))

  it "settles a call whose receiver has no type in the code" do
    expect(targets("py:shop.checkout", :calls)).to eq ["py:shop.Order#pay"]
    expect(Codegraph::Query.new(graph).references(target: "py:shop.Order#pay", include_name_only: true)).to include("0 name-only")
  end

  context "when the file has changed since" do
    let(:call_line) { 3 }

    it "ignores what no longer lines up" do
      expect(targets("py:shop.checkout", :calls)).to eq []
    end
  end

  context "when a .scip file is something else" do
    let(:index) { "not a scip index" }

    it "skips it with a warning" do
      expect { graph }.to output(/index.scip/).to_stderr
      expect(graph.node("py:shop.checkout")).to be_present
    end
  end
end
