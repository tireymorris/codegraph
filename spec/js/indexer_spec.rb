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
      "app/javascript/shared/plugins/joy_fetch.js" => "export const post = (url) => fetch(url, { method: 'POST' });\n",
      "app/javascript/shared/save_button.vue" => <<~VUE,
        <template><button @click="$emit('saved', title)">{{ title }}</button></template>
        <script>
        import highlightable from "./highlightable.js";
        export default { name: "SaveButton", mixins: [highlightable], props: ["title"], methods: { focus() { this.clearHighlight(); } } };
        </script>
      VUE
      "app/javascript/shared/highlightable.js" => "export default { methods: { clearHighlight() {} } };\n",
      "app/javascript/pages/trip_page.vue" => <<~VUE
        <template><save-button ref="button" :title="label" @saved="archive" /></template>
        <script setup>
        import SaveButton from "@/shared/save_button.vue";
        import { post } from "@/shared/plugins/joy_fetch.js";

        const label = "Archive";
        function archive() {
          this.$refs.button.focus();
          post(`/trips/${label}/archive`);
        }
        </script>
      VUE
    }
  end

  let(:page) { "vue:app/javascript/pages/trip_page.vue" }

  before { skip "needs node_modules with @babel/parser" unless Pathname(File.expand_path("../../node_modules/@babel/parser", __dir__)).exist? }

  def edges(from, type) = graph.out_edges(from, type:)

  it "binds imported calls to the exporting declaration" do
    expect(edges("js:app/javascript/pages/trip_page.vue#archive", :calls).pluck(:to)).to include("js:app/javascript/shared/plugins/joy_fetch.js#post")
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
  expect(edges("js:app/javascript/pages/trip_page.vue#archive", :calls).pluck(:to)).to include("js:app/javascript/shared/save_button.vue#focus")
end

it "binds this-calls to members of a default-export mixin" do
  expect(edges("js:app/javascript/shared/save_button.vue#focus", :calls).pluck(:to))
    .to include("js:app/javascript/shared/highlightable.js#default.clearHighlight")
end

  it "records fetched URL patterns with params" do
    expect(graph.node?("url:POST /trips/:param/archive")).to be(true)
  end
end
