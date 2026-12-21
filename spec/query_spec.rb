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

  it "doesn't report namespaces, but does report an unused module with members of its own" do
    graph.add_node("rb:Billing", kind: :module, name: "Billing", lang: :ruby, file: "app/billing/charge.rb", line: 1)
    graph.add_node("rb:Billing::Charge", kind: :class, name: "Billing::Charge", lang: :ruby, file: "app/billing/charge.rb", line: 2)
    graph.add_edge("rb:Billing", "rb:Billing::Charge", :contains)
    graph.add_node("rb:Stale", kind: :module, name: "Stale", lang: :ruby, file: "app/stale.rb", line: 1)

    result = query.unused(kind: "module")

    expect(result).to include("rb:Stale")
    expect(result).not_to include("rb:Billing")
  end

  it "doesn't count a component's own export as a use" do
    %w[used stale].each do |name|
      file = "app/javascript/#{name}.vue"
      graph.add_node("js:#{file}", kind: :js_module, name:, lang: :js, file:, line: 1)
      graph.add_node("vue:#{file}", kind: :vue_component, name:, lang: :vue, file:, line: 1)
      graph.add_edge("js:#{file}", "vue:#{file}", :exports)
    end
    graph.add_edge("js:app/javascript/page.vue", "js:app/javascript/used.vue", :imports)

    result = query.unused(kind: "vue_component")

    expect(result).to include("vue:app/javascript/stale.vue")
    expect(result).not_to include("vue:app/javascript/used.vue")
  end

  it "refuses kinds that have no usage edges" do
    expect { query.unused(kind: "file") }.to raise_error(ArgumentError, /file/)
  end

  it "treats framework-invoked members and framework-discovered classes as entry points" do
    graph.add_node("rb:UserDashboard", kind: :class, name: "UserDashboard", lang: :ruby, file: "app/d.rb", line: 1, ancestors: ["Administrate::BaseDashboard"])
    graph.add_node("rb:UserDashboard::ATTRIBUTE_TYPES", kind: :constant, name: "UserDashboard::ATTRIBUTE_TYPES", lang: :ruby, file: "app/d.rb", line: 2)
    graph.add_node("rb:UserDashboard::STALE", kind: :constant, name: "UserDashboard::STALE", lang: :ruby, file: "app/d.rb", line: 3)
    graph.add_node("rb:Billing.table_name_prefix", kind: :method, name: "table_name_prefix", lang: :ruby, file: "app/b.rb", line: 2, owner: "Billing")
    graph.add_node("js:a.vue#beforeRouteLeave", kind: :js_function, name: "beforeRouteLeave", lang: :js, file: "a.vue", line: 2)

    result = query.unused(kind: %w[class constant method js_function])

    expect(result).to include("UserDashboard::STALE")
    expect(result).not_to include("ATTRIBUTE_TYPES", "table_name_prefix", "beforeRouteLeave", "rb:UserDashboard ")
  end

  it "keeps entries of an object that is itself used, since computed access can reach them" do
    %w[USED STALE].each do |name|
      graph.add_node("js:a.js##{name}", kind: :js_variable, name:, lang: :js, file: "a.js", line: 1)
      graph.add_node("js:a.js##{name}.US", kind: :js_variable, name: "US", lang: :js, file: "a.js", line: 2)
      graph.add_edge("js:a.js##{name}", "js:a.js##{name}.US", :contains)
    end
    graph.add_edge("js:a.js#lookup", "js:a.js#USED", :references)

    result = query.unused(kind: "js_variable")

    expect(result).to include("js:a.js#STALE.US")
    expect(result).not_to include("js:a.js#USED")
  end

  describe "result limits" do
    let(:query) do
      graph = Codegraph::Graph.new
      graph.add_node("rb:Hub", kind: :class, name: "Hub", lang: :ruby, file: "app/hub.rb", line: 1)
      450.times do |i|
        graph.add_node("rb:Spoke#{i}", kind: :class, name: "Spoke#{i}", lang: :ruby, file: "app/spoke#{i}.rb", line: 1)
        graph.add_edge("rb:Spoke#{i}", "rb:Hub", :references, file: "app/spoke#{i}.rb", line: 2)
        graph.add_edge("rb:Hub", "rb:Spoke#{i}", :inherits, file: "app/hub.rb", line: 1)
      end
      described_class.new(graph)
    end

    def rows(text) = text.lines.grep(/Spoke\d/).size

    it "returns everything unless a limit is given" do
      expect(rows(query.search(query: "Spoke"))).to eq 450
      expect(rows(query.references(target: "rb:Hub"))).to eq 450
      expect(rows(query.outgoing(target: "rb:Hub"))).to eq 450
      expect(rows(query.traverse(start: "rb:Hub"))).to eq 450
      expect(rows(query.impact(target: "rb:Hub"))).to eq 450
    end

    it "says how many rows a limit left out" do
      expect(query.search(query: "Spoke", limit: 10)).to end_with("… 440 more (limit 10)")
      expect(query.traverse(start: "rb:Hub", limit: 10)).to end_with("… 440 more (limit 10)")
    end
  end

  describe "code nothing in the app reaches" do
    let(:query) do
      graph = Codegraph::Graph.new
      %w[Tested Recursive Live].each { |name| graph.add_node("rb:#{name}", kind: :class, name:, lang: :ruby, file: "app/#{name.downcase}.rb", line: 1) }
      graph.add_edge("spec:spec/tested_spec.rb", "rb:Tested", :tests, file: "spec/tested_spec.rb", line: 1)
      graph.add_edge("rb:Recursive#again", "rb:Recursive", :instantiates, file: "app/recursive.rb", line: 2)
      graph.add_edge("spec:spec/live_spec.rb", "rb:Live", :tests, file: "spec/live_spec.rb", line: 1)
      graph.add_edge("rb:Other#go", "rb:Live", :references, file: "app/other.rb", line: 1)
      described_class.new(graph)
    end

    it "separates spec-only code and ignores a class's references to itself" do
      definite, spec_only = query.unused(kind: "class").split("spec-only:")

      expect(definite).to include("rb:Recursive")
      expect(definite).not_to include("rb:Tested")
      expect(spec_only).to include("rb:Tested")
      expect("#{definite}#{spec_only}").not_to include("rb:Live")
    end
  end

  describe "questions with a misleading answer" do
    let(:query) do
      graph = Codegraph::Graph.new
      graph.add_node("route:GET /trips/:id(.:format)", kind: :route, name: "GET /trips/:id(.:format)", lang: :ruby)
      graph.add_node("rb:Trip", kind: :class, name: "Trip", lang: :ruby, file: "app/trip.rb", line: 1)
      graph.add_node("rb:Trip#title", kind: :method, name: "title", lang: :ruby, file: "app/trip.rb", line: 2)
      graph.add_node("rb:Page#show", kind: :method, name: "show", lang: :ruby, file: "app/page.rb", line: 2)
      graph.add_edge("rb:Trip", "rb:Trip#title", :contains)
      graph.add_edge("rb:Page#show", "rb:Trip#title", :calls, file: "app/page.rb", line: 3)
      described_class.new(graph)
    end

    it "rejects kinds, edge types, directions and blank searches it doesn't know" do
      expect { query.unused(kind: "klass") }.to raise_error(ArgumentError, /klass.*class/)
      expect { query.search(query: "trip", kind: "klass") }.to raise_error(ArgumentError, /klass/)
      expect { query.references(target: "rb:Trip", types: ["calling"]) }.to raise_error(ArgumentError, /calling.*calls/)
      expect { query.traverse(start: "rb:Trip", direction: "sideways") }.to raise_error(ArgumentError, /sideways/)
      expect { query.search(query: " ") }.to raise_error(ArgumentError)
    end

    it "accepts a numeric string as a limit and rejects other limits" do
      expect(query.search(query: "t", limit: "1")).to include("(limit 1)")
      expect(query.traverse(start: "rb:Trip", limit: "0")).to include("(limit 0)")
      expect { query.search(query: "t", limit: -1) }.to raise_error(ArgumentError, /limit/)
      expect { query.traverse(start: "rb:Trip", limit: "few") }.to raise_error(ArgumentError, /limit/)
    end

    it "outlines a file given as a ./ or absolute path" do
      expect(query.outline(file: "./app/trip.rb")).to include("rb:Trip#title")
      expect(query.outline(file: File.join(Dir.pwd, "app/trip.rb"))).to include("rb:Trip#title")
    end

    it "finds a route without its format suffix" do
      expect(query.describe(target: "route:GET /trips/:id")).to include("(.:format)")
      expect(query.describe(target: "GET /trips/:id")).to include("(.:format)")
    end

    it "doesn't count a class's own members as its dependents" do
      expect(query.impact(target: "rb:Trip")).to include("1 dependent node(s)", "rb:Page#show")
    end

    it "says when both ends of a path are the same node" do
      expect(query.path(from: "rb:Trip", to: "rb:Trip")).to include("same node")
    end
  end
end
