# CRails::CLI::SslCert + CRails::TcpNodelaySslListener — serve --ssl:
# генерация/переиспользование самоподписанного сертификата (SAN с
# localhost и адресами хоста) и TLS-транспорт HTTP::Server с NODELAY
# до handshake. Пути передаются явно (как в server_pidfile_spec) —
# CRails.root в спек-раннере не установлен.

require "spec"
require "http"
require "openssl"
require "../src/ssl_cert"
require "../src/nodelay_server"
require "file_utils"

describe "CRails::CLI::SslCert" do
  it "generates a self-signed pair and reuses it while fresh" do
    dir = File.join(Dir.tempdir, "crails_ssl_spec_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(dir)
    cert = File.join(dir, "server.pem")
    key = File.join(dir, "server.key")

    generated, path = CRails::CLI::SslCert.ensure_pair(cert, key, "localhost", ["127.0.0.1"])
    generated.should be_true
    path.should eq(cert)
    File.exists?(cert).should be_true
    File.exists?(key).should be_true

    # Переиспользование: файлы не переписываются.
    mtime = File.info(cert).modification_time
    sleep 1.second # mtime имеет секундное разрешение
    regenerated, _ = CRails::CLI::SslCert.ensure_pair(cert, key, "localhost", ["127.0.0.1"])
    regenerated.should be_false
    File.info(cert).modification_time.should eq(mtime)

    FileUtils.rm_rf(dir)
  end

  it "regenerates a corrupt or expiring pair" do
    dir = File.join(Dir.tempdir, "crails_ssl_spec_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(dir)
    cert = File.join(dir, "server.pem")
    key = File.join(dir, "server.key")
    CRails::CLI::SslCert.ensure_pair(cert, key, "localhost", [] of String)

    File.write(cert, "not a certificate")
    CRails::CLI::SslCert.fresh?(cert).should be_false
    regenerated, _ = CRails::CLI::SslCert.ensure_pair(cert, key, "localhost", [] of String)
    regenerated.should be_true
    CRails::CLI::SslCert.fresh?(cert).should be_true

    FileUtils.rm_rf(dir)
  end

  it "covers localhost, the host and loopback in the SAN list" do
    sans = CRails::CLI::SslCert.subject_alt_names("localhost", ["127.0.0.1", "::1"])
    sans.should contain("DNS:localhost")
    sans.should contain("IP:127.0.0.1")
    sans.should contain("IP:0:0:0:0:0:0:0:1") # IPv6 в развёрнутой форме
    sans.split(", ").count("DNS:localhost").should eq(1)

    # DNS-хост попадает в SAN, IP-литерал — без DNS-записи.
    sans = CRails::CLI::SslCert.subject_alt_names("myhost.local", ["192.168.1.5"])
    sans.should contain("DNS:myhost.local")
    sans.should contain("IP:192.168.1.5")
    sans.should_not contain("DNS:192.168.1.5")

    sans = CRails::CLI::SslCert.subject_alt_names("192.168.1.5", [] of String)
    sans.should contain("IP:192.168.1.5")
    sans.should_not contain("DNS:192.168.1.5")

    # Бинд на 0.0.0.0 — wildcard-адрес в SAN не нужен.
    sans = CRails::CLI::SslCert.subject_alt_names("0.0.0.0", ["0.0.0.0", "127.0.0.1"])
    sans.should contain("IP:127.0.0.1")
    sans.should_not contain("IP:0.0.0.0")
  end

  it "writes the host and SANs into the generated certificate" do
    dir = File.join(Dir.tempdir, "crails_ssl_spec_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(dir)
    cert = File.join(dir, "server.pem")
    key = File.join(dir, "server.key")
    CRails::CLI::SslCert.generate(cert, key, "localhost", ["127.0.0.1", "::1"])

    text = IO::Memory.new
    Process.run("openssl", ["x509", "-in", cert, "-noout", "-text"], output: text).success?.should be_true
    body = text.rewind.gets_to_end
    # Формат вывода openssl/LibreSSL различается («CN=localhost» против
    # «CN = localhost», «IP:» против «IP Address:») — проверяем подстроки,
    # одинаковые в обоих.
    body.should contain("Subject: CN")
    body.should contain("Subject Alternative Name")
    body.should contain("DNS:localhost")
    (body.includes?("IP Address:127.0.0.1") || body.includes?("IP:127.0.0.1")).should be_true

    FileUtils.rm_rf(dir)
  end
end

describe "CRails::TcpNodelaySslListener" do
  it "serves HTTPS through HTTP::Server (handshake deferred to handle_client)" do
    dir = File.join(Dir.tempdir, "crails_ssl_spec_#{Random::Secure.hex(4)}")
    FileUtils.mkdir_p(dir)
    cert = File.join(dir, "server.pem")
    key = File.join(dir, "server.key")
    CRails::CLI::SslCert.generate(cert, key, "localhost", ["127.0.0.1"])

    server = CRails::TcpNodelayServer.new do |context|
      context.response.print "ok-tls"
    end
    ctx = OpenSSL::SSL::Context::Server.new
    ctx.certificate_chain = cert
    ctx.private_key = key
    tcp = TCPServer.new("127.0.0.1", 0)
    listener = CRails::TcpNodelaySslListener.new(tcp, ctx)
    listener.start_immediately = false
    server.bind(listener)

    spawn { server.listen }
    begin
      client_ctx = OpenSSL::SSL::Context::Client.new
      client_ctx.verify_mode = OpenSSL::SSL::VerifyMode::NONE
      client = HTTP::Client.new("127.0.0.1", tcp.local_address.as(Socket::IPAddress).port, client_ctx)
      response = client.get("/")
      response.status_code.should eq(200)
      response.body.should eq("ok-tls")
      client.close
    ensure
      server.close
      FileUtils.rm_rf(dir)
    end
  end
end
