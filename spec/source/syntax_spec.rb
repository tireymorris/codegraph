require_relative "../support/source_tree"

# Every form tells a reader that `pay` is called on an Item, though another class has a `pay` too.
RSpec.describe "Knowing what a call is made on" do
  {
    "Java" => {
      file: "Shop.java", from: "java:Shop#run", callee: "java:Item#pay",
      program: "class Item extends Exception implements AutoCloseable { void pay() {} }\nclass Gift { void pay() {} }\nclass Shop { %s }\n",
      forms: {
        "an array element" => "void run(Item[] items) { items[0].pay(); }",
        "a cast" => "void run(Object it) { ((Item) it).pay(); }",
        "an instanceof pattern" => "void run(Object it) { if (it instanceof Item one) one.pay(); }",
        "a switch pattern" => "void run(Object it) { switch (it) { case Item one -> one.pay(); default -> {} } }",
        "a resource" => "void run() { try (Item one = new Item()) { one.pay(); } }",
        "a caught exception" => "void run() { try { go(); } catch (Item one) { one.pay(); } }",
        "a loop variable" => "void run(List<Item> items) { for (var one : items) one.pay(); }",
        "a ternary" => "void run(boolean a) { (a ? new Item() : null).pay(); }",
        "a wildcard type" => "void run(List<? extends Item> items) { items.get(0).pay(); }",
        "a typed lambda parameter" => "void run() { use((Item one) -> one.pay()); }",
        "a local variable" => "void run() { var one = new Item(); one.pay(); }",
        "a varargs element" => "void run(Item... items) { items[0].pay(); }",
        "a generic method given varargs" => "<T> T first(T... all) { return all[0]; } void run() { first(new Item()).pay(); }"
      }
    },
    "Kotlin" => {
      file: "Shop.kt", from: "kt:run", callee: "kt:Item#pay",
      program: "class Item {\n  fun pay() {}\n}\nclass Gift {\n  fun pay() {}\n}\n%s\n",
      forms: {
        "a list element" => "fun run(items: List<Item>) { items[0].pay() }",
        "a cast" => "fun run(it: Any) { (it as Item).pay() }",
        "a not-null assertion" => "fun run(one: Item?) { one!!.pay() }",
        "an elvis" => "fun run(one: Item?) { (one ?: Item()).pay() }",
        "a loop variable" => "fun run(items: List<Item>) { for (one in items) one.pay() }",
        "a lambda over a collection" => "fun run(items: List<Item>) { items.forEach { it.pay() } }",
        "a typed lambda parameter" => "fun run() { use { one: Item -> one.pay() } }",
        "an if expression" => "fun run(a: Boolean) { val one = if (a) Item() else null\n one?.pay() }",
        "a local variable" => "fun run() { val one = Item()\n one.pay() }",
        "a let" => "fun run(one: Item?) { one?.let { it.pay() } }",
        "an also" => "fun run(one: Item) { one.also { it.pay() } }",
        "a lazy property" => "class Shop { val one by lazy { Item() } }\nfun run(shop: Shop) { shop.one.pay() }",
        "a list that passed a check" => "fun run(items: List<Item>) { items.takeUnless { it.isEmpty() }?.let { all -> all.first().pay() } }",
        "an object that passed a check" => "fun run(one: Item) { one.takeIf { true }?.pay() }"
      }
    },
    "C#" => {
      file: "Shop.cs", from: "cs:Shop#Run", callee: "cs:Item#Pay",
      program: "class Item { public void Pay() {} }\nclass Gift { public void Pay() {} }\nclass Shop { %s }\n",
      forms: {
        "an array element" => "void Run(Item[] items) { items[0].Pay(); }",
        "a cast" => "void Run(object it) { ((Item)it).Pay(); }",
        "an as cast" => "void Run(object it) { (it as Item).Pay(); }",
        "an is pattern" => "void Run(object it) { if (it is Item one) one.Pay(); }",
        "a switch pattern" => "void Run(object it) { switch (it) { case Item one: one.Pay(); break; } }",
        "an out variable" => "void Run() { if (Find(out Item one)) one.Pay(); }",
        "a loop variable" => "void Run(List<Item> items) { foreach (var one in items) one.Pay(); }",
        "a caught exception" => "void Run() { try { Go(); } catch (Item one) { one.Pay(); } }",
        "a null-conditional call" => "void Run(Item? one) { one?.Pay(); }",
        "a null-coalescing default" => "void Run(Item one) { (one ?? new Item()).Pay(); }",
        "a ternary" => "void Run(bool a) { (a ? new Item() : null).Pay(); }",
        "a target-typed new" => "void Run() { Item one = new(); one.Pay(); }",
        "a typed lambda parameter" => "void Run() { Use((Item one) => one.Pay()); }",
        "a using declaration" => "void Run() { using var one = new Item(); one.Pay(); }",
        "a tuple element" => "public void Run((Item, int) both) { var (one, size) = both; one.Pay(); }",
        "an array literal" => "public void Run() { foreach (var one in new[] { new Item() }) one.Pay(); }",
        "a typed array literal" => "public void Run() { foreach (var one in new Item[] { new Item() }) one.Pay(); }",
        "a lambda over a collection" => "public void Run(List<Item> items) { items.ForEach(one => one.Pay()); }",
        "an event's typed handler" => "public void Run() { Use((Item one) => one.Pay()); }"
      }
    },
    "PHP" => {
      file: "Shop.php", from: "php:Shop#run", callee: "php:Item#pay",
      program: "<?php\nclass Item { function pay() {} static function make(): Item {} }\nclass Gift { function pay() {} }\nclass Shop { %s }\n",
      forms: {
        "a clone" => "function run(Item $one) { (clone $one)->pay(); }",
        "a nullsafe call" => "function run(?Item $one) { $one?->pay(); }",
        "a union type" => "function run(Item|null $one) { $one->pay(); }",
        "a caught exception" => "function run() { try { go(); } catch (Item $one) { $one->pay(); } }",
        "a documented variable" => "function run($x) { /** @var Item $one */\n $one = $x; $one->pay(); }",
        "a documented list" => "/** @param Item[] $all */\n function run($all) { foreach ($all as $one) { $one->pay(); } }",
        "a list element" => "/** @param Item[] $all */\n function run($all) { $all[0]->pay(); }",
        "a null-coalescing default" => "function run(?Item $one) { ($one ?? new Item())->pay(); }",
        "a ternary" => "function run($a) { ($a ? new Item() : null)->pay(); }",
        "a static factory" => "function run() { Item::make()->pay(); }",
        "an arrow function" => "function run() { use_it(fn(Item $one) => $one->pay()); }",
        "an assignment in a condition" => "function run() { if ($one = new Item()) { $one->pay(); } }"
      }
    },
    "Swift" => {
      file: "Shop.swift", from: "swift:run", callee: "swift:Item#pay",
      program: "class Item { func pay() {} }\nclass Gift { func pay() {} }\n%s\n",
      forms: {
        "a conditional cast" => "func run(it: Any) { if let one = it as? Item { one.pay() } }",
        "a guard" => "func run(it: Item?) { guard let one = it else { return }\n one.pay() }",
        "optional chaining" => "func run(one: Item?) { one?.pay() }",
        "a forced unwrap" => "func run(one: Item?) { one!.pay() }",
        "a loop variable" => "func run(items: [Item]) { for one in items { one.pay() } }",
        "a typed closure parameter" => "func run() { use { (one: Item) in one.pay() } }",
        "an existential type" => "func run(one: any Item) { one.pay() }",
        "a local variable" => "func run() { let one = Item()\n one.pay() }",
        "an array element" => "func run(items: [Item]) { items[0].pay() }",
        "a dictionary value" => "func run(items: [String: Item]) { items[\"a\"]?.pay() }",
        "a ternary" => "func run(a: Bool) { (a ? Item() : Item()).pay() }",
        "a ternary that may be nil" => "func run(a: Bool) { (a ? nil : Item())?.pay() }",
        "a try" => "func make() throws -> Item { Item() }\nfunc run() throws { (try make()).pay() }",
        "an await" => "func make() async -> Item { Item() }\nfunc run() async { let one = await make()\n one.pay() }",
        "a default for nil" => "func run(one: Item?) { (one ?? Item()).pay() }",
        "an array literal" => "func run() { for one in [Item()] { one.pay() } }",
        "an opaque type" => "func run(one: some Item) { one.pay() }",
        "a closure over a collection" => "func run(items: [Item]) { items.forEach { $0.pay() } }",
        "a named closure parameter" => "func run(items: [Item]) { items.forEach { one in one.pay() } }",
        "an array with a named type" => "func run(items: Array<Item>) { for one in items { one.pay() } }",
        "an unwrap under the same name" => "func run(one: Item?) { if let one { one.pay() } }"
      }
    },
    "Scala" => {
      file: "Shop.scala", from: "scala:Shop#run", callee: "scala:Item#pay",
      program: "class Item {\n  def pay() = 1\n}\nclass Gift {\n  def pay() = 2\n}\nclass Shop {\n  %s\n}\n",
      forms: {
        "a typed match" => "def run(it: Any) = it match { case one: Item => one.pay() }",
        "a loop variable" => "def run(items: List[Item]) = for (one <- items) one.pay()",
        "an if expression" => "def run(a: Boolean) = { val one = if (a) new Item() else null\n    one.pay() }",
        "a typed lambda parameter" => "def run() = use((one: Item) => one.pay())",
        "a lambda over a collection" => "def run(items: List[Item]) = items.map(one => one.pay())",
        "a local variable" => "def run() = { val one = new Item()\n    one.pay() }"
      }
    },
    "Dart" => {
      file: "lib/shop.dart", from: "dart:run", callee: "dart:Item#pay",
      program: "class Item { void pay() {} }\nclass Gift { void pay() {} }\n%s\n",
      forms: {
        "a list element" => "void run(List<Item> items) { items[0].pay(); }",
        "a cast" => "void run(Object it) { (it as Item).pay(); }",
        "a null-aware call" => "void run(Item? one) { one?.pay(); }",
        "a null assertion" => "void run(Item? one) { one!.pay(); }",
        "a loop variable" => "void run(List<Item> items) { for (var one in items) { one.pay(); } }",
        "a default for null" => "void run(Item? one) { (one ?? Item()).pay(); }",
        "a conditional" => "void run(bool a) { final one = a ? Item() : null; one.pay(); }",
        "an awaited future" => "void run(Future<Item> later) async { (await later).pay(); }",
        "a late variable" => "void run() { late Item one; one.pay(); }",
        "a typed closure parameter" => "void run() { use((Item one) => one.pay()); }",
        "an explicit new" => "void run() { var one = new Item(); one.pay(); }",
        "a cascade" => "void run() { Item()..pay(); }",
        "a variable set by a cascade" => "void run() { var one = Item()..total = 1; one.pay(); }",
        "a cascade on a variable's value" => "void run() { var one = Item()..pay(); }",
        "a cascade in parentheses" => "void run() { (Item()..total = 1).pay(); }"
      }
    },
    "C++" => {
      file: "shop.cpp", from: "cpp:run", callee: "cpp:Item#pay",
      program: "class Item { public: void pay() {} };\nclass Gift { public: void pay() {} };\n%s\n",
      forms: {
        "a pointer" => "void run(Item* one) { one->pay(); }",
        "a dereference" => "void run(Item* one) { (*one).pay(); }",
        "a static cast" => "void run(void* it) { static_cast<Item*>(it)->pay(); }",
        "a C cast" => "void run(void* it) { ((Item*)it)->pay(); }",
        "make_unique" => "void run() { auto one = std::make_unique<Item>(); one->pay(); }",
        "new" => "void run() { auto* one = new Item(); one->pay(); }",
        "a vector element" => "void run(std::vector<Item> items) { items[0].pay(); }",
        "a loop variable" => "void run(std::vector<Item>& items) { for (auto& one : items) one.pay(); }",
        "a ternary" => "void run(Item* a, Item* b) { (a ? a : b)->pay(); }",
        "a lambda parameter" => "void run() { use([](Item& one) { one.pay(); }); }",
        "a variable built in place" => "void run() { Item one(1); one.pay(); }",
        "a caught exception" => "void run() { try { go(); } catch (const Item& one) { one.pay(); } }"
      }
    },
    "Rust" => {
      file: "src/lib.rs", from: "rs:run", callee: "rs:Item#pay",
      program: "struct Item;\nimpl Item { fn pay(&self) {} fn make() -> Self { Item } }\nstruct Gift;\nimpl Gift { fn pay(&self) {} }\n%s\n",
      forms: {
        "if let" => "fn run(it: Option<Item>) { if let Some(one) = it { one.pay(); } }",
        "a match arm" => "fn run(it: Option<Item>) { match it { Some(one) => one.pay(), None => {} } }",
        "an element" => "fn run(items: Vec<Item>) { items[0].pay(); }",
        "an unwrap" => "fn run(it: Option<Item>) { it.unwrap().pay(); }",
        "a question mark" => "fn run(it: Result<Item, E>) -> Result<(), E> { it?.pay(); Ok(()) }",
        "a typed closure parameter" => "fn run() { let f = |one: &Item| one.pay(); }",
        "a closure over an iterator" => "fn run(items: Vec<Item>) { items.iter().for_each(|one| one.pay()); }",
        "a boxed value" => "fn run(one: Box<Item>) { one.pay(); }",
        "a tuple" => "fn run(both: (Item, u8)) { let (one, _) = both; one.pay(); }",
        "a struct literal" => "fn run() { let one = Item {}; one.pay(); }",
        "a reference" => "fn run() { let one = &Item::make(); one.pay(); }"
      }
    },
    "Go" => {
      file: "shop.go", from: "go:run", callee: "go:Item#Pay",
      program: "package shop\n\ntype Item struct{ Size int }\n\nfunc (i *Item) Pay() {}\n\ntype Gift struct{}\n\nfunc (g *Gift) Pay() {}\n\n%s\n",
      forms: {
        "a slice element" => "func run(items []*Item) { items[0].Pay() }",
        "a range variable" => "func run(items []*Item) { for _, one := range items { one.Pay() } }",
        "a map value" => "func run(items map[string]*Item) { items[\"a\"].Pay() }",
        "a type assertion" => "func run(it any) { one := it.(*Item); one.Pay() }",
        "a type switch" => "func run(it any) { switch one := it.(type) { case *Item: one.Pay() } }",
        "an address" => "func run() { one := &Item{Size: 1}; one.Pay() }",
        "new" => "func run() { one := new(Item); one.Pay() }",
        "a var" => "func run() { var one Item; one.Pay() }",
        "a function literal's parameter" => "func run() { use(func(one *Item) { one.Pay() }) }",
        "a variadic parameter" => "func run(items ...*Item) { items[0].Pay() }",
        "a slice literal in a loop" => "func run() { for _, one := range []Item{{}} { one.Pay() } }",
        "functions in a slice literal" => "func run(one *Item) { for _, step := range []func(){one.Pay} { step() } }"
      }
    },
    "TypeScript" => {
      file: "shop.ts", from: "js:shop.ts#run", callee: "js:shop.ts#Item.pay",
      program: "class Item { pay() {} static make(): Item { return new Item(); } }\nclass Gift { pay() {} }\n%s\n",
      forms: {
        "an array element" => "function run(items: Item[]) { items[0].pay(); }",
        "an as cast" => "function run(it: unknown) { (it as Item).pay(); }",
        "a non-null assertion" => "function run(one?: Item) { one!.pay(); }",
        "optional chaining" => "function run(one?: Item) { one?.pay(); }",
        "a union type" => "function run(one: Item | null) { one.pay(); }",
        "an intersection type" => "function run(one: Item & { size: number }) { one.pay(); }",
        "a loop variable" => "function run(items: Item[]) { for (const one of items) one.pay(); }",
        "a ternary" => "function run(a: boolean) { (a ? new Item() : null).pay(); }",
        "a default for null" => "function run(one?: Item) { (one ?? new Item()).pay(); }",
        "an awaited promise" => "async function run(later: Promise<Item>) { (await later).pay(); }",
        "a tuple element" => "function run(both: [Item, number]) { const [one] = both; one.pay(); }",
        "a map value" => "function run(items: Map<string, Item>) { items.get('a')!.pay(); }",
        "a parameter default" => "function run(one = new Item()) { one.pay(); }",
        "a renamed destructured field" => "function run({ item: one }: { item: Item }) { one.pay(); }",
        "a static factory" => "function run() { Item.make().pay(); }",
        "a typed arrow parameter" => "function run() { use((one: Item) => one.pay()); }",
        "a renamed property" => "function run(both: { first: Item }) { const { first: one } = both; one.pay(); }",
        "a property with a default" => "function run({ one = new Item() }) { one.pay(); }",
        "a parameter with a default" => "function run(one = new Item()) { one.pay(); }",
        "an assignment" => "function run() { let one; one = new Item(); one.pay(); }",
        "a logical and" => "function run(a: boolean) { (a && new Item()).pay(); }",
        "a callback over a collection" => "function run(items: Item[]) { items.forEach((one) => one.pay()); }",
        "a callback without parentheses" => "function run(items: Item[]) { items.forEach(one => one.pay()); }",
        "a readonly array" => "function run(items: readonly Item[]) { items[0].pay(); }",
        "a satisfies" => "function run() { (new Item() satisfies Item).pay(); }",
        "an array literal" => "function run() { for (const one of [new Item()]) one.pay(); }",
        "an object literal" => "function run() { const both = { one: new Item() }; both.one.pay(); }"
      }
    },
    "Python" => {
      file: "shop.py", from: "py:shop.run", callee: "py:shop.Item#pay",
      program: "class Item:\n    def pay(self): pass\n    def __enter__(self): return self\nclass Gift:\n    def pay(self): pass\n%s\n",
      forms: {
        "a with block" => "def run():\n    with Item() as one:\n        one.pay()",
        "a conditional expression" => "def run(a):\n    (Item() if a else None).pay()",
        "an or" => "def run(one: Item):\n    (one or Item()).pay()",
        "a list element" => "def run(items: list[Item]):\n    items[0].pay()",
        "a dict value" => "def run(items: dict[str, Item]):\n    items['a'].pay()",
        "an optional" => "def run(one: Item | None):\n    one.pay()",
        "a quoted type" => "def run(one: 'Item'):\n    one.pay()",
        "a loop variable" => "def run(items: list[Item]):\n    for one in items:\n        one.pay()",
        "a tuple" => "def run():\n    one, two = Item(), 1\n    one.pay()",
        "an annotated variable" => "def run(x):\n    one: Item = x\n    one.pay()",
        "a list literal" => "def run():\n    for one in [Item()]:\n        one.pay()",
        "a walrus" => "def run():\n    if one := Item():\n        one.pay()",
        "a walrus in parentheses" => "def run():\n    (one := Item()).pay()",
        "a caught exception" => "def run():\n    try:\n        go()\n    except Item as one:\n        one.pay()"
      }
    }
  }.each do |language, info|
    describe language do
      info[:forms].each do |form, code|
        it "follows #{form}" do
          graph = build_graph(info[:file] => format(info[:program], code))

          expect(graph.out_edges(info[:from], type: :calls).pluck(:to).grep(/[#.]pay\z/i)).to eq [info[:callee]]
        end
      end
    end
  end
end
