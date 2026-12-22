require_relative "../support/source_tree"

RSpec.describe "Working out what a call means" do
  attr_reader :graph

  def callees(from, files)
    @graph = build_graph(files)
    targets(from, :calls)
  end

  it "finds a C# extension method whose receiver comes from a library" do
    files = {
      "Ext.cs" => "namespace Shop;\npublic static class Ext {\n  public static void AddShop(this IHostBuilder builder) { }\n}\n",
      "App.cs" => "namespace Shop;\npublic class App {\n  public void Run() { var builder = Host.Create(); builder.AddShop(); }\n}\n"
    }
    expect(callees("cs:Shop.App#Run", files)).to eq ["cs:Shop.Ext#AddShop"]
  end

  it "finds an imported Kotlin extension function" do
    files = {
      "a/Text.kt" => "package a\n\nfun String.shout(): String = uppercase()\n",
      "b/App.kt" => "package b\n\nimport a.shout\n\nfun run(name: String) = name.shout()\n"
    }
    expect(callees("kt:b.run", files)).to include "kt:a.shout"
  end

  it "follows an Elixir alias into the modules beneath it" do
    files = {
      "lib/totp.ex" => "defmodule Shop.Auth.TOTP do\n  def enable(user), do: user\nend\n",
      "lib/auth.ex" => "defmodule Shop.Auth do\n  def ok, do: 1\nend\n",
      "lib/app.ex" => "defmodule Shop.App do\n  alias Shop.Auth\n  def run(user), do: Auth.TOTP.enable(user)\nend\n"
    }
    expect(callees("ex:Shop.App.run", files)).to eq ["ex:Shop.Auth.TOTP.enable"]
  end

  it "gives a Laravel container lookup the class it was asked for" do
    php = { "Tokens.php" => "<?php\nnamespace App;\nclass Tokens { public function make() {} }\n", "Run.php" => "<?php\nnamespace App;\nclass Run { public function go() { app(Tokens::class)->make(); } }\n" }
    expect(callees("php:App\\Run#go", php)).to eq ["php:App\\Tokens#make"]
  end

  it "gives a .NET service lookup the class it was asked for" do
    cs = { "Tokens.cs" => "namespace App;\npublic class Tokens { public void Make() { } }\n", "Run.cs" => "namespace App;\npublic class Run { public void Go(IServiceProvider all) { all.GetRequiredService<Tokens>().Make(); } }\n" }
    expect(callees("cs:App.Run#Go", cs)).to eq ["cs:App.Tokens#Make"]
  end

  it "reads a generated getter as a use of its field" do
    @graph = build_graph(
      "Item.java" => "package shop;\n@Data\npublic class Item { private int price; }\n",
      "Cart.java" => "package shop;\npublic class Cart { int total(Item item) { return item.getPrice(); } }\n"
    )
    expect(targets("java:shop.Cart#total", :references)).to include "java:shop.Item#price"
    expect(graph.unresolved).to be_empty
  end

  it "sees through a C++ smart pointer and its alias" do
    files = {
      "chain.h" => "class Chain { public: int Tip(); };\nusing ChainRef = std::shared_ptr<const Chain>;\nstruct Node { std::unique_ptr<Chain> chain; ChainRef other; };\n",
      "chain.cpp" => "#include \"chain.h\"\nint Chain::Tip() { return 1; }\nint one(Node& node) { return node.chain->Tip(); }\nint two(ChainRef ref) { return ref->Tip(); }\n"
    }
    expect(callees("cpp:one", files)).to eq ["cpp:Chain#Tip"]
    expect(targets("cpp:two", :calls)).to eq ["cpp:Chain#Tip"]
  end

  it "follows a Rust builder through a returned tuple" do
    files = {
      "Cargo.toml" => "[package]\nname = \"shop\"\n",
      "src/lib.rs" => "mod app;\nmod run;\n",
      "src/app.rs" => "pub struct App;\npub struct User;\npub struct Builder;\nimpl App {\n  pub fn init() -> Builder { Builder }\n  pub fn conn(&self) {}\n}\nimpl Builder {\n  pub async fn with_user(self) -> (App, User) { (App, User) }\n}\n",
      "src/run.rs" => "use crate::app::{App, User};\nasync fn go() {\n  let (app, user) = App::init().with_user().await;\n  app.conn();\n}\n"
    }
    expect(callees("rs:shop::run::go", files)).to include("rs:shop::app::Builder#with_user", "rs:shop::app::App#conn")
  end

  it "lets Rust test modules see what `super` holds" do
    files = {
      "Cargo.toml" => "[package]\nname = \"shop\"\n",
      "src/lib.rs" => "mod cart;\n",
      "src/cart.rs" => "fn total() -> i32 { 1 }\n\nmod tests {\n  use super::*;\n  fn adds() { let total = total(); }\n}\n"
    }
    expect(callees("rs:shop::cart::tests::adds", files)).to eq ["rs:shop::cart::total"]
  end

  it "tells a method from a field of the same name" do
    files = { "Cart.php" => "<?php\nclass Cart {\n  private Store $store;\n  public function store(): Store { return $this->store; }\n  public function run() { $this->store(); }\n}\nclass Store {}\n" }
    expect(callees("php:Cart#run", files)).to eq ["php:Cart#store()"]
    expect(targets("php:Cart#store()", :references)).to include "php:Cart#store"
  end

  it "takes a SwiftUI environment object's type from its attribute" do
    files = {
      "Client.swift" => "class Client { func post() {} }\n",
      "Menu.swift" => "struct Menu {\n  @Environment(Client.self) private var client\n  func send() { client.post() }\n}\n"
    }
    expect(callees("swift:Menu#send", files)).to eq ["swift:Client#post"]
  end

  it "leaves out calls on names the project never defines" do
    @graph = build_graph("Run.java" => "package shop;\npublic class Run { void go() { Integer.toString(1); } }\n")
    expect(graph.unresolved).to be_empty
  end

  it "keeps a call by name when the receiver's class has no such method" do
    graph = build_graph("shop.py" => <<~PYTHON)
      class Plugin: pass
      class Webauthn(Plugin):
          def wait_for(self): pass
      class Login:
          def __init__(self, plugin: Plugin): self.plugin = plugin
          def run(self): self.plugin.wait_for()
    PYTHON
    expect(Codegraph::Query.new(graph).references(target: "py:shop.Webauthn#wait_for", include_name_only: true)).to include "name-only  py:shop.Login#run"
  end

  it "keeps a call by name when the receiver's class is only known to a variable" do
    graph = build_graph("models.py" => "class Wishlist:\n    def editable(self): pass\n", "views.py" => <<~PYTHON)
      from django.shortcuts import get_object_or_404
      from loading import get_model
      Wishlist = get_model("wishlists", "Wishlist")
      def show(key):
          wishlist = get_object_or_404(Wishlist, key=key)
          return wishlist.editable()
    PYTHON
    expect(Codegraph::Query.new(graph).references(target: "py:models.Wishlist#editable", include_name_only: true)).to include "name-only  py:views.show"
  end

  it "lets a Kotlin extension function call the methods of the class it's written in" do
    graph = build_graph("Recorder.kt" => <<~KOTLIN)
      package app
      class Data
      class Recorder {
        private fun stop() {}
        private fun Data.configure() { stop() }
      }
    KOTLIN
    expect(graph.in_edges("kt:app.Recorder#stop", type: :calls).pluck(:from)).to eq ["kt:app.Recorder#configure"]
  end

  it "follows a Java reference to a method of a class that has a constructor" do
    graph = build_graph("Fetcher.java" => <<~JAVA)
      package app;
      class Fetcher {
        Fetcher() {}
        void fetch(Client client) { client.onError(Fetcher::explain); }
        private static String explain(String error) { return error; }
      }
    JAVA
    expect(graph.in_edges("java:app.Fetcher#explain", type: :references).pluck(:from)).to eq ["java:app.Fetcher#fetch"]
  end

  it "reads the calls in a Kotlin constructor's default values" do
    graph = build_graph("Signer.kt" => "package app\nclass Key\nfun Key.info(): String? = null\nclass Signer(private val key: Key, val info: String? = key.info())\n")
    expect(graph.in_edges("kt:app.info", type: :calls).pluck(:from)).to eq ["kt:app.Signer"]
  end

  it "keeps a call by name when it's made on what a Kotlin builder block runs on" do
    graph = build_graph("Flow.kt" => <<~KOTLIN)
      package app
      class Robot { fun tapLogin() {} }
      fun login(block: Robot.() -> Unit) { Robot().block() }
      fun flow() { login { tapLogin() } }
    KOTLIN
    expect(Codegraph::Query.new(graph).references(target: "kt:app.Robot#tapLogin", include_name_only: true)).to include "name-only  kt:app.flow"
  end

  it "keeps a call by name when it could reach one of several extension functions" do
    graph = build_graph("Text.kt" => <<~KOTLIN)
      package app
      fun Widget.draw() {}
      fun Panel.draw() {}
      fun show(shape: lib.Shape) { shape.draw() }
    KOTLIN
    expect(Codegraph::Query.new(graph).unused(kind: "function")).to match(/name-only:\n  kt:app.draw/)
  end

  it "finds a Kotlin extension on a subtype the code has already checked for" do
    files = { "Request.kt" => <<~KOTLIN }
      package app
      sealed class Request {
        class Fillable : Request()
      }
      fun Request.Fillable.toItem() = 1
      fun run(request: Request) = when (request) { is Request.Fillable -> request.toItem() }
    KOTLIN
    expect(callees("kt:app.run", files)).to include "kt:app.toItem"
  end

  it "finds a Kotlin extension on a type that wraps another" do
    files = { "Results.kt" => <<~KOTLIN }
      package app
      class Item
      class Store { fun load(): Result<Item> = TODO() }
      fun <T> Result<T>.orEmpty() = 1
      fun run(store: Store) = store.load().orEmpty()
    KOTLIN
    expect(callees("kt:app.run", files)).to include "kt:app.orEmpty"
  end

  it "finds a Kotlin extension written for several types" do
    files = { "Shop.kt" => <<~KOTLIN }
      package app
      fun String.asText() = 1
      fun Int.asText() = 2
      fun run(id: Int) = id.asText()
    KOTLIN
    expect(callees("kt:app.run", files)).to include "kt:app.asText"
  end

  it "finds a Kotlin extension on every collection from a list" do
    files = { "Shop.kt" => <<~KOTLIN }
      package app
      fun <T> Collection<T>.style() = 1
      fun run(items: List<String>) = items.style()
    KOTLIN
    expect(callees("kt:app.run", files)).to include "kt:app.style"
  end

  it "finds a Kotlin extension on a library class made with a type argument" do
    files = { "Shop.kt" => <<~KOTLIN }
      package app
      import lib.Callbacks
      interface Service
      fun <T : Service> Callbacks<T>.each() = 1
      fun run() {
        val all = Callbacks<Service>()
        all.each()
      }
    KOTLIN
    expect(callees("kt:app.run", files)).to include "kt:app.each"
  end

  it "tells Kotlin overloads apart by the arguments a call names" do
    files = { "Shop.kt" => <<~KOTLIN }
      package app
      class Item {
        fun pay() = 1
      }
      class Page
      class Tree
      fun Page.walk(a: Int): List<Item> = TODO()
      fun Tree.walk(a: Int, depth: Int): Item = TODO()
      fun run() = findTree().walk(a = 1, depth = 2).pay()
    KOTLIN
    expect(callees("kt:app.run", files)).to include "kt:app.Item#pay"
  end

  it "finds a Kotlin list extension from an immutable list" do
    files = { "Shop.kt" => <<~KOTLIN }
      package app
      fun List<String>.style() = 1
      fun run(items: ImmutableList<String>) = items.style()
    KOTLIN
    expect(callees("kt:app.run", files)).to include "kt:app.style"
  end

  it "follows a call to what a Scala self type promises" do
    files = {
      "Orders.scala" => "package shop\n\nclass Empty\ntrait Orders {\n  def find(id: Int): Int = id\n}\ntrait Users {\n  def getUser(id: Int): Int = id\n}\n",
      "Page.scala" => "package shop\n\ntrait Page {\n  self: Orders & Users =>\n  val user = 1\n  def show(): Int = find(getUser(1))\n}\n"
    }
    expect(callees("scala:shop.Page#show", files)).to contain_exactly("scala:shop.Orders#find", "scala:shop.Users#getUser")
    expect(targets("scala:shop.Page", :inherits)).to be_empty
  end

  it "reads a GoogleTest body as part of its fixture" do
    files = { "db_test.cc" => "class DBTest : public testing::Test {\n public:\n  int Get(int key) { return key; }\n};\nTEST_F(DBTest, Empty) {\n  ASSERT_EQ(1, Get(1));\n}\nTEST_F(DBTest, Full) {\n  Get(2);\n}\n" }
    expect(callees("cpp:DBTest#DBTest_Empty_Test", files)).to include("cpp:DBTest#Get")
    expect(targets("cpp:DBTest#DBTest_Full_Test", :calls)).to eq ["cpp:DBTest#Get"]
  end

  it "finds the getter Lombok writes before the interface method it implements" do
    files = { "Post.java" => <<~JAVA }
      package app;
      interface Named { String getTitle(); }
      @Data class Post implements Named { private String title; }
      class Page { String show(Post post) { return post.getTitle(); } }
    JAVA
    callees("java:app.Page#show", files)
    expect(targets("java:app.Page#show", :references)).to include("java:app.Post#title")
    expect(targets("java:app.Page#show", :calls)).to be_empty
  end

  it "keeps a C# global using to its own project" do
    model = ->(space) { "namespace #{space}.Models;\npublic class Order { public void Pay() { } }\n" }
    files = {
      "a/A.csproj" => "<Project/>", "a/Usings.cs" => "global using A.Models;\n", "a/Order.cs" => model["A"],
      "b/B.csproj" => "<Project/>", "b/Order.cs" => model["B"],
      "b/App.cs" => "using B.Models;\nnamespace B;\npublic class App {\n  public void Run(Order order) { order.Pay(); }\n}\n"
    }
    expect(callees("cs:B.App#Run", files)).to eq ["cs:B.Models.Order#Pay"]
  end

  it "prefers the C# extension method whose namespace the file imports" do
    extension = ->(space) { "namespace #{space}.Setup;\npublic static class Ext {\n  public static void AddShop(this IHostBuilder builder) { }\n}\n" }
    files = {
      "a/Ext.cs" => extension["A"], "b/Ext.cs" => extension["B"],
      "c/App.cs" => "using B.Setup;\nnamespace C;\npublic class App {\n  public void Run(IHostBuilder builder) { builder.AddShop(); }\n}\n"
    }
    expect(callees("cs:C.App#Run", files)).to eq ["cs:B.Setup.Ext#AddShop"]
  end

  it "follows a FastEndpoints endpoint's Map to its mapper" do
    files = { "Show.cs" => <<~CSHARP }
      namespace Shop;
      public class Show : Endpoint<ShowRequest, ShowResponse, ShowMapper> {
        public void Run() { Map.FromEntity(1); }
      }
      public class ShowMapper : Mapper<ShowRequest, ShowResponse, int> {
        public override ShowResponse FromEntity(int id) => null;
      }
    CSHARP
    expect(callees("cs:Shop.Show#Run", files)).to eq ["cs:Shop.ShowMapper#FromEntity"]
  end

  it "doesn't call a GoogleTest test unused" do
    unused = Codegraph::Query.new(build_graph("util/hash_test.cc" => "int lost() { return 1; }\nTEST(Hash, Signed) { }\n", "util/more.cc" => "int gone() { return 1; }\n")).unused(kind: "function")

    expect(unused).to include("cpp:gone")
    expect(unused).not_to include("Hash_Signed_Test")
  end

  it "keeps to the Kotlin extension a file imports by name" do
    extension = ->(space) { "package #{space}\n\nfun String.shout(): String = uppercase()\n" }
    files = { "a/Text.kt" => extension["a"], "b/Text.kt" => extension["b"], "b/App.kt" => "package b\n\nimport a.shout\n\nfun run(name: String) = name.shout()\n" }
    found = callees("kt:b.run", files)

    expect(found).to include("kt:a.shout")
    expect(found).not_to include("kt:b.shout")
  end

  it "knows what a Java method returns when it's told the class" do
    files = { "Client.java" => <<~JAVA }
      package app;
      interface Client { <E> Optional<E> fetch(Class<E> type, String name); }
      class Order { void pay() { } }
      class Shop { void run(Client client) { client.fetch(Order.class, "a").ifPresent(order -> { order.pay(); }); } }
    JAVA
    expect(callees("java:app.Shop#run", files)).to include("java:app.Order#pay")
  end

  it "finds a Lombok getter named by reference or called without this" do
    files = { "Post.java" => <<~JAVA }
      package app;
      interface Named { String getTitle(); }
      @Data class Post implements Named {
        private String title;
        private int size;
        String head() { return getTitle(); }
        int half() { return getSize(); }
        Author author;
        int age() { return getAuthor().years(); }
      }
      class Author { int years() { return 1; } }
      class Page { void show(Stream<Post> posts) { posts.map(Post::getSize); } }
    JAVA
    @graph = build_graph(files)
    expect(targets("java:app.Post#head", :references)).to eq ["java:app.Post#title"]
    expect(targets("java:app.Post#age", :calls)).to eq ["java:app.Author#years"]
    expect(targets("java:app.Post#half", :references)).to eq ["java:app.Post#size"]
    expect(targets("java:app.Page#show", :references)).to include("java:app.Post#size")
  end

  it "doesn't take a Scala method for a getter of a value named like one" do
    files = { "Pulls.scala" => "package shop\ntrait Pulls {\n  def show(): Boolean = {\n    val manageable = isManageable(1)\n    manageable\n  }\n  val manageable = true\n  private def isManageable(id: Int): Boolean = id > 0\n}\n" }
    expect(callees("scala:shop.Pulls#show", files)).to include("scala:shop.Pulls#isManageable")
  end

  it "follows a call on an element of a C++ array" do
    files = { "cache.cc" => <<~CPP }
      class Shard { public: void Insert(int key) {} void Clear() {} };
      class Cache {
       public:
        void Add(int key) { shards_[key].Insert(key); }
        void First() { shards_->Clear(); }
       private:
        Shard shards_[16];
      };
    CPP
    expect(callees("cpp:Cache#Add", files)).to include("cpp:Shard#Insert")
    expect(callees("cpp:Cache#First", files)).to include("cpp:Shard#Clear")
  end
end
