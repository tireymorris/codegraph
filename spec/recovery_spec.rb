require_relative "support/source_tree"

RSpec.describe "Recovering from a damaged cache" do
  let(:root) { Dir.mktmpdir }

  after { FileUtils.rm_rf(root) }

  before do
    write_sources(root, "config/application.rb" => "", "app/models/order.rb" => "class Order\nend\n", "app/javascript/a.js" => "export function pay() {}\n", "shop.py" => "def pay(): pass\n")
    indexer.build
    Dir.glob(File.join(root, "tmp/codegraph/**/*.bin")).each { File.binwrite(it, "not a cache") }
  end

  def indexer = Codegraph::Indexer.new(root:, log: nil)

  it "builds the graph again" do
    expect(indexer.load_or_build.nodes.keys).to include("rb:Order", "js:app/javascript/a.js#pay", "py:shop.pay")
  end
end
