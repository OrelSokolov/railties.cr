# CRails::CLI::SslCert — самоподписанный сертификат для `serve --ssl`.
#
# Браузеры отдают getUserMedia (микрофон/камера) только secure origin
# (HTTPS или localhost), поэтому дев-серверу нужен TLS без внешних
# прокси: флаг `--ssl` биндит TLS-листенеры и при отсутствии файлов
# генерит пару openssl-бинарем (как git-хостинг сайта зовёт git).
# Живёт в tmp/ssl/, переиспользуется пока свеж (30+ дней до конца
# 825-дневного срока — потолок iOS: длиннее iOS молча не доверяет даже
# вручную добавленному сертификату). SAN всегда включает localhost,
# все адреса хоста и loopback — предупреждение браузера при первом
# визите закрывается один раз («Подробнее → Перейти»).
#
# Пользовательские --ssl-cert/--ssl-key используются как есть: генерация
# и проверки только для автопути.
module CRails
  module CLI
    module SslCert
      extend self

      class Error < ::Exception; end

      # 825 дней — максимум, который iOS Trust Settings считают валидным
      # для вручную доверенного сертификата; длиннее iOS отклоняет.
      DAYS = 825

      # Переиспользуем сертификат, пока до истечения больше 30 дней.
      CHECKEND_SECS = 30 * 24 * 3600

      # Готовая пара (exist + свежая) — reuse; иначе генерация обеих.
      # Возвращает {generated?, cert_path}.
      def ensure_pair(cert_path : String, key_path : String,
                      host : String, ips : Array(String)) : {Bool, String}
        if File.exists?(cert_path) && File.exists?(key_path) && fresh?(cert_path)
          return {false, cert_path}
        end
        generate(cert_path, key_path, host, ips)
        {true, cert_path}
      end

      # Автоимя файлов сертификата по хосту: tmp/ssl/<host>.pem — у каждого
      # -b свой SAN (сертификат localhost'а не переиспользуется для LAN-IP:
      # у телефона было бы «имя не совпадает» поверх предупреждения).
      def default_paths(root : String, host : String) : {String, String}
        safe = host.gsub(/[^A-Za-z0-9._-]/, "_")
        dir = File.join(root, "tmp", "ssl")
        {File.join(dir, "#{safe}.pem"), File.join(dir, "#{safe}.key")}
      end

      # openssl x509 -checkend: exit 0 — сертификат живёт дольше 30 дней
      # (парсинг дат не нужен, формат вывода openssl не стабилен).
      def fresh?(cert_path : String) : Bool
        Process.run(find_openssl, ["x509", "-in", cert_path, "-noout",
          "-checkend", CHECKEND_SECS.to_s]).success?
      rescue
        false
      end

      def generate(cert_path : String, key_path : String,
                   host : String, ips : Array(String)) : Nil
        Dir.mkdir_p(File.dirname(cert_path))
        Dir.mkdir_p(File.dirname(key_path))
        config_path = cert_path + ".cnf"
        File.write(config_path, build_config(host, subject_alt_names(host, ips)))
        stdout_buf = IO::Memory.new
        stderr_buf = IO::Memory.new
        ok = Process.run(find_openssl, ["req", "-x509", "-newkey", "rsa:2048",
          "-sha256", "-nodes", "-days", DAYS.to_s,
          "-keyout", key_path, "-out", cert_path, "-config", config_path],
          output: stdout_buf, error: stderr_buf).success?
        File.delete(config_path) rescue nil
        unless ok
          File.delete(cert_path) rescue nil
          File.delete(key_path) rescue nil
          raise Error.new("openssl req failed: #{stderr_buf.rewind.inspect}\n#{stdout_buf.rewind.inspect}")
        end
      end

      # SAN: DNS:localhost + DNS-хост (если не IP-литерал) + все IP хоста
      # (IPv6 — в развёрнутой форме: openssl SAN «IP:::1» не парсит).
      # Loopback добавляем всегда — бинд на 0.0.0.0 резолвит пустоту.
      def subject_alt_names(host : String, ips : Array(String)) : String
        sans = ["DNS:localhost"]
        sans << "DNS:#{host}" unless host == "localhost" || ip_literal?(host)
        sans << "IP:#{canonical_ip(host)}" if ip_literal?(host) && host != "0.0.0.0"
        ips.each do |ip|
          next if ip == "0.0.0.0"
          sans << "IP:#{ip.includes?(":") ? expand_ipv6(ip) : ip}"
        end
        sans << "IP:127.0.0.1"
        sans << "IP:#{expand_ipv6("::1")}" # та же развёрнутая форма, что у ips
        sans.uniq.join(", ")
      end

      private def build_config(host : String, sans : String) : String
        # CN для IP-хоста — сам IP (браузеры сверяют SAN, CN — косметика).
        <<-CNF
        [req]
        prompt = no
        distinguished_name = dn
        x509_extensions = v3

        [dn]
        CN = #{host == "0.0.0.0" ? "localhost" : host}

        [v3]
        subjectAltName = #{sans}
        basicConstraints = critical,CA:FALSE
        keyUsage = critical,digitalSignature,keyEncipherment
        extendedKeyUsage = serverAuth
        CNF
      end

      private def find_openssl : String
        Process.find_executable("openssl") || "/usr/bin/openssl"
      end

      private def ip_literal?(host : String) : Bool
        Socket::IPAddress.new(host, 1) # invalid-адрес → Socket::Error
        true
      rescue Socket::Error | ArgumentError
        false
      end

      # «::1»/«fe80::1» → полная 8-групповая форма (openssl SAN).
      private def canonical_ip(host : String) : String
        host.includes?(":") ? expand_ipv6(host) : host
      end

      private def expand_ipv6(ip : String) : String
        head, tail = ip.split("::", 2)
        lead = head.empty? ? [] of String : head.split(":").reject(&.empty?)
        trail = tail.empty? ? [] of String : tail.split(":").reject(&.empty?)
        pad = 8 - lead.size - trail.size
        (lead + Array.new(pad, "0") + trail).join(":") # «::1» → 0:0:0:0:0:0:0:1
      end
    end
  end
end
