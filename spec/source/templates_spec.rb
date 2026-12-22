require_relative "../support/source_tree"

RSpec.describe Codegraph::Source::Frameworks::Templates do
  subject { targets(from, :renders) }

  let(:graph) { build_graph(sources) }

  context "with ASP.NET views" do
    let(:sources) do
      {
        "Controllers/OrdersController.cs" => <<~CS,
          namespace Shop;
          public class OrdersController : Controller {
            public IActionResult Index() { return View(); }
            public IActionResult Show() { return View("Details"); }
            public IActionResult Row() { return PartialView("_Row"); }
            public IActionResult Help() { return View("~/Views/Pages/Help.cshtml"); }
          }
        CS
        "Views/Orders/Index.cshtml" => "@{ Layout = \"_Layout\"; }\n<partial name=\"_Row\" />\n", "Views/Orders/Details.cshtml" => "x\n", "Views/Shared/_Row.cshtml" => "x\n",
        "Views/Shared/_Layout.cshtml" => "x\n", "Views/Pages/Help.cshtml" => "x\n", "Views/Pages/Index.cshtml" => "x\n"
      }
    end

    {
      "the action's own name" => %w[Index Orders/Index],
      "another name" => %w[Show Orders/Details],
      "a shared view" => %w[Row Shared/_Row],
      "a path from the root" => %w[Help Pages/Help]
    }.each do |form, (action, view)|
      context "when an action renders #{form}" do
        let(:from) { "cs:Shop.OrdersController##{action}" }

        it { is_expected.to eq ["view:Views/#{view}.cshtml"] }
      end
    end

    context "when a view names its layout and partials" do
      let(:from) { "view:Views/Orders/Index.cshtml" }

      it { is_expected.to contain_exactly("view:Views/Shared/_Layout.cshtml", "view:Views/Shared/_Row.cshtml") }
    end
  end

  context "with Play's Twirl templates" do
    let(:sources) do
      {
        "app/controllers/Orders.scala" => "package controllers\nimport shop.pages.html\nclass Orders {\n  def full() = Ok(views.html.orders.list(1))\n  def brief() = Ok(html.brief(1))\n}\n",
        "app/views/orders/list.scala.html" => "x\n", "app/views/items/list.scala.html" => "x\n", "app/shop/pages/brief.scala.html" => "x\n"
      }
    end

    context "when named in full" do
      let(:from) { "scala:controllers.Orders#full" }

      it { is_expected.to eq ["view:app/views/orders/list.scala.html"] }
    end

    context "when named through an import" do
      let(:from) { "scala:controllers.Orders#brief" }

      it { is_expected.to eq ["view:app/shop/pages/brief.scala.html"] }
    end
  end

  context "with Phoenix templates" do
    let(:sources) do
      {
        "lib/web/controllers/order_controller.ex" => "defmodule Web.OrderController do\n  def index(conn, _), do: render(conn, :index)\n  def show(conn, _), do: render(conn, \"show.html\")\nend\n",
        "lib/web/controllers/order_html/index.html.heex" => "x\n", "lib/web/controllers/item_html/index.html.heex" => "x\n", "lib/web/templates/order/show.html.eex" => "x\n"
      }
    end

    context "when named by an atom" do
      let(:from) { "ex:Web.OrderController.index" }

      it { is_expected.to eq ["view:lib/web/controllers/order_html/index.html.heex"] }
    end

    context "when named by a file" do
      let(:from) { "ex:Web.OrderController.show" }

      it { is_expected.to eq ["view:lib/web/templates/order/show.html.eex"] }
    end
  end

  context "with a Django view" do
    let(:sources) do
      {
        "shop/urls.py" => "from django.urls import path\nfrom shop import views\nurlpatterns = [path('orders/', views.show, name='orders')]\n",
        "shop/views.py" => "from django.shortcuts import render\ndef show(request): return render(request, 'shop/show.html')\n",
        "shop/templates/shop/show.html" => "{% extends 'shop/base.html' %}\n<a href=\"{% url 'orders' %}\">x</a>\n",
        "shop/templates/shop/base.html" => "<html></html>\n"
      }
    end
    let(:from) { "py:shop.views.show" }

    it { is_expected.to eq ["view:shop/templates/shop/show.html"] }

    it "ties the template to its parent and to the routes it names" do
      expect(targets("view:shop/templates/shop/show.html", :renders, :uses_route)).to eq ["view:shop/templates/shop/base.html", "route:ANY /orders"]
    end
  end

  context "with Blade templates" do
    let(:sources) do
      {
        "app/C.php" => "<?php\nclass C { function show() { return view('orders.show'); } }\n",
        "app/helpers.php" => "<?php\nfunction money($x) { return $x; }\nclass Tax { static function add($x) { return $x; } }\n",
        "resources/views/orders/show.blade.php" => "@include('orders.row')\n<p>{!! money(Tax::add($total)) !!}</p>\n",
        "resources/views/orders/row.blade.php" => "x\n"
      }
    end
    let(:from) { "php:C#show" }

    it { is_expected.to eq ["view:resources/views/orders/show.blade.php"] }

    it "follows what the template includes" do
      expect(targets("view:resources/views/orders/show.blade.php", :renders)).to eq ["view:resources/views/orders/row.blade.php"]
    end

    it "reads the functions the template calls" do
      expect(graph.out_edges("view:resources/views/orders/show.blade.php", type: :calls).pluck(:to, :line)).to contain_exactly(["php:money", 2], ["php:Tax#add", 2])
    end
  end

  context "with a Django view class" do
    let(:sources) { { "shop/views.py" => "class Orders(ListView):\n    template_name = 'shop/orders.html'\n", "shop/templates/shop/orders.html" => "x\n" } }
    let(:from) { "py:shop.views.Orders" }

    it { is_expected.to eq ["view:shop/templates/shop/orders.html"] }
  end

  context "with a Spring controller" do
    let(:sources) do
      {
        "src/Orders.java" => "package shop;\n@Controller\nclass Orders {\n  @GetMapping(\"/orders\")\n  String list() { return \"orders/list\"; }\n  ModelAndView show() { return new ModelAndView(\"orders/show\"); }\n}\n",
        "src/main/resources/templates/orders/list.html" => "<div th:replace=\"~{orders/row :: row}\"></div>\n", "src/main/resources/templates/orders/show.html" => "x\n", "src/main/resources/templates/orders/row.html" => "x\n"
      }
    end

    {
      "java:shop.Orders#list" => "list", "java:shop.Orders#show" => "show", "view:src/main/resources/templates/orders/list.html" => "row"
    }.each do |from, view|
      context "when rendered from #{from}" do
        let(:from) { from }

        it { is_expected.to eq ["view:src/main/resources/templates/orders/#{view}.html"] }
      end
    end
  end

  context "with a Spring controller in Kotlin" do
    let(:sources) { { "src/Orders.kt" => "package shop\n@Controller\nclass Orders {\n  @GetMapping(\"/orders\")\n  fun list(): String { return \"orders/list\" }\n}\n", "src/main/resources/templates/orders/list.html" => "x\n" } }
    let(:from) { "kt:shop.Orders#list" }

    it { is_expected.to eq ["view:src/main/resources/templates/orders/list.html"] }
  end

  context "with a Go template" do
    let(:sources) { { "go.mod" => "module shop\n", "main.go" => "package main\n\nfunc show(c *gin.Context) { c.HTML(200, \"orders.tmpl\", nil) }\n", "templates/orders.tmpl" => "{{ template \"row.tmpl\" . }}\n", "templates/row.tmpl" => "x\n" } }
    let(:from) { "go:show" }

    it { is_expected.to eq ["view:templates/orders.tmpl"] }

    it "follows what the template includes" do
      expect(targets("view:templates/orders.tmpl", :renders)).to eq ["view:templates/row.tmpl"]
    end
  end
end
