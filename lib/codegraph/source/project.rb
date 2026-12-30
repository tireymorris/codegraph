# frozen_string_literal: true

require "open3"

module Codegraph
  module Source
    # The project's own files: what git tracks or would track, or everything outside dependency folders without git.
    # `.codegraphignore` leaves out more, one path or glob per line.
    class Project
      IGNORE_FILE = ".codegraphignore"
      GENERATED = %r{(^|/)(tmp|coverage)/}
      IGNORED = %r{(^|/)(node_modules|vendors?|third_party|bower_components|\.git|\.venv|venv|site-packages|__pycache__|dist|target|\.next|\.nuxt|Pods|\.dart_tool|deps|_build)/}
      RAILS_CODE = %r{\A(app|lib|config|spec|test)/(?!(.*/)?node_modules/)}
      MINIFIED = /\.min\.\w+\z/
      MAX_BYTES = 1_500_000

      attr_reader :root

      def initialize(root)
        @root = File.expand_path(root)
      end

      def files
        @files ||= begin
          found = listed
          rails = found.include?("config/application.rb")
          found.reject { (it.match?(IGNORED) && !(rails && it.match?(RAILS_CODE))) || it.match?(MINIFIED) || excluded?(it) }.sort
        end
      end

      def with_extension(*extensions)
        files.select { extensions.include?(File.extname(it).delete_prefix(".")) && readable?(it) }
      end

      def glob(pattern) = Dir.glob(pattern, base: @root).reject { excluded?(it) }

      def excluded?(file)
        exclusions.any? { |pattern| file.start_with?("#{pattern}/") || File.fnmatch?(pattern, file, File::FNM_PATHNAME | File::FNM_EXTGLOB | File::FNM_DOTMATCH) }
      end

      def named(*names) = files.select { names.include?(File.basename(it)) }

      def read(file)
        @contents ||= {}
        @contents[file] ||= File.read(File.join(@root, file)).scrub
      end

      def file?(path) = (@file_set ||= files.to_set).include?(path)

      private
      def listed
        out, status = Open3.capture2("git", "-C", @root, "ls-files", "-z", "--cached", "--others", "--exclude-standard", err: File::NULL)
        return out.split("\0") if status.success? && !out.empty?

        Dir.glob("**/*", base: @root).select { !it.match?(GENERATED) && File.file?(File.join(@root, it)) }
      end

      def exclusions
        @exclusions ||= begin
          path = File.join(@root, IGNORE_FILE)
          lines = File.exist?(path) ? File.readlines(path, chomp: true) : []
          lines.map(&:strip).reject { it.empty? || it.start_with?("#") }.map { it.delete_prefix("/").delete_suffix("/") }
        end
      end

      def readable?(file) = File.size?(File.join(@root, file))&.<(MAX_BYTES)
    end
  end
end
