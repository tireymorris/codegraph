# frozen_string_literal: true

require "open3"

module Codegraph
  module Source
    # The project's own files: what git tracks or would track, or everything outside dependency folders without git.
    class Project
      IGNORED = %r{(^|/)(node_modules|vendors?|third_party|bower_components|\.git|\.venv|venv|site-packages|__pycache__|dist|target|\.next|\.nuxt|Pods|\.dart_tool|deps|_build)/}
      MINIFIED = /\.min\.\w+\z/
      MAX_BYTES = 1_500_000

      attr_reader :root

      def initialize(root)
        @root = File.expand_path(root)
      end

      def files
        @files ||= listed.reject { it.match?(IGNORED) || it.match?(MINIFIED) }.sort
      end

      def with_extension(*extensions)
        files.select { extensions.include?(File.extname(it).delete_prefix(".")) && readable?(it) }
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

        Dir.glob("**/*", base: @root).select { File.file?(File.join(@root, it)) }
      end

      def readable?(file) = File.size?(File.join(@root, file))&.<(MAX_BYTES)
    end
  end
end
