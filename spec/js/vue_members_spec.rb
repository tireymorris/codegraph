require_relative "../support/source_tree"

RSpec.describe "Vue and Vuex members" do
  def users(graph, id) = graph.in_edges(id).reject { it[:type] == :contains }.pluck(:from)

  it "follows underscored methods and watched properties" do
    graph = build_graph("a.vue" => <<~VUE)
      <script>
      export default {
        computed: { needed() { return 1; } },
        watch: { needed(now) { if (now) this._load(); } },
        methods: { _load() {}, reload() { this._load(); } },
      };
      </script>
    VUE
    expect(users(graph, "js:a.vue#needed")).to eq ["js:a.vue#watch:needed"]
    expect(users(graph, "js:a.vue#_load")).to contain_exactly("js:a.vue#watch:needed", "js:a.vue#reload")
  end

  it "reads a store action wrapped in another function" do
    graph = build_graph("store.js" => <<~JS)
      import Vue from "vue"; import Vuex from "vuex"; import debounce from "debounce";
      export default new Vuex.Store({
        state: { saving: false },
        mutations: { setSaving(state, saving) { state.saving = saving; } },
        actions: { save: debounce(async ({ commit }) => { commit("setSaving", true); }, 500) },
      });
    JS
    expect(users(graph, "vuex:mutation:setSaving")).to eq ["js:store.js#default.actions.save"]
  end

  it "reads createStore as a Vuex store only when it comes from vuex" do
    store = "export default createStore({ state: { saving: false }, mutations: { setSaving(state) { state.saving = true; } } });"
    graph = build_graph("ours.js" => "import { createStore } from './factory';\n#{store}\n")
    expect(graph.node?("vuex:mutation:setSaving")).to be false

    graph = build_graph("theirs.js" => "import { createStore } from 'vuex';\n#{store}\n")
    expect(graph.node?("vuex:mutation:setSaving")).to be true
  end

  it "doesn't call a window event handler unused" do
    graph = build_graph("nav.js" => "window.onpopstate = function (event) { load(event); };\nwindow.leftover = function () {};\n")
    unused = Codegraph::Query.new(graph).unused(kind: "js_function")
    expect(unused).to include "leftover"
    expect(unused).not_to include "onpopstate"
  end
end
