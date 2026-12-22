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

  it "reads every top-level element of a template" do
    graph = build_graph("a.vue" => <<~VUE)
      <script setup>
      const open = () => {};
      const close = () => {};
      </script>
      <template>
        <header @click="open" />
        <footer @click="close" />
      </template>
    VUE
    expect(graph.in_edges("js:a.vue#close").reject { it[:type] == :contains }.pluck(:from, :line)).to eq [["vue:a.vue", 7]]
  end

  it "follows `this` in a template" do
    graph = build_graph("a.vue" => <<~VUE)
      <template><input :placeholder="this.hint" /></template>
      <script>
      export default { computed: { hint() { return "Name"; } } };
      </script>
    VUE
    expect(users(graph, "js:a.vue#hint")).to eq ["vue:a.vue"]
  end

  it "gives a store action one definition when its section is a separate constant" do
    graph = build_graph("store.js" => <<~JS)
      const state = { saving: false };
      const mutations = { setSaving(state, saving) { state.saving = saving; } };
      const actions = {
        save({ commit }) { commit("setSaving", true); },
        saveTwice({ dispatch }) { dispatch("save"); },
      };
      export default { state, mutations, actions };
    JS
    query = Codegraph::Query.new(graph)
    expect(query.unused(kind: "js_function")).to include "0 with no references at all"
    expect(query.search(query: "save", kind: "js_function").scan(/js:store\S+/)).to contain_exactly("js:store.js#actions.save", "js:store.js#actions.saveTwice")
    expect(users(graph, "vuex:action:save")).to eq ["js:store.js#actions.saveTwice"]
  end

  it "lists the project's subclasses of a library's class" do
    graph = build_graph("a.jsx" => %(import React from "react";\nexport class Box extends React.Component { render() { return null; } }\n))
    parent = graph.out_edges("js:a.jsx#Box", type: :inherits).first[:to]
    expect(Codegraph::Query.new(graph).hierarchy(target: parent)).to include("descendants (1):\n  js:a.jsx#Box")
  end

  it "reads a template that uses TypeScript" do
    graph = build_graph("a.vue" => <<~VUE)
      <script setup lang="ts">
      const focus = () => {};
      </script>
      <template><input v-if="!node" /><iframe v-else :src="node!.attrs.src" @mouseenter="focus" /></template>
    VUE
    expect(users(graph, "js:a.vue#focus")).to eq ["vue:a.vue"]
  end

  it "counts a computed key as reaching everything the object holds" do
    graph = build_graph("quotes.js" => <<~JS)
      const RAILS = { wire: { keep: () => 1 }, card: { keep: () => 2 } };
      const FIXED = { wire: { keep: () => 3 } };
      export function fetchQuote(rail) {
        const { keep } = RAILS[rail];
        return [keep(), FIXED];
      }
      fetchQuote("wire");
    JS
    unused = Codegraph::Query.new(graph).unused(kind: "js_function")
    expect(unused).to include("1 with no references at all", "js:quotes.js#FIXED.wire.keep")
  end
end
