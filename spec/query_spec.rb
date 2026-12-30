require "codegraph/query"
require "codegraph/rails/locales"

RSpec.describe Codegraph::Query do
  let(:query) { described_class.new(graph) }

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

  it "says which unresolved calls could be to the project's own code" do
    graph.unresolved = { "run" => [["rb:Caller#go", "app/caller.rb", 5, nil, nil], ["rb:Caller#go", "app/caller.rb", 6, "Stripe::Charge", :exact]], "map" => [["rb:Caller#go", "app/caller.rb", 7, nil, nil]] }

    expect(query.stats).to include("unresolved call sites: 3", "1 call a name the project doesn't define, 1 are on a known class that doesn't define it, 1 share a name")
  end

  it "keeps code that only a script uses apart, and doesn't list the script's own" do
    graph.add_node("rb:Object@script/fix.rb#fix", kind: :method, name: "fix", lang: :ruby, file: "script/fix.rb", line: 1, owner: "Object@script/fix.rb")
    graph.add_edge("rb:Object@script/fix.rb#fix", "rb:Base#other", :calls, file: "script/fix.rb", line: 2)

    result = query.unused(kind: "method")

    expect(result).to match(/script-only:\n  rb:Base#other/)
    expect(result).not_to include("script/fix.rb")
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
    expect { query.unused(kind: "spec") }.to raise_error(ArgumentError, "Nothing in the code uses a spec: the test runner finds and runs them all.")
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

  describe "kinds other than classes and methods" do
    def table(name, *columns)
      graph.add_node("db:#{name}", kind: :table, name:, lang: :sql, file: "db/schema.rb", line: 1)
      columns.each do |column|
        graph.add_node("db:#{name}.#{column}", kind: :column, name: "#{name}.#{column}", lang: :sql, file: "db/schema.rb", line: 2)
        graph.add_edge("db:#{name}", "db:#{name}.#{column}", :contains)
        graph.add_node("rb:Base##{column}", kind: :method, name: column, lang: :ruby, file: "db/schema.rb", line: 2, owner: "Base", generated_by: :column)
        graph.add_edge("rb:Base##{column}", "db:#{name}.#{column}", :maps_to_column)
      end
    end

    it "reports columns nobody reads, writes or calls an accessor for" do
      table("bases", "written", "called", "maybe", "stale")
      graph.add_edge("rb:Caller#go", "db:bases.written", :writes_column)
      graph.add_edge("rb:Caller#go", "rb:Base#called", :calls)
      graph.unresolved["maybe"] = [["rb:Caller#go", "app/caller.rb", 5, nil, nil]]

      definite, name_only = query.unused(kind: "column").split("name-only:")

      expect(definite).to include("db:bases.stale")
      expect(definite).not_to include("db:bases.written", "db:bases.called", "db:bases.maybe")
      expect(name_only).to include("db:bases.maybe")
    end

    it "leaves out columns Rails or an association manages" do
      table("bases", "id", "created_at", "updated_at", "lock_version", "owner_id", "owner_type", "replies_count", "photo_file_name", "booking_type")

      expect(query.unused(kind: "column")).to include("1 with no references", "db:bases.booking_type")
    end

    it "leaves out the columns an attachment fills in" do
      table("bases", "photo_file_name", "photo_updated_at", "photo_processing", "synced_updated_at")

      expect(query.unused(kind: "column")).to include("1 with no references", "db:bases.synced_updated_at")
    end

    it "leaves out columns of a table with no model, such as a gem's own" do
      graph.add_node("db:tags", kind: :table, name: "tags", lang: :sql, file: "db/schema.rb", line: 1)
      graph.add_node("db:tags.label", kind: :column, name: "tags.label", lang: :sql, file: "db/schema.rb", line: 2)

      expect(query.unused(kind: "column")).to start_with("0 with no references")
    end

    it "reports tables no model is backed by" do
      table("bases")
      table("stale")
      graph.add_edge("rb:Base", "db:bases", :backed_by)

      result = query.unused(kind: "table")

      expect(result).to include("db:stale")
      expect(result).not_to include("db:bases")
    end

    it "counts uses of a store module's entries as uses of the module" do
      %w[used stale].each do |name|
        graph.add_node("vuex:#{name}", kind: :vuex_module, name:, lang: :js, file: "app/#{name}.js", line: 1)
        graph.add_node("vuex:action:#{name}/load", kind: :vuex_action, name: "#{name}/load", lang: :js, file: "app/#{name}.js", line: 2)
        graph.add_edge("vuex:#{name}", "vuex:action:#{name}/load", :contains)
      end
      graph.add_edge("js:app/page.js#go", "vuex:action:used/load", :dispatches, file: "app/page.js", line: 3)

      result = query.unused(kind: "vuex_module")

      expect(result).to include("vuex:stale")
      expect(result).not_to include("vuex:used")
    end

    it "answers what a store module's users are through its entries" do
      graph.add_node("vuex:cart", kind: :vuex_module, name: "cart", lang: :js, file: "app/cart.js", line: 1)
      graph.add_node("vuex:action:cart/load", kind: :vuex_action, name: "cart/load", lang: :js, file: "app/cart.js", line: 2)
      graph.add_node("js:app/page.js#go", kind: :js_function, name: "go", lang: :js, file: "app/page.js", line: 2)
      graph.add_edge("vuex:cart", "vuex:action:cart/load", :contains)
      graph.add_edge("js:app/page.js#go", "vuex:action:cart/load", :dispatches, file: "app/page.js", line: 3)

      expect(query.references(target: "vuex:cart")).to include("app/page.js:3")
      expect(query.impact(target: "vuex:cart")).to include("1 dependent", "js:app/page.js#go")
    end

    it "answers for a file through what the file defines" do
      graph.add_node("file:app/base.rb", kind: :file, name: "app/base.rb", lang: :ruby, file: "app/base.rb", line: 1)
      graph.add_edge("rb:Base#run", "rb:Base#other", :calls, file: "app/base.rb", line: 2)

      expect(query.references(target: "app/base.rb")).to include("app/caller.rb:3")
      expect(query.references(target: "app/base.rb")).not_to include("app/base.rb:2")
      expect(query.impact(target: "app/base.rb")).to include("rb:Caller#go")
      expect(query.members(target: "app/base.rb")).to include("rb:Base#run")
    end

    it "reports files whose definitions are all unused" do
      graph.add_node("rb:Stale", kind: :class, name: "Stale", lang: :ruby, file: "app/stale.rb", line: 1)
      %w[app/base.rb app/stale.rb app/script.rb].each { graph.add_node("file:#{it}", kind: :file, name: it, lang: :ruby, file: it, line: 1) }

      result = query.unused(kind: "file")

      expect(result).to include("file:app/stale.rb")
      expect(result).not_to include("file:app/base.rb", "file:app/script.rb")
    end

    it "lists routes the app never links to, counting any verb on the same path" do
      { "GET /used" => "/used", "PATCH /used" => "/used", "GET /stale" => "/stale" }.each do |name, path|
        graph.add_node("route:#{name}", kind: :route, name:, lang: :ruby, file: "config/routes.rb", line: 1, path:)
      end
      graph.add_edge("rb:Caller#go", "route:GET /used", :uses_route)

      result = query.unused(kind: "route")

      expect(result).to include("route:GET /stale")
      expect(result).not_to include("/used")
    end

    it "doesn't let matching method names vouch for an unused file" do
      graph.add_node("rb:Stale", kind: :class, name: "Stale", lang: :ruby, file: "app/stale.rb", line: 1)
      graph.add_node("rb:Stale#save", kind: :method, name: "save", lang: :ruby, file: "app/stale.rb", line: 2, owner: "Stale")
      graph.add_node("file:app/stale.rb", kind: :file, name: "app/stale.rb", lang: :ruby, file: "app/stale.rb", line: 1)
      graph.unresolved["save"] = [["rb:Caller#go", "app/caller.rb", 5, nil, nil]]

      expect(query.unused(kind: "file")).to start_with("1 with no references")
    end

    it "finds the callers of a name whose definition is unknown" do
      graph.add_node("name:toast", kind: :name, name: "toast", lang: nil)
      graph.add_node("js:app/page.js#go", kind: :js_function, name: "go", lang: :js, file: "app/page.js", line: 1)
      graph.add_edge("js:app/page.js#go", "name:toast", :calls_unresolved, file: "app/page.js", line: 9)

      expect(query.references(target: "name:toast")).to include("app/page.js:9")
      expect(query.impact(target: "name:toast")).to include("js:app/page.js#go")
      expect(query.path(from: "js:app/page.js#go", to: "name:toast")).to include("calls_unresolved")
    end

    it "says so when a kind only exists because something uses it, and still reports the spec-only ones" do
      graph.add_node("flag:live", kind: :flag, name: "live", lang: nil)
      graph.add_node("flag:tested", kind: :flag, name: "tested", lang: nil)
      graph.add_edge("rb:Caller#go", "flag:live", :uses_flag, file: "app/caller.rb", line: 1)
      graph.add_edge("spec:spec/a_spec.rb", "flag:tested", :uses_flag, file: "spec/a_spec.rb", line: 1)

      result = query.unused(kind: "flag")

      expect(result).to include("only known from their uses", "spec-only:", "flag:tested")
      expect(result).not_to include("flag:live")
    end

    it "shows the overrides of a method instead of an inheritance chain" do
      graph.add_node("rb:Child#run", kind: :method, name: "run", lang: :ruby, file: "app/child.rb", line: 2, owner: "Child")
      graph.add_edge("rb:Child#run", "rb:Base#run", :overrides)

      expect(query.hierarchy(target: "rb:Base#run")).to eq "overridden by (1):\n  rb:Child#run  (app/child.rb:2)"
      expect(query.hierarchy(target: "rb:Child#run")).to eq "overrides:\n  rb:Base#run  (app/base.rb:2)"
    end

    it "shows what holds a node of any other kind, and what it holds" do
      table("bases", "label")

      expect(query.hierarchy(target: "db:bases.label")).to eq "inside:\n  db:bases  (db/schema.rb:1)"
      expect(query.hierarchy(target: "db:bases")).to eq "contains (1):\n  db:bases.label  (db/schema.rb:2)"
    end

    it "counts a module used only for its constants as used" do
      graph.add_node("rb:Limits", kind: :module, name: "Limits", lang: :ruby, file: "app/limits.rb", line: 1)
      graph.add_node("rb:Limits::MAX", kind: :constant, name: "Limits::MAX", lang: :ruby, file: "app/limits.rb", line: 2)
      graph.add_edge("rb:Limits", "rb:Limits::MAX", :contains)
      graph.add_edge("rb:Caller#go", "rb:Limits::MAX", :references, file: "app/caller.rb", line: 4)

      expect(query.unused(kind: "module")).to start_with("0 with no references")
    end

    it "keeps a file alive through a used module that also nests another" do
      graph.add_node("file:app/tools.rb", kind: :file, name: "app/tools.rb", lang: :ruby, file: "app/tools.rb", line: 1)
      graph.add_node("rb:Tools", kind: :module, name: "Tools", lang: :ruby, file: "app/tools.rb", line: 1)
      graph.add_node("rb:Tools.fix", kind: :method, name: "fix", lang: :ruby, file: "app/tools.rb", line: 2, owner: "Tools", singleton: true)
      graph.add_node("rb:Tools::Diff", kind: :module, name: "Tools::Diff", lang: :ruby, file: "app/tools/diff.rb", line: 2)
      graph.add_node("rb:Tools::KEYS", kind: :constant, name: "Tools::KEYS", lang: :ruby, file: "app/tools.rb", line: 3)
      %w[rb:Tools.fix rb:Tools::Diff rb:Tools::KEYS].each { graph.add_edge("rb:Tools", it, :contains) }
      graph.add_edge("rb:Caller#go", "rb:Tools", :references, file: "app/caller.rb", line: 4)

      expect(query.unused(kind: "file")).to start_with("0 with no references")
    end

    it "counts a store entry mounted under two names as one" do
      %w[load cart/load].each { graph.add_node("vuex:action:#{it}", kind: :vuex_action, name: it, lang: :js, file: "app/cart.js", line: 2) }
      graph.add_edge("js:app/page.js#go", "vuex:action:cart/load", :dispatches, file: "app/page.js", line: 3)

      expect(query.unused(kind: "vuex_action")).to start_with("0 with no references")
    end

    it "doesn't call something spec-only when it's also vouched for by a name in the app" do
      table("bases", "settings")
      graph.add_edge("spec:spec/base_spec.rb", "db:bases.settings", :writes_column, file: "spec/base_spec.rb", line: 3)
      graph.word_sites["settings"] = [["app/base.rb", 2]]

      expect(query.unused(kind: "column")).to include("name-only:\n  db:bases.settings (1 name-only sites)")
    end

    it "leaves out a concern's ClassMethods, which Rails extends by name" do
      graph.add_node("rb:Trackable", kind: :module, name: "Trackable", lang: :ruby, file: "app/trackable.rb", line: 1, concern: true)
      graph.add_node("rb:Trackable::ClassMethods", kind: :module, name: "Trackable::ClassMethods", lang: :ruby, file: "app/trackable.rb", line: 3)
      graph.add_edge("rb:Trackable", "rb:Trackable::ClassMethods", :contains)

      expect(query.unused(kind: "module")).to start_with("0 with no references")
    end

    it "leaves out a file that does its work when it loads" do
      graph.add_node("file:lib/patch.rb", kind: :file, name: "lib/patch.rb", lang: :ruby, file: "lib/patch.rb", line: 1)
      graph.add_node("rb:Patch", kind: :module, name: "Patch", lang: :ruby, file: "lib/patch.rb", line: 1)
      graph.add_edge("file:lib/patch.rb", "rb:Patch", :references, file: "lib/patch.rb", line: 5)

      expect(query.unused(kind: "file")).to start_with("0 with no references")
    end

    it "leaves out the tables Rails ships and the views its gems look up" do
      table("active_storage_blobs")
      table("action_text_rich_texts")
      %w[active_storage/blobs/_blob layouts/action_text/contents/_content layouts/turbo_rails/frame].each do |name|
        graph.add_node("view:app/views/#{name}.html.erb", kind: :view, name:, lang: :ruby, file: "app/views/#{name}.html.erb", line: 1)
      end

      expect(query.unused(kind: "table")).to start_with("0 with no references")
      expect(query.unused(kind: "view")).to start_with("0 with no references")
    end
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

    {
      "an unused kind it doesn't know" => [:unused, { kind: "klass" }, /klass.*class/],
      "a search kind it doesn't know" => [:search, { query: "trip", kind: "klass" }, /klass/],
      "an edge type it doesn't know" => [:references, { target: "rb:Trip", types: ["calling"] }, /calling.*calls/],
      "a direction it doesn't know" => [:traverse, { start: "rb:Trip", direction: "sideways" }, /sideways/],
      "a blank search" => [:search, { query: " " }, nil]
    }.each do |mistake, (tool, arguments, message)|
      it "rejects #{mistake}" do
        expect { query.public_send(tool, **arguments) }.to raise_error(ArgumentError, message)
      end
    end

    it "accepts a numeric string as a limit" do
      expect(query.search(query: "t", limit: "1")).to include("(limit 1)")
      expect(query.traverse(start: "rb:Trip", limit: "0")).to include("(limit 0)")
    end

    it "rejects other limits" do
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

  describe "names that several things share" do
    let(:graph) do
      Codegraph::Graph.new.tap do |graph|
        graph.add_node("rb:Order#pay", kind: :method, name: "pay", lang: :ruby, file: "app/order.rb", line: 2)
        graph.add_node("rb:Trip#pay", kind: :method, name: "pay", lang: :ruby, file: "app/trip.rb", line: 2)
        graph.add_node("rb:Shop", kind: :class, name: "Shop", lang: :ruby, file: "app/shop.rb", line: 1)
        graph.add_node("py:Shop", kind: :external, name: "Shop", lang: :python)
      end
    end

    it "asks for an id, listing the choices" do
      expect { query.describe(target: "pay") }.to raise_error(Codegraph::Query::NotFound, /Ambiguous "pay" \(2 matches\).*rb:Order#pay.*rb:Trip#pay/m)
    end

    it "takes the end of an id" do
      expect(query.describe(target: "Trip#pay")).to include("rb:Trip#pay")
    end

    it "prefers the project's own" do
      expect(query.describe(target: "Shop")).to include("rb:Shop")
    end

    it "says when nothing has the name" do
      expect { query.describe(target: "gone") }.to raise_error(Codegraph::Query::NotFound, 'No node matches "gone". Try the search tool.')
    end
  end

  describe "methods a computed send may reach" do
    let(:graph) do
      Codegraph::Graph.new.tap do |graph|
        graph.add_node("rb:Shop", kind: :class, name: "Shop", lang: :ruby, file: "app/shop.rb", line: 1, dynamic_send: :any)
        graph.add_node("rb:Shop#pay", kind: :method, name: "pay", lang: :ruby, file: "app/shop.rb", line: 2, owner: "Shop")
        graph.add_node("rb:Late", kind: :class, name: "Late", lang: :ruby, file: "app/late.rb", line: 1)
        graph.add_edge("rb:Late", "rb:Shop", :inherits)
        graph.add_node("rb:Late#ship", kind: :method, name: "ship", lang: :ruby, file: "app/late.rb", line: 2, owner: "Late")
        graph.add_node("rb:Trip#go", kind: :method, name: "go", lang: :ruby, file: "app/trip.rb", line: 2, owner: "Trip")
      end
    end

    it "sets them apart, on the class and its subclasses" do
      definite, dynamic = query.unused.split("dynamic send:")

      expect(definite).to start_with("1 with no references").and include("rb:Trip#go")
      expect(dynamic).to include("rb:Shop#pay", "rb:Late#ship")
    end
  end
end
