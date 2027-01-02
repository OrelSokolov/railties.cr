# `crails watch` — the transactional dev loop.
#
# The server never goes down for a build's duration: a change builds
# to a temporary binary while the old process keeps serving, and the
# swap is a commit transaction:
#
#   BUILD     crystal build -o bin/.<name>.next (the old server keeps
#             running). Edits arriving mid-build do NOT kill the
#             compiler — killing on every mid-build edit livelocks a
#             long Crystal build against an active editor; they
#             coalesce into the next chained build instead.
#   RE-CHECK  a stat scan against the build's start time: the
#             filesystem, not the event queue, is the source of
#             truth. Changed under the compiler → chain: build again.
#   COMMIT    rename(.<name>.next → bin/<name>) — atomic, and the
#             running process holds the old inode (building straight
#             to the app binary could SIGBUS it); TERM the old server
#             and wait for the exit (the port is guaranteed free); exec
#             the new binary.
#   VERIFY    the new server must survive BOOT_GRACE. A boot crash
#             (compile-clean but an initializer raises) rolls back to
#             bin/.<name>.lkg — the last known good binary — so one
#             broken iteration never kills the dev loop.
#
# The FIRST build of a session has no old server to keep up: a
# failure falls back to serving the previous binary right away, so
# a broken tree never leaves the developer without a server (no
# previous binary — nothing to serve, the error aborts as before).
#
# Events come from ProjectWatch (fswatch): gitignore/hidden subtrees
# never reach the kernel watch tables, the storm of one logical edit
# arrives as one batch, and the app's `lib/` symlinks are watched
# through their real checkouts (inotify does not follow symlinks).
# Events are only a HINT — every gate and re-check re-stats the
# world, so a lost or overflowed event queue cannot desync the loop.
#
# Events are also an INCOMPLETE wake-up. kqueue (macOS) reports an
# existing file's content write only through the file's own vnode
# watch, and only files born under the watch have one — an in-place
# edit (same inode: several editor save modes, `cat >`, generators)
# of a pre-existing file changes neither the directory entry nor a
# watched vnode and produces NO event at all. The loop therefore
# wakes itself too: a RESYNC heartbeat re-stats the world, so the
# loop converges on what the filesystem says even when the event
# stream stays silent.
#
# One watcher per app (Watch::Lock): the session claims flock on
# tmp/pids/watch.pid BEFORE the first build — a second `crails watch`
# is refused instead of rebuilding bin/<name> under the running server.

require "project_watch"
require "./app_binary"
require "./build"
require "./changes_checker"
require "./watch_lock"

