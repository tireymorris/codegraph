require_relative "../support/source_tree"

RSpec.describe "Declarations and imports" do
  {
    "Lua" => {
      "a table of functions a module returns" => [{ "pay.lua" => "local function charge() end\nreturn { charge = charge }\n", "run.lua" => "local pay = require('pay')\nfunction run() pay.charge() end\n" }, "lua:run.run", "lua:pay.charge"],
      "a module named from another root" => [{ "plugins/shop/pay.lua" => "local M = {}\nfunction M.charge() end\nreturn M\n", "run.lua" => "local pay = require('shop.pay')\nfunction run() pay.charge() end\n" }, "lua:run.run", "lua:plugins.shop.pay.charge"],
      "a function assigned to an exported table" => [{ "pay.lua" => "local M = {}\nlocal function charge() end\nM.settle = charge\nreturn M\n", "run.lua" => "local pay = require('pay')\nfunction run() pay.settle() end\n" }, "lua:run.run", "lua:pay.charge"],
      "a function expression in an exported table" => [{ "pay.lua" => "local M = {}\nM.charge = function(a) end\nreturn M\n", "run.lua" => "local pay = require('pay')\nfunction run() pay.charge(1) end\n" }, "lua:run.run", "lua:pay.charge"],
      "a method called on self" => [{ "shop.lua" => "local M = {}\nfunction M:charge() end\nfunction M:run() self:charge() end\nreturn M\n", "gift.lua" => "local M = {}\nfunction M:charge() end\nreturn M\n" }, "lua:shop.run", "lua:shop.charge"],
      "a self parameter" => [{ "shop.lua" => "local M = {}\nfunction M.charge(self) end\nfunction M.run(self) self:charge() end\nreturn M\n", "gift.lua" => "local M = {}\nfunction M:charge() end\nreturn M\n" }, "lua:shop.run", "lua:shop.charge"],
      "a table the module keeps to itself" => [{ "shop.lua" => "local Shop = {}\nfunction Shop:charge() end\nfunction Shop:run() self:charge() end\n", "gift.lua" => "local M = {}\nfunction M:charge() end\nreturn M\n" }, "lua:shop.Shop.run", "lua:shop.Shop.charge"],
      "a module required in the middle of the call" => [{ "pay.lua" => "local M = {}\nfunction M.charge() end\nreturn M\n", "run.lua" => "function run() require('pay').charge() end\n" }, "lua:run.run", "lua:pay.charge"],
      "a function passed along" => [{ "a.lua" => "local function charge() end\nlocal function run(each)\n  each(function(a) charge() end)\nend\n" }, "lua:a.run", "lua:a.charge"]
    },
    "Elixir" => {
      "an alias with another name" => [{ "a.ex" => "defmodule Shop.Pay do\n  def charge(a), do: a\nend\ndefmodule Shop.Run do\n  alias Shop.Pay, as: Till\n  def run(x), do: Till.charge(x)\nend\n" }, "ex:Shop.Run.run", "ex:Shop.Pay.charge"],
      "several aliases at once" => [{ "a.ex" => "defmodule Shop.Pay do\n  def charge(a), do: a\nend\ndefmodule Shop.Run do\n  alias Shop.{Pay, Other}\n  def run(x), do: Pay.charge(x)\nend\n" }, "ex:Shop.Run.run", "ex:Shop.Pay.charge"],
      "a pipe" => [{ "a.ex" => "defmodule Pay do\n  def charge(a), do: a\n  def run(x), do: x |> charge()\nend\n" }, "ex:Pay.run", "ex:Pay.charge"],
      "a pipe without parentheses" => [{ "a.ex" => "defmodule Pay do\n  def charge(a), do: a\n  def run(x), do: x |> charge\nend\n" }, "ex:Pay.run", "ex:Pay.charge"],
      "a function with a guard" => [{ "a.ex" => "defmodule Pay do\n  def charge(a) when is_integer(a), do: a\n  def run(x), do: charge(x)\nend\n" }, "ex:Pay.run", "ex:Pay.charge"],
      "an imported module" => [{ "a.ex" => "defmodule Pay do\n  def charge(a), do: a\nend\ndefmodule Run do\n  import Pay\n  def run(x), do: charge(x)\nend\n" }, "ex:Run.run", "ex:Pay.charge"],
      "a pipe into another module" => [{ "a.ex" => "defmodule Pay do\n  def charge(a), do: a\nend\ndefmodule Run do\n  def run(x), do: x |> Pay.charge()\nend\n" }, "ex:Run.run", "ex:Pay.charge"],
      "an anonymous function" => [{ "a.ex" => "defmodule Pay do\n  def charge(a), do: a\n  def run(x), do: Enum.map(x, fn a -> charge(a) end)\nend\n" }, "ex:Pay.run", "ex:Pay.charge"],
      "a protocol" => [{ "a.ex" => "defprotocol Pay do\n  def charge(a)\nend\ndefimpl Pay, for: Gift do\n  def charge(a), do: a\nend\ndefmodule Run do\n  def run(x), do: Pay.charge(x)\nend\n" }, "ex:Run.run", "ex:Pay.charge"]
    },
    "JavaScript" => {
      "a module required in the middle of the call" => [{ "pay.js" => "exports.charge = () => {};\n", "run.js" => "function run() { require('./pay').charge(); }\n" }, "js:run.js#run", "js:pay.js#charge"],
      "a function expression in an exported object" => [{ "pay.js" => "const settle = () => {};\nmodule.exports = { charge: function () {} };\n", "tax.js" => "module.exports = function add() {};\n", "run.js" => "const pay = require('./pay');\nfunction run() { pay.charge(); }\n" }, "js:run.js#run", "js:pay.js#charge"],
      "a renamed function in an exported object" => [{ "pay.js" => "const settle = () => {};\nmodule.exports = { charge: settle };\n", "tax.js" => "module.exports = function add() {};\n", "run.js" => "const pay = require('./pay');\nfunction run() { pay.charge(); }\n" }, "js:run.js#run", "js:pay.js#settle"],
      "another module in an exported object" => [{ "pay.js" => "const settle = () => {};\nmodule.exports = { charge: require('./tax') };\n", "tax.js" => "module.exports = function add() {};\n", "run.js" => "const pay = require('./pay');\nfunction run() { pay.charge(); }\n" }, "js:run.js#run", "js:tax.js#add"],
      "a class a module is" => [{ "till.js" => "module.exports = class Till { static open() {} };\n", "run.js" => "const Till = require('./till');\nfunction run() { Till.open(); }\n" }, "js:run.js#run", "js:till.js#Till.open"]
    },
    "Dart" => {
      "a package import" => [{ "pubspec.yaml" => "name: shop\n", "lib/pay.dart" => "void charge() {}\n", "bin/run.dart" => "import 'package:shop/pay.dart';\nvoid run() { charge(); }\n" }, "dart:run", "dart:charge"]
    },
    "Swift" => {
      "an extension" => [{ "a.swift" => "class Item {}\nextension Item { func pay() {} }\nfunc run(one: Item) { one.pay() }\n" }, "swift:run", "swift:Item#pay"],
      "a computed property" => [{ "a.swift" => "class Item {\n  func pay() -> Int { 1 }\n  var total: Int { pay() }\n}\n" }, "swift:Item#total", "swift:Item#pay"],
      "super" => [{ "a.swift" => "class Base { func pay() {} }\nclass Item: Base { func run() { super.pay() } }\n" }, "swift:Item#run", "swift:Base#pay"],
      "an enum's method" => [{ "a.swift" => "enum Kind {\n  case card, cash\n  func pay() {}\n}\nfunc run(kind: Kind) { kind.pay() }\n" }, "swift:run", "swift:Kind#pay"]
    },
    "C#" => {
      "an alias" => [{ "a.cs" => "namespace Shop { public class Pay { public static void Charge() {} } }\n", "b.cs" => "using Till = Shop.Pay;\nclass Runner { void Run() { Till.Charge(); } }\n" }, "cs:Runner#Run", "cs:Shop.Pay#Charge"],
      "a static import" => [{ "a.cs" => "namespace Shop { public static class Pay { public static void Charge() {} } }\n", "b.cs" => "using static Shop.Pay;\nclass Runner { void Run() { Charge(); } }\n" }, "cs:Runner#Run", "cs:Shop.Pay#Charge"],
      "an extension method" => [{ "a.cs" => "class Item {}\nstatic class More { public static void Pay(this Item one) {} }\nclass Runner { void Run(Item one) { one.Pay(); } }\n" }, "cs:Runner#Run", "cs:More#Pay"],
      "a local function" => [{ "a.cs" => "class Runner { void Run() { void Pay() {} Pay(); } }\n" }, "cs:Runner#Run", "cs:Runner#Run.Pay"],
      "base" => [{ "a.cs" => "class Base { public virtual void Pay() {} }\nclass Item : Base { public void Run() { base.Pay(); } }\n" }, "cs:Item#Run", "cs:Base#Pay"],
      "a property's body" => [{ "a.cs" => "class Item { int Pay() => 1; int Total => Pay(); }\n" }, "cs:Item#Total", "cs:Item#Pay"]
    },
    "Kotlin" => {
      "a companion object" => [{ "a.kt" => "class Item {\n  companion object {\n    fun make() {}\n  }\n}\nfun run() { Item.make() }\n" }, "kt:run", "kt:Item#make"],
      "an object" => [{ "a.kt" => "object Till {\n  fun pay() {}\n}\nfun run() { Till.pay() }\n" }, "kt:run", "kt:Till#pay"],
      "an extension function" => [{ "a.kt" => "class Item\nfun Item.pay() {}\nfun run(one: Item) { one.pay() }\n" }, "kt:run", "kt:pay"],
      "super" => [{ "a.kt" => "open class Base {\n  open fun pay() {}\n}\nclass Item : Base() {\n  fun run() { super.pay() }\n}\n" }, "kt:Item#run", "kt:Base#pay"]
    },
    "Rust" => {
      "a renamed use" => [{ "src/pay.rs" => "pub fn charge() {}\n", "src/lib.rs" => "mod pay;\nuse crate::pay::charge as settle;\nfn run() { settle(); }\n" }, "rs:run", "rs:pay::charge"],
      "a module brought in with self" => [{ "src/pay.rs" => "pub fn charge() {}\n", "src/lib.rs" => "mod pay;\nuse crate::pay::{self};\nfn run() { pay::charge(); }\n" }, "rs:run", "rs:pay::charge"],
      "a trait's default method" => [{ "src/lib.rs" => "trait Pay { fn charge(&self) {} }\nstruct Item;\nimpl Pay for Item {}\nfn run(one: Item) { one.charge(); }\n" }, "rs:run", "rs:Pay#charge"],
      "a type alias" => [{ "src/lib.rs" => "struct Item;\nimpl Item { fn pay(&self) {} }\ntype One = Item;\nfn run(one: One) { one.pay(); }\n" }, "rs:run", "rs:Item#pay"],
      "an enum's method" => [{ "src/lib.rs" => "enum Kind { Card(u8), Cash }\nimpl Kind { fn pay(&self) {} }\nfn run(kind: Kind) { kind.pay(); }\n" }, "rs:run", "rs:Kind#pay"],
      "a call inside a macro" => [{ "src/lib.rs" => "fn pay() -> u8 { 1 }\nfn run() { println!(\"{}\", pay()); }\n" }, "rs:run", "rs:pay"],
      "a macro" => [{ "src/lib.rs" => "macro_rules! pay { () => {} }\nfn run() { pay!(); }\n" }, "rs:run", "rs:pay!"]
    },
    "Go" => {
      "an embedded struct" => [{ "go.mod" => "module a\n", "a.go" => "package a\n\ntype Base struct{}\n\nfunc (b *Base) Pay() {}\n\ntype Item struct{ Base }\n\nfunc run(one *Item) { one.Pay() }\n" }, "go:run", "go:Base#Pay"],
      "an interface with one implementation" => [{ "go.mod" => "module a\n", "a.go" => "package a\n\ntype Payer interface{ Pay() }\n\nfunc run(one Payer) { one.Pay() }\n" }, "go:run", "go:Payer#Pay"],
      "a renamed import" => [{ "go.mod" => "module a\n", "pay/pay.go" => "package pay\n\nfunc Charge() {}\n", "a.go" => "package a\n\nimport till \"a/pay\"\n\nfunc run() { till.Charge() }\n" }, "go:run", "go:pay.Charge"],
      "a generic type" => [{ "go.mod" => "module a\n", "a.go" => "package a\n\ntype Box[T any] struct{ held T }\n\nfunc (b *Box[T]) Pay() {}\n\ntype Item struct{}\n\nfunc run(one *Box[Item]) { one.Pay() }\n" }, "go:run", "go:Box#Pay"],
      "a type alias" => [{ "go.mod" => "module a\n", "a.go" => "package a\n\ntype Item struct{}\n\nfunc (i *Item) Pay() {}\n\ntype One = Item\n\nfunc run(one *One) { one.Pay() }\n" }, "go:run", "go:Item#Pay"]
    },
    "TypeScript" => {
      "a class held in a constant" => [{ "a.ts" => "export const Item = class {\n  pay() {}\n};\nfunction run() { new Item().pay(); }\n" }, "js:a.ts#run", "js:a.ts#Item.pay"],
      "an interface's method" => [{ "a.ts" => "interface Item {\n  pay(): void;\n}\nfunction run(one: Item) { one.pay(); }\n" }, "js:a.ts#run", "js:a.ts#Item.pay"],
      "an abstract method" => [{ "a.ts" => "abstract class Item {\n  abstract pay(): void;\n  run() { this.pay(); }\n}\n" }, "js:a.ts#Item.run", "js:a.ts#Item.pay"],
      "a function held by a class field" => [{ "a.ts" => "class Item {\n  pay = () => {};\n  run() { this.pay(); }\n}\n" }, "js:a.ts#Item.run", "js:a.ts#Item.pay"],
      "a parameter that is also a property" => [{ "a.ts" => "class Item { pay() {} }\nclass Shop {\n  constructor(private one: Item) {}\n  run() { this.one.pay(); }\n}\n" }, "js:a.ts#Shop.run", "js:a.ts#Item.pay"],
      "a function in an object" => [{ "a.ts" => "const till = {\n  pay: () => {},\n  charge() {},\n};\nfunction run() { till.pay(); }\n" }, "js:a.ts#run", "js:a.ts#till.pay"],
      "a destructured require" => [{ "pay.js" => "function charge() {}\nmodule.exports = { charge };\n", "a.js" => "const { charge: settle } = require('./pay');\nfunction run() { settle(); }\n" }, "js:a.js#run", "js:pay.js#charge"],
      "a type taken from a value" => [{ "a.ts" => "class Item { pay() {} }\nconst made = new Item();\nfunction run(one: typeof made) { one.pay(); }\n" }, "js:a.ts#run", "js:a.ts#Item.pay"]
    }
  }.each do |language, forms|
    describe language do
      forms.each do |form, (files, from, callee)|
        it "follows a call through #{form}" do
          graph = build_graph(files)

          expect(graph.out_edges(from, type: :calls).pluck(:to)).to eq [callee]
        end
      end
    end
  end

  {
    "Lua" => [{ "pay.lua" => "return {}\n", "run.lua" => "function run() require('pay').charge() end\n" }, "file:run.lua", "file:pay.lua"],
    "JavaScript" => [{ "pay.js" => "exports.charge = () => {};\n", "run.js" => "function run() { require('./pay').charge(); }\n" }, "js:run.js", "js:pay.js"]
  }.each do |language, (files, from, to)|
    it "imports a #{language} module required in the middle of a call" do
      graph = build_graph(files)

      expect(graph.out_edges(from, type: :imports).pluck(:to)).to eq [to]
    end
  end

  it "references a function an Elixir capture passes along" do
    graph = build_graph("a.ex" => "defmodule Pay do\n  def charge(a), do: a\n  def run(x), do: Enum.map(x, &charge/1)\nend\n")

    expect(graph.out_edges("ex:Pay.run", type: :references).pluck(:to)).to eq ["ex:Pay.charge"]
  end

  it "ties an Elixir module to the behaviour it follows" do
    graph = build_graph("a.ex" => "defmodule Payer do\n  @callback charge(any) :: any\nend\ndefmodule Card do\n  @behaviour Payer\n  def charge(a), do: a\nend\n")

    expect(graph.out_edges("ex:Card", type: :inherits).pluck(:to)).to eq ["ex:Payer"]
  end
end
