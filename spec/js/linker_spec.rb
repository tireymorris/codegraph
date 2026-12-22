require_relative "../support/source_tree"

RSpec.describe Codegraph::JS::Linker do
  let(:graph) { build_graph("config/application.rb" => "", **sources.transform_keys { "app/javascript/#{it}" }) }
  let(:run) { "js:app/javascript/run.js#run" }

  describe "imports" do
    subject { targets(run, :calls) }

    let(:sources) do
      {
        "pay.js" => "export function pay() {}\nexport default function settle() {}\n",
        "named.js" => "export { pay as charge } from './pay';\n",
        "all.js" => "export * from './named';\nexport * from './loop';\n",
        "loop.js" => "export * from './all';\n",
        "spaced.js" => "export * as money from './pay';\n",
        "folder/index.js" => "import { pay } from '../pay';\nexport { pay };\n",
        "run.js" => "#{import}\nexport function run() { #{call} }\n"
      }
    end

    {
      "a renamed export passed on" => ["import { charge } from './named';", "charge()", %w[pay.js#pay]],
      "a star export" => ["import { charge } from './all';", "charge()", %w[pay.js#pay]],
      "a namespace" => ["import * as money from './pay';", "money.pay()", %w[pay.js#pay]],
      "a default" => ["import settle from './pay';", "settle()", %w[pay.js#settle]],
      "a folder's index" => ["import { pay } from './folder';", "pay()", %w[pay.js#pay]],
      "a path from the script root" => ["import { pay } from '@/pay';", "pay()", %w[pay.js#pay]],
      "a bare path from the script root" => ["import { pay } from 'pay';", "pay()", %w[pay.js#pay]]
    }.each do |form, (import, call, expected)|
      context "with #{form}" do
        let(:import) { import }
        let(:call) { call }

        it { is_expected.to eq(expected.map { "js:app/javascript/#{it}" }) }
      end
    end

    context "with an alias from the Vite config" do
      let(:graph) do
        build_graph(
          "config/application.rb" => "",
          "vite.config.ts" => "export default { resolve: { alias: {\n  \"money\": \"app/javascript/shared/money\",\n} } }\n",
          "app/javascript/shared/money/pay.js" => "export function pay() {}\n",
          "app/javascript/run.js" => "import { pay } from 'money/pay';\nexport function run() { pay(); }\n"
        )
      end

      it { is_expected.to eq ["js:app/javascript/shared/money/pay.js#pay"] }
    end

    context "with a package" do
      let(:import) { "import { debounce } from '@scope/tools/fast';" }
      let(:call) { "debounce()" }

      it { is_expected.to eq ["pkg:@scope/tools#debounce"] }
    end

    context "with a name that star exports only pass around in a circle" do
      let(:import) { "import { gone } from './loop';" }
      let(:call) { "gone()" }

      it "settles for the module" do
        expect(subject).to eq ["js:app/javascript/loop.js"]
      end
    end
  end

  describe "assets" do
    let(:sources) { { "logo.svg" => "<svg/>", "run.js" => "import logo from './logo.svg';\nimport './gone.css';\n" } }

    it "keeps one that exists apart from one that's missing" do
      expect(targets("js:app/javascript/run.js", :imports)).to eq %w[asset:app/javascript/logo.svg asset:app/javascript/gone.css]
      expect(graph.node("asset:app/javascript/gone.css")[:props]).to include(missing: true)
      expect(graph.node("asset:app/javascript/logo.svg")[:props]).not_to include(missing: true)
    end
  end

  describe "requests" do
    subject { targets(run, :fetches) }

    let(:sources) { { "run.js" => "import axios from 'axios';\nimport { get } from 'lodash';\nexport function run() { #{call} }\n" } }

    {
      "an HTTP package" => ["axios.post('/orders')", ["url:POST /orders"]],
      "a global client given a path" => ["this.$api.get('/orders')", ["url:GET /orders"]],
      "a global client given anything else" => ["this.$store.get('orders')", []],
      "a function that only shares a verb's name" => ["get('/orders')", []]
    }.each do |form, (call, expected)|
      context "with #{form}" do
        let(:call) { call }

        it { is_expected.to eq expected }
      end
    end
  end

  describe "components" do
    let(:page) { "vue:app/javascript/page.vue" }
    let(:sources) do
      {
        "main.js" => "import Vue from 'vue';\nimport Badge from './badge.vue';\nVue.component('order-badge', Badge);\n",
        "badge.vue" => "<template><i /></template>\n<script>\nexport default { name: 'Badge' };\n</script>\n",
        "modal.vue" => "<template><i /></template>\n<script>\nexport default { name: 'Modal' };\n</script>\n",
        "base.vue" => "<template><i /></template>\n<script>\nexport default { methods: { close() {} } };\n</script>\n",
        "page.vue" => <<~VUE
          <template><div><order-badge /><late-modal /><unknown-thing /></div></template>
          <script>
          import Base from './base.vue';
          export default { extends: Base, components: { LateModal: () => import('./modal.vue') } };
          </script>
        VUE
      }
    end

    it "finds a tag registered for the whole app, one loaded late, and names one nobody defines" do
      expect(targets(page, :renders)).to eq %w[vue:app/javascript/badge.vue vue:app/javascript/modal.vue vue_tag:unknown-thing]
    end

    it "links a component to the one it extends" do
      expect(targets(page, :inherits)).to eq ["vue:app/javascript/base.vue"]
    end
  end

  describe "Vuex" do
    let(:sources) do
      {
        "store.js" => "import Vuex from 'vuex';\nimport cart from './cart';\nimport late from './late';\nconst store = new Vuex.Store({ modules: { cart } });\nstore.registerModule('late', late);\nexport default store;\n",
        "cart.js" => "import * as actions from './cart_actions';\nimport { mutations } from './cart_mutations';\nexport default { namespaced: true, state: { items: [], total: 0 }, actions, mutations };\n",
        "cart_actions.js" => "export function load({ commit, state }) { commit('fill', state.items); }\n",
        "cart_mutations.js" => "export const mutations = { fill(state) {} };\n",
        "late.js" => "export default { namespaced: true, actions: { load() {} }, getters: { ready: () => true } };\n",
        "page.vue" => <<~VUE
          <template><i /></template>
          <script>
          import { mapActions, mapState, mapGetters } from 'vuex';
          export default {
            props: ['kind'],
            computed: { ...mapState('cart', ['items']), ...mapGetters('late', { done: 'ready' }) },
            methods: {
              ...mapActions('cart', ['load']),
              any() { this.$store.dispatch(`${this.kind}/load`); },
              total() { return this.$store.state.cart.total; },
              ready() { return this.$store.getters['late/ready']; }
            }
          };
          </script>
        VUE
      }
    end

    def member(name) = "js:app/javascript/page.vue##{graph.nodes.keys.filter_map { it[/\Ajs:app\/javascript\/page\.vue#(.*\b#{name})\z/, 1] }.first}"

    it "places entries kept in other files under the module that uses them" do
      expect(targets("vuex:action:cart/load", :implemented_by)).to eq ["js:app/javascript/cart_actions.js#load"]
      expect(targets("vuex:mutation:cart/fill", :implemented_by)).to eq ["js:app/javascript/cart_mutations.js#mutations.fill"]
    end

    it "places a module registered later" do
      expect(targets("vuex:action:late/load", :implemented_by)).to eq ["js:app/javascript/late.js#default.actions.load"]
    end

    it "resolves names inside a module against the module" do
      expect(targets("js:app/javascript/cart_actions.js#load", :commits)).to eq ["vuex:mutation:cart/fill"]
      expect(targets("js:app/javascript/cart_actions.js#load", :references)).to include "vuex:state:cart/items"
    end

    it "ties mapped members to the entries they stand for" do
      expect(targets(member("load"), :alias_of)).to eq ["vuex:action:cart/load"]
      expect(targets(member("items"), :alias_of)).to eq ["vuex:state:cart/items"]
      expect(targets(member("done"), :alias_of)).to eq ["vuex:getter:late/ready"]
    end

    it "guesses every module when the namespace is only known at runtime" do
      edges = graph.out_edges(member("any"), type: :dispatches)

      expect(edges.pluck(:to)).to contain_exactly("vuex:action:cart/load", "vuex:action:late/load")
      expect(edges.map { it[:props][:confidence] }).to all eq :heuristic
    end

    it "reads state and getters off the store" do
      expect(targets(member("total"), :references)).to include "vuex:state:cart/total"
      expect(targets(member("ready"), :maps_getter)).to eq ["vuex:getter:late/ready"]
    end
  end
end
