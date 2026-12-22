require_relative "../support/source_tree"

RSpec.describe "Python" do
  subject(:graph) { build_graph(sources) }

  let(:sources) do
    {
      "shop/__init__.py" => "from .models import Order\n",
      "shop/models.py" => <<~PY,
        from typing import Optional
        from .base import Record

        LIMIT = 5

        class Line(Record):
            def total(self) -> int:
                return LIMIT

        class Order(Record):
            line: Line

            def __init__(self):
                self.first = Line()

            def total(self):
                self.save()
                return self.first.total()

            def cheapest(self) -> Optional[Line]:
                return self.line

        def load(pk) -> Order:
            return Order()
      PY
      "shop/base.py" => "class Record:\n    def save(self):\n        pass\n",
      "shop/views.py" => <<~PY,
        import json
        from shop import Order
        from shop import models as m

        def show(request, order: Order):
            order.save()
            found = m.load(1)
            found.total()
            found.cheapest().total()
            json.dumps({})
            request.mystery()

        def every(orders: list[Order]):
            for order in orders:
                order.total()
            return [each.cheapest() for each in orders]
      PY
      "tests/test_views.py" => "from shop.views import show\n\ndef test_show():\n    show(None, None)\n"
    }
  end

  it "names definitions by module path" do
    expect(graph.node("py:shop.models.Order#total")).to include(kind: :method, locations: [{ file: "shop/models.py", line: 16, end_line: 18 }])
    expect(graph.node("py:shop.models.LIMIT")).to include(kind: :constant)
    expect(graph.node("py:shop.models.load")).to include(kind: :function)
  end

  it "resolves calls through annotations, return types, fields and imports" do
    expect(targets("py:shop.views.show", :calls)).to contain_exactly(
      "py:shop.base.Record#save", "py:shop.models.load", "py:shop.models.Order#total", "py:shop.models.Order#cheapest", "py:shop.models.Line#total", "py:json.dumps"
    )
    expect(targets("py:shop.models.Order#total", :calls)).to contain_exactly("py:shop.base.Record#save", "py:shop.models.Line#total")
  end

  it "knows what a collection holds" do
    expect(targets("py:shop.views.every", :calls)).to contain_exactly("py:shop.models.Order#total", "py:shop.models.Order#cheapest")
  end

  it "links inheritance, constants and instantiation" do
    expect(targets("py:shop.models.Order", :inherits)).to eq ["py:shop.base.Record"]
    expect(targets("py:shop.models.Line#total", :references)).to include("py:shop.models.LIMIT")
    expect(targets("py:shop.models.load", :instantiates)).to eq ["py:shop.models.Order"]
  end

  it "keeps calls on unknown receivers apart" do
    expect(graph.unresolved["py:mystery"]).to eq [["py:shop.views.show", "shop/views.py", 11, nil, nil]]
  end

  it "answers unused and references" do
    query = Codegraph::Query.new(graph)

    expect(query.unused(kind: "function")).to match(/py:shop.views.every.*spec-only:\n  py:shop.views.show/m)
    expect(query.references(target: "shop.views.show")).to include("tests/test_views.py:4")
  end

  it "follows a dotted name in a string, as settings and test patches use" do
    graph = build_graph("shop/context.py" => "def branding(request): return {}\n", "settings.py" => "CONTEXT = {'processors': ['shop.context.branding', 'not.here']}\n")
    expect(Codegraph::Query.new(graph).references(target: "py:shop.context.branding")).to match(/\A1 reference.*settings.py:1/m)
  end
end
