require_relative "support/source_tree"

RSpec.describe "Choosing which files to index" do
  let(:graph) { build_graph(sources) }

  let(:sources) do
    {
      "config/application.rb" => "module Shop\nend\n",
      "app/models/order.rb" => "class Order\n  def pay = settle\n  def settle = nil\nend\n",
      "app/services/target/ship.rb" => "class Ship\nend\n",
      "db/data/1_backfill.rb" => "class Backfill\n  def up = Order.new.pay\nend\n",
      "script/oneoffs/fix.rb" => "Order.new.pay\n",
      "script/oneoffs/old/fix.rb" => "Order.new.settle\n",
      "tools/report.js" => "export function report() {}\n",
      "app/javascript/terms.js" => "export const terms = '#{'x' * 2000}';\n"
    }
  end

  def files = graph.files

  it "reads every folder of a Rails app" do
    expect(files).to include("db/data/1_backfill.rb", "script/oneoffs/fix.rb", "tools/report.js", "app/services/target/ship.rb", "app/javascript/terms.js")
  end

  context "with a .codegraphignore" do
    before { sources[".codegraphignore"] = "# one-offs\n/script/oneoffs/old/\n\ntools/*.js\napp/services\n" }

    it "leaves out what it lists" do
      expect(files).to include("script/oneoffs/fix.rb")
      expect(files).not_to include("script/oneoffs/old/fix.rb", "tools/report.js", "app/services/target/ship.rb")
    end

    it "rebuilds when the list changes" do
      Dir.mktmpdir do |root|
        write_sources(root, sources)
        indexer = Codegraph::Indexer.new(root:, log: nil)
        expect { write_sources(root, ".codegraphignore" => "script\n") }.to(change { indexer.fingerprint })
      end
    end
  end
end