module CRails
  module CLI
    module Watch
      def self.run(args : Array(String)) : Nil
        Session.new.run(args)
      end

      # The loop's mutable state (the running server, the watcher) —
      # a class so signal handlers can reach both.
      class Session
        # The binary under watch and its transaction files resolve per
        # call from AppBinary: bin/<app name> (the app's own shard.yml
        # name, visible in `ps`), bin/app as the fallback.
        QUIET      = 500.milliseconds # ProjectWatch batch window
        BOOT_GRACE = 3.seconds        # a boot crash must surface here
        RESYNC     = 2.seconds        # heartbeat: re-stat with no events

        @app_args = ["serve"]
        @release = false
        @roots = [] of String # app root + extra watch roots
        @server : Process?
        @watcher : ProjectWatch::Watcher?
        @lock : Lock? # flock on tmp/pids/watch.pid — held for the process lifetime
        # Everything that feeds the RUNNING process is measured from
        # this moment: the binary (sources) and propshaft's boot-time
        # asset snapshot (assets). Set by start_server on every start,
        # so asset-only restarts re-arm the measurement too.
        @booted_at = Time.unix(0)

        def run(args : Array(String)) : Nil
          port : String? = nil
          host : String? = nil
          env = "development"
          ssl_flags = [] of String
          i = 0
          while i < args.size
            case args[i]
            when "-p", "--port" then port = args[i + 1]; i += 2
            when "-b", "--bind" then host = args[i + 1]; i += 2
            when "-e", "--env"  then env = args[i + 1]; i += 2
            # serve --ssl (--ssl-cert/--ssl-key): watch сам не биндит,
            # пробрасывает флаги в bin/<app> serve (TLS-сторона — там).
            when "--ssl"        then ssl_flags << "--ssl"; i += 1
            when "--ssl-cert"   then ssl_flags << "--ssl-cert" << args[i + 1]; i += 2
            when "--ssl-key"    then ssl_flags << "--ssl-key" << args[i + 1]; i += 2
            else
              abort "ERROR: unknown option #{args[i]}"
            end
          end
          ENV["CRAILS_ENV"] = env
          @release = env == "production"
          @app_args << "-p" << port if port
          @app_args << "-b" << host if host
          @app_args.concat(ssl_flags)

          Build.ensure_app
          claim_lock
          # Initial build: no server is running yet, so building
          # straight to the app binary in place is safe (the SIGBUS
          # concern only exists while an old process maps the binary).
          # A failed first build falls back to the previous binary —
          # the same contract as a mid-session failed build, which
          # leaves the old server up: crystal does not touch the
          # output on a failed compile, so bin/<name> still holds the
          # last good build. Nothing to fall back to — abort, as before.
          unless Build.build_if_needed(@release)
            abort("ERROR: build failed") unless File.exists?(AppBinary.path)
            puts "==> build failed — serving the previous binary #{AppBinary.path}"
          end

          @roots = [File.expand_path(Dir.current)] + extra_roots
          @server = start_server
          trap_signals

          batches = Channel(ProjectWatch::Batch).new
          @watcher = ProjectWatch.watch(Dir.current, extra_roots: @roots[1..],
                                        quiet: QUIET) do |batch|
            # The main fiber may be busy building; ProjectWatch keeps
            # coalescing meanwhile, and the commit re-check makes any
            # dropped event harmless.
            batches.send(batch) rescue Channel::ClosedError
          end

          loop do
            batch : ProjectWatch::Batch? = nil
            select
            when batch = batches.receive?
              # Event wake-up.
            when timeout(RESYNC)
              # Heartbeat: no event arrived — stat decides anyway
              # (kqueue cannot see an in-place edit of a pre-existing
              # file; the heartbeat closes that hole).
            end
            break if batches.closed? && batch.nil?
            next unless batch.nil? || batch.overflow? || relevant?(batch)
            act_if_stale
          end
        end

        # --- single instance ------------------------------------------------

        # Must run before the first build: that build goes straight to
        # bin/<name> in place, which a second watcher must never do under
        # a running server. A filesystem that cannot host the lock is no
        # reason to refuse the dev loop — the guard is best-effort, like
        # the server's own pidfile.
        private def claim_lock : Nil
          @lock = Lock.claim(File.join(CRails.root, "tmp", "pids", "watch.pid"))
        rescue e : Lock::Held
          abort "ERROR: #{e.message}"
        rescue IO::Error
          # read-only FS or no flock support
        end

        # --- the wake-up ----------------------------------------------------

        # Stat decides what the wake meant: sources feed the binary —
        # rebuild + commit; assets are consumed by the RUNNING server
        # only through propshaft's boot-time snapshot — restart, no
        # rebuild (a rebuild would produce a byte-identical binary and
        # cost a full compile for a CSS tweak).
        private def act_if_stale : Nil
          boot = @booted_at
          if ChangesChecker.changed_since?(boot)
            rebuild_cycle
          elsif ChangesChecker.assets_changed_since?(boot)
            puts "==> assets changed — restarting #{AppBinary.path}"
            stop_server
            @server = start_server
          end
        end

        # --- the transaction ---------------------------------------------

        # One rebuild iteration; chains while sources keep changing
        # under the compiler. Returns with the server running the new
        # binary (commit verified) — or the OLD one if a build failed
        # or the new binary could not boot.
        private def rebuild_cycle : Nil
          loop do
            started = Time.local
            puts "==> building #{AppBinary.next_path} (server keeps running)"
            return unless build_next # failed: the old server keeps
            #                        serving; the next batch retries
            if ChangesChecker.changed_since?(started)
              puts "    sources changed during the build — chaining"
              next
            end
            commit
            return
          end
        end

        private def build_next : Bool
          args = ["build", "src/app.cr", "-o", AppBinary.next_path]
          args << "--release" if @release
          started = Time.instant
          ok = system("crystal", args)
          if ok
            elapsed = (Time.instant - started).total_seconds.round(2)
            puts "    compiled in #{elapsed}s"
          else
            puts "    build FAILED — the old server keeps running"
            File.delete(AppBinary.next_path) if File.exists?(AppBinary.next_path)
          end
          ok
        end

        # The swap: preserve the running binary as the rollback
        # target, move the new one in, restart. Only called with a
        # finished next-binary and no build in flight.
        private def commit : Nil
          File.rename(AppBinary.path, AppBinary.lkg_path)
          File.rename(AppBinary.next_path, AppBinary.path)
          stop_server
          @server = start_server
          return if booted?

          puts "    new binary failed to boot — rolling back to #{AppBinary.lkg_path}"
          File.delete(AppBinary.path) # the broken one; next is rewritten anyway
          File.rename(AppBinary.lkg_path, AppBinary.path)
          stop_server
          @server = start_server
          puts "    rollback failed — fix and save; the next build retries" unless booted?
        end

        # The new server process must survive BOOT_GRACE; boot crashes
        # (a migration error, an initializer raise) surface here.
        private def booted? : Bool
          deadline = Time.local + BOOT_GRACE
          while Time.local < deadline
            return false if (proc = @server) && proc.terminated?
            sleep 0.1.seconds
          end
          true
        end

        # --- server lifecycle --------------------------------------------

        private def start_server : Process?
          proc = Process.new(AppBinary.path, @app_args, output: STDOUT, error: STDERR)
          # From this moment the running process owns the binary and
          # propshaft's asset snapshot — stale-checks measure against it.
          @booted_at = Time.local
          proc
        rescue e : Exception
          puts "    failed to start #{AppBinary.path}: #{e.message}"
          nil
        end

        private def stop_server : Nil
          if (proc = @server)
            begin
              proc.terminate
            rescue Exception
            end
            proc.wait if proc.exists?
          end
          @server = nil
        end

        private def trap_signals : Nil
          Signal::INT.trap { shutdown }
          Signal::TERM.trap { shutdown }
          {% if flag?(:unix) %}
            # SIGQUIT is POSIX-only: the win32 Signal module has no QUIT
            # constant, and trapping it broke the CLI compile on Windows.
          Signal::QUIT.trap { shutdown }
          {% end %}
        end

        private def shutdown : Nil
          stop_server
          @watcher.try(&.stop)
          exit 0
        end

        # --- event classification ----------------------------------------

        # Whether a batch touches anything the running process consumes:
        # sources that feed the binary (ChangesChecker::SOURCE_GLOBS —
        # the same trees the gate and the commit re-check stat) plus
        # assets, which the running server consumes through its boot
        # snapshot (ChangesChecker::ASSET_GLOBS).
        private def relevant?(batch : ProjectWatch::Batch) : Bool
          batch.paths.any? do |path|
            rel_to_roots(path).try { |rel| consumed?(rel) }
          end
        end

        private def rel_to_roots(path : String) : String?
          @roots.each do |root|
            rel = Path[path].relative_to(root).to_s
            return rel unless rel.starts_with?("..")
          end
          nil
        end

        private def consumed?(rel : String) : Bool
          return true if {"shard.yml", "shard.lock"}.includes?(rel)
          return true if rel.starts_with?("app/assets/") &&
                         (rel.ends_with?(".css") || rel.ends_with?(".js"))
          {"src", "config", "app"}.any? { |dir| rel.starts_with?("#{dir}/") } &&
            (rel.ends_with?(".cr") || rel.ends_with?(".erb"))
        end

        # The app's lib/ holds symlinked shards (monorepo layout), and
        # inotify does not follow symlinks — watch each child through
        # its realpath. Real directories are watched directly (they
        # may be gitignored in the app, which would keep them out of
        # the root watch). Overlap with the root watch is harmless:
        # batches deduplicate by path.
        private def extra_roots : Array(String)
          roots = [] of String
          return roots unless Dir.exists?("lib")
          Dir.each_child("lib") do |name|
            path = File.expand_path(File.join("lib", name))
            info = File.info?(path, follow_symlinks: true)
            next unless info.try(&.type.directory?)
            roots << (File.realpath(path) rescue path)
          rescue File::Error | File::AccessDeniedError
          end
          roots
        end
      end
    end
  end
end
