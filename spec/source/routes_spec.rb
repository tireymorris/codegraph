require_relative "../support/source_tree"

RSpec.describe "Framework routes" do
  attr_reader :graph

  def routes(files)
    @graph = build_graph(files)
    graph.nodes.each_value.select { it[:kind] == :route }.to_h { |route| [route[:name], targets(route[:id], :routes_to)] }
  end

  it "reads Express routers mounted under a path" do
    expect(routes(
             "app.js" => "const express = require('express');\nconst orders = require('./orders');\nconst app = express();\napp.use('/api', orders);\n",
             "orders.js" => "const express = require('express');\nconst { show } = require('./handlers');\nconst router = express.Router();\nrouter.get('/orders/:id', auth, show);\nrouter.route('/orders').post(async (req, res) => {\n  show();\n});\nmodule.exports = router;\n",
             "handlers.js" => "exports.show = (req, res) => {};\n"
           )).to eq("GET /api/orders/:id" => ["js:handlers.js#show"], "POST /api/orders" => [])
    expect(targets("route:POST /api/orders", :calls)).to eq ["js:handlers.js#show"]
  end

  it "reads NestJS controllers" do
    expect(routes(
             "main.ts" => "import { NestFactory } from '@nestjs/core';\nasync function boot() { const app = await NestFactory.create(X); app.setGlobalPrefix('api'); }\n",
             "orders.ts" => "import { Controller, Get } from '@nestjs/common';\n@Controller('orders')\nexport class OrdersController {\n  @Get(':id')\n  show() {}\n}\n"
           )).to eq("GET /api/orders/:id" => ["js:orders.ts#OrdersController.show"])
  end

  it "reads Next.js pages and handlers from their paths" do
    expect(routes(
             "package.json" => "{\"dependencies\": {\"next\": \"15\"}}",
             "app/(shop)/orders/[id]/page.tsx" => "export default function Page() { return null; }\n",
             "app/api/orders/route.ts" => "export async function GET() {}\nexport const POST = async () => {};\n"
           )).to eq("PAGE /orders/:id" => ["js:app/(shop)/orders/[id]/page.tsx#Page"], "GET /api/orders" => ["js:app/api/orders/route.ts#GET"], "POST /api/orders" => ["js:app/api/orders/route.ts#POST"])
  end

  it "reads Route elements in the browser" do
    expect(routes(
             "app.tsx" => "import { Orders } from './orders';\nexport const App = () => (\n  <Routes>\n    <Route path=\"/shop\" element={<Layout />}>\n      <Route path=\"orders\" element={<Orders />} />\n    </Route>\n  </Routes>\n);\nfunction Layout() { return null; }\n",
             "orders.tsx" => "export function Orders() { return null; }\n"
           )).to eq("PAGE /shop" => ["js:app.tsx#Layout"], "PAGE /shop/orders" => ["js:orders.tsx#Orders"])
  end

  it "reads route tables in the browser" do
    expect(routes(
             "routes.ts" => "import { Orders } from './orders';\nexport const routes = [{ path: 'admin', children: [{ path: 'orders', component: Orders }, { path: 'late', loadComponent: () => import('./orders').then((m) => m.Orders) }] }];\n",
             "orders.tsx" => "export function Orders() { return null; }\n"
           )).to eq("PAGE /admin/orders" => ["js:orders.tsx#Orders"], "PAGE /admin/late" => ["js:orders.tsx#Orders"])
  end

  it "reads Fastify's described routes" do
    expect(routes("app.ts" => "import fastify from 'fastify';\nconst app = fastify();\nfunction list() {}\napp.route({ method: ['GET', 'HEAD'], url: '/orders', handler: list });\n")).to eq("GET|HEAD /orders" => ["js:app.ts#list"])
  end

  it "reads utoipa's documented paths" do
    expect(routes("src/lib.rs" => "#[utoipa::path(post, path = \"/orders/{id}\")]\nasync fn pay() {}\n")).to eq("POST /orders/:id" => ["rs:pay"])
  end

  it "reads FastAPI routers" do
    expect(routes(
             "shop/orders.py" => "from fastapi import APIRouter\nrouter = APIRouter(prefix='/orders')\n@router.get('/{order_id}')\ndef show(order_id): pass\n",
             "shop/main.py" => "from fastapi import FastAPI\nfrom shop import orders\napp = FastAPI()\napp.include_router(orders.router, prefix='/api')\n"
           )).to eq("GET /api/orders/:order_id" => ["py:shop.orders.show"])
  end

  it "reads Flask blueprints" do
    expect(routes("web/views.py" => "from flask import Blueprint\nbp = Blueprint('web', __name__, url_prefix='/web')\n@bp.route('/pay/<int:id>', methods=['POST'])\ndef pay(id): pass\n")).to eq("POST /web/pay/:id" => ["py:web.views.pay"])
  end

  it "reads Django urlpatterns, class-based views and REST routers" do
    found = routes(
      "site_app/urls.py" => "from django.urls import path, include\nurlpatterns = [path('shop/', include('shop.urls'))]\n",
      "shop/urls.py" => "from django.urls import path\nfrom rest_framework.routers import DefaultRouter\nfrom shop import views\nrouter = DefaultRouter()\nrouter.register(r'items', views.ItemViewSet)\nurlpatterns = [path('orders/<int:pk>/', views.show, name='order'), path('pay/', views.Pay.as_view())]\n",
      "shop/views.py" => "from django.views import View\nfrom rest_framework import viewsets\ndef show(request, pk): pass\nclass Pay(View):\n    def post(self, request): pass\nclass ItemViewSet(viewsets.GenericViewSet):\n    def list(self, request): pass\n"
    )
    expect(found).to include("ANY /shop/orders/:pk" => ["py:shop.views.show"], "GET /shop/items" => ["py:shop.views.ItemViewSet#list"])
    expect(found["POST /shop/pay"]).to include "py:shop.views.Pay#post"
  end

  it "links a wrapped view that is only known by the attribute holding it" do
    expect(routes(
             "manage.py" => "",
             "shop/apps.py" => "from django.urls import path\nclass Shop:\n    def ready(self):\n        self.saved_view = get_class('shop.views', 'Saved')\n    def get_urls(self):\n        return [path('saved/', login_required(self.saved_view.as_view()))]\n"
           )).to eq("ANY /saved" => ["py:shop.apps.Shop#saved_view"])
  end

  it "reads Spring controllers" do
    expect(routes("src/OrderController.java" => <<~JAVA)).to eq("GET /orders/:id" => ["java:shop.OrderController#show"], "POST /orders/a" => ["java:shop.OrderController#make"], "POST /orders/b" => ["java:shop.OrderController#make"])
      package shop;
      @RestController
      @RequestMapping("/orders")
      class OrderController {
        @GetMapping("/{id}")
        Order show() { return null; }
        @RequestMapping(path = {"/a", "/b"}, method = RequestMethod.POST)
        void make() {}
      }
    JAVA
  end

  it "reads ASP.NET controllers" do
    expect(routes("Orders.cs" => "namespace Shop;\n[ApiController]\n[Route(\"api/[controller]\")]\npublic class OrdersController : ControllerBase {\n  [HttpGet(\"{id:int}\")]\n  public string Show(int id) => null;\n}\npublic class HomeController : Controller {\n  public string Index() => null;\n}\n")).to eq("GET /api/Orders/:id" => ["cs:Shop.OrdersController#Show"], "GET /Home/Index" => ["cs:Shop.HomeController#Index"])
  end

  it "reads ASP.NET minimal APIs" do
    expect(routes("Api.cs" => "namespace Shop;\npublic static class Api {\n  public static void Map(WebApplication app) {\n    var api = app.MapGroup(\"/items\");\n    api.MapGet(\"/{id}\", GetItem);\n  }\n  public static string GetItem(int id) => null;\n}\n")).to eq("GET /items/:id" => ["cs:Shop.Api#GetItem"])
  end

  it "keeps apart overloads that answer different verbs, on the lines of their attributes" do
    routes("A.cs" => "public class HomeController : Controller {\n  [HttpGet]\n  public string Login() => null;\n  [HttpPost]\n  public string Login(int id) => null;\n}\n")
    expect(graph.nodes.each_value.select { it[:kind] == :route }.map { [it[:name], it[:locations].first[:line]] }).to eq [["GET /Home/Login", 2], ["POST /Home/Login", 4]]
  end

  it "reads Flask-RESTful resources" do
    expect(routes(
             "shop/__init__.py" => "",
             "shop/setup.py" => "from flask import Blueprint\n",
             "shop/api.py" => "from flask_restful import Api\nfrom shop.orders import Orders\napi = Api()\napi.add_resource(Orders, '/orders/<id>')\n",
             "shop/orders.py" => "class Orders:\n    def get(self, id): pass\n"
           )).to eq("GET /orders/:id" => ["py:shop.orders.Orders#get"])
  end

  it "reads Actix scopes" do
    expect(routes("src/main.rs" => "use actix_web::web;\nfn config(cfg: &mut ServiceConfig) {\n  cfg.service(\n    web::scope(\"/api\")\n      .service(web::resource(\"/items\").route(web::get().to(items))),\n  );\n}\nasync fn items() {}\n")).to eq("GET /api/items" => ["rs:items"])
  end

  it "reads Laravel route files" do
    expect(routes(
             "routes/api.php" => "<?php\nuse App\\OrderController;\nRoute::prefix('admin')->middleware('auth')->group(function () {\n    Route::get('/orders/{order}', [OrderController::class, 'show'])->name('orders.show');\n    Route::apiResource('items', OrderController::class);\n});\n",
             "app/OrderController.php" => "<?php\nnamespace App;\nclass OrderController {\n    public function show() {}\n}\n"
           )).to eq("GET /api/admin/orders/:order" => ["php:App\\OrderController#show"], "GET /api/admin/items/:id" => ["php:App\\OrderController#show"])
  end

  it "reads Symfony attributes" do
    expect(routes("src/OrderController.php" => "<?php\nnamespace App;\nclass OrderController {\n    #[Route('/late', methods: ['POST'])]\n    public function late() {}\n}\n")).to eq("POST /late" => ["php:App\\OrderController#late"])
  end

  it "reads Go routers and their groups" do
    expect(routes(
             "go.mod" => "module shop\n",
             "main.go" => "package main\n\nimport (\n\t\"net/http\"\n\t\"github.com/go-chi/chi\"\n\t\"github.com/gin-gonic/gin\"\n)\n\ntype H struct{}\n\nfunc (h *H) Show() {}\n\nfunc main() {\n\th := &H{}\n\tr := gin.Default()\n\tregister(r.Group(\"/api\"), h)\n\tc := chi.NewRouter()\n\tc.Route(\"/shop\", func(r chi.Router) {\n\t\tr.Get(\"/items\", h.Show)\n\t})\n\thttp.HandleFunc(\"POST /pay\", http.HandlerFunc(h.Show))\n}\n\nfunc register(g *gin.RouterGroup, h *H) {\n\tg.GET(\"/orders/:id\", h.Show)\n}\n"
           )).to eq(["GET /api/orders/:id", "GET /shop/items", "POST /pay"].index_with { ["go:H#Show"] })
  end

  it "reads Axum routers and attribute routes" do
    expect(routes(
             "Cargo.toml" => "[package]\nname = \"shop\"\n",
             "src/main.rs" => "use axum::{Router, routing::get};\nfn app() -> Router { Router::new().nest(\"/api\", orders()) }\nfn orders() -> Router { Router::new().route(\"/orders/{id}\", get(show).post(make)) }\nasync fn show() {}\nasync fn make() {}\n#[get(\"/late\")]\nasync fn late() {}\n"
           )).to eq("GET /api/orders/:id" => ["rs:shop::show"], "POST /api/orders/:id" => ["rs:shop::make"], "GET /late" => ["rs:shop::late"])
  end

  it "reads Phoenix routes" do
    expect(routes(
             "lib/router.ex" => "defmodule ShopWeb.Router do\n  scope \"/api\", ShopWeb do\n    get \"/orders/:id\", OrderController, :show\n    resources \"/items\", OrderController, only: [:show]\n  end\nend\n",
             "lib/order_controller.ex" => "defmodule ShopWeb.OrderController do\n  def show(conn, _), do: conn\nend\n"
           )).to eq("GET /api/orders/:id" => ["ex:ShopWeb.OrderController.show"], "GET /api/items/:id" => ["ex:ShopWeb.OrderController.show"])
  end

  it "reads Ktor routes" do
    routes("App.kt" => "package shop\nimport io.ktor.server.routing.*\nfun Route.orders() {\n  route(\"/orders\") {\n    get(\"/{id}\") {\n      find()\n    }\n  }\n}\nfun find() {}\n")
    expect(targets("route:GET /orders/:id", :calls)).to eq ["kt:shop.find"]
  end

  it "reads Vapor routes" do
    expect(routes("Sources/routes.swift" => "import Vapor\nfunc routes(_ app: Application) {\n  let api = app.grouped(\"api\")\n  api.get(\"orders\", \":id\", use: show)\n}\nfunc show() {}\n")).to eq("GET /api/orders/:id" => ["swift:show"])
  end

  {
    "SvelteKit" => ["@sveltejs/kit", { "src/routes/orders/[id]/+page.svelte" => "<p/>", "src/routes/api/+server.ts" => "export async function POST() {}" }, ["PAGE /orders/:id", "POST /api"]],
    "Nuxt" => ["nuxt", { "pages/orders/[id].vue" => "<template><p/></template>", "server/api/orders.post.ts" => "export default defineEventHandler(() => {})" }, ["PAGE /orders/:id", "POST /api/orders"]]
  }.each do |framework, (package, files, expected)|
    it "reads #{framework} routes from where files are" do
      expect(routes("package.json" => { dependencies: { package => "1" } }.to_json, **files).keys).to match_array expected
    end
  end

  it "reads Angular's lazy routes" do
    expect(routes(
             "package.json" => { dependencies: { "@angular/router" => "1" } }.to_json,
             "src/routes.ts" => "import { Routes } from '@angular/router';\nexport const routes: Routes = [{ path: 'orders', loadComponent: () => import('./orders').then(m => m.OrdersComponent) }];\n",
             "src/orders.ts" => "export class OrdersComponent {}\n"
           )).to eq("PAGE /orders" => ["js:src/orders.ts#OrdersComponent"])
  end

  it "reads Play's routes file" do
    expect(routes(
             "conf/routes" => "GET  /orders/:id  controllers.Orders.show(id: Long)\n",
             "app/controllers/Orders.scala" => "package controllers\nclass Orders {\n  def show(id: Long) = 1\n}\n"
           )).to eq("GET /orders/:id" => ["scala:controllers.Orders#show"])
  end

  it "reads Flutter's GoRoute" do
    expect(routes(
             "lib/router.dart" => "import 'orders.dart';\nfinal router = GoRouter(routes: [GoRoute(path: '/cart', builder: (c, s) => CartPage())]);\n",
             "lib/orders.dart" => "class CartPage { CartPage(); }\n"
           )).to eq("PAGE /cart" => [])
    expect(targets("route:PAGE /cart", :instantiates)).to eq ["dart:CartPage"]
  end

  it "keeps the paths of chained Axum routes apart and ignores verbs that aren't routes" do
    expect(routes(
             "Cargo.toml" => "[package]\nname = \"shop\"\n",
             "src/main.rs" => "use axum::{Router, routing::{get, post}};\nfn app() -> Router { Router::new().route(\"/orders\", get(list)).route(\"/items\", post(make)) }\nasync fn list() {}\nasync fn make() {}\nfn draw(w: &mut Writer) { w.put(\"* \", style(1)); }\nfn style(n: i32) {}\n#[case::delete(\"/x\")]\nfn quotes() {}\n"
           )).to eq("GET /orders" => ["rs:shop::list"], "POST /items" => ["rs:shop::make"])
  end

  it "reads Spring's functional routes" do
    expect(routes("src/Orders.java" => <<~JAVA)).to eq("GET /orders/:id" => ["java:shop.Orders#show"], "POST /orders" => ["java:shop.Orders#make"])
      package shop;
      import org.springframework.web.reactive.function.server.RouterFunction;
      class Orders {
        RouterFunction<R> routes() { return route().GET("/orders/{id}", this::show, b -> b.tag("x")).POST("orders", this::make).build(); }
        Mono<R> show(Q q) { return null; }
        Mono<R> make(Q q) { return null; }
      }
    JAVA
  end

  it "reads FastEndpoints classes" do
    expect(routes("Show.cs" => <<~CS)).to eq("GET /orders/:id" => ["cs:Shop.Show#HandleAsync"])
      using FastEndpoints;
      namespace Shop;
      public class Show : Endpoint<Request, Response> {
        public const string Route = "/orders/{id}";
        public override void Configure() { Get(Route); AllowAnonymous(); }
        public override async Task HandleAsync(Request r, CancellationToken c) { }
      }
    CS
  end

  it "finds the controller a Laravel route names by its group's namespace" do
    expect(routes(
             "composer.json" => "{}",
             "app/A.php" => "<?php\nnamespace App\\Admin;\nclass ListController { public function all() {} }\n",
             "app/B.php" => "<?php\nnamespace App\\Shop;\nclass ListController { public function all() {} }\n",
             "routes/web.php" => "<?php\nRoute::group(['namespace' => 'App\\Shop', 'prefix' => 'v1'], static function (): void {\n    Route::get('shop', ['uses' => 'ListController@all', 'as' => 'shop']);\n});\nRoute::namespace('App\\Admin')->group(function () {\n    Route::get('admin', 'ListController@all');\n});\nRoute::get('either', 'ListController@all');\n"
           )).to eq("GET /v1/shop" => ["php:App\\Shop\\ListController#all"], "GET /admin" => ["php:App\\Admin\\ListController#all"], "GET /either" => [])
  end

  it "reads a Laravel group that names its controller once" do
    expect(routes(
             "composer.json" => "{}",
             "app/A.php" => "<?php\nnamespace App;\nclass Pay { public function create() {} public function store() {} }\n",
             "routes/web.php" => "<?php\nuse App\\Pay;\nRoute::controller(Pay::class)->prefix('pay')->group(function () {\n    Route::get('', 'create')->name('pay');\n    Route::post('', 'store')\n        ->middleware('x');\n});\nRoute::controller(Pay::class)->group(function () {\n    Route::get('new', 'create');\n});\n"
           )).to eq("GET /pay" => ["php:App\\Pay#create"], "POST /pay" => ["php:App\\Pay#store"], "GET /new" => ["php:App\\Pay#create"])
  end
end
