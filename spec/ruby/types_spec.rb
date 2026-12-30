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
          attr_reader :held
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
    "an attribute reader" => "Order.new.held.price",
    "a method that returns early" => "Order.new.early(1).price",
    "a memoized variable" => "(@any ||= Item.new).price",
    "a begin block" => "begin; Item.new; end.price",
    "an unless" => "(unless flag then Item.new end).price",
    "a case" => "(case flag when 1 then Item.new end).price",
    "a block over a query" => "Item.where(a: 1).each { |one| one.price }",
    "a block over a loaded query" => "Item.where(a: 1).to_a.each { |one| one.price }",
    "a symbol passed as a block" => "Item.where(a: 1).map(&:price)",
    "the value of a locked block" => "Gift.new.with_lock { Item.new }.price",
    "the value of a block given to then" => "Gift.new.then { |gift| Item.new }.price",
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

  context "when a record hands itself to a service" do
    let(:graph) do
      build_graph(
        "config/application.rb" => "",
        "db/schema.rb" => <<~RUBY,
          ActiveRecord::Schema[7.2].define(version: 1) do
            create_table("bookings") { |t| t.string "name" }
            create_table("cabins") { |t| t.string "status"; t.bigint "booking_id" }
          end
        RUBY
        "app/models/booking.rb" => <<~RUBY,
          class Booking < ActiveRecord::Base
            has_many :cabins
            def cancel! = CancelService.call(self)
          end
        RUBY
        "app/models/cabin.rb" => "class Cabin < ActiveRecord::Base\n  belongs_to :booking\nend\n",
        "app/services/base_service.rb" => <<~RUBY,
          class BaseService
            def self.call(...) = new(...).call
            def call = perform
          end
        RUBY
        "app/services/cancel_service.rb" => <<~RUBY
          class CancelService < BaseService
            attr_reader :subject
            def initialize(subject)
              @subject = subject
            end
            def perform = subject.cabins.first.update!(status: "cancelled")
          end
        RUBY
      )
    end

    it "links the service to the columns it writes" do
      expect(sources_of("db:cabins.status", :writes_column)).to eq ["rb:CancelService#perform"]
    end
  end

  context "when a service takes its record by keyword" do
    let(:graph) do
      build_graph(
        "app/models/item.rb" => "class Item\n  def price = 1\nend\n",
        "app/models/gift.rb" => "class Gift\n  def price = 1\nend\n",
        "app/services/service.rb" => "class Service\n  def self.call(...) = new(...).call\nend\n",
        "app/services/page.rb" => "class Page < Service\n  def initialize(thing:, note: nil) = @thing = thing\n  def show = @thing.price\nend\n",
        "app/services/caller.rb" => "class Caller\n  def run\n    thing = Item.new\n    Page.call(thing:, note: 1)\n  end\nend\n"
      )
    end

    it { is_expected.to eq [["rb:Item#price", :inferred]] }
  end

  context "when a private method is handed its record" do
    let(:graph) do
      build_graph(
        "app/models/item.rb" => "class Item\n  def price = 1\nend\n",
        "app/models/gift.rb" => "class Gift\n  def price = 1\nend\n",
        "app/services/page.rb" => "class Page\n  def run = show(Item.new, extra: 1)\n  private\n  def show(thing, extra:) = thing.price\nend\n"
      )
    end

    it { is_expected.to eq [["rb:Item#price", :inferred]] }
  end

  context "when a caller's guess disagrees with the parameter's own name" do
    let(:graph) do
      build_graph(
        "app/models/item.rb" => "class Item\n  def price = 1\nend\n",
        "app/models/gift.rb" => "class Gift\n  def price = 1\nend\n",
        "app/services/page.rb" => "class Page\n  def run(gift) = show(gift)\n  private\n  def show(item) = item.price\nend\n"
      )
    end

    it { is_expected.to eq [["rb:Item#price", :heuristic]] }
  end

  context "when a name is only ever an association to one class" do
    let(:graph) do
      build_graph(
        "config/application.rb" => "",
        "app/models/item.rb" => "class Item < ActiveRecord::Base\n  def price = 1\nend\n",
        "app/models/gift.rb" => "class Gift < ActiveRecord::Base\n  def price = 1\nend\n",
        "app/models/order.rb" => "class Order < ActiveRecord::Base\n  belongs_to :prize, class_name: 'Item'\nend\n",
        "app/models/page.rb" => "class Page\n  def show(prize) = #{expression}\nend\n"
      )
    end

    let(:expression) { "prize.price" }

    it { is_expected.to eq [["rb:Item#price", :heuristic]] }

    context "with that name called on another class" do
      let(:expression) { "Gift.new.prize.price" }

      it { is_expected.to be_empty }
    end
  end

  context "when callers hand a constructor different types" do
    let(:graph) do
      build_graph(
        "config/application.rb" => "",
        "app/models/item.rb" => "class Item\n  def price = 1\nend\n",
        "app/models/gift.rb" => "class Gift\n  def price = 2\nend\n",
        "app/models/till.rb" => "class Till\n  def one = Page.new(Item.new)\n  def two = Page.new(Gift.new)\nend\n",
        "app/models/page.rb" => "class Page\n  attr_reader :thing\n  def initialize(thing) = @thing = thing\n  def show = thing.price\nend\n"
      )
    end

    it { is_expected.to be_empty }
  end

  context "when a value is handed down through hundreds of constructors" do
    let(:graph) do
      steps = (1..600).to_h do |step|
        ["app/models/step#{step}.rb", "class Step#{step}\n  attr_reader :thing\n  def initialize(thing) = @thing = thing\n  def onward = Step#{step - 1}.new(thing)\nend\n"]
      end
      build_graph(
        "config/application.rb" => "",
        "app/models/step0.rb" => "class Step0\n  attr_reader :thing\n  def initialize(thing) = @thing = thing\n  def show = thing.price\nend\n",
        **steps
      )
    end

    it "stops following it" do
      expect(graph.out_edges("rb:Step0#show", type: :calls).pluck(:to)).to eq ["rb:Step0#thing"]
    end
  end

  context "when a class delegates to another of its own kind" do
    let(:graph) do
      build_graph(
        "config/application.rb" => "",
        "app/models/branch.rb" => "class Branch\n  delegate :root, to: :parent\n  def parent = Branch.new\nend\n",
        "app/models/page.rb" => "class Page\n  def show = Branch.new.root.price\nend\n"
      )
    end

    it "leaves what the method returns unknown" do
      expect(graph.out_edges("rb:Page#show", type: :calls).pluck(:to)).to include("rb:Branch#root")
    end
  end

  context "when a method was first reached at the end of a long chain" do
    let(:graph) do
      links = (1..8).map { "  def link#{it} = link#{it + 1}\n" }.join
      build_graph(
        "config/application.rb" => "",
        "app/models/chain.rb" => "class Chain\n  def start = link1.price\n#{links}  def link9 = Item.new\nend\n",
        "app/models/item.rb" => "class Item\n  def price = 1\nend\n",
        "app/models/page.rb" => "class Page\n  def show = Chain.new.link5.price\nend\n"
      )
    end

    it "still knows what it returns" do
      expect(subject).to eq [["rb:Item#price", :inferred]]
    end
  end

  context "when a method picks one of many classes to build" do
    let(:graph) do
      names = ("A".."J").map { "Kind#{it}" }
      build_graph(
        "config/application.rb" => "",
        "app/models/picker.rb" => "class Picker\n  def build(key) = pick(key).new\n  def pick(key)\n    case key\n#{names.map { "    when '#{it}' then #{it}\n" }.join}    end\n  end\nend\n",
        **names.to_h { ["app/models/#{it.underscore}.rb", "class #{it}\nend\n"] }
      )
    end

    it "links every one of them" do
      expect(targets("rb:Picker#build", :instantiates)).to match_array(("A".."J").map { "rb:Kind#{it}" })
    end
  end
end
