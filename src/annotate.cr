# `crails annotate` — the annotate-gem analog: refresh the
# `# == Schema Information` comment block at the top of every model in
# app/models/ from db/schema.cr (the single source of truth the attribute
# codegen reads; `crails db:migrate` / `db:rollback` / `db:schema:dump`
# refresh it after touching the schema).
#
# Model → table resolution mirrors the ActiveRecord codegen (base.cr
# `macro finished` + codegen_runner.cr): a `set_table_name` override
# wins, else the pluralized underscore of the class's LAST name segment;
# STI subclasses take their concrete model superclass's table (one
# level, same as the codegen). Primary key: `set_primary_key` or "id"
# (schema.cr omits the implicit serial pk — it is synthesized back).

require "./build"

module CRails
  module CLI
    module Annotate
      START_MARKER = "# == Schema Information"

      # A `class NAME < SUPER` declaration found in app/models/**.
      # `table`/`primary_key` hold `set_table_name`/`set_primary_key`
      # overrides parsed from the same file.
      record ModelDecl, file : String, name : String, abstract : Bool,
        superclass : String, table : String?, primary_key : String?

      # One table of the parsed db/schema.cr: columns + indexes. The pk
      # column of a serial pk is NOT in the DSL (schema.rb style) — it is
      # synthesized at render time.
      record Column, name : String, type : String, nullable : Bool, default : String?
      record Index, name : String, columns : Array(String), unique : Bool, where : String?
      record Table, columns : Array(Column), indexes : Array(Index)

      CLASS_DECL = /^\s*(abstract\s+)?class\s+([A-Z][A-Za-z0-9_]*(?:::[A-Z][A-Za-z0-9_]*)*)\s+<\s*([A-Z][A-Za-z0-9_:]*)/

      def self.run(argv : Array(String), io : IO = STDOUT) : Nil
        if argv.any? { |a| {"--help", "-h"}.includes?(a) }
          io.puts usage
          return
        end
        Build.ensure_app

        schema_path = ENV["CRAILS_SCHEMA"]? || "db/schema.cr"
        abort "ERROR: #{schema_path} not found (run `crails db:schema:dump` first)" unless File.exists?(schema_path)

        files = Dir.glob(File.join("app", "models", "**", "*.cr")).sort
        abort "ERROR: no models in app/models/" if files.empty?

        schema = parse_schema(schema_path)

        # Pass 1: every declaration in app/models (the superclass map).
        decls_by_file = {} of String => Array(ModelDecl)
        models = {} of String => ModelDecl
        files.each do |file|
          decls = parse_file(file)
          decls_by_file[file] = decls
          decls.each { |d| models[d.name] = d }
        end

        # Pass 2: annotate each file's first concrete model.
        files.each do |file|
          target = decls_by_file[file].find { |d| concrete?(d, models) }
          next unless target # abstract bases / non-model files (app glue)

          table = table_for(target, models)
          unless entry = schema[table]?
            io.puts %(Unable to annotate #{file}: table "#{table}" not found in #{schema_path})
            next
          end

          content = File.read(file)
          annotated = apply_annotation(content, render(table, entry, target.primary_key || "id"))
          if annotated == content
            io.puts "Unchanged #{file}"
          else
            File.write(file, annotated)
            io.puts "Annotated #{file}"
          end
        end
      end

      def self.usage : String
        <<-TEXT
        Usage: crails annotate

        Refresh the `# == Schema Information` comment block at the top of
        every model in app/models/ from db/schema.cr (the annotate-gem
        analog). Re-running replaces the previous block in place.

        db/schema.cr is refreshed by `crails db:migrate` / `crails db:rollback`
        / `crails db:schema:dump`; CRAILS_SCHEMA=path overrides its location.
        TEXT
      end

      # --- schema.cr parsing -----------------------------------------------------

      # Line-wise parse of the dumped DSL — the same rigid format
      # codegen_runner.cr parses (one column per line, fixed option
      # order: limit/precision/scale, then default, then null).
      def self.parse_schema(path : String) : Hash(String, Table)
        tables = {} of String => Table
        columns = [] of Column
        indexes = [] of Index

        File.each_line(path) do |line|
          if m = line.match(/^\s*create_table "((?:[^"\\]|\\.)*)"(?:, id: false)?, force: :cascade do \|t\|/)
            columns = [] of Column
            indexes = [] of Index
            tables[m[1]] = Table.new(columns, indexes)
            next
          end

          if m = line.match(/^\s*t\.index \[(.*?)\], name: "((?:[^"\\]|\\.)*)"(, unique: true)?(?:, where: "((?:[^"\\]|\\.)*)")?/)
            indexes << Index.new(m[2].not_nil!, unquote_all(m[1].not_nil!),
              !m[3]?.nil?, m[4]?)
            next
          end

          m = line.match(/^\s*t\.(\w+) "((?:[^"\\]|\\.)*)"(?:, (.*))?$/)
          next unless m
          dsl, name, rest = m[1], m[2], m[3]?
          next if dsl == "check_constraint" # not a column
          nullable, default = parse_options(rest)
          columns << Column.new(name.not_nil!, dsl.not_nil!, nullable, default)
        end
        tables
      end

      # "a", "b" → ["a", "b"] (quoted column list of a t.index line).
      private def self.unquote_all(src : String) : Array(String)
        cols = [] of String
        rest = src
        while m = rest.match(/"((?:[^"\\]|\\.)*)"/)
          cols << m[1].not_nil!
          rest = m.post_match
        end
        cols
      end

      # Trailing column options → {nullable, default literal} (the fixed
      # dumper order; mirrors codegen_runner.parse_options).
      private def self.parse_options(rest : String?) : {Bool, String?}
        return {true, nil} unless rest
        nullable = true
        # the options part starts after ", " — a lone "null: false" has no
        # leading comma (e.g. t.string "title", null: false)
        if rest.ends_with?(", null: false") || rest == "null: false"
          nullable = false
          rest = rest.ends_with?(", null: false") ? rest[0, rest.size - ", null: false".size] : ""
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

      # --- model discovery -----------------------------------------------------

      private def self.parse_file(file : String) : Array(ModelDecl)
        code_lines = File.read(file).lines.reject { |l| l.lstrip.starts_with?("#") }
        code = code_lines.join("\n") # join with \n: lines are chomped, a bare join would glue tokens
        table = string_arg(code, "set_table_name")
        primary_key = string_arg(code, "set_primary_key")
        decls = [] of ModelDecl
        code_lines.each do |line|
          next unless m = line.match(CLASS_DECL)
          decls << ModelDecl.new(
            file: file,
            name: m[2].not_nil!,
            abstract: !m[1]?.nil?,
            superclass: m[3].not_nil!,
            table: table,
            primary_key: primary_key)
        end
        decls
      end

      # set_table_name "posts" → "posts" (first occurrence in the file).
      private def self.string_arg(code : String, macro_name : String) : String?
        return nil unless m = code.match(/#{macro_name}\s+["']([^"']+)["']/)
        m[1]?
      end

      # ApplicationRecord / ActiveRecord::Base (or a namespaced
      # Admin::ApplicationRecord analog) terminates the superclass walk.
      private def self.model_base?(superclass : String) : Bool
        superclass == "ApplicationRecord" ||
          superclass == "ActiveRecord::Base" ||
          superclass.ends_with?("::ApplicationRecord")
      end

      # The declaration's superclass chain (through app/models classes)
      # reaches a model base — abstract intermediates (ApplicationRecord)
      # count as chain steps but are not annotation targets themselves.
      private def self.reaches_base?(decl : ModelDecl, models : Hash(String, ModelDecl)) : Bool
        visited = Set(String).new
        current = decl
        while current
          return false if visited.includes?(current.name)
          visited << current.name
          return true if model_base?(current.superclass)
          current = models[current.superclass]?
        end
        false
      end

      # A model to annotate: non-abstract and chained to a model base.
      private def self.concrete?(decl : ModelDecl, models : Hash(String, ModelDecl)) : Bool
        !decl.abstract && reaches_base?(decl, models)
      end

      # set_table_name override, else the codegen convention (concrete
      # model superclass's table for one-level STI, own name otherwise).
      private def self.table_for(decl : ModelDecl, models : Hash(String, ModelDecl)) : String
        return decl.table.not_nil! if decl.table
        if (s = decl.superclass) && !model_base?(s) && (sup = models[s]?) && concrete?(sup, models)
          return sup.table || sup.name.split("::").last.underscore.pluralize
        end
        decl.name.split("::").last.underscore.pluralize
      end

      # --- rendering ------------------------------------------------------------

      # The block, in the annotate-gem shape:
      #
      #   # == Schema Information
      #   #
      #   # Table name: projects
      #   #
      #   #  id         :integer  not null, primary key
      #   ...
      #   #
      #   # Indexes
      #   #
      #   #  index_projects_on_name  (name) UNIQUE
      #   #
      private def self.render(table : String, entry : Table, pk : String) : String
        columns = entry.columns
        # the serial pk is not in the DSL (schema.rb style) — synthesize
        # it back, like Rails' annotate renders the implicit id
        unless columns.any? { |c| c.name == pk }
          columns = [Column.new(pk, "bigint", false, nil)] + columns
        end
        name_w = columns.map(&.name.size).max
        type_w = columns.map(&.type.size).max

        lines = [START_MARKER, "#", "# Table name: #{table}", "#"]
        columns.each do |c|
          mods = [] of String
          if lit = default_literal(c.type, c.default)
            mods << "default(#{lit})"
          end
          mods << "not null" unless c.nullable
          mods << "primary key" if c.name == pk
          line = "#  #{c.name.ljust(name_w)} :#{c.type.ljust(type_w)}"
          line = mods.empty? ? line.rstrip : "#{line}  #{mods.join(", ")}"
          lines << line
        end

        unless entry.indexes.empty?
          idx_w = entry.indexes.map(&.name.size).max
          lines << "#"
          lines << "# Indexes"
          lines << "#"
          entry.indexes.each do |i|
            desc = "(#{i.columns.join(", ")})"
            desc += " UNIQUE" if i.unique
            if where = i.where
              desc += " WHERE #{where}" unless where.empty?
            end
            lines << "#  #{i.name.ljust(idx_w)}  #{desc}"
          end
        end
        lines << "#"
        lines.join("\n")
      end

      # DSL default literal (SchemaDumper.default_literal vocabulary) →
      # annotation literal: `default: "pending"` → default("pending");
      # ints/bools keep their value; `[] of Int64` (jsonb) → default([]);
      # expression defaults (now()) are never dumped, and nextval ones
      # belong to the omitted serial pk.
      private def self.default_literal(dsl : String, lit : String?) : String?
        return nil if lit.nil? || lit.empty?
        case dsl
        when "integer", "bigint"
          lit.match(/\A-?\d+\z/) ? lit : nil
        when "float"
          lit.match(/\A-?\d+(\.\d+)?\z/) ? lit : nil
        when "boolean"
          lit == "true" || lit == "false" ? lit : nil
        when "json", "jsonb"
          case lit
          when "[] of Int64", %(JSON.parse("[]")), %(::JSON.parse("[]")) then "[]"
          when "{}", %(JSON.parse("{}")), %(::JSON.parse("{}"))          then "{}"
          else nil
          end
        else # string, text, uuid: the DSL literal is already a Crystal literal
          (lit.starts_with?('"') && lit.ends_with?('"') && lit.size >= 2) ? lit : nil
        end
      end

      # --- rewriting --------------------------------------------------------------

      # Drop a previously generated block: the leading comment run from
      # the marker line to the last `#` line, plus one separator blank
      # line. Non-comment first lines (plain models) leave content as-is.
      # split('\n', remove_empty: false) is the lossless inverse of
      # join("\n") — String#lines chomps and would eat the file's
      # trailing newline on reconstruction.
      private def self.strip_annotation(content : String) : String
        return content unless content.starts_with?(START_MARKER)
        lines = content.split('\n', remove_empty: false)
        last = 0
        (1...lines.size).each do |i|
          break unless lines[i].starts_with?("#")
          last = i
        end
        rest = lines[(last + 1)..]
        rest.shift if rest[0]? == ""
        rest.join("\n")
      end

      # Fresh block at the top, one blank line separator, then the file.
      private def self.apply_annotation(content : String, block : String) : String
        "#{block}\n\n#{strip_annotation(content)}"
      end
    end
  end
end
