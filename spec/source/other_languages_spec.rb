require_relative "../support/source_tree"

RSpec.describe "Rust, Elixir, Lua and C" do
  let(:graph) { build_graph(sources) }

  describe "Rust" do
    let(:sources) do
      {
        "Cargo.toml" => "[package]\nname = \"my-shop\"\n",
        "src/lib.rs" => "pub mod order;\npub mod store;\npub const LIMIT: u32 = 1;\n",
        "src/order.rs" => "#[derive(Debug)]\npub struct Order { id: u32 }\n\nimpl Order {\n    pub fn new(id: u32) -> Self { Order { id } }\n    pub fn settle(&self) {}\n}\n",
        "src/store/mod.rs" => <<~RUST
          use crate::order::Order;
          use crate::LIMIT;
          use std::sync::Arc;

          pub trait Finder { fn find(&self, id: u32) -> Option<Order>; }

          pub struct Store { cache: Vec<Order> }

          impl Finder for Store {
              fn find(&self, id: u32) -> Option<Order> {
                  self.close();
                  Some(Order::new(id))
              }
          }

          impl Store { fn close(&self) {} }

          pub fn pay(finder: Arc<dyn Finder>) -> Result<(), Error> {
              let order = finder.find(LIMIT)?;
              order.settle();
              Ok(())
          }

          fn every(orders: &[Order]) {
              for order in orders.iter() { order.settle(); }
              println!("{}", pay(orders));
          }
        RUST
      }
    end

    it "resolves traits, impls, wrappers and macro arguments" do
      expect(targets("rs:my_shop::store::pay", :calls)).to include("rs:my_shop::store::Finder#find", "rs:my_shop::order::Order#settle")
      expect(targets("rs:my_shop::store::pay", :references)).to include("rs:my_shop::LIMIT")
      expect(targets("rs:my_shop::store::Store#find", :calls)).to include("rs:my_shop::store::Store#close", "rs:my_shop::order::Order#new")
      expect(targets("rs:my_shop::store::Finder#find", :implemented_by)).to eq ["rs:my_shop::store::Store#find"]
      expect(targets("rs:my_shop::store::every", :calls)).to include("rs:my_shop::order::Order#settle", "rs:my_shop::store::pay")
    end
  end

  describe "Elixir" do
    let(:sources) do
      {
        "lib/shop/order.ex" => "defmodule Shop.Order do\n  defstruct [:id]\n\n  def settle(order), do: check(order)\n\n  defp check(order), do: order\nend\n",
        "lib/shop/service.ex" => "defmodule Shop.Service do\n  alias Shop.{Order, Store}\n  import Shop.Helpers\n\n  def pay(id) do\n    id |> Store.find() |> Order.settle()\n    help(%Order{id: id})\n    Enum.each([], &Order.settle/1)\n  end\nend\n",
        "lib/shop/store.ex" => "defmodule Shop.Store do\n  def find(id), do: id\nend\n\ndefmodule Shop.Helpers do\n  def help(x), do: x\nend\n"
      }
    end

    it "resolves aliases, imports, pipes and private functions" do
      expect(targets("ex:Shop.Service.pay", :calls)).to include("ex:Shop.Store.find", "ex:Shop.Order.settle", "ex:Shop.Helpers.help")
      expect(targets("ex:Shop.Order.settle", :calls)).to eq ["ex:Shop.Order.check"]
      expect(targets("ex:Shop.Service.pay", :references)).to include("ex:Shop.Order")
    end
  end

  describe "Lua" do
    let(:sources) do
      {
        "lua/shop/order.lua" => "local M = {}\n\nfunction M.settle(id)\n  return M.check(id)\nend\n\nfunction M.check(id) end\n\nreturn M\n",
        "lua/shop/init.lua" => "local order = require(\"shop.order\")\n\nlocal function pay()\n  order.settle(1)\nend\n\npay()\n"
      }
    end

    it "follows require and module tables" do
      expect(targets("lua:shop.pay", :calls)).to eq ["lua:shop.order.settle"]
      expect(targets("lua:shop.order.settle", :calls)).to eq ["lua:shop.order.check"]
    end
  end

  describe "C" do
    let(:sources) do
      {
        "src/order.h" => "#define LIMIT 1\ntypedef struct order { int id; void (*done)(int); } order;\nvoid settle(order *o);\n",
        "src/order.c" => "#include \"order.h\"\nstatic void check(order *o) {}\nvoid settle(order *o) { check(o); }\n",
        "src/main.c" => "#include \"order.h\"\nstatic void check(int x) {}\nint main(void) {\n  order o = { LIMIT };\n  settle(&o);\n  check(1);\n  return 0;\n}\n"
      }
    end

    it "links functions across files and keeps static ones apart" do
      expect(targets("c:main", :calls)).to contain_exactly("c:settle", "c:check@src/main.c")
      expect(targets("c:settle", :calls)).to eq ["c:check@src/order.c"]
      expect(targets("c:main", :references)).to include("c:LIMIT", "c:order")
    end
  end

  it "makes no node for what a Swift file imports from outside" do
    graph = build_graph("a.swift" => "import LeafKit\nstruct A {}\n", "b.swift" => "struct B {}\n")
    expect(graph.node?("swift:")).to be false
  end

  it "outlines every version of an overloaded method" do
    graph = build_graph("Order.java" => "class Order {\n  void add(int a) {}\n\n  void add(String a) {}\n}\n")
    expect(Codegraph::Query.new(graph).outline(file: "Order.java").lines.grep(/#add/).map(&:to_i)).to eq [2, 4]
  end

  it "keeps the `main` of each C program apart" do
    graph = build_graph("get.c" => "static void fetch(void) {}\nint main(void) { fetch(); }\n", "put.c" => "static void send(void) {}\nint main(void) { send(); }\n")
    callers = %w[get.c put.c].map { |file| graph.nodes_in_file(file).find { it[:name] == "main" }[:id] }
    expect(callers.map { graph.out_edges(it, type: :calls).pluck(:to) }).to eq [["c:fetch@get.c"], ["c:send@put.c"]]
  end

  it "reads the functions and components an Elixir template calls" do
    graph = build_graph(
      "mix.exs" => "",
      "lib/web/page_html.ex" => <<~ELIXIR,
        defmodule Web.PageHTML do
          def show(assigns) do
            ~H"""
            <.title />
            {total(assigns)}
            """
          end
          def title(assigns), do: assigns
          def total(assigns), do: assigns
          def footer(assigns), do: assigns
        end
      ELIXIR
      "lib/web/page_html/index.html.heex" => "<p>\n<Web.PageHTML.footer /> {total(@order)}\n</p>\n"
    )
    expect(graph.out_edges("ex:Web.PageHTML.show", type: :calls).pluck(:to, :line)).to contain_exactly(["ex:Web.PageHTML.title", 4], ["ex:Web.PageHTML.total", 5])
    expect(graph.out_edges("view:lib/web/page_html/index.html.heex", type: :calls).pluck(:to)).to contain_exactly("ex:Web.PageHTML.footer", "ex:Web.PageHTML.total")
  end

  it "references the Swift property a subscript reads from a call's result" do
    graph = build_graph("Shop.swift" => "struct Shop {\n  let items: [Int]\n}\nfunc load() -> Shop { fatalError() }\nfunc run() -> Int { load().items[0] }\n")

    expect(graph.out_edges("swift:run", type: :references).pluck(:to)).to eq ["swift:Shop#items"]
  end
end
