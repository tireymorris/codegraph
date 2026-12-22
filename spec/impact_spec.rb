require "codegraph/query"
require_relative "support/source_tree"

RSpec.describe "Impact through a shared base class" do
  let(:base) do
    <<~RUBY
      class Base
        def self.call(...) = new(...).call
        def call = perform
        def perform = raise
      end
    RUBY
  end
  let(:services) do
    <<~RUBY
      class Book < Base
        def perform = 1
      end
      class BookLater < Book
      end
      class Refund < Base
        def perform = 2
      end
    RUBY
  end

  def impact(files, target) = Codegraph::Query.new(build_graph(files)).impact(target:)

  it "leaves out callers of the base class's other subclasses" do
    result = impact({ "base.rb" => base, "services.rb" => services, "pages.rb" => <<~RUBY }, "rb:Book#perform")
      class Checkout
        def book = Book.new.call
        def later = BookLater.call
        def refund = Refund.new.call
        def refund_now = Refund.call
      end
    RUBY

    expect(result).to include("rb:Checkout#book", "rb:Checkout#later")
    expect(result).not_to include("rb:Checkout#refund")
  end

  it "keeps every caller of a base method that creates the subclass itself" do
    result = impact({ "services.rb" => <<~RUBY }, "rb:Book#perform")
      class Base
        def start = Book.new.perform
      end
      class Book < Base
        def perform = 1
      end
      class Refund < Base
      end
      class Page
        def refund = Refund.new.start
      end
    RUBY

    expect(result).to include("rb:Page#refund")
  end

  it "keeps callers of a shared method reached from two subclasses" do
    files = { "base.rb" => base, "services.rb" => services, "pages.rb" => <<~RUBY }
      class Refund
        def perform = Book.new.perform
      end
      class Page
        def refund = Refund.new.call
      end
    RUBY

    expect(impact(files, "rb:Book#perform")).to include("rb:Page#refund")
  end

  it "keeps a view that calls a controller's helper method" do
    files = {
      "config/application.rb" => "",
      "app/controllers/orders_controller.rb" => <<~RUBY,
        class OrdersController < ActionController::Base
          helper_method :total
          def index = nil
          def total = add_tax
          def add_tax = 1
        end
      RUBY
      "app/views/orders/index.html.erb" => "<%= total %>\n"
    }

    expect(impact(files, "rb:OrdersController#add_tax")).to include("view:app/views/orders/index.html.erb")
  end
end
