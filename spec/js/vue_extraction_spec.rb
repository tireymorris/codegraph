require_relative "../support/source_tree"

RSpec.describe "What a Vue file's script and template say" do
  let(:graph) { build_graph("config/application.rb" => "", **sources.transform_keys { "app/javascript/#{it}" }) }
  let(:page) { "vue:app/javascript/page.vue" }

  def member(name) = "js:app/javascript/page.vue##{name}"

  describe "templates" do
    let(:child) { "vue:app/javascript/child.vue" }
    let(:sources) do
      {
        "child.vue" => "<template><i /></template>\n<script>\nexport default { name: 'Child', props: ['value', 'title', 'open'] };\n</script>\n",
        "page.vue" => <<~VUE
          <template><div>#{template}</div></template>
          <script>
          import Child from './child.vue';
          export default {
            components: { Child },
            data() { return { item: 1 }; },
            methods: { pay(a) {}, items() { return []; }, other() {} }
          };
          </script>
        VUE
      }
    end

    {
      "a call in v-for" => "<p v-for=\"(one, i) in items()\" :key=\"i\">{{ one }}</p>",
      "an inline handler" => "<b @click=\"pay(item)\" />",
      "a handler with several statements" => "<b @click=\"item = 2; items()\" />",
      "a filter's argument" => "<b>{{ items() | upper }}</b>"
    }.each do |form, template|
      context "with #{form}" do
        let(:template) { template }

        it "calls the method" do
          expect(targets(page, :calls)).to eq [member(template.include?("items()") ? "items" : "pay")]
        end
      end
    end

    context "with a loop variable named after a method" do
      let(:template) { "<b v-for=\"pay in [1]\">{{ pay }}</b>" }

      it "doesn't take the variable for the method" do
        expect(targets(page, :calls, :references)).not_to include member("pay")
      end
    end

    context "with bindings on a child" do
      let(:template) { "<child v-model=\"item\" :title=\"item\" :open.sync=\"item\" @saved=\"pay\" />" }

      it "records the props they pass and the events they listen for" do
        expect(graph.out_edges(page, type: :renders).first[:props]).to include(props: %w[value title open], events: contain_exactly("input", "update:open", "saved"))
      end
    end

    context "with every attribute passed on" do
      let(:template) { "<child v-bind=\"$attrs\" />" }

      it "says any prop may be passed" do
        expect(graph.out_edges(page, type: :renders).first[:props]).to include(props: ["*"])
      end
    end

    context "with a component chosen by a variable" do
      let(:template) { "<component :is=\"Child\" />" }

      it "renders the component of that name" do
        expect(targets(page, :renders)).to eq [child]
      end
    end
  end

  describe "options" do
    let(:sources) do
      {
        "page.vue" => <<~VUE
          <template><i /></template>
          <script>
          export default {
            emits: { saved: null },
            props: { title: String },
            watch: { title: 'load', open: { handler: 'load', immediate: true } },
            computed: { label: { get() { return this.title; }, set(v) { this.save(v); } } },
            created() { this.load(); },
            methods: { load() { const vm = this; vm.save(); }, save() { this.$emit('stored', 1); } }
          };
          </script>
        VUE
      }
    end

    it "follows watchers that name a method, lifecycle hooks and aliases of this" do
      expect(sources_of(member("load"), :calls)).to contain_exactly(member("watch:title"), member("watch:open"), member("created"))
      expect(sources_of(member("save"), :calls)).to contain_exactly(member("load"), member("label"))
    end

    it "lists declared and emitted events" do
      expect(targets(page, :emits)).to eq ["vue_event:saved"]
      expect(targets(member("save"), :emits)).to eq ["vue_event:stored"]
    end
  end

  describe "a script setup" do
    let(:sources) do
      {
        "page.vue" => <<~VUE
          <template><b @click="save">{{ title }}</b></template>
          <script setup lang="ts">
          const { title } = defineProps<{ title: string }>();
          const emit = defineEmits(['saved']);
          function save() { emit('saved'); }
          </script>
        VUE
      }
    end

    it "reads typed props and declared events" do
      expect(graph.node(page)[:props]).to include(props: ["title"], emits: ["saved"], script_setup: true)
      expect(targets(member("save"), :emits)).to eq ["vue_event:saved"]
    end
  end

  describe "translations" do
    subject { targets("js:app/javascript/run.js#run", :translates) }

    let(:sources) { { "run.js" => "const tt = (key) => window.t(`shop.${key}`);\nexport function run(a) { #{call} }\n" } }

    {
      "either of two keys" => ["window.t(a ? 'shop.open' : 'shop.shut')", %w[i18n:shop.open i18n:shop.shut]],
      "a fallback key" => ["window.t(a || 'shop.open')", %w[i18n:shop.open]],
      "an interpolated key" => ["this.$t(`shop.${a}.title`)", %w[i18n:shop.*.title]],
      "a wrapper that adds a prefix" => ["tt('open')", %w[i18n:shop.open]]
    }.each do |form, (call, keys)|
      context "with #{form}" do
        let(:call) { call }

        it { is_expected.to match_array keys }
      end
    end
  end

  describe "requests and routes" do
    let(:sources) do
      {
        "run.js" => <<~JS
          import axios from 'axios';
          import * as Routes from './routes';
          export function load(id) { axios.get('/orders/' + id); }
          export function send() { axios.post(Routes.orders_path()); }
          export function visit() { window.location = Routes.order_path(1); }
          export function plain(id) { fetch(`/orders/${id}`, { method: 'DELETE' }); }
        JS
      }
    end

    it "joins the parts of a URL and reads fetch's method" do
      expect(targets("js:app/javascript/run.js#load", :fetches)).to eq ["url:GET /orders/:param"]
      expect(targets("js:app/javascript/run.js#plain", :fetches)).to eq ["url:DELETE /orders/:param"]
    end

    it "ties route helpers to requests and to other uses" do
      expect(targets("js:app/javascript/run.js#send", :fetches)).to eq ["route_helper:orders"]
      expect(targets("js:app/javascript/run.js#visit", :uses_route)).to eq ["route_helper:order"]
    end
  end

  describe "files that don't parse" do
    let(:sources) { { "page.vue" => "<template><b>{{ 1 + }}</b></template>\n<script>\nexport default { methods: { load() {} } };\n</script>\n" } }

    it "keeps what it can read" do
      expect(graph.node(member("load"))).to be_present
    end
  end
end
