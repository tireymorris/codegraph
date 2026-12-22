require "codegraph/query"
require_relative "support/source_tree"

RSpec.describe "Paths through a shared base class" do
  subject(:query) { Codegraph::Query.new(build_graph("app.rb" => <<~RUBY)) }
    class Base
      def run = work
      def work = raise
    end
    class Book < Base
      def work = 1
    end
    class Refund < Base
      def work = 2
    end
    class Page
      def book = Book.new.run
    end
  RUBY

  it "follows a base method to the subclass it was called on" do
    expect(query.path(from: "rb:Page#book", to: "rb:Book#work")).to end_with "-overridden_by-> rb:Book#work (app.rb:6)"
  end

  it "doesn't reach the base class's other subclasses" do
    expect(query.path(from: "rb:Page#book", to: "rb:Refund#work")).to start_with "No path"
  end

  it "doesn't go up from one subclass and down into another" do
    expect(query.path(from: "rb:Book", to: "rb:Refund#work")).to start_with "No path"
  end
end
