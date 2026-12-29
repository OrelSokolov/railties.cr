# Single-instance guard for `crails watch`. A second watcher in one app
# would rebuild bin/<name> in place under the running server (SIGBUS)
# and die on the busy port — the guard stops it before the first build.
#
# The lock, not the pid, is the source of truth: the kernel releases
# flock on ANY exit (SIGKILL, a closed terminal), so there is no stale
# state to clean up and a recycled pid can never pass for a live
# watcher — both problems of a pidfile liveness check. The pid written
# inside the file is for humans and scripts (cat tmp/pids/watch.pid).
#
# The file is never deleted: unlinking on exit would race a concurrent
# starter (it opens the inode, the holder unlinks it, the starter locks
# an orphaned inode while the next one creates a fresh file — two
# watchers). The next claim truncates the old content away.

module CRails
  module CLI
    module Watch
      class Lock
        # Raised when another process holds the lock; `pid` is what the
        # holder wrote (nil — a foreign lock, not a crails watcher, or
        # the holder died between locking and writing its pid).
        class Held < Exception
          getter pid : Int32?

          def initialize(@pid : Int32?, path : String)
            super("crails watch is already running in this app#{" (pid #{@pid})" if @pid} — stop it first (#{path})")
          end
        end

        getter path : String
        @file : File # the lock lives as long as the fd — keep it referenced

        def self.claim(path : String) : Lock
          Dir.mkdir_p(File.dirname(path))
          # Create if missing, never truncate: the holder's pid stays
          # readable for the refusal message.
          file = File.open(path, "a")
          begin
            file.flock_exclusive(blocking: false)
          rescue e : IO::Error
            file.close
            raise Held.new(File.read(path).strip.to_i?, path) if e.os_error == Errno::EWOULDBLOCK
            raise e # the filesystem cannot lock at all (NFS/SMB) — not "already running"
          end
          file.truncate
          file.print Process.pid
          file.flush
          new(path, file)
        end

        def initialize(@path : String, @file : File)
        end

        def release : Nil
          @file.close
        end
      end
    end
  end
end
