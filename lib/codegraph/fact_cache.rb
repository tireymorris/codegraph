# frozen_string_literal: true

require "digest"
require "fileutils"

module Codegraph
  # Per-file facts on disk, keyed by content digest, so only changed files are parsed again.
  class FactCache
    VERSION = Digest::SHA256.hexdigest(Dir[File.join(__dir__, "**/*.rb"), File.join(__dir__, "../../js/**/*.mjs")].sort.map { File.read(it) }.join)

    # An indexer and a server can work on the same project at once.
    def self.write_atomically(path, data)
      FileUtils.mkdir_p(File.dirname(path))
      temporary = "#{path}.#{Process.pid}"
      File.binwrite(temporary, data)
      File.rename(temporary, path)
    end

    def initialize(path)
      @path = path
    end

    # Yields the sources that changed and expects their facts back, both keyed by file.
    def fetch(sources)
      cached = read
      digests = sources.transform_values { Digest::SHA256.hexdigest(it) }
      stale = sources.reject { |file, _| cached.dig(file, :digest) == digests[file] }
      fresh = stale.any? ? yield(stale) : {}
      entries = sources.to_h { |file, _| [file, stale.key?(file) ? { digest: digests[file], facts: fresh[file] } : cached[file]] }
      self.class.write_atomically(@path, Marshal.dump({ version: VERSION, entries: }))
      entries.transform_values { it[:facts] }
    end

    private
    def read
      data = File.exist?(@path) ? Marshal.load(File.binread(@path)) : {} # rubocop:disable Security/MarshalLoad -- our own cache file
      data[:version] == VERSION ? data[:entries] : {}
    rescue StandardError
      {}
    end
  end
end
