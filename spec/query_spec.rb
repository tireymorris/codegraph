require "codegraph/query"
require "codegraph/rails/locales"

RSpec.describe Codegraph::Query do
  subject(:query) { described_class.new(graph) }

  let(:graph) do
    Codegraph::Graph.new.tap do |graph|
      graph.add_node("rb:Base", kind: :class, name: "Base", lang: :ruby, file: "app/base.rb", line: 1)
      graph.add_node("rb:Sub", kind: :class, name: "Sub", lang: :ruby, file: "app/sub.rb", line: 1, ancestors: ["Base"])
      graph.add_node("rb:Base#run", kind: :method, name: "run", lang: :ruby, file: "app/base.rb", line: 2, owner: "Base")
      graph.add_node("rb:Base#other", kind: :method, name: "other", lang: :ruby, file: "app/base.rb", line: 3, owner: "Base")
      graph.add_node("rb:Caller#go", kind: :method, name: "go", lang: :ruby, file: "app/caller.rb", line: 1, owner: "Caller")
      graph.add_edge("rb:Sub", "rb:Base", :inherits)
      graph.add_edge("rb:Base", "rb:Base#run", :contains)
      graph.add_edge("rb:Base", "rb:Base#other", :contains)
      graph.add_edge("rb:Caller#go", "rb:Base", :references, file: "app/caller.rb", line: 2)
      graph.add_edge("rb:Caller#go", "rb:Base#run", :calls, file: "app/caller.rb", line: 3, receiver: "Sub")
      graph.add_edge("rb:Caller#go", "rb:Base#run", :calls, file: "app/caller.rb", line: 4, receiver: "Base")
    end
  end

  it "doesn't fake a path from a class reference through the class's members" do
    expect(query.path(from: "rb:Caller#go", to: "rb:Base#other")).to start_with("No path")
  end

  it "narrows references to an inherited method to calls on the named subclass" do
    result = query.references(target: "rb:Sub#run")

    expect(result).to include("app/caller.rb:3")
    expect(result).not_to include("app/caller.rb:4")
  end

  it "reports routes to controller actions that have neither a method nor a template" do
    graph.add_node("rb:OrdersController", kind: :class, name: "OrdersController", lang: :ruby, file: "app/controllers/orders_controller.rb", line: 1)
    graph.add_node("rb:OrdersController#show", kind: :method, name: "show", lang: :ruby, file: "app/controllers/orders_controller.rb", line: 2)
    graph.add_node("view:app/views/orders/index.html.erb", kind: :view, name: "index", lang: :erb, file: "app/views/orders/index.html.erb", line: 1)
    %w[show index archive].each { graph.add_edge("route:GET /orders/#{it}", "rb:OrdersController##{it}", :routes_to, file: "config/routes.rb", line: 1) }

    result = query.unused(kind: "route")

    expect(result).to include("OrdersController#archive")
    expect(result).not_to include("OrdersController#show", "OrdersController#index")
  end

  it "reports locale keys that nothing translates, but not ones under a dynamic key" do
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, "config/locales"))
      File.write(File.join(root, "config/locales/en.yml"), "en:\n  orders:\n    title: Orders\n    stale: Old\n  states:\n    open: Open\n")
      graph.add_edge("rb:Caller#go", "i18n:orders.title", :translates)
      graph.add_node("i18n:states.*", kind: :i18n_key, name: "states.*", lang: :yaml, dynamic: true)
      graph.add_edge("rb:Caller#go", "i18n:states.*", :translates)
      Codegraph::Rails::Locales.new(root:).link(graph)
    end

    unused = query.unused(kind: "i18n_key")

    expect(unused).to include("i18n:orders.stale")
    expect(unused).not_to include("i18n:orders.title", "i18n:states.open")
  end
end
