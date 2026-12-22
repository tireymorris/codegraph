# frozen_string_literal: true

require "spec_helper"
require "support/source_tree"

RSpec.describe "TypeScript with types" do
  include SourceTree

  attr_reader :graph

  def callees(from, files)
    @graph = build_graph(files)
    targets(from, :calls)
  end

  it "follows injected services, interfaces and path aliases" do
    files = {
      "tsconfig.json" => "{\n  // aliases\n  \"compilerOptions\": { \"paths\": { \"#db/*\": [\"./src/db/*\"] } },\n}\n",
      "src/db/store.ts" => "export interface Finder { find(id: number): Promise<Order>; }\nexport class Order { settle() {} }\nexport class Store implements Finder { async find(id: number) { return new Order(); } }\n",
      "src/pay.ts" => "import { Finder } from '#db/store.js';\nexport class Pay {\n  constructor(private readonly finder: Finder) {}\n  async run() { const order = await this.finder.find(1); order.settle(); }\n}\n"
    }
    expect(callees("js:src/pay.ts#Pay.run", files)).to contain_exactly("js:src/db/store.ts#Finder.find", "js:src/db/store.ts#Order.settle")
    expect(targets("js:src/db/store.ts#Finder.find", :implemented_by)).to eq ["js:src/db/store.ts#Store.find"]
  end

  it "reads what a returned or typed object holds" do
    files = {
      "a.ts" => "export class Ctx { newUser() {} }\nexport const setup = () => { const ctx = new Ctx(); return { ctx }; };\nexport function use({ ctx }: { ctx: Ctx }) { ctx.newUser(); }\n",
      "b.ts" => "import { setup } from './a';\nexport function go() { const { ctx } = setup(); ctx.newUser(); }\n"
    }
    expect(callees("js:b.ts#go", files)).to include "js:a.ts#Ctx.newUser"
    expect(targets("js:a.ts#use", :calls)).to eq ["js:a.ts#Ctx.newUser"]
  end

  it "fills in type parameters from subclasses, arguments and constructors" do
    files = {
      "a.ts" => "export class Order { settle() {} }\nexport class Repo<T> { find(): Promise<T> { return null!; } }\nexport class Orders extends Repo<Order> {}\n" \
        "export class Ctx<S extends new () => any> { sut: InstanceType<S>; constructor(type: S) {} }\nexport const make = <S extends new () => any>(type: S) => { const ctx = new Ctx(type); return { sut: ctx.sut }; };\n",
      "b.ts" => "import { Order, Orders, make } from './a';\nexport async function kept(orders: Orders) { const order = await orders.find(); order.settle(); }\nexport function built() { const { sut } = make(Order); sut.settle(); }\n"
    }
    expect(callees("js:b.ts#kept", files)).to include "js:a.ts#Order.settle"
    expect(targets("js:b.ts#built", :calls)).to include "js:a.ts#Order.settle"
  end

  it "resolves workspace packages and CommonJS exports" do
    files = {
      "packages/core/package.json" => "{\"name\": \"@shop/core\", \"main\": \"dist/index.js\"}",
      "packages/core/src/index.js" => "const Cart = require('./cart');\nmodule.exports = { Cart, total() { return new Cart().sum(); } };\n",
      "packages/core/src/cart.js" => "class Cart { sum() { return 1; } }\nmodule.exports = Cart;\n",
      "app/main.js" => "const core = require('@shop/core');\nfunction run() { return core.total(); }\n"
    }
    expect(callees("js:app/main.js#run", files)).to eq ["js:packages/core/src/index.js#total"]
    expect(targets("js:packages/core/src/index.js#total", :calls)).to eq ["js:packages/core/src/cart.js#Cart.sum"]
  end

  it "reads Svelte components and their markup" do
    @graph = build_graph(
      "src/lib/Button.svelte" => "<button>ok</button>\n",
      "src/lib/pay.ts" => "export function pay() {}\n",
      "src/App.svelte" => "<script lang=\"ts\">\n  import Button from '$lib/Button.svelte';\n  import { pay } from '$lib/pay';\n</script>\n\n<Button on:click={() => pay()} />\n"
    )
    expect(targets("js:src/App.svelte", :references)).to eq ["js:src/lib/Button.svelte"]
    expect(targets("js:src/App.svelte", :calls)).to eq ["js:src/lib/pay.ts#pay"]
  end

  it "names the outside class that a class inherits" do
    graph = build_graph("a.ts" => "import { Controller } from '@hotwired/stimulus';\nexport class Menu extends Controller {}\nexport class Lost extends Error {}\n")
    parents = graph.edges.select { it[:type] == :inherits }.pluck(:to)
    expect(parents).to contain_exactly("pkg:@hotwired/stimulus#Controller", "js:Error")
    expect(parents).to all(satisfy { graph.node?(it) })
  end

  it "gives a class made inside a function a node of its own" do
    graph = build_graph("a.ts" => "import { pay } from './b';\nexport function make() {\n  class Orders {\n    settle() { return pay(); }\n  }\n  return Orders;\n}\n", "b.ts" => "export function pay() {}\n")
    expect(graph.out_edges("js:a.ts#make.Orders.settle", type: :calls).pluck(:to)).to eq ["js:b.ts#pay"]
    expect(graph.edges.reject { graph.node?(it[:from]) && graph.node?(it[:to]) }).to eq []
  end

  it "knows what a class made from a Map holds, and what destructuring reads" do
    graph = build_graph(
      "a.ts" => "export class Module {\n  get controllers() { return 1; }\n  close() {}\n}\nexport class Modules extends Map<string, Module> {}\n",
      "b.ts" => "import { Module, Modules } from './a';\nclass Host {\n  constructor(private modules: Modules) {}\n  stop(key: string) { this.modules.get(key).close(); }\n  every() { this.modules.forEach(module => module.close()); }\n  read(module: Module) { const { controllers } = module; return controllers; }\n  list() { this.modules.forEach(({ controllers }) => controllers); }\n}\n"
    )
    used = ->(name) { graph.out_edges("js:b.ts#Host.#{name}", type: %i[calls references]).pluck(:to) }
    expect(used["stop"]).to include "js:a.ts#Module.close"
    expect(used["every"]).to include "js:a.ts#Module.close"
    expect(used["read"]).to include "js:a.ts#Module.controllers"
    expect(used["list"]).to include "js:a.ts#Module.controllers"
  end

  it "takes a dependency from npm even when a sample app has its name" do
    files = {
      "package.json" => %({ "name": "nest", "workspaces": ["packages/*"], "dependencies": { "fastify": "5.0.0", "common": "1.0.0" } }),
      "sample/package.json" => %({ "name": "fastify" }), "sample/src/main.ts" => "export const start = () => 1;\n",
      "packages/common/package.json" => %({ "name": "common" }), "packages/common/src/index.ts" => "export const shared = () => 1;\n",
      "src/app.ts" => %(import { start } from "fastify";\nimport { shared } from "common";\nexport const run = () => { start(); shared(); };\n)
    }
    expect(callees("js:src/app.ts#run", files).grep(/\Ajs:/)).to eq ["js:packages/common/src/index.ts#shared"]
  end
end
