require "tmpdir"
require "codegraph/graph"
require "codegraph/js/indexer"

RSpec.describe Codegraph::JS::Indexer do
  subject(:graph) do
    Dir.mktmpdir do |root|
      sources.each do |path, body|
        FileUtils.mkdir_p(File.join(root, File.dirname(path)))
        File.write(File.join(root, path), body)
      end
      described_class.new(root:, cache_dir: File.join(root, "tmp/js")).index(Codegraph::Graph.new)
    end
  end

  let(:sources) do
    {
      "app/javascript/shared/i18n.js" => "window.tt = (key, params) => window.t(key, params);\n",
      "app/javascript/shared/http.js" => "export const get = (url) => fetch(url);\nexport const post = (url) => fetch(url, { method: 'POST' });\n",
      "app/javascript/shared/save_button.vue" => <<~VUE,
        <template><button @click="$emit('saved', title)">{{ title }}</button></template>
        <script>
        import highlightable from "./highlightable.js";
        export default { name: "SaveButton", mixins: [highlightable], props: ["title"], methods: { focus() { this.clearHighlight(); } } };
        </script>
      VUE
      "app/javascript/shared/highlightable.js" => "export default { methods: { clearHighlight() {} } };\n",
      "app/javascript/shared/counter.js" => "class Counter {\n  tick() {}\n}\nexport const run = () => {\n  const counter = new Counter();\n  counter.tick();\n};\n",
      "app/javascript/store.js" => "export default {\n  getters: {\n    orders: () => [],\n    titles: (state, getters) => getters.orders.map((order) => order.title),\n  },\n};\n",
      "app/javascript/pages/order_page.vue" => <<~VUE
        <template><save-button ref="button" :title="label" @saved="archive" /></template>
        <script setup>
        import SaveButton from "@/shared/save_button.vue";
        import { post } from "@/shared/http.js";

        const label = "Archive";
        function archive() {
          window.tt("orders.archive.confirm");
          this.$refs.button.focus();
          post(`/orders/${label}/archive`);
        }
        </script>
      VUE
    }
  end

  let(:page) { "vue:app/javascript/pages/order_page.vue" }

  before { skip "needs node_modules with @babel/parser" unless Pathname(File.expand_path("../../node_modules/@babel/parser", __dir__)).exist? }

  def edges(from, type) = graph.out_edges(from, type:)

  it "binds imported calls to the exporting declaration" do
    expect(edges("js:app/javascript/pages/order_page.vue#archive", :calls).pluck(:to)).to include("js:app/javascript/shared/http.js#post")
  end

  it "resolves template tags to components with the props they pass" do
    render = edges(page, :renders).find { it[:to] == "vue:app/javascript/shared/save_button.vue" }

    expect(render[:props][:props]).to include("title")
  end

  it "links template listeners to the child's emitted events and the handler" do
    listen = edges(page, :listens).find { it[:props][:event] == "saved" }

    expect(listen).to include(to: "vue:app/javascript/shared/save_button.vue")
    expect(edges("vue:app/javascript/shared/save_button.vue", :emits).pluck(:to)).to include("vue_event:saved")
  end

  it "binds $refs calls to the referenced child component's method" do
    expect(edges("js:app/javascript/pages/order_page.vue#archive", :calls).pluck(:to)).to include("js:app/javascript/shared/save_button.vue#focus")
  end

  it "binds this-calls to members of a default-export mixin" do
    expect(edges("js:app/javascript/shared/save_button.vue#focus", :calls).pluck(:to))
      .to include("js:app/javascript/shared/highlightable.js#default.clearHighlight")
  end

  it "records keys passed to app-defined translation wrappers" do
    expect(graph.node?("i18n:orders.archive.confirm")).to be(true)
  end

  it "binds method calls on a local holding `new Class()` to the class's method" do
    expect(edges("js:app/javascript/shared/counter.js#run", :calls).pluck(:to)).to include("js:app/javascript/shared/counter.js#Counter.tick")
  end

  it "counts a getter read followed by a method call as a use of the getter" do
    expect(graph.in_edges("vuex:getter:orders")).not_to be_empty
  end

  it "records fetched URL patterns with params" do
    expect(graph.node?("url:POST /orders/:param/archive")).to be(true)
  end

  describe "props and sprockets" do
    let(:sources) do
      {
        "app/javascript/setup.vue" => <<~VUE,
          <template><p>{{ title }}</p></template>
          <script setup>
          const props = defineProps({ title: String, token: String, stale: String });
          const url = () => `/x/${props.token}`;
          </script>
        VUE
        "app/javascript/destructured.vue" => "<template><p>{{ title }}</p></template>\n<script setup>\nconst { title } = defineProps({ title: String });\n</script>\n",
        "app/javascript/kebab.vue" => "<template><p>{{ agentToken }}</p></template>\n<script>\nexport default { props: ['agent-token', 'stale-token'] };\n</script>\n",
        "app/assets/javascripts/application.js" => "//= require jquery\n//= require_tree ./widgets\n//= require menu\n",
        "app/assets/javascripts/widgets/modal.js" => "function modal() {}\n",
        "app/assets/javascripts/menu.js" => "function menu() {}\n",
        "app/assets/javascripts/stale.js" => "function stale() {}\n"
      }
    end

    def used?(id) = graph.in_edges("js:app/javascript/#{id}", type: %i[references calls]).any?

    it "links script-setup prop reads from the script and the template" do
      expect(used?("setup.vue#title")).to be(true)
      expect(used?("setup.vue#token")).to be(true)
      expect(used?("setup.vue#stale")).to be(false)
      expect(used?("destructured.vue#title")).to be(true)
    end

    it "links camelCase reads to kebab-case props" do
      expect(used?("kebab.vue#agent-token")).to be(true)
      expect(used?("kebab.vue#stale-token")).to be(false)
    end

    it "follows sprockets require directives" do
      required = edges("js:app/assets/javascripts/application.js", :imports).pluck(:to)

      expect(required).to contain_exactly("js:app/assets/javascripts/widgets/modal.js", "js:app/assets/javascripts/menu.js")
    end
  end

  describe "indirect member use" do
    let(:sources) do
      {
        "app/javascript/api.js" => "export default {\n  download() { this.trigger(); },\n  trigger() {},\n};\n",
        "app/javascript/forms.js" => "class Forms {\n  static confirm() {}\n  static reset() {}\n  static orphan() {}\n}\ndocument.addEventListener('click', Forms.confirm);\nwindow.forms = Forms;\n",
        "app/javascript/searchable.js" => "export default { methods: { search() { this.beforeSearch(); return this.searchBody; }, beforeSearch() {} } };\n",
        "app/javascript/table.vue" => <<~VUE,
          <template><div /></template>
          <script>
          import searchable from "./searchable.js";
          export default { mixins: [searchable], computed: { searchBody() { return 1; } }, methods: { beforeSearch() {} } };
          </script>
        VUE
        "app/views/forms/show.html.erb" => "<p><%= form.orphan(1) %></p>\n<script>\n  window.forms.reset();\n</script>\n"
      }
    end

    def users(id) = graph.in_edges(id).reject { %i[contains exports].include?(it[:type]) }.pluck(:from)

    it "resolves this inside a plain exported object" do
      expect(users("js:app/javascript/api.js#default.trigger")).to eq ["js:app/javascript/api.js#default.download"]
    end

    it "links a class member passed as a value" do
      expect(users("js:app/javascript/forms.js#Forms.confirm")).to eq ["js:app/javascript/forms.js"]
    end

    it "links a mixin's this.x to the component that defines x" do
      table = graph.nodes.keys.grep(/table\.vue#.*(beforeSearch|searchBody)\z/)

      expect(table.size).to eq 2
      expect(table.map { users(it).size }).to all(be_positive)
    end

    it "counts calls made from inline scripts in ERB, but not from the ERB tags" do
      called = graph.edges.select { it[:from] == "view:app/views/forms/show.html.erb" }.map { [it[:to], it[:line]] }

      expect(called).to eq [["name:reset", 3]]
    end
  end

  describe "graph integrity" do
    let(:sources) do
      {
        "app/javascript/markup.js" => "export default { computed: { fees() { return this.format(1); } }, methods: { format(x) { return x; } } };\n",
        "app/javascript/feed.js" => "export const feed = { url: window.Routes.orders_path() };\n",
        "app/javascript/form.vue" => <<~VUE
          <template><p v-html="$t('form.note_html', { status: $t('form.status') })" @click="$emit('done', $t('form.saved'))">{{ title }}</p></template>
          <script>
          import { mapFields } from "vuex-map-fields";
          export default { computed: { ...mapFields(["title"]) } };
          </script>
        VUE
      }
    end

    it "starts every mixin edge at a node that exists" do
      expect(graph.edges.pluck(:from).reject { graph.node?(it) }).to eq []
      expect(graph.in_edges("js:app/javascript/markup.js#default.format").pluck(:from)).to include("js:app/javascript/markup.js#default.fees")
    end

    it "records calls nested in another call's arguments in a template" do
      keys = graph.edges.select { it[:from] == "vue:app/javascript/form.vue" && it[:type] == :translates }.pluck(:to)

      expect(keys).to contain_exactly("i18n:form.note_html", "i18n:form.status", "i18n:form.saved")
    end

    it "finds path helpers read off window" do
      expect(graph.in_edges("route_helper:orders").pluck(:file, :line)).to eq [["app/javascript/feed.js", 1]]
    end

    it "doesn't invent a member for the getField getter" do
      expect(graph.nodes.keys.grep(/undefined/)).to eq []
    end
  end
end
