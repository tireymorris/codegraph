require_relative "support/source_tree"

RSpec.describe Codegraph::CrossStack do
  subject { graph.edges.select { it[:type] == :resolves_to }.map { it.values_at(:from, :to) } }

  let(:graph) { build_graph("config/application.rb" => "", "config/routes.rb" => "Rails.application.routes.draw do\n#{routes}\nend\n", "app/javascript/api.js" => script) }
  let(:routes) { "resources :orders, only: %i[index show update]" }
  let(:script) { "export const load = () => fetch('/orders');\n" }

  it { is_expected.to eq [["url:GET /orders", "route:GET /orders(.:format)"]] }

  context "with a value in the path" do
    let(:script) { "export const load = (id) => fetch(`/orders/${id}?full=1`);\n" }

    it { is_expected.to eq [["url:GET /orders/:param", "route:GET /orders/:id(.:format)"]] }
  end

  context "with both a literal and a dynamic route that fit" do
    let(:routes) { "get '/orders/:id', to: 'orders#show'\nget '/orders/recent', to: 'orders#recent'" }
    let(:script) { "export const load = () => fetch('/orders/recent');\n" }

    it { is_expected.to eq [["url:GET /orders/recent", "route:GET /orders/recent(.:format)"]] }
  end

  context "with a route that answers several verbs" do
    let(:routes) { "match '/orders', to: 'orders#sync', via: %i[put post]" }
    let(:script) { "export const sync = () => fetch('/orders', { method: 'POST' });\n" }

    it { is_expected.to eq [["url:POST /orders", "route:PUT|POST /orders(.:format)"]] }
  end

  {
    "a verb no route answers" => "fetch('/orders', { method: 'DELETE' })",
    "a longer path than any route" => "fetch('/orders/1/items')",
    "a path that differs from every route" => "fetch('/items')",
    "the root path" => "fetch('/')"
  }.each do |request, call|
    context "with #{request}" do
      let(:script) { "export const load = () => #{call};\n" }

      it { is_expected.to be_empty }
    end
  end

  context "with a js-routes helper" do
    let(:script) { "export const load = () => fetch(Routes.order_path(1));\n" }

    it { is_expected.to eq [["route_helper:order", "route:GET /orders/:id(.:format)"]] }
  end
end
