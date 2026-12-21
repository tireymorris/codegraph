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
        create_table "trips" do |t|
          t.string "title"
          t.bigint "user_id"
        end
        create_table "users" do |t|
          t.string "email"
        end
      end
    RUBY
  end
  let(:routes) { "Rails.application.routes.draw do\n  resources :trips, only: :show\nend\n" }
  let(:sources) do
    {
      "app/models/application_record.rb" => "class ApplicationRecord < ActiveRecord::Base\n  self.abstract_class = true\nend\n",
      "app/models/user.rb" => <<~RUBY,
        class User < ApplicationRecord
          has_many :trips
          def display_name = email
          def stale_helper = nil
        end
      RUBY
      "app/models/tokenizable_record.rb" => "class TokenizableRecord < ApplicationRecord\n  self.abstract_class = true\nend\n",
      "app/models/trip.rb" => <<~RUBY,
        class Trip < TokenizableRecord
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

          class_methods do
            def archived_count = 0
          end
        end
      RUBY
      "app/services/abstract_service.rb" => "class AbstractService\n  def self.call(...) = new(...).call\n\n  def call = perform_service\nend\n",
      "app/services/trips/close_service.rb" => <<~RUBY,
        module Trips
          class CloseService < AbstractService
            def initialize(trip)
              @trip = trip
            end

            def perform_service
              Trip.recent.first.owner_name
              Trip.archived_count
              @trip.user.display_name
            end
          end
        end
      RUBY
      "app/controllers/application_controller.rb" => "class ApplicationController < ActionController::Base\nend\n",
      "app/controllers/trips_controller.rb" => <<~RUBY,
        class TripsController < ApplicationController
          def show
            @trip = Trip.find(params[:id])
            Trips::CloseService.call(@trip)
          end
        end
      RUBY
      "app/views/trips/show.html.erb" => "<h1><%= @trip.owner_name %></h1>\n<%= link_to 'x', trip_path(@trip) %>\n",
      "spec/models/trip_spec.rb" => <<~RUBY,
        RSpec.describe Trip do
          let(:trip) { create(:trip) }

          it { expect(trip.owner_name).to be_present }
        end
      RUBY
      "spec/factories/trips.rb" => "FactoryBot.define do\n  factory :trip do\n  end\nend\n"
    }
  end

  def edge?(from, to, type) = graph.out_edges(from, type:).any? { it[:to] == to }

  def call_confidence(from, to) = graph.out_edges(from, type: :calls).find { it[:to] == to }&.dig(:props, :confidence)

  it "resolves calls through association return types" do
    expect(call_confidence("rb:Trip#owner_name", "rb:User#display_name")).to eq(:inferred)
  end

  it "types relation chains from scopes and finders" do
    expect(edge?("rb:Trips::CloseService#perform_service", "rb:Trip#owner_name", :calls)).to be(true)
  end

  it "finds concern class_methods on the including class" do
    expect(edge?("rb:Trips::CloseService#perform_service", "rb:Archivable.archived_count", :calls)).to be(true)
  end

  it "types instance variables from their assignments" do
    expect(edge?("rb:Trips::CloseService#perform_service", "rb:Trip#user", :calls)).to be(true)
  end

  it "dispatches Service.call to the subclass perform_service" do
    expect(edge?("rb:TripsController#show", "rb:Trips::CloseService#perform_service", :dispatches)).to be(true)
  end

  it "links callbacks to their methods" do
    expect(edge?("rb:Trip", "rb:Trip#normalize_title", :callback)).to be(true)
  end

  it "links delegated methods to their target" do
    expect(edge?("rb:Trip#display_name", "rb:User#display_name", :delegates_to)).to be(true)
  end

  it "generates column readers backed by the schema" do
    expect(edge?("rb:Trip#title", "db:trips.title", :maps_to_column)).to be(true)
  end

  it "routes to the controller action and its implicit template" do
    expect(edge?("route:GET /trips/:id(.:format)", "rb:TripsController#show", :routes_to)).to be(true)
    expect(edge?("rb:TripsController#show", "view:app/views/trips/show.html.erb", :renders)).to be(true)
  end

  it "types view ivars from the controller and resolves path helpers" do
    view = "view:app/views/trips/show.html.erb"
    expect(edge?(view, "rb:Trip#owner_name", :calls)).to be(true)
    expect(edge?(view, "route:GET /trips/:id(.:format)", :uses_route)).to be(true)
  end

  it "types spec lets through factories" do
    expect(call_confidence("spec:spec/models/trip_spec.rb", "rb:Trip#owner_name")).to eq(:inferred)
  end

  it "reports unreferenced methods as unused" do
    unused = Codegraph::Query.new(graph).unused(path_prefix: "app/models")

    expect(unused).to include("rb:User#stale_helper")
    expect(unused).not_to include("rb:Trip#owner_name")
  end
end
