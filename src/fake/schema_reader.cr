# CRails::Fake::SchemaReader — runtime-парсер db/schema.cr для fake-режима.
#
# schema.cr — жёсткий построчный DSL, который дампер шарда пишет сам
# (create_table … do |t| / t.<type> "name", default: …, null: false /
# t.index […], unique: true); тот же формат на компиляции разбирает
# кодоген active_record_cr (codegen_runner.cr) — runtime-парсер здесь
# зеркалит его правила. Модели приложения скомпилированы из этой же
# схемы, поэтому созданные таблицы точно совпадают с ожиданиями кодегена.

module CRails
  module Fake
    struct Column
      getter name : String
      getter dsl_type : String
      getter null : Bool
      # Сырой литерал default из DSL (%("queued") / 0 / false) — без
      # кавычек, строкой; сидер кладёт его в пул значений и в DDL.
      getter default : String?
      getter? unique : Bool = false

      def initialize(@name : String, @dsl_type : String,
                     @null : Bool, @default : String?, @unique : Bool = false)
      end
    end

    struct Table
      getter name : String
      getter columns : Array(Column)
      # create_table "x", id: false (schema_migrations) — без pk-колонки.
      getter? has_id : Bool

      def initialize(@name : String, @has_id : Bool, @columns : Array(Column))
      end

      def column(name : String) : Column?
        columns.find { |c| c.name == name }
      end
    end

    class SchemaReader
      CREATE_RE = /^\s*create_table "((?:[^"\\]|\\.)*)"(.*?) do \|t\|/
      COLUMN_RE = /^\s*t\.(\w+) "((?:[^"\\]|\\.)*)"(?:, (.*))?$/
      END_RE    = /^\s*end\s*$/

      # SQLite-тип для DSL-типа (зеркало migrations.cr sql_type, sqlite-
      # ветка). Индексы создаются только для unique-колонок (см. Seeder).
      def self.sqlite_type(dsl : String) : String
        case dsl
        when "string"           then "varchar"
        when "text"             then "text"
        when "integer"          then "integer"
        when "bigint"           then "bigint"
        when "float"            then "float"
        when "decimal"          then "numeric"
        when "boolean"          then "boolean"
        when "datetime"         then "datetime(6)"
        when "time"             then "time(6)"
        when "date"             then "date"
        when "json", "jsonb"    then "json"
        when "uuid"             then "text"
        when "binary"           then "blob"
        else                         "text"
        end
      end

      def self.parse(path : String) : Array(Table)
        tables = [] of Table
        current_name : String? = nil
        current_id = true
        cols = [] of Column
        unique_cols = Set(String).new
        in_table = false
        File.each_line(path) do |line|
          if (m = line.match(CREATE_RE))
            in_table = true
            current_name = m[1]
            current_id = !m[2]?.to_s.includes?("id: false")
            cols = [] of Column
            unique_cols = Set(String).new
            next
          end
          next unless in_table
          if line =~ END_RE
            if (name = current_name)
              # Column — struct: копия из find не мутирует массив, флаг
              # unique вшиваем при сборке таблицы из множества имён.
              tables << Table.new(name, current_id,
                cols.map { |c| Column.new(c.name, c.dsl_type, c.null, c.default,
                                           unique_cols.includes?(c.name)) })
            end
            in_table = false
            current_name = nil
            next
          end
          # t.index ["col"], name: "…", unique: true — однострочная
          # unique-колонка запоминается (составные unique остаются на
          # skip-стратегии сидера).
          if (m = line.match(/^\s*t\.index \[(.*?)\](?:, (.*))?$/))
            opts = m[2]?.to_s
            next unless opts.includes?("unique: true")
            cols_in = m[1].scan(/"((?:[^"\\]|\\.)*)"/).map(&.[1])
            next unless cols_in.size == 1
            unique_cols << cols_in.first.not_nil!
            next
          end
          if (m = line.match(COLUMN_RE))
            dsl, name, rest = m[1], m[2], m[3]?
            next if dsl == "index" || dsl == "check_constraint"
            null, default = parse_options(rest)
            # raw-дефолт: литерал без кавычек
            default = default.try { |d| d.starts_with?('"') ? d[1..-2] : d }
            cols << Column.new(name, dsl, null, default)
          end
        end
        tables
      end

      # Опции хвоста колонки → {nullable, raw default} — правила те же,
      # что у кодегена: null: false последним элементом, числовые
      # limit/precision/scale до default.
      private def self.parse_options(rest : String?) : {Bool, String?}
        return {true, nil} unless rest
        nullable = true
        if rest.ends_with?(", null: false") || rest == "null: false"
          nullable = false
          rest = rest.ends_with?(", null: false") ? rest[0, rest.size - 13] : ""
        end
        while m = rest.match(/\A(?:limit|precision|scale): \d+, /)
          rest = rest[m[0].size..]
        end
        if rest.starts_with?("default: ")
          {nullable, rest["default: ".size..]}
        else
          {nullable, nil}
        end
      end
    end
  end
end
