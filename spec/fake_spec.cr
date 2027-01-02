# Спеки fake-режима (lib/railties_cr/src/fake.cr): детерминизм PRNG,
# уникальность Faker, парсер db/schema.cr (фикстура в rigid-формате
# дампера) и сидер на tmp-SQLite (таблицы, DDL-дефолты, словари, FK,
# unique-колонки). Запуск: из каталога шарда
#   cd lib/railties_cr && crystal spec spec/fake_spec.cr

require "spec"
require "../src/railties_cr"

describe "fake mode" do
  it "is off without CRAILS_FAKE" do
    old = ENV["CRAILS_FAKE"]?
    ENV.delete("CRAILS_FAKE")
    CRails::Fake.mode?.should be_false
    ENV["CRAILS_FAKE"] = old if old
  end

  it "is on with CRAILS_FAKE=1" do
    ENV["CRAILS_FAKE"] = "1"
    CRails::Fake.mode?.should be_true
  ensure
    ENV.delete("CRAILS_FAKE")
  end
end

describe "CRails::Fake::Rng" do
  it "repeats the sequence for the same seed" do
    a = CRails::Fake::Rng.new(42_i64)
    b = CRails::Fake::Rng.new(42_i64)
    10.times { a.next_u32.should eq(b.next_u32) }
  end

  it "differs between seeds" do
    a = CRails::Fake::Rng.new(1_i64)
    b = CRails::Fake::Rng.new(2_i64)
    (0...10).map { a.next_u32 }.should_not eq((0...10).map { b.next_u32 })
  end

  it "keeps int within the range" do
    rng = CRails::Fake::Rng.new("spec")
    50.times do
      v = rng.int(3, 7)
      v.should be >= 3
      v.should be <= 7
    end
  end
end

describe "CRails::Fake::Faker" do
  it "generates unique emails" do
    faker = CRails::Fake::Faker.new(CRails::Fake::Rng.new(7_i64))
    emails = Array.new(30) { faker.unique_email("users.email") }
    emails.uniq.size.should eq(30)
    emails.first.should match(/@example\.com\z/)
  end

  it "does not repeat a unique string, colliding titles get a suffix" do
    faker = CRails::Fake::Faker.new(CRails::Fake::Rng.new(9_i64))
    values = Array.new(30) { faker.unique_string("projects.name") }
    values.uniq.size.should eq(30)
  end

  it "produces 40-char sha and deterministic names" do
    a = CRails::Fake::Faker.new(CRails::Fake::Rng.new(5_i64))
    b = CRails::Fake::Faker.new(CRails::Fake::Rng.new(5_i64))
    a_sha = a.sha
    b_sha = b.sha
    a_sha.size.should eq(40)
    a_sha.should eq(b_sha)
    a.name.should eq(b.name)
  end
end

describe "CRails::Fake::SchemaReader" do
  schema = CRails::Fake::SchemaReader.parse("#{__DIR__}/fixtures/fake_schema.cr")

  it "parses tables and columns" do
    schema.map(&.name).should eq(
      ["widgets", "gadgets", "threads", "thread_messages", "logs", "schema_migrations"])
    widgets = schema.first
    widgets.has_id?.should be_true
    widgets.column("name").not_nil!.null.should be_false
    widgets.column("status").not_nil!.default.should eq("queued")
    widgets.column("email").not_nil!.unique?.should be_true # unique-индекс
    widgets.column("name").not_nil!.unique?.should be_true
    widgets.column("active").not_nil!.default.should eq("true")
  end

  it "marks id: false tables" do
    schema.find { |t| t.name == "schema_migrations" }.not_nil!.has_id?.should be_false
  end

  it "maps dsl types to sqlite types" do
    CRails::Fake::SchemaReader.sqlite_type("string").should eq("varchar")
    CRails::Fake::SchemaReader.sqlite_type("datetime").should eq("datetime(6)")
    CRails::Fake::SchemaReader.sqlite_type("jsonb").should eq("json")
  end
end

