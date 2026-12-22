# frozen_string_literal: true

require "fileutils"
require "zlib"
require_relative "../lib/codegraph/indexer"
require_relative "compiler_answers"
require_relative "route_check"
require_relative "tool_check"

module Codegraph
  module Benchmark
    # One public project: its checkout, its accepted graph, and how the current code does on it.
    class Project
      HOME = File.expand_path("../tmp/benchmark", __dir__)

      attr_reader :name

      def initialize(name, options)
        @name = name
        @options = options
      end

      def quick? = @options["quick"] || false

      def root = File.join(HOME, "projects", name)

      def answers_path = File.join(__dir__, "compiler", "#{name}.json.gz")

      def fetch
        return restore if checked_out?

        FileUtils.mkdir_p(root)
        git("init", "-q")
        git("fetch", "-q", "--depth", "1", @options["url"], @options["commit"])
        git("checkout", "-q", "--force", "FETCH_HEAD")
      end

      def measure
        fetch
        FileUtils.rm_rf(cache)
        started = cpu_time
        graph = index
        seconds = (cpu_time - started).round(1)
        { "seconds" => seconds, **counts(graph), "compiler" => answers&.score(graph), "routes" => routes(graph), "tools" => ToolCheck.new(graph).run }.compact
      end

      def time
        FileUtils.rm_rf(cache)
        started = cpu_time
        index
        (cpu_time - started).round(1)
      end

      def graph = Marshal.load(File.binread(File.join(cache, "graph.bin"))) # rubocop:disable Security/MarshalLoad -- our own cache file

      def accept
        FileUtils.mkdir_p(File.dirname(accepted_path))
        FileUtils.cp(File.join(cache, "graph.bin"), accepted_path)
      end

      # The graph the baseline was made from, when this machine made it.
      def accepted(digest)
        graph = Marshal.load(File.binread(accepted_path)) if File.file?(accepted_path) # rubocop:disable Security/MarshalLoad -- our own cache file
        graph if graph && counts(graph)["digest"] == digest
      end

      def answers = (@answers ||= CompilerAnswers.read(answers_path) if File.file?(answers_path))

      private
      def cache = File.join(HOME, "cache", name)

      def accepted_path = File.join(HOME, "accepted", "#{name}.bin")

      def index = Indexer.new(root:, cache_dir: cache, log: nil).build

      # Processor time, so that projects running side by side don't slow each other's result.
      def cpu_time = Process.times.to_a.sum

      def restore
        git("checkout", "-q", "--force", "HEAD")
        git("clean", "-q", "-ffdx")
      end

      def checked_out?
        File.directory?(File.join(root, ".git")) && IO.popen(["git", "-C", root, "rev-parse", "HEAD"], err: File::NULL, &:read).strip == @options["commit"]
      end

      def git(*) = system({ "GIT_TERMINAL_PROMPT" => "0", "GIT_LFS_SKIP_SMUDGE" => "1" }, "git", "-C", root, *, exception: true)

      def counts(graph)
        {
          "nodes" => graph.nodes.each_value.map { it[:kind].to_s }.tally.sort.to_h,
          "links" => graph.edges.map { it.values_at(:type).push(it[:props][:confidence]).compact.join(" ") }.tally.sort.to_h,
          "digest" => format("%08x", (graph.nodes.keys + graph.edges.map { it.values_at(:from, :to, :type, :file, :line).join(" ") }).sum { Zlib.crc32(it) } & 0xffffffff)
        }
      end

      def routes(graph) = @options["routes"] && RouteCheck.new(root, @options["routes"]).run(graph)
    end
  end
end
