require_relative "../support/source_tree"

RSpec.describe Codegraph::Rails::Schema do
  let(:graph) { build_graph("config/application.rb" => "", "db/schema.rb" => "ActiveRecord::Schema.define do\n  create_table \"sales\" do |t|\n    t.string \"code\"\n    t.timestamps\n  end\nend\n") }

  it "gives a table with timestamps both of their columns" do
    expect(targets("db:sales", :contains)).to eq %w[db:sales.id db:sales.code db:sales.created_at db:sales.updated_at]
  end
end
