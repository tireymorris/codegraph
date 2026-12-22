require_relative "../support/source_tree"

RSpec.describe "Framework models" do
  attr_reader :graph

  def expect_model(files, order, item, table:, column:)
    @graph = build_graph(files)
    expect(targets(order, :backed_by)).to eq ["db:#{table}"]
    expect(targets(order, :association)).to eq [item].compact
    expect(graph.node("db:#{table}.#{column}")).to be_present
  end

  {
    "Django" => [{ "shop/models.py" => "from django.db import models\nclass Item(models.Model):\n    pass\nclass Order(models.Model):\n    total = models.IntegerField()\n    item = models.ForeignKey(Item, on_delete=models.CASCADE)\n" }, "py:shop.models.Order", "py:shop.models.Item", { table: "shop_order", column: "item_id" }],
    "SQLAlchemy" => [{ "models.py" => "from sqlalchemy.orm import Mapped, mapped_column, relationship\nclass Item(Base):\n    __tablename__ = 'items'\nclass Order(Base):\n    __tablename__ = 'orders'\n    total: Mapped[int] = mapped_column()\n    items: Mapped[list['Item']] = relationship()\n" }, "py:models.Order", "py:models.Item", { table: "orders", column: "total" }],
    "JPA" => [{ "O.java" => "package a;\n@Entity\nclass Item {}\n@Entity\n@Table(name = \"orders\")\nclass Order {\n  @Column(name = \"total_cents\")\n  int total;\n  @OneToMany\n  List<Item> items;\n}\n" }, "java:a.Order", "java:a.Item", { table: "orders", column: "total_cents" }],
    "Entity Framework" => [{ "O.cs" => "namespace A;\nclass Item { public int Id { get; set; } }\nclass Order { public int Total { get; set; } public List<Item> Items { get; set; } }\nclass Db : DbContext { public DbSet<Order> Orders { get; set; } public DbSet<Item> Items { get; set; } }\n" }, "cs:A.Order", "cs:A.Item", { table: "Orders", column: "Total" }],
    "TypeORM" => [{ "o.ts" => "@Entity('items')\nexport class Item {}\n@Entity('orders')\nexport class Order {\n  @Column()\n  total: number;\n  @OneToMany(() => Item, (item) => item.order)\n  items: Item[];\n}\n" }, "js:o.ts#Order", "js:o.ts#Item", { table: "orders", column: "total" }],
    "GORM" => [{ "go.mod" => "module a\n", "o.go" => "package a\n\nimport \"gorm.io/gorm\"\n\ntype Item struct {\n\tgorm.Model\n\tName string\n\tSize int\n}\n\ntype Order struct {\n\tgorm.Model\n\tTotal int\n\tItems []Item\n}\n" }, "go:Order", "go:Item", { table: "orders", column: "total" }],
    "Exposed" => [{ "O.kt" => "package a\nobject Items : IntIdTable() {\n  val name = varchar(\"name\", 50)\n}\nobject Orders : IntIdTable() {\n  val total = integer(\"total_cents\")\n}\n" }, "kt:a.Orders", nil, { table: "orders", column: "total_cents" }],
    "Drizzle" => [{ "o.ts" => "import { pgTable, integer } from 'drizzle-orm/pg-core';\nexport const orders = pgTable('orders', { total: integer('total') });\n" }, "js:o.ts#orders", nil, { table: "orders", column: "total" }],
    "Diesel" => [{ "src/lib.rs" => "#[derive(Queryable)]\n#[diesel(table_name = orders)]\nstruct Order { total: i32 }\n" }, "rs:Order", nil, { table: "orders", column: "total" }],
    "Fluent" => [{ "Sources/App/O.swift" => "final class Item: Model {\n  static let schema = \"items\"\n}\nfinal class Order: Model {\n  static let schema = \"orders\"\n  @Field(key: \"total_cents\") var total: Int\n  @Parent(key: \"item_id\") var item: Item\n}\n" }, "swift:Order", "swift:Item", { table: "orders", column: "total_cents" }],
    "Ecto" => [{ "o.ex" => "defmodule A.Item do\nend\ndefmodule A.Order do\n  schema \"orders\" do\n    field :total, :integer\n    has_many :items, A.Item\n  end\nend\n" }, "ex:A.Order", "ex:A.Item", { table: "orders", column: "total" }]
  }.each do |name, (files, order, item, expected)|
    it("maps #{name} models to tables") { expect_model(files, order, item, **expected) }
  end

  it "takes a GORM table's name from its TableName method" do
    @graph = build_graph("go.mod" => "module a\n", "o.go" => "package a\n\nimport \"gorm.io/gorm\"\n\ntype Order struct {\n\tgorm.Model\n\tTotal int\n}\n\nfunc (Order) TableName() string { return \"shop_orders\" }\n")
    expect(targets("go:Order", :backed_by)).to eq ["db:shop_orders"]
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
end
