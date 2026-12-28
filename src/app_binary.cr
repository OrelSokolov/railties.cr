require "yaml"

module CRails
  module CLI
    # The application's server binary: bin/<shard.yml name> — the app's own
    # name, so the process is recognizable in `ps`/Activity Monitor instead
    # of a generic `app`. `bin/app` is the fallback when the manifest is
    # missing or hostile. One source of truth for every place the CLI
    # builds, runs, re-execs, deploys or gitignores the binary; watch's
    # NEXT/LKG transaction files derive from it too.
    module AppBinary
      def self.path : String
        "bin/#{name}"
      end

      # watch's build target: hidden temp beside the real binary (the old
      # server keeps running until the atomic rename commits the swap).
      def self.next_path : String
        "bin/.#{name}.next"
      end

      # watch's rollback target: the last known good binary.
      def self.lkg_path : String
        "bin/.#{name}.lkg"
      end

      # `name:` from the app's shard.yml. Shard names are [a-zA-Z0-9_-]+;
      # anything else (missing key, non-scalar, broken YAML, path-hostile
      # characters) falls back to the generic `app` so the CLI never
      # builds a binary path it did not intend.
      private def self.name : String
        return "app" unless File.exists?("shard.yml")
        manifest = File.read("shard.yml")
        raw = YAML.parse(manifest)["name"]?.try(&.to_s)
        return "app" if raw.nil? || raw.empty?
        raw.each_char.all? { |c| c.alphanumeric? || c == '_' || c == '-' } ? raw : "app"
      rescue YAML::ParseException | IO::Error
        "app"
      end
    end
  end
end
