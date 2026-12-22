require_relative "../support/source_tree"

RSpec.describe Codegraph::Ruby::Extractor do
  let(:graph) { build_graph("shop.rb" => source) }

  describe "classes made by a call" do
    let(:source) do
      <<~RUBY
        class Base
        end
        Refused = Class.new(Base) do
          def reason = 1
        end
        Point = Struct.new(:x, :y) do
          def sum = x + y
        end
        Money = Data.define(:cents)
      RUBY
    end

    it "gives them a parent, members and methods" do
      expect(targets("rb:Refused", :inherits)).to eq ["rb:Base"]
      expect(targets("rb:Refused", :contains)).to eq ["rb:Refused#reason"]
      expect(targets("rb:Point#sum", :calls)).to include("rb:Point#x", "rb:Point#y")
      expect(graph.node("rb:Money#cents")).to be_present
    end
  end

  describe "visibility" do
    subject { %w[a b c d e f].index_with { graph.node("rb:Shop#{it == 'e' ? '.' : '#'}#{it}")[:props][:visibility] } }

    let(:source) do
      <<~RUBY
        class Shop
          def a = 1
          private def b = 2
          def c = 3
          protected :c
          private attr_reader :d
          def self.e = 5
          private_class_method :e

          private

          def f = 6
        end
      RUBY
    end

    it { is_expected.to eq("a" => :public, "b" => :private, "c" => :protected, "d" => :private, "e" => :private, "f" => :private) }
  end

  describe "methods reached by name" do
    subject { targets("rb:Shop#run", :calls).grep(/rb:Shop/) }

    let(:source) { "class Shop\n  STEPS = %i[pay ship].freeze\n  def pay = 1\n  def ship = 2\n  def lost = 3\n  def run = #{expression}\nend\n" }

    {
      "send" => ["send(:pay)", %w[rb:Shop#pay]],
      "try" => ["Shop.new.try(:pay)", %w[rb:Shop#pay]],
      "method" => ["[1].each(&method(:pay))", %w[rb:Shop#pay]],
      "send inside a loop over symbols" => ["%i[pay ship].each { |step| public_send(step) }", %w[rb:Shop#pay rb:Shop#ship]],
      "send inside a loop over a constant" => ["STEPS.each { |step| public_send(step) }", %w[rb:Shop#pay rb:Shop#ship]]
    }.each do |way, (expression, reached)|
      context "with #{way}" do
        let(:expression) { expression }

        it { is_expected.to match_array reached }
      end
    end
  end

  describe "aliases" do
    let(:source) { "class Shop\n  def pay = 1\n  alias settle pay\n  class << self\n    def open = 2\n    alias_method :start, :open\n  end\nend\n" }

    it "links each to the method it renames" do
      expect(targets("rb:Shop#settle", :alias_of)).to eq ["rb:Shop#pay"]
      expect(targets("rb:Shop.start", :alias_of)).to eq ["rb:Shop.open"]
    end
  end

  describe "modules extended by name in the singleton class" do
    let(:source) { "module Loud\n  def shout = 1\nend\nclass Shop\n  class << self\n    include Loud\n  end\n  def run = Shop.shout\nend\n" }

    it "finds their methods on the class" do
      expect(targets("rb:Shop#run", :calls)).to eq ["rb:Loud#shout"]
    end
  end

  describe "a variable assigned with others" do
    let(:source) { "class Item\n  def price = 1\nend\nclass Gift\n  def price = 2\nend\nclass Shop\n  def run\n    one = Item.new\n    one, two = load\n    one.price\n  end\nend\n" }

    it "forgets the class it had" do
      expect(targets("rb:Shop#run", :calls)).not_to include("rb:Item#price")
    end
  end

  describe "code in a schedule's runner string" do
    let(:graph) { build_graph("config/application.rb" => "", "config/schedule.rb" => "every 1.day do\n  runner \"Shop.sync\"\n  runner \"Shop.tidy(\#{1})\"\nend\n", "app/models/shop.rb" => "class Shop\n  def self.sync = 1\n  def self.tidy(days) = days\nend\n") }

    it "calls what the string calls, on the string's line" do
      expect(graph.in_edges("rb:Shop.sync", type: :calls).pluck(:file, :line)).to eq [["config/schedule.rb", 2]]
      expect(graph.in_edges("rb:Shop.tidy", type: :calls).pluck(:file, :line)).to eq [["config/schedule.rb", 3]]
    end
  end
end
