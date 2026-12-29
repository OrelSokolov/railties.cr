# CRails::VirtualFS: packer→PackSource roundtrip, PackResolver, гейты
# standalone-режима и отдача из пака через Middleware::Static (бр-
# неготиация, ETag/immutable, HEAD, 404). Фикстуры — временный каталог
# с мини-сборкой propshaft (как static_spec: HTTP::Server + фолбэк).

require "spec"
require "../src/railties_cr"
require "file_utils"
require "brotli"

VFS_ROOT = File.join(Dir.tempdir, "crails_vfs_spec_#{Random::Secure.hex(4)}")
FileUtils.mkdir_p(File.join(VFS_ROOT, "app/assets/stylesheets"))
FileUtils.mkdir_p(File.join(VFS_ROOT, "public"))

VFS_CSS = "body { background: url(logo.png) }\n"
VFS_LOGO = Bytes.new(24) { |i| (i * 7 + 3).to_u8 }
VFS_FAVICON = Bytes.new(16) { |i| (i * 11 + 1).to_u8 }

File.write(File.join(VFS_ROOT, "app/assets/stylesheets/application.css"), VFS_CSS)
File.write(File.join(VFS_ROOT, "app/assets/stylesheets/logo.png"), VFS_LOGO)
File.write(File.join(VFS_ROOT, "public/favicon.ico"), VFS_FAVICON)

VFS_CONFIG = Propshaft::Config.new
VFS_CONFIG.paths = [File.join(VFS_ROOT, "app/assets/stylesheets")]
VFS_CONFIG.version = "1"
VFS_CONFIG.output_path = File.join(VFS_ROOT, "public/assets")
VFS_CONFIG.manifest_path = File.join(VFS_ROOT, "public/assets/.manifest.json")
VFS_ASSEMBLY = Propshaft::Assembly.new(VFS_CONFIG)

VFS_PACK_PATH = File.join(VFS_ROOT, "tmp/assets.pack")
VFS_STATS = CRails::VirtualFS::Packer.pack(VFS_ASSEMBLY, VFS_PACK_PATH,
  File.join(VFS_ROOT, "public"))
VFS_PACK_DATA = File.read(VFS_PACK_PATH)

VFS_PACK = CRails::VirtualFS::PackSource.new(VFS_PACK_DATA)
VFS_CSS_ENTRY = VFS_PACK.manifest_entry("application.css").not_nil!
VFS_CSS_URL = "/assets/#{VFS_CSS_ENTRY.digested_path}"

class StaticFallback
  include HTTP::Handler

  def call(context : HTTP::Server::Context) : Nil
    context.response.status_code = 404
    context.response.headers["Content-Type"] = "text/plain"
    context.response.print "404-fallback"
  end
end

# Standalone: несуществующие public/ и app/assets — всё из пака.
# embedded_pack выставляется в before_each Static-блока (примеры
# static_spec грузятся раньше и глобального состояния не видят);
# сброс — Spec.after_suite.
VFS_STATIC = CRails::Middleware::Static.new(
  File.join(VFS_ROOT, "no-public"),
  {} of String => String,
  assets_root: File.join(VFS_ROOT, "no-app-assets"))

module SpecVFS
  class_property addr : Socket::IPAddress?
end

static_server = HTTP::Server.new([VFS_STATIC, StaticFallback.new] of HTTP::Handler)
SpecVFS.addr = static_server.bind_tcp("127.0.0.1", 0)
spawn { static_server.listen }
sleep 50.milliseconds

def vfs_call(method : String, path : String,
             headers : Hash(String, String) = {} of String => String) : HTTP::Client::Response
  addr = SpecVFS.addr.not_nil!
  h = HTTP::Headers.new
  headers.each { |k, v| h[k] = v }
  HTTP::Client.new(addr.address, addr.port) do |client|
    client.compress = false
    client.exec(HTTP::Request.new(method, path, headers: h))
  end
end

def compiled_css : String
  File.read(File.join(VFS_ROOT, "public/assets", VFS_CSS_ENTRY.digested_path))
end

describe CRails::VirtualFS::Packer do
  it "packs assets and public files" do
    # raw_bytes — по СКОМПИЛИРОВАННЫМ телам (css url-rewrite удлиняет).
    VFS_STATS.files.should eq(3) # application.css, logo.png, favicon.ico
    VFS_STATS.raw_bytes.should eq(compiled_css.bytesize + VFS_LOGO.size + VFS_FAVICON.size)
    VFS_STATS.pack_bytes.should be > 0
    VFS_STATS.pack_bytes.should be < VFS_PACK_DATA.bytesize + 100 # header + блобы
  end
end

