require_relative "../support/source_tree"

RSpec.describe "Ruby files a Rails app never loads" do
  let(:graph) do
    build_graph(
      "config/application.rb" => "module Shop\nend\n",
      "app/models/order.rb" => "class Order\n  def pay = settle\n  def settle = nil\n  def audit = nil\nend\n",
      "app/models/gift.rb" => "class Gift\n  def pay = nil\nend\n",
      "app/services/charge.rb" => "class Charge\n  def initialize(thing) = @thing = thing\n  def run = @thing.pay\nend\n",
      "app/services/checkout.rb" => "class Checkout\n  def run = Charge.new(Order.new).run\n  def other(x) = x.audit\nend\n",
      "spec/models/order_spec.rb" => "RSpec.describe Order do\n  it { create(:order) }\nend\n",
      "script/fix.rb" => "class Order\n  def settle = nil\n  def patch = pay\nend\ndef create(name) = Order.new.pay\ndef audit = nil\ncreate(1)\nOrder.new.patch\nCharge.new(Gift.new)\n",
      "script/other.rb" => "def create(name) = nil\ncreate(2)\n"
    )
  end

  it "keeps a script's own methods to that script" do
    expect(targets("spec:spec/models/order_spec.rb", :calls)).not_to include(a_string_matching(/#create\z/))
    expect(targets("file:script/fix.rb", :calls)).to include("rb:Object@script/fix.rb#create")
    expect(targets("file:script/other.rb", :calls)).to eq ["rb:Object@script/other.rb#create"]
  end

  it "keeps a script's patches out of the app's classes" do
    expect(targets("rb:Order#pay", :calls)).to eq ["rb:Order#settle"]
    expect(graph.node("rb:Order#settle")[:locations].pluck(:file)).to eq ["app/models/order.rb"]
    expect(targets("rb:Order@script/fix.rb#patch", :calls)).to eq ["rb:Order#pay"]
  end

  it "links what a script uses" do
    expect(sources_of("rb:Order#pay", :calls)).to include("rb:Object@script/fix.rb#create")
  end

  it "doesn't let a script decide what the app's names and arguments mean" do
    expect(targets("rb:Charge#run", :calls)).to eq ["rb:Order#pay"]
    expect(targets("rb:Checkout#other", :calls)).to eq ["rb:Order#audit"]
  end
end
