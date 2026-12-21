require "tmpdir"
require "codegraph/graph"
require "codegraph/ruby/extractor"
require "codegraph/ruby/linker"
require "codegraph/rails/schema"
require "codegraph/rails/routes"
require "codegraph/rails/views"
require "codegraph/query"

RSpec.describe Codegraph::Ruby::Linker do
  subject(:graph) do
    Dir.mktmpdir do |root|
      sources.merge("db/schema.rb" => schema, "config/routes.rb" => routes).each do |path, body|
        FileUtils.mkdir_p(File.join(root, File.dirname(path)))
        File.write(File.join(root, path), body)
      end
      views = Codegraph::Rails::Views.new(root:)
      facts = sources.keys.grep(/\.rb\z/).index_with { |path| Codegraph::Ruby::Extractor.extract(sources[path], file: path) }
      sources.keys.grep(/\.erb\z/).each { |path| facts[path] = Codegraph::Ruby::Extractor.extract(views.to_ruby(sources[path]), file: path, view: true) }
      facts[Codegraph::Rails::Views::CONTEXT_FILE] = Codegraph::Ruby::Extractor.extract(views.context_source([]), file: Codegraph::Rails::Views::CONTEXT_FILE)
      Codegraph::Graph.new.tap do |graph|
        Codegraph::Ruby::Linker.new(facts, graph:, schema: Codegraph::Rails::Schema.new(root:), routes: Codegraph::Rails::Routes.new(root:).routes, views:).link
      end
    end
  end

  let(:schema) do
    <<~RUBY
      ActiveRecord::Schema[7.2].define(version: 1) do
        create_table "orders" do |t|
          t.string "title"
          t.bigint "user_id"
        end
        create_table "users" do |t|
          t.string "email"
        end
      end
    RUBY
  end
  let(:routes) { "Rails.application.routes.draw do\n  resources :orders, only: :show\nend\n" }
  let(:sources) do
    {
      "app/models/application_record.rb" => "class ApplicationRecord < ActiveRecord::Base\n  self.abstract_class = true\nend\n",
      "app/models/user.rb" => <<~RUBY,
        class User < ApplicationRecord
          has_many :orders
          def display_name = email
          def stale_helper = nil
        end
      RUBY
      "app/models/tokenizable_record.rb" => "class TokenizableRecord < ApplicationRecord\n  self.abstract_class = true\nend\n",
      "app/models/order.rb" => <<~RUBY,
        class Order < TokenizableRecord
          include Archivable
          belongs_to :user
          scope :recent, -> { where(archived: false) }
          before_save :normalize_title
          delegate :display_name, to: :user

          def owner_name = user.display_name

          private

          def normalize_title = title
        end
      RUBY
      "app/models/concerns/archivable.rb" => <<~RUBY,
        module Archivable
          extend ActiveSupport::Concern

          included do
            has_many :notes, as: :notable
          end

          class_methods do
            def archived_count = 0
          end

          def noted = nil
        end
      RUBY
      "app/models/note.rb" => "class Note < ApplicationRecord\n  belongs_to :notable, polymorphic: true\n\n  def touch_parent = notable.noted\nend\n",
      "app/serializers/base_serializer.rb" => "class BaseSerializer\n  FIELDS = %i[title].freeze\n\n  def serialize = FIELDS.index_with { |field| send(field) }\nend\n",
      "app/serializers/order_serializer.rb" => "class OrderSerializer < BaseSerializer\n  def title = \"x\"\nend\n",
      "app/services/application_service.rb" => "class ApplicationService\n  def self.call(...) = new(...).call\n\n  def call = execute\nend\n",
      "app/services/orders/close_service.rb" => <<~RUBY,
        module Orders
          class CloseService < ApplicationService
            def initialize(order)
              @order = order
            end

            def execute
              Order.recent.first.owner_name
              Order.archived_count
              @order.user.display_name
            end
          end
        end
      RUBY
      "app/controllers/application_controller.rb" => "class ApplicationController < ActionController::Base\nend\n",
      "app/controllers/orders_controller.rb" => <<~RUBY,
        class OrdersController < ApplicationController
          def show
            @order = Order.find(params[:id])
            Orders::CloseService.call(@order)
            flash[:notice] = t(".closed")
          end
        end
      RUBY
      "app/views/orders/show.html.erb" => "<h1><%= @order.owner_name %></h1>\n<%= link_to 'x', order_path(@order) %>\n",
      "spec/models/order_spec.rb" => <<~RUBY,
        RSpec.describe Order do
          let(:order) { create(:order) }

          it { expect(order.owner_name).to be_present }
        end
      RUBY
      "spec/factories/orders.rb" => "FactoryBot.define do\n  factory :order do\n    user\n  end\n\n  factory :user do\n  end\nend\n"
    }
  end

  def edge?(from, to, type) = graph.out_edges(from, type:).any? { it[:to] == to }

  def call_confidence(from, to) = graph.out_edges(from, type: :calls).find { it[:to] == to }&.dig(:props, :confidence)

  it "links factory call sites and implicit factory associations" do
    expect(edge?("spec:spec/models/order_spec.rb", "factory:order", :uses_factory)).to be(true)
    expect(graph.in_edges("factory:user", type: :uses_factory)).not_to be_empty
  end

  it "resolves controller lazy translation keys to controller.action" do
    expect(edge?("rb:OrdersController#show", "i18n:orders.show.closed", :translates)).to be(true)
  end

  it "types a polymorphic belongs_to as the one owner declaring it with as:" do
    expect(call_confidence("rb:Note#touch_parent", "rb:Archivable#noted")).to eq(:inferred)
  end

  it "dispatches send over a constant symbol list to the subclass implementations" do
    expect(edge?("rb:BaseSerializer#serialize", "rb:OrderSerializer#title", :dispatches)).to be(true)
  end

  it "resolves calls through association return types" do
    expect(call_confidence("rb:Order#owner_name", "rb:User#display_name")).to eq(:inferred)
  end

  it "types relation chains from scopes and finders" do
    expect(edge?("rb:Orders::CloseService#execute", "rb:Order#owner_name", :calls)).to be(true)
  end

  it "finds concern class_methods on the including class" do
    expect(edge?("rb:Orders::CloseService#execute", "rb:Archivable.archived_count", :calls)).to be(true)
  end

  it "types instance variables from their assignments" do
    expect(edge?("rb:Orders::CloseService#execute", "rb:Order#user", :calls)).to be(true)
  end

  it "dispatches Service.call to the hook the subclass overrides" do
    expect(edge?("rb:OrdersController#show", "rb:Orders::CloseService#execute", :dispatches)).to be(true)
  end

  it "links callbacks to their methods" do
    expect(edge?("rb:Order", "rb:Order#normalize_title", :callback)).to be(true)
  end

  it "links delegated methods to their target" do
    expect(edge?("rb:Order#display_name", "rb:User#display_name", :delegates_to)).to be(true)
  end

  it "generates column readers backed by the schema" do
    expect(edge?("rb:Order#title", "db:orders.title", :maps_to_column)).to be(true)
  end

  it "routes to the controller action and its implicit template" do
    expect(edge?("route:GET /orders/:id(.:format)", "rb:OrdersController#show", :routes_to)).to be(true)
    expect(edge?("rb:OrdersController#show", "view:app/views/orders/show.html.erb", :renders)).to be(true)
  end

  it "types view ivars from the controller and resolves path helpers" do
    view = "view:app/views/orders/show.html.erb"
    expect(edge?(view, "rb:Order#owner_name", :calls)).to be(true)
    expect(edge?(view, "route:GET /orders/:id(.:format)", :uses_route)).to be(true)
  end

  it "types spec lets through factories" do
    expect(call_confidence("spec:spec/models/order_spec.rb", "rb:Order#owner_name")).to eq(:inferred)
  end

  it "reports unreferenced methods as unused" do
    unused = Codegraph::Query.new(graph).unused(path_prefix: "app/models")

    expect(unused).to include("rb:User#stale_helper")
    expect(unused).not_to include("rb:Order#owner_name")
  end
end