describe "CRails::Fake::Seeder" do
  db_path = "#{__DIR__}/../tmp/fake_spec.sqlite3"
  schema = CRails::Fake::SchemaReader.parse("#{__DIR__}/fixtures/fake_schema.cr")

  it "creates tables and seeds rows with vocab, FK coherence and DDL defaults" do
    File.delete(db_path) if File.exists?(db_path)
    db = DB.open("sqlite3://#{db_path}")
    config = CRails::Fake::Config.new
    config.values("widgets", "status", ["alpha", "beta"])
    config.row("widgets", {"name" => "fixed one"} of String => ::DB::Any)
    config.count("gadgets", 5)
    config.count("widgets", 15)
    config.skip("schema_migrations")

    seeder = CRails::Fake::Seeder.new(db, schema, config, 20260102_i64)
    seeder.create_schema
    seeder.seed

    # 15 сгенерированных + 1 фиксированная (id 1)
    db.query_one("SELECT count(*) FROM widgets", as: Int64).should eq(16)
    db.query_one("SELECT name FROM widgets WHERE id = 1", as: String).should eq("fixed one")
    # unique-колонка: имён столько же, сколько строк (дубли пропущены)
    db.query_one("SELECT count(DISTINCT name) FROM widgets", as: Int64).should eq(16)
    # статус из пула конфига
    statuses = db.query_all("SELECT DISTINCT status FROM widgets", as: String)
    statuses.sort.should eq(["alpha", "beta"])
    # FK указывает на существующие id
    gadgets = db.query_one("SELECT count(*) FROM gadgets", as: Int64)
    fks = db.query_all("SELECT gadget_id FROM widgets WHERE gadget_id IS NOT NULL", as: Int64)
    fks.each { |fk| fk.should be >= 1; fk.should be <= gadgets }
    # boolean записан, datetime читается
    db.query_one("SELECT active FROM widgets WHERE id = 1", as: Bool).should be_true
    created = db.query_all("SELECT created_at FROM widgets LIMIT 3", as: Time)
    created.size.should eq(3)
    # DDL-дефолт: runtime-вставка без status (как Project.unassigned)
    db.exec %(INSERT INTO "widgets" ("name", "created_at", "updated_at") VALUES (?, ?, ?)),
      args: ["late insert", Time.utc, Time.utc]
    db.query_one("SELECT status FROM widgets WHERE name = 'late insert'", as: String).should eq("queued")
    db.close
  ensure
    File.delete(db_path) if File.exists?(db_path)
  end

  it "seeds deterministically for the same seed" do
    File.delete(db_path) if File.exists?(db_path)
    db = DB.open("sqlite3://#{db_path}")
    schema2 = CRails::Fake::SchemaReader.parse("#{__DIR__}/fixtures/fake_schema.cr")
    CRails::Fake::Seeder.new(db, schema2, CRails::Fake::Config.new, 77_i64).tap do |s|
      s.create_schema
      s.seed
    end
    first = db.query_one("SELECT name FROM widgets WHERE id = 2", as: String)
    db.close
    File.delete(db_path)

    db = DB.open("sqlite3://#{db_path}")
    CRails::Fake::Seeder.new(db, schema, CRails::Fake::Config.new, 77_i64).tap do |s|
      s.create_schema
      s.seed
    end
    db.query_one("SELECT name FROM widgets WHERE id = 2", as: String).should eq(first)
    db.close
  ensure
    File.delete(db_path) if File.exists?(db_path)
  end

  # Переписки (эвристика role + body): реплики чередуются user → agent
  # телами из банка, тайтл родительского треда — первый вопрос;
  # role-журнал (default "agent" / словарь без user) не пересобирается,
  # значения берутся из словаря «модели» (register_vocab — ручной вызов
  # того же реестра, который в приложении наполняет fake/vocab.cr).
  it "assembles conversations and thread titles, skips role journals" do
    CRails::Fake.register_vocab("logs", "ROLES", ["worker", "reader"])
    File.delete(db_path) if File.exists?(db_path)
    db = DB.open("sqlite3://#{db_path}")
    config = CRails::Fake::Config.new
    config.count("threads", 3)
    config.count("thread_messages", 8)
    config.count("logs", 6)
    seeder = CRails::Fake::Seeder.new(db, schema, config, 20260102_i64)
    seeder.create_schema
    seeder.seed

    rows = db.query_all(
      "SELECT thread_id, role, body FROM thread_messages ORDER BY thread_id, id",
      as: {Int64, String, String})
    rows.should_not be_empty
    rows.group_by(&.[0]).each do |_tid, msgs|
      msgs.each_with_index do |(gid, role, body), i|
        role.should eq(i.even? ? "user" : "agent")
        question, answer = CRails::Fake::Faker::DIALOG[(i // 2 + gid.to_i32) % CRails::Fake::Faker::DIALOG.size]
        body.should eq(i.even? ? question : answer)
      end
    end

    # Тайтл треда — первый вопрос (substr 60); тред без сообщений
    # сохраняет сидер-заголовок (генерённые слова).
    db.query_all(
      "SELECT t.title, (SELECT body FROM thread_messages m WHERE m.thread_id = t.id AND m.role = 'user' ORDER BY m.id LIMIT 1) FROM threads t",
      as: {String, String?}).each do |(title, first)|
      if first
        title.should eq(first[0, 60])
      else
        title.should_not be_empty
      end
    end

    # logs: словарь «модели» (ROLES) без user-ролей — перепиской НЕ стал,
    # значения из словаря, не из generic-пула.
    db.query_all("SELECT DISTINCT role FROM logs", as: String).sort
      .should eq(["reader", "worker"])
    db.close
  ensure
    File.delete(db_path) if File.exists?(db_path)
  end
end
