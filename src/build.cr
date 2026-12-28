require "./app_binary"
require "./changes_checker"

module CRails
  module CLI
    module Build
      def self.ensure_app : Nil
        unless File.exists?("shard.yml") && File.exists?("src/app.cr")
          abort "ERROR: not in a CRails app (no shard.yml / src/app.cr). Run from the app root."
        end
        if File.read("shard.yml").includes?("dependencies:") && !Dir.exists?("lib")
          puts "==> shards install"
          system("shards", ["install"]) || abort("ERROR: shards install failed")
        end
      end

      # Builds the app binary (bin/<app name>, see AppBinary). Returns
      # true on success.
      def self.build(release : Bool = false) : Bool
        bin = AppBinary.path
        args = ["build", "src/app.cr", "-o", bin]
        args << "--release" if release
        puts "==> crystal build src/app.cr -o #{bin}#{" --release" if release}"
        started = Time.instant
        ok = system("crystal", args)
        if ok
          elapsed = (Time.instant - started).total_seconds.round(2)
          puts "    compiled in #{elapsed}s"
        end
        ok
      end

      # Builds the app binary only when app sources or dependencies changed since
      # the last build (see ChangesChecker). Returns true when the binary
      # is already up to date. `force` rebuilds unconditionally (--build).
      def self.build_if_needed(release : Bool = false, force : Bool = false) : Bool
        return true if !force && !ChangesChecker.changed?
        build(release)
      end
    end
  end
end
