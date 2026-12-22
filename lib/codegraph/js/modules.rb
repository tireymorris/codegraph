# frozen_string_literal: true

require "json"
require_relative "../source/project"

module Codegraph
  module JS
    # Which files are JavaScript or TypeScript, and which file an import names: relative paths, tsconfig aliases,
    # workspace packages and package `imports`.
    class Modules
      EXTENSIONS = %w[ts tsx mts cts js jsx mjs cjs vue svelte astro].freeze
      BUILT = %r{(^|/)(node_modules|coverage|builds?|vite-[^/]+|dist|public/assets)/}
      RAILS_ROOTS = %w[app/javascript app/assets/javascripts spec/javascript stories src js lib test].freeze
      LONG_LINES = 300
      DEPENDENCIES = %w[dependencies devDependencies peerDependencies optionalDependencies].freeze
      ENTRY_POINTS = %w[src/index index src/main main src/lib/index lib/index].freeze

      def initialize(root)
        @project = Source::Project.new(root)
        @configs = {}
        @resolved = {}
      end

      # Rails keeps scripts in known folders, next to generated and vendored ones; anywhere else every script counts.
      def files
        @files ||= if rails?
                     RAILS_ROOTS.flat_map { |dir| Dir.glob("#{dir}/**/*.{#{EXTENSIONS.join(',')}}", base: @project.root) }.grep_v(BUILT).sort
                   else
                     @project.with_extension(*EXTENSIONS).grep_v(BUILT).reject { minified?(it) }
                   end
      end

      def rails? = @project.file?("config/application.rb")

      def resolve(from, spec)
        @resolved.fetch([from, spec]) { @resolved[[from, spec]] = find(from, spec.sub(/\?.*\z/, "")) }
      end

      private
      def minified?(file)
        text = @project.read(file)
        text.size > LONG_LINES * 20 && text.size / (text.count("\n") + 1) > LONG_LINES
      end

      def find(from, spec)
        return if spec.empty?
        return file_at(File.expand_path(spec, "/#{File.dirname(from)}").delete_prefix("/")) if spec.start_with?(".")

        aliased(from, spec) || packaged(from, spec) || conventional(from, spec)
      end

      def file_at(path)
        @file_set ||= files.to_set
        bare = path.sub(/\.(?:js|jsx|mjs|cjs)\z/, "")
        [path, *EXTENSIONS.map { "#{path}.#{it}" }, *EXTENSIONS.map { "#{bare}.#{it}" }, *EXTENSIONS.map { "#{path}/index.#{it}" }].map { it.delete_prefix("./") }.find { @file_set.include?(it) }
      end

      def aliased(from, spec)
        ancestors(from).each do |dir|
          configs(dir).each do |base, paths|
            paths.each do |pattern, targets|
              rest = matched(pattern, spec) or next
              targets.each { |target| found = file_at(clean(File.join(base, target.sub("*", rest)))) and return found }
            end
            found = file_at(clean(File.join(base, spec))) if paths[:base]
            return found if found
          end
        end
        nil
      end

      def matched(pattern, spec)
        return if pattern == :base

        prefix, suffix = pattern.split("*", 2)
        return ("" if spec == pattern) if suffix.nil?

        spec[prefix.size..].to_s.delete_suffix(suffix) if spec.start_with?(prefix) && spec.end_with?(suffix)
      end

      # Every tsconfig in a directory, as [base directory, { pattern => targets }].
      def configs(dir)
        @configs[dir] ||= names_in(dir).grep(/\A(?:tsconfig|jsconfig)[\w.-]*\.json\z/).filter_map { options(join(dir, it)) }
      end

      def options(file, seen = [])
        return if seen.include?(file) || !@project.file?(file)

        config = json(file)
        settings = config["compilerOptions"] || {}
        if settings["paths"] || settings["baseUrl"]
          base = clean(File.join(File.dirname(file), settings["baseUrl"] || "."))
          paths = (settings["paths"] || {}).transform_values { Array(it) }
          return [base, settings["baseUrl"] ? paths.merge(base: []) : paths]
        end
        Array(config["extends"]).filter_map { options(clean(File.join(File.dirname(file), it.end_with?(".json") ? it : "#{it}.json")), seen + [file]) if it.start_with?(".") }.first
      end

      def packaged(from, spec)
        if spec.start_with?("#")
          ancestors(from).each do |dir|
            manifest = join(dir, "package.json")
            next unless @project.file?(manifest) && (imports = json(manifest)["imports"])

            return exported(dir, imports, spec)
          end
          return
        end
        name = spec.start_with?("@") ? spec.split("/").first(2).join("/") : spec.split("/").first
        dir = packages[name] or return
        return if from_registry?(from, name, dir)

        rest = spec.delete_prefix(name).delete_prefix("/")
        manifest = json(join(dir, "package.json"))
        exported(dir, manifest["exports"], rest.empty? ? "." : "./#{rest}") || (rest.empty? ? entry(dir, manifest) : file_at(join(dir, rest)) || file_at(join(dir, "src/#{rest}")))
      end

      # A declared dependency comes from npm unless the project's workspaces hold it, whatever else shares its name.
      def from_registry?(from, name, dir)
        version = ancestors(from).lazy.map { manifest_in(it) }.filter_map { |manifest| manifest.values_at(*DEPENDENCIES).grep(Hash).filter_map { it[name] }.first }.first
        version && !version.to_s.match?(/\A(workspace|file|link|portal):/) && !workspace?(dir)
      end

      def workspace?(dir) = workspaces.any? { File.fnmatch?(it.sub(/\*\*\z/, "**/*"), dir, File::FNM_PATHNAME) }

      def workspaces
        @workspaces ||= begin
          given = @project.named("package.json", "lerna.json").flat_map do |file|
            listed = json(file).values_at("workspaces", "packages").flat_map { it.is_a?(Hash) ? it["packages"] : it }
            listed.grep(String).map { join(File.dirname(file), it) }
          end
          given + @project.named("pnpm-workspace.yaml").flat_map { |file| @project.read(file).scan(/^\s*-\s*["']?([^"'\s#]+)/).flatten.map { join(File.dirname(file), it) } }
        end
      end

      def manifest_in(dir)
        file = join(dir, "package.json")
        @project.file?(file) ? json(file) : {}
      end

      def entry(dir, manifest)
        listed = manifest.values_at("source", "types", "module", "main").grep(String)
        [*listed, *ENTRY_POINTS].each { |path| found = source_of(dir, path) and return found }
        nil
      end

      # A build output named in package.json usually has its source beside it.
      def source_of(dir, path)
        path = clean(path)
        [path, path.sub(%r{\A(?:dist|build|lib|out)/}, "src/"), path.sub(%r{\A(?:dist|build|lib|out)/}, "")].map { it.sub(/\.d\.ts\z/, "") }.each { |try| found = file_at(join(dir, try)) and return found }
        nil
      end

      def exported(dir, exports, name)
        return if exports.nil?

        exports = { "." => exports } unless exports.is_a?(Hash) && exports.keys.any? { it.start_with?(".", "#") }
        exports.each do |pattern, target|
          rest = matched(pattern, name) or next
          strings(target).each { |path| found = source_of(dir, path.sub("*", rest)) and return found }
        end
        nil
      end

      def strings(target) = target.is_a?(Hash) ? target.values.flat_map { strings(it) } : Array(target).grep(String)

      # `@/`, `~/` and `$lib/` with no configuration mean the nearest source folder.
      def conventional(from, spec)
        rest = spec[%r{\A(?:@|~|\$lib)/(.+)}, 1] or return
        ancestors(from).each do |dir|
          (spec.start_with?("$lib") ? %w[src/lib] : ["src", "app", "."]).each { |source| found = file_at(join(dir, source, rest)) and return found }
        end
        nil
      end

      def packages
        @packages ||= @project.named("package.json").to_h { |file| [json(file)["name"], File.dirname(file)] }.compact
      end

      def ancestors(file)
        parts = File.dirname(file).split("/").reject { it == "." }
        parts.size.downto(0).map { parts.first(it).join("/") }
      end

      def names_in(dir)
        @names ||= @project.files.group_by { File.dirname(it) }.transform_values { |files| files.map { File.basename(it) } }
        @names.fetch(dir.empty? ? "." : dir, [])
      end

      def join(*parts) = clean(File.join(*parts.reject(&:empty?)))

      def clean(path) = File.expand_path(path, "/").delete_prefix("/")

      # tsconfig files allow comments and trailing commas.
      def json(file)
        @json ||= {}
        @json[file] ||= begin
          text = @project.read(file)
          parsed = begin
            JSON.parse(text)
          rescue JSON::ParserError
            JSON.parse(text.gsub(%r{("(?:\\.|[^"\\])*")|//[^\n]*|/\*.*?\*/}m) { Regexp.last_match(1).to_s }.gsub(/,(\s*[}\]])/, '\1'))
          end
          parsed.is_a?(Hash) ? parsed : {}
        rescue StandardError
          {}
        end
      end
    end
  end
end
