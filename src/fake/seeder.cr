# CRails::Fake::Seeder — создание таблиц из распарсенной схемы и заполнение
# их фейк-строками. Работает по db/schema.cr + эвристикам по имени/типу
# колонок (приложение уточняет словари через CRails::Fake.configure,
# см. config.cr): значения правдоподобны без единой строки настройки, а
# тюнинг поднимает их до «как настоящие».
#
# INSERT'ы идут типизированными аргументами через драйвер (Time/Bool/
# Int64/String) — чтение моделями round-trip'ится так же, как записи,
# написанные самим ActiveRecord (persistence.cr пишет теми же типами).
# FK-ограничений в SQLite-DDL схемы нет (миграции объявляют только
# индексы), когерентность *_id обеспечивается здесь: FK указывает на
# существующий id целевой таблицы.

module CRails
  module Fake
    class Seeder
      def initialize(@db : ::DB::Database, @tables : Array(Table),
                     @config : Config, seed : Int64)
        @faker = Faker.new(Rng.new(seed))
        # table → total rows (fixed + generic): FK знают диапазон id
        # целей ДО первой вставки — порядок таблиц не важен. Таблицы-
        # переписки (role+body, см. assemble_conversations) получают
        # ×4 строк — треды по 3-4 реплики, а не по одной.
        @counts = {} of String => Int64
        # Пропущенные строки (unique-конфликты составных индексов):
        # молчаливый счётчик, одна строка в лог на таблицу.
        @skipped = Hash(String, Int32).new(0)
        # Таблицы-переписки → колонка-группа (первый FK): реплики
        # распределяются round-robin (value_for), тред без сообщений
        # не остаётся.
        @conv_group = {} of String => String
        @tables.each do |t|
          next if @config.skip.includes?(t.name)
          @counts[t.name] = (fixed_rows(t) + generic_count(t)).to_i64
          if conversation?(t) && (g = conversation_group_col(t))
            @conv_group[t.name] = g.name
          end
        end
      end

      private def fixed_rows(table : Table) : Int32
        @config.rows[table.name]?.try(&.size) || 0
      end

      # Строк на таблицу: явный конфиг → дефолт; переписки — ×4 (треды
      # по 3-4 реплики, а не по одной). Общая для карты FK-диапазонов и
      # цикла вставки.
      private def generic_count(table : Table) : Int32
        @config.counts[table.name]? ||
          (conversation?(table) ? @config.default_count * 4 : @config.default_count)
      end

      def users_seeded? : Bool
        (@counts["users"]? || 0) > 0
      end

      def create_schema : Nil
        @tables.each do |table|
          @db.exec(%(DROP TABLE IF EXISTS "#{table.name}"))
          cols = String.build do |s|
            if table.has_id?
              s << %("id" integer PRIMARY KEY AUTOINCREMENT NOT NULL)
              table.columns.each { |c| s << ", " << column_sql(c) }
            else
              table.columns.each_with_index { |c, i| s << ", " if i > 0; s << column_sql(c) }
            end
          end
          @db.exec(%(CREATE TABLE "#{table.name}" (#{cols})))
          table.columns.select(&.unique?).each do |c|
            @db.exec(%(CREATE UNIQUE INDEX IF NOT EXISTS "idx_fake_#{table.name}_#{c.name}" ON "#{table.name}" ("#{c.name}")))
          end
        end
        @db.exec(%(CREATE TABLE IF NOT EXISTS "_crails_fake" ("seed" bigint NOT NULL, "user_id" integer NOT NULL)))
      end

      private def column_sql(col : Column) : String
        base = %(#{col.name.inspect} #{SchemaReader.sqlite_type(col.dsl_type)})
        base += " DEFAULT #{default_sql(col)}" if (d = default_sql(col))
        base + (col.null ? "" : " NOT NULL")
      end

      # SQL-литерал schema-default (runtime-вставки вида Project.unassigned
      # приходят без колонок и ждут DDL-дефолт, как в миграциях). Строка —
      # в одинарных кавычках, bool — 1/0 (SQLite), JSON-дефолты не
      # поддерживаем (в схемах CRails не встречаются).
      private def default_sql(col : Column) : String?
        d = col.default
        return nil if d.nil? || d.empty?
        case col.dsl_type
        when "boolean"
          d == "true" ? "1" : "0"
        when "integer", "bigint", "float", "decimal"
          d.matches?(/\A-?\d+(\.\d+)?\z/) ? d : nil
        when "json", "jsonb"
          nil
        else
          if d.starts_with?('"') && d.ends_with?('"') && d.size >= 2
            d = d[1..-2]
          end
          "'#{d.gsub('\'', "''")}'"
        end
      end

      def seed : Nil
        @tables.each do |table|
          next if @config.skip.includes?(table.name)
          fixed = @config.rows[table.name]? || [] of Hash(String, ::DB::Any)
          fixed.each_with_index do |row, i|
            complete = build_row(table, i + 1)
            row.each { |k, v| complete[k] = v if table.column(k) || k == "id" }
            prime_unique(table, complete)
            insert_row(table, complete)
          end
          generic = generic_count(table)
          generic.times do |i|
            insert_row(table, build_row(table, fixed.size + i + 1))
          end
        end
        assemble_conversations
        @skipped.each do |table, n|
          STDERR.puts "CRails fake: #{table} — #{n} rows skipped (unique conflicts)"
        end
      end

      # --- переписки (эвристика таблиц role + body) ---------------------
      # Таблица с колонками role и body, где известные значения role
      # «чатовые» (default/пул содержит user/human/customer/client) —
      # это переписка: реплики внутри группы FK чередуются user → agent,
      # тела — связанными парами вопрос/ответ из банка Faker::DIALOG.
      # Таблицы с role-журналами (default "agent" и пр.) не трогаем.
      # Родительский «тред» (таблица chat|thread|conversation|topic|…
      # с title, на которую указывает FK группы) получает title из
      # первого вопроса — как live-конвенция авто-тайтла тредов.
      CONVERSATION_USER_ROLES = %w(user human customer client)
      THREAD_TABLE_RE = /chat|thread|conversation|discussion|topic|dialog/

      private def assemble_conversations : Nil
        @tables.each do |table|
          next if @config.skip.includes?(table.name)
          next unless conversation?(table)
          assemble_dialogue(table)
        end
      end

      # Таблица-переписка: колонки role+body, известные значения role
      # «чатовые» (default схемы / словарь модели / конфиг содержат
      # user/human/customer/client). Журналы с role "agent" и пр. — мимо.
      private def conversation?(table : Table) : Bool
        return false unless table.column("role") && table.column("body")
        known_role_values(table).any? { |v| CONVERSATION_USER_ROLES.includes?(v) }
      end

      # Колонка-группа переписки: первый FK-столбец (chat_id/task_id) —
      # по нему реплики распределяются round-robin и собираются в диалог.
      private def conversation_group_col(table : Table) : Column?
        table.columns.find { |c| c.name != "id" && c.name.ends_with?("_id") }
      end

      # Известные значения role: default схемы + пул из констант модели
      # + пул конфига (пересечение источников, как pick_small).
      private def known_role_values(table : Table) : Array(String)
        vals = [] of String
        if (d = table.column("role").not_nil!.default) && !d.empty?
          vals << d
        end
        vocab_pool(table, "role").try { |p| vals.concat(p) }
        @config.value_pools[{table.name, "role"}]?.try { |p| vals.concat(p) }
        vals
      end

      private def assemble_dialogue(table : Table) : Nil
        group = conversation_group_col(table)
        group_sql = group ? %("#{group.name}") : %(0)
        rows = @db.query_all(
          %(SELECT "id", COALESCE(#{group_sql}, 0) FROM "#{table.name}" ORDER BY #{group_sql}, "id"),
          as: {Int64, Int64})
        counters = Hash(Int64, Int32).new(0)
        rows.each do |(id, gid)|
          n = counters[gid] += 1
          # Сдвиг стартовой пары по номеру треда: заголовки/вопросы
          # распределены, а не начинаются с одного и того же.
          question, answer = Faker::DIALOG[(((n - 1) // 2) + gid.to_i32) % Faker::DIALOG.size]
          role = n.odd? ? "user" : "agent"
          body = n.odd? ? question : answer
          @db.exec(%(UPDATE "#{table.name}" SET "role" = ?, "body" = ? WHERE "id" = ?),
            args: [role, body, id])
        end
        if group && (parent = parent_thread_table(group.name))
          @db.exec(%(UPDATE "#{parent}" SET "title" = COALESCE((
            SELECT substr("body", 1, 60) FROM "#{table.name}"
            WHERE "#{table.name}"."#{group.name}" = "#{parent}"."id"
              AND "role" = 'user' ORDER BY "id" LIMIT 1), "title")))
        end
      end

      private def parent_thread_table(fk : String) : String?
        parent = pluralize(fk.rchop("_id"))
        return nil unless parent.matches?(THREAD_TABLE_RE)
        @tables.any? { |t| t.name == parent && t.column("title") } ? parent : nil
      end

      # Фиксированные значения unique-колонок входят в множество
      # занятых ДО генерации (генератор не повторит email из c.row).
      private def prime_unique(table : Table, row : Hash(String, ::DB::Any)) : Nil
        table.columns.each do |c|
          @faker.mark_used("#{table.name}.#{c.name}", row[c.name]) if c.unique?
        end
      end

      private def insert_row(table : Table, row : Hash(String, ::DB::Any)) : Nil
        cols = (table.has_id? ? ["id"] : [] of String) + table.columns.map(&.name)
        present = cols.select { |c| row.has_key?(c) }
        return if present.empty?
        sql = %(INSERT INTO "#{table.name}" (#{present.map { |c| %("#{c}") }.join(", ")}) VALUES (#{present.map { "?" }.join(", ")}))
        args = present.map { |c| row[c].as(::DB::Any) }
        begin
          @db.exec(sql, args: args)
        rescue ex : SQLite3::Exception
          # Составные unique-индексы и редкие коллизии — строку тихо
          # пропускаем (версточному серверу пара строк не критична),
          # счётчик уходит в сводку seed.
          @skipped[table.name] += 1
        end
      end

      # Полная строка таблицы: id + значение каждой колонки по эвристикам
      # (proc/пул конфига → FK → имя колонки → тип).
      private def build_row(table : Table, index : Int32) : Hash(String, ::DB::Any)
        row = {} of String => ::DB::Any
        row["id"] = index.to_i64 if table.has_id?
        table.columns.each do |col|
          row[col.name] = value_for(table, col, index)
        end
        row
      end

      private def value_for(table : Table, col : Column, index : Int32) : ::DB::Any
        if (block = @config.procs[{table.name, col.name}]?)
          return block.call(@faker.rng, index)
        end

        name = col.name
        case col.dsl_type
        when "boolean"
          return @faker.rng.bool(0.85)
        when "integer", "bigint"
          if name.ends_with?("_id") && name != "id"
            # Колонка-группа переписки: реплики round-robin — каждый
            # тред гарантированно получает сообщения, распределение
            # равномерное (случайный FK оставлял треды пустыми).
            if @conv_group[table.name]? == name
              total = @counts[pluralize(name.rchop("_id"))]? || 0_i64
              return 1_i64 if total == 0
              return ((index.to_i64 - 1) % total) + 1
            end
            return fk_value(name, col)
          end
          return int_value(name, col)
        when "float", "decimal"
          return @faker.rng.next_float * 100
        when "date", "datetime", "time"
          case name
          when "created_at"
            return @faker.time_back(540)
          when "updated_at"
            # «Последний час», а не равномерные 0..48h: today-фильтры
            # («закрыта сегодня», таймлайны активности) живые в любое
            # время суток — глубокой ночью равномерный разброс почти не
            # попадает в «сегодня».
            return Time.utc - @faker.rng.int(0, 60).to_i32.minutes
          else
            return @faker.time_back(90)
          end
        when "json", "jsonb"
          return @faker.rng.bool(0.5) ? "[]" : "{}"
        else
          string_value(table, col, index)
        end
      end

      # --- целочисленные ------------------------------------------------

      private def int_value(name : String, col : Column) : ::DB::Any
        case name
        when "attempt", "version", "seq", "retries", "priority", "concurrency"
          @faker.rng.int(0, 5)
        when .includes?("count"), .includes?("size"), .includes?("bytes"),
             .includes?("additions"), .includes?("deletions"),
             .includes?("duration")
          @faker.rng.int(0, 2000)
        when "fail_reason"
          # enum-подобные int-категории: NULL читается моделями как nil
          col.null && @faker.rng.bool(0.6) ? nil : @faker.rng.int(0, 4)
        else
          col.null && @faker.rng.bool(0.08) ? nil : @faker.rng.int(0, 50)
        end
      end

      # FK: project_id → случайный существующий id таблицы projects.
      # Ссылки на таблицу юзеров тяготеют к id 1 (залогиненный фейк-юзер)
      # — скоупы current_user не пустуют. Целевой таблицы нет в схеме —
      # маленький id (ограничений FK в SQLite нет, любые значения безопасны).
      private def fk_value(name : String, col : Column) : ::DB::Any
        return nil if col.null && @faker.rng.bool(0.2)
        target = pluralize(name.rchop("_id"))
        total = @counts[target]?
        if total.nil? || total == 0
          return 1_i64
        end
        if target == "users" && @faker.rng.bool(@config.user_fk_bias)
          return 1_i64
        end
        @faker.rng.int(1, total.to_i32)
      end

      private def pluralize(word : String) : String
        if word.ends_with?('y') && !word.empty? &&
           !"aeiou".includes?(word[word.size - 2]? || 'a')
          word.rchop('y') + "ies"
        else
          word + "s"
        end
      end

      # --- строки -------------------------------------------------------

      # Пул из констант модели (CRails::Fake.app_vocab, fake/vocab.cr):
      # кандидаты-имена — формы множественного числа имени колонки
      # (полного стема и последнего сегмента: status → STATUSES,
      # task_type → TYPES, close_reason → CLOSE_REASONS). Только для
      # string-колонок (вызывается из string_value).
      private def vocab_pool(table : Table, column : String) : Array(String)?
        vocab = CRails::Fake.app_vocab[table.name]?
        return nil unless vocab
        stems = [column]
        stems << column.split('_').last if column.includes?('_')
        stems.each do |stem|
          up = stem.upcase
          {"S", "ES", "IES"}.each do |suffix|
            if (pool = vocab["#{up}#{suffix}"]?)
              return pool
            end
          end
        end
        nil
      end

      private def string_value(table : Table, col : Column, index : Int32) : ::DB::Any
        name = col.name
        scope = "#{table.name}.#{name}"

        # шифрованные атрибуты (api_key и пр.): сырой текст в БД геттер
        # расшифрует в мусор — NULL безопасен (nullable по валидации)
        return nil if col.null && name.matches?(/api_key|password|secret/)

        return @faker.unique_email(scope) if name == "email"
        if col.unique?
          return @faker.unique_email(scope) if name == "email"
          return @faker.unique_string(scope)
        end

        # Пул из КОНСТАНТ модели (Task::STATUSES и пр. — Rails-конвенция):
        # приоритет НИЖЕ конфига приложения (values), ВЫШЕ эвристик.
        if (pool = vocab_pool(table, name))
          return @faker.rng.pick(pool)
        end

        case name
        when .matches?(/(_sha|sha)\z/)
          @faker.sha
        when "token", "key"
          @faker.token
        when "name", "author", "external_login", "full_name"
          @faker.name
        when "title", "label", "subject"
          @faker.title
        when "filename"
          "#{@faker.word}.txt"
        when "default_branch"
          "main"
        when "gradient_from", "gradient_to"
          "##{@faker.hex(6)}"
        when .matches?(/url\z/), "href", "link"
          @faker.url
        when .matches?(/path\z/)
          @faker.path
        when .matches?(/(body|goal|summary|description|payload|content|patch|diff_text|comments|notes|input|output|question|answer|args|metadata|error|text)\z/)
          @faker.paragraph
        when "status", "state"
          return pick_status(table, col)
        when .matches?(/(kind|type|role|source|side|placement|topic|os|provider|visibility|theme|mode|layout|display)\z/)
          return pick_small(table, col)
        else
          return nil if col.null && @faker.rng.bool(0.08)
          @faker.sentence
        end
      end

      # Пул значений для статус-колонки: конфиг приложения → (default из
      # схемы + общий пул). Дефолт схемы часто легаси (tasks.status
      # "inbox"), поэтому он не единственный вариант.
      private def pick_status(table : Table, col : Column) : ::DB::Any
        pool = @config.value_pools[{table.name, col.name}]?
        return @faker.rng.pick(pool) if pool
        base = %w(active pending done)
        if (d = col.default) && !d.empty? && !base.includes?(d)
          base = [d] + base
        end
        @faker.rng.pick(base)
      end

      # kind/type/…-колонки: конфиг → default схемы → маленький общий пул.
      private def pick_small(table : Table, col : Column) : ::DB::Any
        pool = @config.value_pools[{table.name, col.name}]?
        return @faker.rng.pick(pool) if pool
        if (d = col.default) && !d.empty?
          return d
        end
        @faker.rng.pick(%w(primary secondary))
      end
    end
  end
end