describe CRails::VirtualFS::PackSource do
  it "parses the manifest (logical → digested)" do
    VFS_CSS_ENTRY.digested_path.should match(/\Aapplication-[0-9a-zA-Z]{8}\.css\z/)
    VFS_PACK.manifest_entry("logo.png").not_nil!.digested_path.should match(/\Alogo-[0-9a-zA-Z]{8}\.png\z/)
  end

  it "reads decoded bodies and raw brotli blobs" do
    VFS_PACK.read(VFS_CSS_URL).not_nil!.should eq(compiled_css.to_slice)
    VFS_PACK.read("/favicon.ico").not_nil!.should eq(VFS_FAVICON)

    blob = VFS_PACK.read_br(VFS_CSS_URL).not_nil!
    blob.should_not eq(compiled_css.to_slice) # сжат
    Brotli::Decoder.new.decode(blob).should eq(compiled_css.to_slice)

    VFS_PACK.read("/assets/missing.css").should be_nil
  end

  it "keys entries by URL path with digest etags" do
    entry = VFS_PACK.entry(VFS_CSS_URL).not_nil!
    entry.raw_len.should eq(compiled_css.bytesize)
    entry.etag.should eq(VFS_CSS_ENTRY.digested_path[/\Aapplication-([0-9a-zA-Z]{8})\.css\z/, 1])
    VFS_PACK.entry("/favicon.ico").should_not be_nil
    VFS_PACK.entry("/favicon.ico").not_nil!.etag.should_not be_empty
  end

  it "raises FormatError on garbage" do
    expect_raises(CRails::VirtualFS::PackSource::FormatError) do
      CRails::VirtualFS::PackSource.new("not a pack")
    end
  end
end

describe CRails::VirtualFS::PackResolver do
  resolver = CRails::VirtualFS::PackResolver.new(VFS_PACK, VFS_ASSEMBLY.prefix)

  it "resolves logical → prefix + digested" do
    resolver.resolve("application.css").should eq(VFS_CSS_URL)
    resolver.resolve("nope.css").should be_nil
  end

  it "reads asset content without disk" do
    resolver.read("application.css").should eq(compiled_css)
    resolver.read("nope.css").should be_nil
  end
end

describe CRails::VirtualFS do
  before_each do
    CRails::VirtualFS.reset!
    CRails::VirtualFS.embedded_pack = VFS_PACK_DATA
  end

  it "gates standalone mode on pack presence and assets root" do
    CRails::VirtualFS.pack_active?(File.join(VFS_ROOT, "no-app-assets")).should be_true
    CRails::VirtualFS.pack_active?(File.join(VFS_ROOT, "app/assets/stylesheets")).should be_false
    CRails::VirtualFS.pack_active?(File.join(VFS_ROOT, "app")).should be_false
  end

  it "fail-softs a broken embedded pack" do
    CRails::VirtualFS.reset!
    CRails::VirtualFS.embedded_pack = "garbage"
    CRails::VirtualFS.pack_source?.should be_nil
    CRails::VirtualFS.pack_active?(File.join(VFS_ROOT, "no-app-assets")).should be_true
    CRails::VirtualFS.pack_source?.should be_nil # мемо отказа, не источник
    CRails::VirtualFS.reset!
    CRails::VirtualFS.embedded_pack = VFS_PACK_DATA
    CRails::VirtualFS.pack_source?.should_not be_nil
  ensure
    CRails::VirtualFS.reset!
    CRails::VirtualFS.embedded_pack = VFS_PACK_DATA
  end
end

describe CRails::Middleware::Static do
  before_each do
    CRails::VirtualFS.reset!
    CRails::VirtualFS.embedded_pack = VFS_PACK_DATA
  end

  it "serves /assets/* from the pack" do
    response = vfs_call("GET", VFS_CSS_URL)
    response.status_code.should eq(200)
    response.headers["Content-Type"].should eq("text/css; charset=utf-8")
    response.headers["Cache-Control"].should eq("public, max-age=31536000, immutable")
    response.headers["ETag"].should eq("\"#{VFS_PACK.entry(VFS_CSS_URL).not_nil!.etag}\"")
    response.headers["Vary"].should eq("Accept-Encoding")
    response.headers["Content-Encoding"]?.should be_nil
    response.body.should eq(compiled_css)
  end

  it "serves brotli blobs without decompression" do
    response = vfs_call("GET", VFS_CSS_URL, {"Accept-Encoding" => "br, gzip"})
    response.status_code.should eq(200)
    response.headers["Content-Encoding"].should eq("br")
    response.body.to_slice.should eq(VFS_PACK.read_br(VFS_CSS_URL).not_nil!)
    Brotli::Decoder.new.decode(response.body.to_slice).should eq(compiled_css.to_slice)
  end

  it "serves public files from the pack" do
    response = vfs_call("GET", "/favicon.ico")
    response.status_code.should eq(200)
    response.headers["Content-Type"].should eq("image/vnd.microsoft.icon")
    response.body.to_slice.should eq(VFS_FAVICON)
  end

  it "answers HEAD with headers and no body" do
    response = vfs_call("HEAD", VFS_CSS_URL)
    response.status_code.should eq(200)
    response.headers["Content-Length"].should eq(compiled_css.bytesize.to_s)
    response.body.empty?.should be_true
  end

  it "404s unknown /assets/* like Propshaft::Server (no router leak)" do
    response = vfs_call("GET", "/assets/nope-12345678.js")
    response.status_code.should eq(404)
    response.headers["Content-Type"].should eq("text/plain")
    response.body.should eq("Not found")
  end
end

# Глобальный сброс после КАЖДОГО примера: embedded_pack — глобальное
# состояние Static-мидлвари, порядок файлов в прогоне не гарантирован
# (Dir.glob — readdir, не алфавит) — без сброса пак протекает в
# чужие примеры (assets_pipeline prod: default assets_root «app/assets»
# в каталоге шарда не существует → pack-ветка → 404).
Spec.after_each do
  CRails::VirtualFS.reset!
end

Spec.after_suite do
  CRails::VirtualFS.reset!
  FileUtils.rm_r(VFS_ROOT) if Dir.exists?(VFS_ROOT)
end
