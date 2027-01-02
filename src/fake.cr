# CRails::Fake — fake-режим приложения: throwaway SQLite-база с
# генерированными данными + автологин (devise_cr) на каждый запрос.
# Для просмотра вёрстки БЕЗ логина, сидов и дев-базы — дизайнеру/фронту.
#
# Включение: `bin/<app> fake` (Application#boot мутирует ARGV в serve и
# ставит ENV["CRAILS_FAKE"]=1) или `CRAILS_FRESH=... CRAILS_FAKE=1
# bin/<app> serve`. ENV-контракт (читает и devise_cr — см. автологин):
#   CRAILS_FAKE=1        — режим (ставит команда fake)
#   CRAILS_FAKE_USER_ID  — id юзера автологина (пишет сидер, дефолт 1)
#   CRAILS_FAKE_DB       — url базы (дефолт sqlite3://tmp/fake.sqlite3)
#   CRAILS_FAKE_SEED     — seed PRNG (детерминизм данных)
#   CRAILS_FAKE_FRESH=1  — пересоздать базу на буте (свежие данные)
#   CRAILS_FAKE_PORT     — порт fake-команды по умолчанию (дефолт 9090)
#
# Данные автономны: пулы значений выводятся из КОНСТАНТ моделей
# (fake/vocab.cr — Task::STATUSES и т.п., Rails-конвенция), диалоги
# собираются эвристикой (fake/seeder.cr — таблица с role+body, где role
# «чатовый»), тюнинг через CRails::Fake.configure — ОПЦИОНАЛЕН.

require "file_utils"
require "./fake/faker"
require "./fake/schema_reader"
require "./fake/config"
require "./fake/seeder"
require "./fake/vocab"

module CRails
  module Fake
    @@config = Config.new

    def self.config : Config
      @@config
    end

    def self.configure(&block : Config -> Nil) : Nil
      yield @@config
    end

    def self.mode? : Bool
      ENV["CRAILS_FAKE"]? == "1"
    end

    # Порт fake-сервера по умолчанию (`bin/<app> fake` без -p): ОТДЕЛЬНЫЙ
    # от дев-сервера (config.port, 3000) — процессы живут параллельно,
    # pid-файлы порто-скоупные (tmp/pids/app-<port>.pid), гварды
    # двойного запуска не конфликтуют. ENV["CRAILS_FAKE_PORT"]
    # перекрывает дефолт; явный -p/--port сильнее обоих.
    class_property default_port : Int32 = (ENV["CRAILS_FAKE_PORT"]? || "9090").to_i? || 9090

    def self.db_url : String
      ENV["CRAILS_FAKE_DB"]? || "sqlite3://tmp/fake.sqlite3"
    end

    def self.seed_value : Int64
      (ENV["CRAILS_FAKE_SEED"]? || "20260102").to_i64? || 20260102_i64
    end

    def self.schema_path : String
      ENV["CRAILS_SCHEMA"]? || File.join(CRails.root, "db", "schema.cr")
    end

    # Бут fake-режима (Application#serve, до бинда): подмена соединения
    # на throwaway-базу, создание таблиц из db/schema.cr + сид + баннер.
    # Соединение приложения закрывается establish_connection'ом — запросов
    # в полёте нет, сервер ещё не слушает.
    def self.boot!(port : Int32) : Nil
      establish!
      prepare!
      user = ENV["CRAILS_FAKE_USER_ID"]? || "1"
      STDERR.puts "==> CRails fake mode: #{db_url} (seeded, auto-login user ##{user}) — open http://localhost:#{port}/dashboard"
    end

    def self.establish! : ::DB::Database
      url = db_url
      if url.includes?(":memory:")
        # keyword-конфиг: build_url даёт pool=1 для :memory: (raw URL
        # раздал бы каждому коннекту пула свою приватную базу)
        ActiveRecord::Base.establish_connection(adapter: "sqlite3", database: ":memory:")
      else
        path = url.sub(/\Asqlite3:\/\//, "")
        dir = File.dirname(path)
        FileUtils.mkdir_p(dir) unless dir.empty? || Dir.exists?(dir)
        ActiveRecord::Base.establish_connection(url)
      end
    end

    # Таблицы из db/schema.cr + сид. Тёплый бут: база уже засеяна
    # (маркерная таблица _crails_fake) и нет CRAILS_FAKE_FRESH=1 —
    # пересев пропускается, бут за миллисекунды.
    def self.prepare! : Nil
      path = schema_path
      unless File.exists?(path)
        STDERR.puts "ERROR: fake mode needs #{path} (run `crails db:migrate` first)".colorize.red
        exit 1
      end
      tables = SchemaReader.parse(path)
      db = ActiveRecord::Base.connection
      unless ENV["CRAILS_FRESH"]? == "1" || !seeded?(db)
        read_meta(db)
        return
      end
      seeder = Seeder.new(db, tables, config, seed_value)
      seeder.create_schema
      seeder.seed
      config.after_seed_hook.try(&.call)
      user_id = seeder.users_seeded? ? 1 : 0
      db.exec("DELETE FROM _crails_fake")
      db.exec("INSERT INTO _crails_fake (seed, user_id) VALUES (?, ?)",
        args: [seed_value, user_id.to_i64])
      ENV["CRAILS_FAKE_USER_ID"] = user_id > 0 ? user_id.to_s : "1"
    end

    # Пересев с новым seed (свежие данные без пересоздания файла базы):
    # консоль/скрипты; HTTP-эндпоинта нет — рестарт с CRAILS_FAKE_FRESH=1.
    def self.refresh! : Nil
      ENV["CRAILS_FAKE_SEED"] = Random::Secure.rand(Int64::MAX).to_s
      ENV["CRAILS_FRESH"] = "1"
      prepare!
    end

    private def self.seeded?(db : ::DB::Database) : Bool
      marker = db.query_one?(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '_crails_fake'",
        as: Int32)
      return false unless marker
      db.query_one?("SELECT 1 FROM _crails_fake LIMIT 1", as: Int32) ? true : false
    end

    private def self.read_meta(db : ::DB::Database) : Nil
      if (uid = db.query_one?("SELECT user_id FROM _crails_fake LIMIT 1", as: Int64))
        ENV["CRAILS_FAKE_USER_ID"] = uid > 0 ? uid.to_s : "1"
      end
    end
  end
end
