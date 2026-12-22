require "tmpdir"
require "codegraph/indexer"
require "codegraph/query"

# Builds the graph of a few inline files.
module SourceTree
  def build_graph(sources)
    Dir.mktmpdir do |root|
      sources.each do |path, body|
        FileUtils.mkdir_p(File.join(root, File.dirname(path)))
        File.write(File.join(root, path), body)
      end
      Codegraph::Indexer.new(root:, log: nil).build
    end
  end

  def targets(from, *types) = graph.out_edges(from, type: types).pluck(:to)

  def sources_of(to, *types) = graph.in_edges(to, type: types).pluck(:from)
end

RSpec.configure { it.include SourceTree }
