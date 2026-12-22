require_relative "../support/source_tree"

RSpec.describe Codegraph::Ruby::Types do
  subject { graph.out_edges("rb:Page#show", type: :calls).select { it[:to].end_with?("#price") }.map { [it[:to], it[:props][:confidence]] } }

  let(:graph) do
    build_graph(
      "config/application.rb" => "",
      "app/models/order.rb" => <<~RUBY,
        class Order < ActiveRecord::Base
          has_many :items
          has_one :item
          alias_method :lines, :items
          delegate :twin, to: :item
          delegate :make, to: "Item"
          delegate :build_item, to: :class
          delegate :held_twin, to: :@held
          def initialize = @held = Item.new
          def self.build_item = Item.new
          def self.newest = where(paid: true)
          def either(flag) = flag ? Item.new : Gift.new
          def early(flag)
            return Item.new if flag

            nil
          end
        end
      RUBY
      "app/models/item.rb" => <<~RUBY,
        class Item < ActiveRecord::Base
          def self.make = new
          def price = 1
          def twin = self
          def held_twin = self
        end
      RUBY
      "app/models/rare_item.rb" => "class RareItem < Item\n  def price = 2\nend\n",
      "app/models/gift.rb" => "class Gift\n  def price = 3\nend\n",
      "app/models/page.rb" => "class Page\n  SAMPLE = Item.new\n  def show(flag, thing) = #{expression}\nend\n"
    )
  end

  {
    "new" => "Item.new.price",
    "a finder" => "Item.find(1).price",
    "a chain of query methods" => "Item.where(a: 1).order(:b).first.price",
    "a loaded query" => "Item.where(a: 1).to_a.reverse.first.price",
    "an association" => "Order.new.items.first.price",
    "an aliased association" => "Order.new.lines.first.price",
    "a method that returns self" => "Item.new.twin.price",
    "an object's class" => "Item.new.class.new.price",
    "a class named in a string" => "'Item'.constantize.new.price",
    "a constant holding an object" => "SAMPLE.price",
    "a method delegated to an association" => "Order.new.twin.price",
    "a method delegated to a class by name" => "Order.new.make.price",
    "a method delegated to its own class" => "Order.new.build_item.price",
    "a method delegated to an instance variable" => "Order.new.held_twin.price",
    "a method that returns early" => "Order.new.early(1).price",
    "a memoized variable" => "(@any ||= Item.new).price",
    "a begin block" => "begin; Item.new; end.price",
    "an unless" => "(unless flag then Item.new end).price",
    "a case" => "(case flag when 1 then Item.new end).price",
    "a block over a query" => "Item.where(a: 1).each { |one| one.price }",
    "a block over a loaded query" => "Item.where(a: 1).to_a.each { |one| one.price }",
    "a symbol passed as a block" => "Item.where(a: 1).map(&:price)",
    "tap" => "Item.new.tap { |one| one.price }"
  }.each do |source, expression|
    context "with #{source}" do
      let(:expression) { expression }

      it "knows the receiver is an Item" do
        expect(subject.map(&:first)).to eq ["rb:Item#price"]
        expect(subject.map(&:last)).to all(eq(:exact).or(eq(:inferred)))
      end
    end
  end

  context "with a class method inherited from the parent" do
    let(:expression) { "RareItem.make.price" }

    it "returns the subclass it was called on" do
      expect(subject.map(&:first)).to eq ["rb:RareItem#price"]
    end
  end

  context "with a method that returns one of two classes" do
    let(:expression) { "Order.new.either(flag).price" }

    it "reaches both" do
      expect(subject.map(&:first)).to contain_exactly("rb:Item#price", "rb:Gift#price")
    end
  end

  context "with a parameter named after a model" do
    let(:expression) { "->(item) { item.price }" }

    it "guesses the model from the name, and says it's a guess" do
      expect(subject).to eq [["rb:Item#price", :heuristic]]
    end
  end

  context "with a parameter whose name says nothing" do
    let(:expression) { "thing.price" }

    it { is_expected.to be_empty }
  end
end
