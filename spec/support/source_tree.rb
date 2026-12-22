require "tmpdir"
require "codegraph/indexer"
require "codegraph/query"

# Writes a few inline files, and builds their graph.
module SourceTree
  def write_sources(root, sources)
    sources.each do |path, body|
      FileUtils.mkdir_p(File.join(root, File.dirname(path)))
      File.write(File.join(root, path), body)
    end
  end

  def build_graph(sources)
    Dir.mktmpdir do |root|
      write_sources(root, sources)
      Codegraph::Indexer.new(root:, log: nil).build
    end
  end

  def targets(from, *types) = graph.out_edges(from, type: types).pluck(:to)

  def sources_of(to, *types) = graph.in_edges(to, type: types).pluck(:from)
end

RSpec.configure { it.include SourceTree }
