# frozen_string_literal: true

require "etc"
require "json"
require "yaml"
require_relative "comparison"
require_relative "project"

module Codegraph
  module Benchmark
    class Runner
      BASELINE = File.join(__dir__, "baseline.json")
      SHOWN = 12

      def initialize(names, full: false, update: false, jobs: (Etc.nprocessors / 2).clamp(1, 4), compiler: nil, prefix: "", only: "")
        all = YAML.load_file(File.join(__dir__, "projects.yml")).map { |name, options| Project.new(name, options) }
        unknown = names - all.map(&:name)
        abort "Unknown project: #{unknown.join(', ')}" if unknown.any?

        @projects = names.any? ? all.select { names.include?(it.name) } : all.select { full || it.quick? }
        @update = update
        @jobs = jobs
        @scip = compiler && { path: compiler, prefix:, extension: only }
        @baseline = File.file?(BASELINE) ? JSON.parse(File.read(BASELINE)) : {}
      end

      def run
        return store_answers if @scip

        results = measure
        failed = @projects.reject { report(it, results[it.name]) }
        accept(results) if @update
        puts failed.any? ? "\nWorse than the baseline: #{failed.map(&:name).join(', ')}" : "\nNothing is worse than the baseline."
        failed.any? { !@update || results[it.name]["error"] } ? 1 : 0
      end

      private
      def store_answers
        abort "--compiler needs one project" unless @projects.one?

        project = @projects.first
        project.fetch
        CompilerAnswers.write(project.answers_path, CompilerAnswers.from_scip(@scip[:path], project.root, **@scip.slice(:prefix, :extension)))
        0
      end

      def measure
        queue = Queue.new(@projects)
        queue.close
        Array.new(@jobs) do
          Thread.new do
            done = {}
            while (project = queue.pop)
              done[project.name] = apart { project.measure }
            end
            done
          end
        end.map(&:value).reduce({}, :merge)
      end

      # Each project gets its own process, so that they run on separate cores and memory is given back.
      def apart
        reader, writer = IO.pipe
        pid = fork do
          reader.close
          writer.write(JSON.generate(yield))
          writer.close
          exit!(0)
        rescue StandardError => e
          writer.write(JSON.generate("error" => "#{e.class}: #{e.message[0, 300]} (#{e.backtrace&.first})"))
          writer.close
          exit!(0)
        end
        writer.close
        text = reader.read
        Process.wait(pid)
        text.empty? ? { "error" => "the process died" } : JSON.parse(text)
      end

      def report(project, result)
        puts summary(project, result)
        return false if result["error"]
        return true.tap { puts "    not in the baseline yet; add it with --update" } unless (before = @baseline[project.name])

        comparison = Comparison.new(before, result)
        found = comparison.regressions + lost(project, before, result) + slower(project, comparison, before, result)
        list(found)
        found.empty?
      end

      def summary(project, result)
        return "#{project.name}: failed, #{result['error']}" if result["error"]

        compiler, routes = result.values_at("compiler", "routes")
        parts = ["#{result['seconds']}s", "#{result['nodes'].values.sum} items", "#{result['links'].values.sum} links"]
        parts << "uses #{(100.0 * compiler['found'] / compiler['uses']).round(1)}% of #{compiler['uses']}, #{compiler['exact_wrong']} wrong" if compiler
        parts << "routes #{routes['declared'] - routes['missed'].size} of #{routes['declared']}" if routes
        "#{project.name}: #{parts.join(' | ')}"
      end

      def lost(project, before, result)
        return [] if before["digest"] == result["digest"]
        return [].tap { puts "    links differ from the baseline; run --update on the old code to see which" } unless (accepted = project.accepted(before["digest"]))

        graph = project.graph
        missed = project.answers ? project.answers.score(graph)["missed"] - project.answers.score(accepted)["missed"] : []
        Comparison.lost(accepted, graph).map { "lost #{it}" } + missed.map { "use no longer found: #{it}" }
      end

      # A slow result is measured again on its own before it counts, and shared CI machines only get a warning.
      def slower(project, comparison, before, result)
        return [] unless comparison.slower

        result["seconds"] = [result["seconds"], apart { { "seconds" => project.time } }["seconds"]].min
        slower = Comparison.new(before, result).slower
        return [slower].compact unless ENV["CI"]

        puts "    warning: #{slower}" if slower
        []
      end

      def list(found)
        found.first(SHOWN).each { puts "    #{it}" }
        puts "    … #{found.size - SHOWN} more" if found.size > SHOWN
      end

      def accept(results)
        @projects.each do |project|
          result = results[project.name]
          next if result["error"]

          project.accept
          result["compiler"] = result["compiler"].slice("uses", "found", "exact_wrong") if result["compiler"]
          @baseline[project.name] = result
        end
        File.write(BASELINE, "#{JSON.pretty_generate(@baseline.sort.to_h)}\n")
      end
    end
  end
end
