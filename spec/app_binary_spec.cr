# CRails::CLI::AppBinary: имя бинарника приложения — из `name:` в shard.yml, чтобы
# процесс был виден в ps под именем приложения (bin/my_blog, не bin/app).
# Фолбэк bin/app — при отсутствии/поломке/мусорном имени манифеста.

require "spec"
require "../src/app_binary"
require "file_utils"

describe "CRails::CLI::AppBinary" do
  it "derives bin/<name> from shard.yml plus watch's transaction files" do
    dir = File.join(Dir.tempdir, "crails_appbin_spec_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(dir)
    Dir.cd(dir) do
      File.write("shard.yml", "name: my_blog\nversion: 0.1.0\n")
      CRails::CLI::AppBinary.path.should eq("bin/my_blog")
      CRails::CLI::AppBinary.next_path.should eq("bin/.my_blog.next")
      CRails::CLI::AppBinary.lkg_path.should eq("bin/.my_blog.lkg")

      # no manifest (not an app root) — the generic name
      FileUtils.rm("shard.yml")
      CRails::CLI::AppBinary.path.should eq("bin/app")
      CRails::CLI::AppBinary.next_path.should eq("bin/.app.next")
      CRails::CLI::AppBinary.lkg_path.should eq("bin/.app.lkg")

      # manifest without a name key — the generic name
      File.write("shard.yml", "version: 0.1.0\n")
      CRails::CLI::AppBinary.path.should eq("bin/app")

      # hostile names never reach the path
      File.write("shard.yml", "name: ../../etc/passwd\n")
      CRails::CLI::AppBinary.path.should eq("bin/app")

      # a non-scalar name is not a shard name
      File.write("shard.yml", "name: [1, 2]\n")
      CRails::CLI::AppBinary.path.should eq("bin/app")

      # broken YAML
      File.write("shard.yml", "name: {unclosed\n")
      CRails::CLI::AppBinary.path.should eq("bin/app")

      # underscores and dashes are fine (shard naming rules)
      File.write("shard.yml", "name: my-blog_2\n")
      CRails::CLI::AppBinary.path.should eq("bin/my-blog_2")
    end
  ensure
    FileUtils.rm_rf(dir) if dir
  end
end
