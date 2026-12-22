require_relative "../support/source_tree"

# The same small program in every language: a service holds a finder, whose implementation inherits `close`.
RSpec.describe "Typed languages" do
  subject(:graph) { build_graph(sources) }

  shared_examples "a typed language" do |service:, finder:, store:, base:, order:, constant:|
    it "resolves calls through fields, return types, collections and inheritance" do
      expect(targets("#{service}#pay", :calls)).to include("#{finder}#find", "#{order}#settle")
      expect(targets("#{service}#every", :calls)).to include("#{order}#settle")
      expect(targets("#{store}#find", :calls)).to include("#{base}#close")
    end

    it "links implementations, instantiation and constants" do
      expect(targets(store, :inherits)).to include(finder, base)
      expect(targets("#{finder}#find", :implemented_by)).to eq ["#{store}#find"]
      expect(targets("#{store}#find", :instantiates)).to eq [order]
      expect(targets("#{service}#pay", :references)).to include(constant)
    end

    it "traces a call through the interface to its implementation" do
      expect(Codegraph::Query.new(graph).path(from: "#{service}#pay", to: "#{base}#close")).to include("implemented_by")
    end
  end

  describe "Java" do
    let(:sources) do
      {
        "src/main/java/shop/Finder.java" => "package shop;\npublic interface Finder { Order find(int id); }\n",
        "src/main/java/shop/db/Base.java" => "package shop.db;\npublic abstract class Base { protected void close() {} }\n",
        "src/main/java/shop/db/Store.java" => "package shop.db;\nimport shop.*;\npublic class Store extends Base implements Finder {\n  @Override public Order find(int id) { close(); return new Order(id); }\n}\n",
        "src/main/java/shop/Order.java" => "package shop;\npublic class Order {\n  static final int LIMIT = 1;\n  Order(int id) {}\n  void settle() {}\n}\n",
        "src/main/java/shop/Service.java" => <<~JAVA
          package shop;
          import java.util.List;
          class Service {
            private final Finder finder;
            Service(Finder finder) { this.finder = finder; }
            void pay() { this.finder.find(Order.LIMIT).settle(); }
            void every(List<Order> orders) { orders.stream().forEach(order -> order.settle()); }
          }
        JAVA
      }
    end

    it_behaves_like "a typed language", service: "java:shop.Service", finder: "java:shop.Finder", store: "java:shop.db.Store", base: "java:shop.db.Base", order: "java:shop.Order", constant: "java:shop.Order#LIMIT"
  end

  describe "Kotlin" do
    let(:sources) do
      {
        "Finder.kt" => "package shop\n\ninterface Finder {\n    fun find(id: Int): Order?\n}\n",
        "Store.kt" => "package shop.db\n\nimport shop.Finder\nimport shop.Order\n\nabstract class Base {\n    fun close() {}\n}\n\nclass Store : Base(), Finder {\n    override fun find(id: Int): Order? {\n        close()\n        return Order(id)\n    }\n}\n",
        "Order.kt" => "package shop\n\nconst val LIMIT = 1\n\ndata class Order(val id: Int) {\n    fun settle() {}\n}\n",
        "Service.kt" => "package shop\n\nclass Service(private val finder: Finder) {\n    fun pay() {\n        finder.find(LIMIT)?.settle()\n    }\n\n    fun every(orders: List<Order>) {\n        orders.forEach { it.settle() }\n    }\n}\n"
      }
    end

    it_behaves_like "a typed language", service: "kt:shop.Service", finder: "kt:shop.Finder", store: "kt:shop.db.Store", base: "kt:shop.db.Base", order: "kt:shop.Order", constant: "kt:shop.LIMIT"
  end

  describe "C#" do
    let(:sources) do
      {
        "Finder.cs" => "namespace Shop;\npublic interface IFinder { Task<Order> Find(int id); }\npublic class Order { public const int Limit = 1; public Order(int id) {} public void settle() {} }\n",
        "Store.cs" => "using Shop;\nnamespace Shop.Db { public abstract class Base { protected void close() {} }\n  public class Store : Base, IFinder { public async Task<Order> find(int id) { close(); return new Order(id); } } }\n",
        "Service.cs" => "namespace Shop;\npublic class Service(IFinder finder) {\n  private readonly IFinder _finder = finder;\n  public async Task pay() { var order = await _finder.find(Order.Limit); order.settle(); }\n  public void every(IEnumerable<Order> orders) { foreach (var order in orders) order.settle(); }\n}\n"
      }.transform_values { it.gsub(" Find(", " find(") }
    end

    it_behaves_like "a typed language", service: "cs:Shop.Service", finder: "cs:Shop.IFinder", store: "cs:Shop.Db.Store", base: "cs:Shop.Db.Base", order: "cs:Shop.Order", constant: "cs:Shop.Order#Limit"
  end

  describe "PHP" do
    let(:sources) do
      {
        "app/Finder.php" => "<?php\nnamespace App;\ninterface Finder { public function find(int $id): ?Order; }\n",
        "app/Order.php" => "<?php\nnamespace App;\nclass Order {\n  const LIMIT = 1;\n  public function settle() {}\n}\n",
        "app/Db/Store.php" => "<?php\nnamespace App\\Db;\nuse App\\{Finder, Order};\nabstract class Base { protected function close() {} }\nclass Store extends Base implements Finder {\n  public function find(int $id): ?Order { $this->close(); return new Order($id); }\n}\n",
        "app/Service.php" => <<~PHP
          <?php
          namespace App;
          class Service {
            public function __construct(private Finder $finder) {}
            public function pay() { $order = $this->finder->find(Order::LIMIT); $order->settle(); }
            /** @param Order[] $orders */
            public function every(array $orders) { foreach ($orders as $order) { $order->settle(); } }
          }
        PHP
      }
    end

    it_behaves_like "a typed language", service: "php:App\\Service", finder: "php:App\\Finder", store: "php:App\\Db\\Store", base: "php:App\\Db\\Base", order: "php:App\\Order", constant: "php:App\\Order#LIMIT"
  end

  describe "Swift" do
    let(:sources) do
      {
        "Finder.swift" => "protocol Finder {\n    func find(_ id: Int) -> Order?\n}\n\nclass Base {\n    func close() {}\n}\n",
        "Order.swift" => "let limit = 1\n\nstruct Order {\n    let id: Int\n    func settle() {}\n}\n",
        "Store.swift" => "class Store: Base, Finder {\n    func find(_ id: Int) -> Order? {\n        close()\n        return Order(id: id)\n    }\n}\n",
        "Service.swift" => "final class Service {\n    private let finder: Finder\n\n    init(finder: Finder) {\n        self.finder = finder\n    }\n\n    func pay() {\n        finder.find(limit)?.settle()\n    }\n\n    func every(orders: [Order]) {\n        for order in orders {\n            order.settle()\n        }\n    }\n}\n"
      }
    end

    it_behaves_like "a typed language", service: "swift:Service", finder: "swift:Finder", store: "swift:Store", base: "swift:Base", order: "swift:Order", constant: "swift:limit"
  end

  describe "Scala" do
    let(:sources) do
      {
        "Finder.scala" => "package shop\n\ntrait Finder {\n  def find(id: Int): Option[Order]\n}\n\nclass Order(id: Int) {\n  def settle(): Unit = ()\n}\n\nobject Limits {\n  val Max = 1\n}\n",
        "Store.scala" => "package shop.db\n\nimport shop.{Finder, Order}\n\nabstract class Base {\n  def close(): Unit = ()\n}\n\nclass Store extends Base with Finder {\n  def find(id: Int): Option[Order] = {\n    close()\n    Some(new Order(id))\n  }\n}\n",
        "Service.scala" => "package shop\n\nclass Service(finder: Finder) {\n  def pay(): Unit = finder.find(Limits.Max).foreach(_.settle())\n\n  def every(orders: List[Order]): Unit = for (order <- orders) order.settle()\n}\n"
      }
    end

    it_behaves_like "a typed language", service: "scala:shop.Service", finder: "scala:shop.Finder", store: "scala:shop.db.Store", base: "scala:shop.db.Base", order: "scala:shop.Order", constant: "scala:shop.Limits#Max"
  end

  describe "Dart" do
    let(:sources) do
      {
        "lib/finder.dart" => "abstract class Finder {\n  Order? find(int id);\n}\n\nclass Base {\n  void close() {}\n}\n\nconst limit = 1;\n\nclass Order {\n  Order(int id);\n  void settle() {}\n}\n",
        "lib/store.dart" => "import 'finder.dart';\n\nclass Store extends Base implements Finder {\n  @override\n  Order? find(int id) {\n    close();\n    return Order(id);\n  }\n}\n",
        "lib/service.dart" => "import 'finder.dart';\n\nclass Service {\n  final Finder finder;\n  Service(this.finder);\n\n  void pay() {\n    finder.find(limit)?.settle();\n  }\n\n  void every(List<Order> orders) {\n    for (final order in orders) {\n      order.settle();\n    }\n  }\n}\n"
      }
    end

    it_behaves_like "a typed language", service: "dart:Service", finder: "dart:Finder", store: "dart:Store", base: "dart:Base", order: "dart:Order", constant: "dart:limit"
  end

  describe "C++" do
    let(:sources) do
      {
        "shop/finder.h" => "#pragma once\nnamespace shop {\nconst int kLimit = 1;\nclass Order {\n public:\n  explicit Order(int id);\n  void settle();\n};\nclass Finder {\n public:\n  virtual Order* find(int id) = 0;\n};\nclass Base {\n public:\n  void close();\n};\n}\n",
        "shop/store.cc" => "#include \"finder.h\"\nnamespace shop {\nclass Store : public Base, public Finder {\n public:\n  Order* find(int id) override;\n};\nOrder* Store::find(int id) {\n  close();\n  return new Order(id);\n}\nvoid Order::settle() {}\n}\n",
        "shop/service.cc" => "#include \"finder.h\"\nnamespace shop {\nclass Service {\n public:\n  void pay() { finder_->find(kLimit)->settle(); }\n  void every(const std::vector<Order>& orders) { for (auto& order : orders) order.settle(); }\n private:\n  std::unique_ptr<Finder> finder_;\n};\n}\n"
      }
    end

    it_behaves_like "a typed language", service: "cpp:shop::Service", finder: "cpp:shop::Finder", store: "cpp:shop::Store", base: "cpp:shop::Base", order: "cpp:shop::Order", constant: "cpp:shop::kLimit"
  end
end
