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

  context "with a script in a template" do
    let(:sources) { super().merge("app/views/orders/refresh.js.erb" => "<%= 1 %>\n$.ajax({\n  url: Routes.order_path('<%= 1 %>')\n});\n") }

    it "links the template to the routes its script asks js-routes for" do
      expect(graph.out_edges("view:app/views/orders/refresh.js.erb", type: :uses_route).map { it.values_at(:to, :line) }).to eq [["route:GET /orders/:id(.:format)", 3]]
    end
  end

  context "with a layout picked by a method" do
    let(:sources) do
      super().merge(
        "app/views/layouts/plain.html.erb" => "<%= yield %>\n", "app/views/layouts/forgotten.html.erb" => "<%= yield %>\n",
        "app/controllers/orders_controller.rb" => "class OrdersController\n  def show = render(layout: pick)\n  def pick = \"plain\"\nend\n"
      )
    end

    it "doesn't call a layout unused when code spells its name" do
      definite, possible = Codegraph::Query.new(graph).unused(kind: "view").split("name-only:")

      expect(definite).to include("layouts/forgotten")
      expect(definite).not_to include("layouts/plain")
      expect(possible).to include("layouts/plain")
    end
  end

  context "with routes that share options" do
    let(:routes) { "Rails.application.routes.draw do\n  with_options only: :show do\n    resources :orders\n  end\nend\n" }

    it "draws the routes inside with_options" do
      expect(graph.nodes.keys.grep(/\Aroute:/)).to eq ["route:GET /orders/:id(.:format)"]
    end
  end

  context "with Devise routes inside a module scope" do
    let(:routes) { "Rails.application.routes.draw do\n  scope module: :auth do\n    devise_for :users\n  end\nend\n" }
    let(:sources) { super().merge("app/models/user.rb" => "class User < ApplicationRecord\n  devise :database_authenticatable, :recoverable\nend\n") }

    it "sends them to the controllers in that module" do
      controllers = graph.nodes.values.select { it[:kind] == :route }.map { it[:props][:controller] }.uniq

      expect(controllers).to contain_exactly("auth/sessions", "auth/passwords")
    end
  end

  context "with a scope that filters on a column" do
    let(:sources) { super().merge("app/models/user.rb" => "class User < ApplicationRecord\n  scope :reachable, -> { where(email: nil) }\nend\n") }

    it "counts the scope as reading the column" do
      expect(graph.in_edges("db:users.email", type: :reads_column).map { it.values_at(:file, :line) }).to eq [["app/models/user.rb", 2]]
    end
  end

  context "with columns that only appear as symbols" do
    let(:schema) { %(ActiveRecord::Schema[7.2].define(version: 1) do\n  create_table "users" do |t|\n    t.string "nickname"\n    t.string "retired"\n  end\nend\n) }
    let(:sources) do
      {
        "app/models/user.rb" => "class User < ActiveRecord::Base\n  self.ignored_columns += %i[retired]\nend\n",
        "app/controllers/users_controller.rb" => "class UsersController\n  def user_params = params.permit(:nickname)\nend\n"
      }
    end

    it "separates a column named elsewhere from one the model ignores" do
      definite, possible = Codegraph::Query.new(graph).unused(kind: "column").split("name-only:")

      expect(definite).to include("db:users.retired")
      expect(definite).not_to include("db:users.nickname")
      expect(possible).to include("db:users.nickname")
    end
  end

  it "reports unreferenced methods as unused" do
    unused = Codegraph::Query.new(graph).unused(path_prefix: "app/models")

    expect(unused).to include("rb:User#stale_helper")
    expect(unused).not_to include("rb:Order#owner_name")
  end

  describe "liveness through Rails conventions" do
    let(:sources) do
      super().merge(
        "app/models/shape.rb" => "class Shape\n  def self.all = descendants\nend\n",
        "app/models/circle.rb" => "class Circle < Shape\nend\n",
        "app/models/rule.rb" => "class Rule\n  PREFIX = 'Rules::'.freeze\n  def klass = \"\#{PREFIX}\#{name}\".constantize\nend\n",
        "app/models/rules/late.rb" => "module Rules\n  class Late\n    class Error < StandardError\n    end\n  end\nend\n",
        "app/models/orphan.rb" => "class Orphan\nend\n",
        "app/models/registry.rb" => <<~RUBY,
          class Registry
            include ActiveModel::Validations
            validates :kind, known_kind: true
            JUDGES = { "a" => { service: "Judges::Strict" } }.freeze
            def lookup(kind) = Lookups.const_get("\#{kind}Provider")
            def command(name) = Commands.const_get(name.capitalize)
          end
        RUBY
        "app/validators/known_kind_validator.rb" => "class KnownKindValidator < ActiveModel::EachValidator\nend\n",
        "app/models/judges/strict.rb" => "module Judges\n  class Strict\n  end\nend\n",
        "app/models/lookups/open_provider.rb" => "module Lookups\n  class OpenProvider\n  end\n  class Stale\n  end\nend\n",
        "app/models/commands/list.rb" => "module Commands\n  class List\n  end\nend\n",
        "app/controllers/orders_controller.rb" => <<~RUBY,
          class OrdersController < ApplicationController
            layout "plain"
            def show
              @order = Order.find(params[:id])
              @pack = "packs/orders/index_vue"
              render partial: "row"
            end
          end
        RUBY
        "app/javascript/packs/orders/index_vue.js" => "",
        "app/assets/javascripts/application.js" => "",
        "app/views/layouts/plain.html.erb" => "<%= javascript_include_tag 'application' %><%= yield %>",
        "app/views/layouts/stale.html.erb" => "<%= yield %>",
        "app/views/orders/_row.html.erb" => "<%= render 'badge' %><%= render(admin? ? 'orders/on' : 'orders/off') %><% part = 'orders/held' %><%= render partial: part %>",
        "app/views/orders/_on.html.erb" => "",
        "app/views/orders/_off.html.erb" => "",
        "app/views/orders/_held.html.erb" => "",
        "app/views/orders/_stale.html.erb" => "",
        "app/views/orders/index.html.erb" => "",
        "app/views/orders/show.js.erb" => "",
        "app/views/application/_badge.html.erb" => "badge"
      )
    end

    let(:routes) { "Rails.application.routes.draw do\n  resources :orders, only: %i[index show]\nend\n" }
    let(:query) { Codegraph::Query.new(graph) }

    it "links a route to its controller, so routed controllers aren't unused" do
      expect(query.unused(kind: "class")).not_to include("OrdersController")
    end

    it "keeps classes reached by descendants or a constantized prefix" do
      unused = query.unused(kind: "class")

      expect(unused).to include("rb:Orphan", "rb:Rules::Late::Error")
      expect(unused).not_to match(/rb:(Circle|Rules::Late) /)
    end

    it "keeps classes reached by a registry string, const_get or a validates key" do
      unused = query.unused(kind: "class")

      expect(unused).to include("rb:Lookups::Stale")
      expect(unused).not_to match(/rb:(Judges::Strict|Lookups::OpenProvider|Commands::List|KnownKindValidator) /)
    end

    it "resolves controller partials, and falls back to application/ for shared ones" do
      expect(edge?("rb:OrdersController#show", "view:app/views/orders/_row.html.erb", :renders)).to be(true)
      expect(edge?("view:app/views/orders/_row.html.erb", "view:app/views/application/_badge.html.erb", :renders)).to be(true)
    end

    it "links templates rendered through a ternary, a variable, a bare route, or in a second format" do
      unused = query.unused(kind: "view")

      expect(unused).to include("orders/_stale")
      expect(unused).not_to include("orders/_on", "orders/_off", "orders/_held", "orders/index", "orders/show")
    end

    it "links declared layouts" do
      unused = query.unused(kind: "view")

      expect(unused).to include("layouts/stale")
      expect(unused).not_to include("layouts/plain")
    end

    it "mounts sprockets tags and packs named by a string literal" do
      expect(edge?("view:app/views/layouts/plain.html.erb", "js:app/assets/javascripts/application.js", :mounts)).to be(true)
      expect(edge?("rb:OrdersController#show", "js:app/javascript/packs/orders/index_vue.js", :mounts)).to be(true)
    end
  end

  describe "dispatch through super" do
    let(:sources) do
      {
        "app/services/base_service.rb" => "class BaseService\n  def self.call(...) = new.call\n  def call = work\n  def work = raise\nend\n",
        "app/services/retries.rb" => <<~RUBY,
          module Retries
            extend ActiveSupport::Concern
            class_methods do
              def call(...)
                attempt { super(...) }
              end
            end

            def call
              super
            end
          end
        RUBY
        "app/services/submit.rb" => "class Submit < BaseService\n  include Retries\n  def work = 1\nend\n",
        "app/services/logged.rb" => "class Logged < BaseService\n  def self.call(...) = super\n  def work = 2\nend\n",
        "app/services/entry.rb" => "class Entry\n  def submit = Submit.call(1)\n  def log = Logged.call(1)\nend\n"
      }
    end

    it "reaches the subclass's method when a concern overrides the entry point" do
      expect(edge?("rb:Entry#submit", "rb:Submit#work", :dispatches)).to be(true)
      expect(edge?("rb:Entry#submit", "rb:Retries#call", :dispatches)).to be(true)
    end

    it "reaches the subclass's method when the class itself overrides the entry point" do
      expect(edge?("rb:Entry#log", "rb:Logged#work", :dispatches)).to be(true)
      expect(edge?("rb:Entry#log", "rb:Submit#work", :dispatches)).to be(false)
    end
  end

  describe "calls that need more than one type or a runtime class" do
    let(:sources) do
      {
        "app/models/quote_a.rb" => "class QuoteA\n  def price = 1\nend\n",
        "app/models/quote_b.rb" => "class QuoteB\n  def price = 2\nend\n",
        "app/models/quote_c.rb" => "class QuoteC\n  def price = 3\nend\n",
        "app/models/trip.rb" => <<~RUBY,
          class Trip
            attr_accessor :due_at
            delegate :price, to: :fallback, prefix: true

            def quote = quote_a || quote_b
            def quote_a = QuoteA.new
            def quote_b = QuoteB.new
            def fallback = QuoteC.new
            def total = quote.price
            def picked = (due_at ? QuoteA.new : QuoteC.new).price
            def schedule
              self.due_at ||= 1
            end
          end
        RUBY
        "app/models/current.rb" => "class Current < ActiveSupport::CurrentAttributes\n  def pdf? = true\nend\n",
        "app/models/exporter.rb" => <<~RUBY,
          class Exporter
            def initialize(trip) = @trip = trip
            def self.run(trip) = new(trip).name
            def name = self.class::BASENAME
            def pdf = Current.pdf?
          end
        RUBY
        "app/models/csv_exporter.rb" => "class CsvExporter < Exporter\n  CsvExporter::BASENAME = 'csv'\n  def initialize(trip) = super\nend\n",
        "app/models/runner.rb" => <<~RUBY,
          class Runner
            attr_reader :thing
            delegate :shelf_mark, to: :thing
            def go = CsvExporter.run(1)
            def fail_loudly
              raise Rejected, "no"
            end
          end
        RUBY
        "app/models/rejected.rb" => "class Rejected < StandardError\n  def initialize(message) = super\nend\n",
        "app/models/book.rb" => "class Book\n  def shelf_mark = 1\nend\n"
      }
    end

    def sources_of(id) = graph.in_edges(id).reject { it[:type] == :contains }.map { [it[:from], it[:type]] }

    it "binds a call to every type its receiver can have" do
      expect(sources_of("rb:QuoteA#price")).to include(["rb:Trip#total", :calls], ["rb:Trip#picked", :calls])
      expect(sources_of("rb:QuoteB#price")).to include(["rb:Trip#total", :calls])
      expect(sources_of("rb:QuoteC#price")).to include(["rb:Trip#picked", :calls])
    end

    it "treats `self.x ||= y` as a read and a write" do
      expect(sources_of("rb:Trip#due_at=")).to include(["rb:Trip#schedule", :calls])
      expect(sources_of("rb:Trip#due_at")).to include(["rb:Trip#schedule", :calls])
    end

    it "links a delegate to the method it goes through" do
      expect(sources_of("rb:Trip#fallback")).to include(["rb:Trip#fallback_price", :calls])
    end

    it "links constructors, including through an inherited factory method" do
      expect(sources_of("rb:Exporter#initialize")).to include(["rb:Exporter.run", :calls])
      expect(sources_of("rb:CsvExporter#initialize")).to include(["rb:Runner#go", :dispatches])
    end

    it "links a raised error's constructor" do
      expect(sources_of("rb:Rejected#initialize")).to include(["rb:Runner#fail_loudly", :calls])
    end

    it "keeps a delegate to an unknown type as a name-only site" do
      expect(graph.unresolved["shelf_mark"].map(&:first)).to include("rb:Runner#shelf_mark")
    end

    it "links constants read through self.class to subclass definitions" do
      expect(sources_of("rb:CsvExporter::BASENAME")).to include(["rb:Exporter#name", :references])
    end

    it "calls CurrentAttributes instance methods through the class" do
      expect(sources_of("rb:Current#pdf?")).to include(["rb:Exporter#pdf", :calls])
    end
  end

  describe "facts checked against a booted Rails app" do
    let(:schema) do
      <<~RUBY
        ActiveRecord::Schema[7.2].define(version: 1) do
          create_table "app_ledger_entries" do |t|
            t.string "memo"
          end
          create_table "trips" do |t|
            t.string "title"
          end
        end
      RUBY
    end
    let(:routes) do
      <<~RUBY
        Rails.application.routes.draw do
          post "notes", to: "first#create"
          post "notes", to: "second#create"
        end
      RUBY
    end
    let(:sources) do
      {
        "app/models/application_record.rb" => "class ApplicationRecord < ActiveRecord::Base\n  self.abstract_class = true\nend\n",
        "app/models/trip.rb" => <<~RUBY,
          class Trip < ApplicationRecord
            include Titled
            has_many :bookings
            has_many :travelers, through: :bookings, source: :client
            has_many :homes, through: :travelers
            def label = title
            UNKNOWN.call.each { |name| define_method(name) { label } }
          end
        RUBY
        "app/controllers/notes_controller.rb" => "class NotesController < ApplicationController\n  def create = nil\nend\n",
        "app/views/notes/create.js" => "window.location.reload();\n",
        "app/views/notes/unused.js" => "window.location.reload();\n",
        "app/models/titled.rb" => "module Titled\n  def title = super.upcase\nend\n",
        "app/models/booking.rb" => "class Booking < ApplicationRecord\n  belongs_to :client\nend\n",
        "app/models/client.rb" => "class Client < ApplicationRecord\n  has_many :homes\nend\n",
        "app/models/home.rb" => "class Home < ApplicationRecord\nend\n",
        "app/models/ledger.rb" => "module Ledger\n  def self.table_name_prefix\n    'app_ledger_'\n  end\nend\n",
        "app/models/ledger/entry.rb" => "module Ledger\n  class Entry < ApplicationRecord\n  end\nend\n",
        "app/helpers/mixins.rb" => "module Shared\nend\nmodule Extra\n  include Shared\nend\nmodule Late\nend\n",
        "app/services/base.rb" => "class Base\n  include Shared\nend\n",
        "app/services/child.rb" => <<~RUBY,
          class Child < Base
            include Extra, Late
            NAMES = %w[red blue].freeze
            class << self
              include Shared
              attr_reader :registry
              NAMES.each { |name| define_method("paint_\#{name}!") { name } }
            end
            Palette::TONES.each_key { |tone| define_method(tone) { tone } }
            class_attribute :limit

            protected
            attr_reader :secret
            def initialize = @secret = 1
            private attr_reader :hidden
          end
        RUBY
        "app/services/palette.rb" => "module Palette\n  TONES = { warm: 1, cold: 2 }.freeze\nend\n",
        "app/controllers/application_controller.rb" => "class ApplicationController < ActionController::Base\n  def locale = 1\nend\n",
        "app/controllers/sessions_controller.rb" => "class SessionsController < Devise::SessionsController\nend\n"
      }
    end

    def prop(id, key) = graph.node(id)&.dig(:props, key)

    it "types has_many through: associations by their source" do
      expect(prop("rb:Trip#travelers", :returns)).to include("Client")
      expect(prop("rb:Trip#homes", :returns)).to include("Home")
      expect(edge?("rb:Trip", "rb:Client", :association)).to be(true)
    end

    it "uses the namespace's table_name_prefix" do
      expect(prop("rb:Ledger::Entry", :table)).to eq "app_ledger_entries"
    end

    it "orders ancestors as Ruby does and keeps singleton includes out of them" do
      expect(prop("rb:Child", :ancestors)).to eq %w[Extra Late Base Shared]
    end

    it "gives Devise controllers the app's ApplicationController" do
      expect(prop("rb:SessionsController", :ancestors)).to include("ApplicationController")
    end

    it "tracks visibility of generated readers and constructors" do
      expect(prop("rb:Child#secret", :visibility)).to eq :protected
      expect(prop("rb:Child#hidden", :visibility)).to eq :private
      expect(prop("rb:Child#initialize", :visibility)).to eq :private
    end

    it "defines methods made by class << self readers, class_attribute and define_method loops" do
      expect(%w[rb:Child.registry rb:Child.limit? rb:Child.paint_red! rb:Child.paint_blue! rb:Child#warm rb:Child#cold].reject { graph.node?(it) }).to eq []
    end

    it "prefers an included module's method to the column it overrides" do
      expect(graph.in_edges("rb:Titled#title", type: :calls).pluck(:from)).to include("rb:Trip#label")
    end

    it "makes no method for a name it can't work out" do
      expect(graph.nodes.keys.grep(/__expr__/)).to eq []
      expect(graph.edges.flat_map { it.values_at(:from, :to) }.grep(/__expr__/)).to eq []
    end

    it "indexes templates that aren't ERB" do
      expect(edge?("rb:NotesController#create", "view:app/views/notes/create.js", :renders)).to be(true)
      expect(graph.node?("view:app/views/notes/unused.js")).to be(true)
    end

    it "describes a route declared twice by the declaration Rails serves" do
      expect(prop("route:POST /notes(.:format)", :controller)).to eq "first"
    end
  end
end
