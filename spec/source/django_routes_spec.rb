require_relative "../support/source_tree"

RSpec.describe Codegraph::Source::Frameworks::DjangoRoutes do
  subject { graph.nodes.each_value.select { it[:kind] == :route }.to_h { [it[:name], targets(it[:id], :routes_to)] } }

  let(:graph) { build_graph("shop/views.py" => views, **sources) }
  let(:sources) { { "shop/urls.py" => "from rest_framework.routers import DefaultRouter\nfrom shop.views import Orders\nrouter = DefaultRouter()\nrouter.register('orders', Orders)\n" } }
  let(:views) do
    <<~PYTHON
      from rest_framework.viewsets import ViewSet
      from rest_framework.decorators import action
      def orders(request): pass
      class Orders(ViewSet):
          def list(self, request): pass
          @action(detail=True, methods=['post'])
          def pay(self, request, pk): pass
          @action(detail=False, url_path='late-ones')
          def late(self, request): pass
    PYTHON
  end

  context "with a REST router" do
    it "adds a route for each extra action" do
      expect(subject).to include("GET /orders" => ["py:shop.views.Orders#list"], "POST /orders/:pk/pay" => ["py:shop.views.Orders#pay"], "GET /orders/late-ones" => ["py:shop.views.Orders#late"])
    end
  end

  context "with a viewset that defines only some actions" do
    let(:views) { "from rest_framework.viewsets import ViewSet\nclass Orders(ViewSet):\n    def list(self, request): pass\n" }

    it "adds no route for the others" do
      expect(subject).to eq("GET /orders" => ["py:shop.views.Orders#list"])
    end
  end

  context "with a read-only model viewset" do
    let(:views) { "from rest_framework.viewsets import ReadOnlyModelViewSet\nclass Orders(ReadOnlyModelViewSet):\n    pass\n" }

    it "adds only the routes that read" do
      expect(subject).to eq("GET /orders" => ["py:shop.views.Orders"], "GET /orders/:pk" => ["py:shop.views.Orders"])
    end
  end

  context "with a viewset built from mixins" do
    let(:views) { "from rest_framework import mixins, viewsets\nclass Orders(mixins.CreateModelMixin, mixins.UpdateModelMixin, viewsets.GenericViewSet):\n    pass\n" }

    it "adds the routes each mixin answers" do
      expect(subject.keys).to contain_exactly("POST /orders", "PUT /orders/:pk", "PATCH /orders/:pk")
    end
  end

  context "with urls included by module" do
    let(:sources) do
      {
        "shop/urls.py" => "from django.urls import include, path\nfrom shop import api\nurlpatterns = [path('api/', include(api))]\n",
        "shop/api.py" => "from django.urls import path\nfrom shop import views\nurlpatterns = [path('orders/', views.orders)]\n"
      }
    end

    it { is_expected.to eq("ANY /api/orders" => ["py:shop.views.orders"]) }
  end

  context "with a project's own path function that names views by verb" do
    let(:sources) { { "shop/urls.py" => "from shop import views\nfrom shop.lib import rest_path\nurlpatterns = [rest_path('mine', GET=views.orders, POST=[views.orders, 1])]\n" } }

    it { is_expected.to include("GET /mine" => ["py:shop.views.orders"], "POST /mine" => ["py:shop.views.orders"]) }
  end
end
