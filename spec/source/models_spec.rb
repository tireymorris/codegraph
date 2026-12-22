# frozen_string_literal: true

require "spec_helper"
require "support/source_tree"

RSpec.describe "Framework models, messages and templates" do
  attr_reader :graph

  def expect_model(files, order, item, table:, column:)
    @graph = build_graph(files)
    expect(targets(order, :backed_by)).to eq ["db:#{table}"]
    expect(targets(order, :association)).to eq [item]
    expect(graph.node("db:#{table}.#{column}")).to be_present
  end

  {
    "Django" => [{ "shop/models.py" => "from django.db import models\nclass Item(models.Model):\n    pass\nclass Order(models.Model):\n    total = models.IntegerField()\n    item = models.ForeignKey(Item, on_delete=models.CASCADE)\n" }, "py:shop.models.Order", "py:shop.models.Item", { table: "shop_order", column: "item_id" }],
    "SQLAlchemy" => [{ "models.py" => "from sqlalchemy.orm import Mapped, mapped_column, relationship\nclass Item(Base):\n    __tablename__ = 'items'\nclass Order(Base):\n    __tablename__ = 'orders'\n    total: Mapped[int] = mapped_column()\n    items: Mapped[list['Item']] = relationship()\n" }, "py:models.Order", "py:models.Item", { table: "orders", column: "total" }],
    "JPA" => [{ "O.java" => "package a;\n@Entity\nclass Item {}\n@Entity\n@Table(name = \"orders\")\nclass Order {\n  @Column(name = \"total_cents\")\n  int total;\n  @OneToMany\n  List<Item> items;\n}\n" }, "java:a.Order", "java:a.Item", { table: "orders", column: "total_cents" }],
    "Entity Framework" => [{ "O.cs" => "namespace A;\nclass Item { public int Id { get; set; } }\nclass Order { public int Total { get; set; } public List<Item> Items { get; set; } }\nclass Db : DbContext { public DbSet<Order> Orders { get; set; } public DbSet<Item> Items { get; set; } }\n" }, "cs:A.Order", "cs:A.Item", { table: "Orders", column: "Total" }],
    "TypeORM" => [{ "o.ts" => "@Entity('items')\nexport class Item {}\n@Entity('orders')\nexport class Order {\n  @Column()\n  total: number;\n  @OneToMany(() => Item, (item) => item.order)\n  items: Item[];\n}\n" }, "js:o.ts#Order", "js:o.ts#Item", { table: "orders", column: "total" }],
    "GORM" => [{ "go.mod" => "module a\n", "o.go" => "package a\n\nimport \"gorm.io/gorm\"\n\ntype Item struct {\n\tgorm.Model\n\tName string\n\tSize int\n}\n\ntype Order struct {\n\tgorm.Model\n\tTotal int\n\tItems []Item\n}\n" }, "go:Order", "go:Item", { table: "orders", column: "total" }],
    "Ecto" => [{ "o.ex" => "defmodule A.Item do\nend\ndefmodule A.Order do\n  schema \"orders\" do\n    field :total, :integer\n    has_many :items, A.Item\n  end\nend\n" }, "ex:A.Order", "ex:A.Item", { table: "orders", column: "total" }]
  }.each do |name, (files, order, item, expected)|
    it("maps #{name} models to tables") { expect_model(files, order, item, **expected) }
  end

  it "maps Eloquent models to tables" do
    @graph = build_graph("app/Models/Order.php" => "<?php\nnamespace App\\Models;\nuse Illuminate\\Database\\Eloquent\\Model;\nclass Item extends Model {}\nclass Order extends Model {\n    public function items() { return $this->hasMany(Item::class)->latest(); }\n}\n")
    expect(targets("php:App\\Models\\Order", :backed_by, :association)).to contain_exactly("db:orders", "php:App\\Models\\Item")
  end

  it "ties Prisma calls to the tables they read" do
    @graph = build_graph(
      "schema.prisma" => "model Order {\n  id Int @id\n  items Item[]\n  @@map(\"orders\")\n}\nmodel Item {\n  id Int @id\n}\n",
      "a.ts" => "export const list = () => prisma.order.findMany();\n"
    )
    expect(targets("js:a.ts#list", :references)).to include "db:orders"
    expect(targets("db:orders", :association)).to eq ["db:Item"]
  end

  it "follows queued tasks and signals" do
    @graph = build_graph("shop/tasks.py" => <<~PYTHON)
      from celery import shared_task
      from django.dispatch import Signal, receiver
      paid = Signal()
      @shared_task
      def send(): pass
      @receiver(paid)
      def notify(sender): pass
      def pay():
          send.delay(1)
          paid.send(sender=None)
    PYTHON
    expect(targets("py:shop.tasks.pay", :dispatches)).to contain_exactly("py:shop.tasks.send", "py:shop.tasks.notify")
  end

  it "follows events, jobs and commands to their handlers" do
    @graph = build_graph(
      "A.java" => "package a;\nclass Paid {}\nclass Pay {\n  ApplicationEventPublisher bus;\n  void run() { bus.publishEvent(new Paid()); }\n}\nclass Mailer {\n  @EventListener\n  void onPaid(Paid event) {}\n}\n",
      "A.cs" => "namespace A;\nclass Pay : IRequest {}\nclass PayHandler : IRequestHandler<Pay> { public void Handle(Pay command, CancellationToken token) {} }\nclass Api { IMediator mediator; public void Run() { mediator.Send(new Pay()); } }\n",
      "app/A.php" => "<?php\nnamespace App;\nclass Ship { public function handle() {} }\nclass Orders { public function run() { Ship::dispatch(1); } }\n",
      "a.ts" => "class A {\n  @OnEvent('order.paid')\n  mail() {}\n  run() { this.bus.emit('order.paid'); }\n}\n"
    )
    expect(["java:a.Pay#run", "cs:A.Api#Run", "php:App\\Orders#run", "js:a.ts#A.run"].flat_map { targets(it, :dispatches) }).to eq ["java:a.Mailer#onPaid", "cs:A.PayHandler#Handle", "php:App\\Ship#handle", "js:a.ts#A.mail"]
  end

  it "ties code to the templates it renders and templates to each other and to routes" do
    @graph = build_graph(
      "shop/urls.py" => "from django.urls import path\nfrom shop import views\nurlpatterns = [path('orders/', views.show, name='orders')]\n",
      "shop/views.py" => "from django.shortcuts import render\ndef show(request): return render(request, 'shop/show.html')\n",
      "shop/templates/shop/show.html" => "{% extends 'shop/base.html' %}\n<a href=\"{% url 'orders' %}\">x</a>\n",
      "shop/templates/shop/base.html" => "<html></html>\n",
      "resources/views/orders/show.blade.php" => "@include('orders.row')\n",
      "resources/views/orders/row.blade.php" => "x\n",
      "app/C.php" => "<?php\nclass C { function show() { return view('orders.show'); } }\n"
    )
    expect(targets("py:shop.views.show", :renders)).to eq ["view:shop/templates/shop/show.html"]
    expect(targets("view:shop/templates/shop/show.html", :renders, :uses_route)).to eq ["view:shop/templates/shop/base.html", "route:ANY /orders"]
    expect(targets("php:C#show", :renders)).to eq ["view:resources/views/orders/show.blade.php"]
    expect(targets("view:resources/views/orders/show.blade.php", :renders)).to eq ["view:resources/views/orders/row.blade.php"]
  end

  it "reads the functions a Blade template calls" do
    @graph = build_graph("app/helpers.php" => "<?php\nfunction money($x) { return $x; }\nclass Tax { static function add($x) { return $x; } }\n", "resources/views/total.blade.php" => "<h1>Total</h1>\n<p>{!! money(Tax::add($total)) !!}</p>\n")
    expect(@graph.out_edges("view:resources/views/total.blade.php", type: :calls).pluck(:to, :line)).to contain_exactly(["php:money", 2], ["php:Tax#add", 2])
  end
end
