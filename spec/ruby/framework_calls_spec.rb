require_relative "../support/source_tree"

RSpec.describe "Calls a framework makes or defines" do
  def uses(graph, id) = graph.in_edges(id).reject { it[:type] == :contains }.pluck(:file).uniq

  it "doesn't take RSpec's words for the app's only method of that name" do
    graph = build_graph(
      "app/models/user.rb" => "class User\n  def self.it = 1\n  def self.once = 2\nend\nmodule Waiting\n  def wait_for_page = 3\nend\n",
      "spec/user_spec.rb" => "RSpec.describe 'x' do\n  it 'works' do\n    wait_for_page\n    expect(thing).to receive(:x).once\n  end\nend\n"
    )
    expect(uses(graph, "rb:User.it")).to be_empty
    expect(uses(graph, "rb:User.once")).to be_empty
    expect(uses(graph, "rb:Waiting#wait_for_page")).to eq ["spec/user_spec.rb"]
  end

  it "follows a method named to a class-level macro" do
    graph = build_graph("a.rb" => "class Profile\n  friendly_id :name_and_number, use: [:slugged]\n  def name_and_number = 1\n  private :hidden\n  def hidden = 2\nend\n")
    expect(uses(graph, "rb:Profile#name_and_number")).to eq ["a.rb"]
    expect(uses(graph, "rb:Profile#hidden")).to be_empty
  end

  it "links a callback once" do
    graph = build_graph("config/application.rb" => "", "app/models/order.rb" => "class Order < ActiveRecord::Base\n  before_save :total\n  def total = 1\nend\n")
    expect(graph.in_edges("rb:Order#total").pluck(:type)).to contain_exactly(:contains, :callback)
  end

  it "sends events to the methods of a Wisper listener" do
    graph = build_graph(
      "listeners.rb" => "class Fraud\n  def self.paid = 1\n  def self.other = 2\nend\nclass Audit\n  def saved = 3\nend\n",
      "setup.rb" => "Wisper.subscribe(Fraud, async: true, on: [:paid])\nWisper.subscribe(Audit.new)\n"
    )
    expect(uses(graph, "rb:Fraud.paid")).to eq ["setup.rb"]
    expect(uses(graph, "rb:Fraud.other")).to be_empty
    expect(uses(graph, "rb:Audit#saved")).to eq ["setup.rb"]
  end

  it "sends only the names in the constant being looped over" do
    graph = build_graph(
      "brand.rb" => "module Brand\n  FIELDS = %w[color].freeze\nend\n",
      "a.rb" => "class Style\n  def color = 1\n  def id = 2\nend\nclass Kit\n  SKIPPED = %w[id].freeze\n  def build\n    style = Style.new\n    Brand::FIELDS.index_with { |field| style.public_send(field) }\n  end\nend\n"
    )
    expect(uses(graph, "rb:Style#color")).to eq ["a.rb"]
    expect(uses(graph, "rb:Style#id")).to be_empty
  end

  it "reads a loop over a constant of an unknown class" do
    graph = build_graph("a.rb" => "class Style\n  def color = 1\nend\nclass Kit\n  def build(kind)\n    style = Style.new\n    kind::FIELDS.each { |field| style.public_send(field) }\n  end\nend\n")
    expect(uses(graph, "rb:Style#color")).to be_empty
  end
end
