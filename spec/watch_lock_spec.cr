# CRails::CLI::Watch::Lock: одну копию `crails watch` на приложение.
# flock на tmp/pids/watch.pid — ядро снимает его при любом выходе, stale-lock
# не бывает; внутри файла — pid держателя для людей и скриптов.

require "spec"
require "../src/watch_lock"
require "file_utils"

describe "CRails::CLI::Watch::Lock" do
  it "claims the pidfile exclusively, refuses a second claim with the holder's pid" do
    dir = File.join(Dir.tempdir, "crails_wlock_spec_#{Random::Secure.hex(4)}")
    path = File.join(dir, "tmp", "pids", "watch.pid")

    lock = CRails::CLI::Watch::Lock.claim(path) # creates tmp/pids/
    File.read(path).should eq(Process.pid.to_s)

    # held — the loser learns who holds it and never rewrites the file
    refused = expect_raises(CRails::CLI::Watch::Lock::Held) { CRails::CLI::Watch::Lock.claim(path) }
    refused.pid.should eq(Process.pid)
    refused.message.to_s.should contain("already running")
    refused.message.to_s.should contain("pid #{Process.pid}")
    File.read(path).should eq(Process.pid.to_s)

    lock.release
    FileUtils.rm_rf(dir)
  end

  it "reclaims after a release and overwrites the stale pid" do
    dir = File.join(Dir.tempdir, "crails_wlock_spec_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(dir)
    path = File.join(dir, "watch.pid")
    File.write(path, "4242\nsome junk from a dead watcher") # stale, nobody holds it

    lock = CRails::CLI::Watch::Lock.claim(path)
    File.read(path).should eq(Process.pid.to_s)
    lock.release
    FileUtils.rm_rf(dir)
  end

  it "reports no pid when the holder wrote nothing (a foreign lock)" do
    dir = File.join(Dir.tempdir, "crails_wlock_spec_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(dir)
    path = File.join(dir, "watch.pid")
    File.write(path, "not a pid")

    holder = File.open(path, "a")
    holder.flock_exclusive(false)
    refused = expect_raises(CRails::CLI::Watch::Lock::Held) { CRails::CLI::Watch::Lock.claim(path) }
    refused.pid.should be_nil
    refused.message.to_s.should contain("already running")
    File.read(path).should eq("not a pid")
    holder.close
    FileUtils.rm_rf(dir)
  end
end
