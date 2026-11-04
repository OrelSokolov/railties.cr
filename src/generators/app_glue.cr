# App glue — CRails apps compile every app/ dir explicitly (no zeitwerk),
# so generators patch src/app.cr with the requires for the dirs they touch.
# Printed as a thor-style `patch` line (documented CRails extension).

module CRails
  module Generators
    module AppGlue
      # require order: models before controllers (controllers use models),
      # then the leaf dirs.
      ORDER = {"app/models", "app/controllers", "app/jobs", "app/mailers",
               "app/channels", "app/mailboxes", "app/bots", "app/helpers"}

      def self.patch_requires(gen : Base, dir : String) : Nil
        return unless Dir.exists?(dir.split('/').first)
        path = File.join("src", "app.cr")
        return unless File.exists?(path)
        src = File.read(path)
        req = %(require "../#{dir}/**")
        return if src.includes?(req)

        lines = src.lines(chomp: true)
        rank = ORDER.index(dir) || ORDER.size

        # Positions of the existing app/ requires (keeps the ORDER priority:
        # models must compile before the controllers that reference them).
        app_positions = lines.each_index.select { |i|
          lines[i].starts_with?(%(require "../app/))
        }.to_a

        insert_at =
          if lower = app_positions.find { |i|
               existing = lines[i][%r{require "\.\./app/([a-z_]+)/}, 1]? || ""
               (ORDER.index("app/#{existing}") || ORDER.size) > rank
             }
            lower
          elsif !app_positions.empty?
            app_positions.last + 1
          else
            (lines.rindex { |l| l.starts_with?("require ") } || -1) + 1
          end

        lines.insert(insert_at, req)
        gen.say("patch", path)
        File.write(path, lines.join('\n') + "\n") unless gen.pretend?
      end

      # CRails deviation standing in for `rails active_storage:install`:
      # model codegen reads db/schema.yml of the app, so a mailbox app
      # (which compiles active_storage) needs the two framework tables.
      # Idempotent: skipped when an install migration already exists.
      def self.ensure_active_storage_tables(gen : Base) : Nil
        return unless Dir.exists?(File.join("db", "migrate"))
        return if Dir.glob(File.join("db", "migrate", "*_create_active_storage_tables.cr")).any?

        gen.create_file(File.join("db", "migrate", Base.migration_filename("create_active_storage_tables")),
          <<-CODE + "\n")
          class CreateActiveStorageTables < ActiveRecord::Migration
            def change
              create_table :active_storage_blobs do |t|
                t.string :key, null: false
                t.string :filename, null: false
                t.string :content_type
                t.text :metadata
                t.string :service_name, null: false
                t.bigint :byte_size, null: false
                t.string :checksum
                t.timestamps
              end
              add_index :active_storage_blobs, :key, unique: true

              create_table :active_storage_attachments do |t|
                t.string :name, null: false
                t.string :record_type, null: false
                t.bigint :record_id, null: false
                t.bigint :blob_id, null: false
                t.timestamps
              end
              add_index :active_storage_attachments, [:record_type, :record_id], name: "index_active_storage_attachments_on_record"
              add_index :active_storage_attachments, :blob_id
            end
          end
          CODE
      end

      # Insert `req` immediately before an existing require line. Channels
      # need it: `Dir["app/channels/**"]` yields root files before the
      # application_cable/ subdir, so the base classes must be required
      # explicitly first.
      def self.require_before(gen : Base, existing : String, req : String) : Nil
        path = File.join("src", "app.cr")
        return unless File.exists?(path)
        src = File.read(path)
        return if src.includes?(req)
        lines = src.lines(chomp: true)
        idx = lines.index(existing)
        return unless idx
        lines.insert(idx, req)
        gen.say("patch", path)
        File.write(path, lines.join('\n') + "\n") unless gen.pretend?
      end

      # Models compile against active_record_cr and need a DB connection
      # at boot (the Iteration-0 skeleton has neither — model/scaffold
      # generators add both to src/app.cr, like the demo app does).
      def self.ensure_active_record(gen : Base) : Nil
        path = File.join("src", "app.cr")
        return unless File.exists?(path)
        src = File.read(path)
        changed = false

        unless src.includes?(%(require "active_record_cr"))
          src = src.sub(%(require "railties_cr"\n),
            %(require "railties_cr"\nrequire "active_record_cr"\n))
          changed = true
        end

        unless src.includes?("establish_connection")
          anchor = "CRails.application.initialize!"
          block = <<-CODE
            begin
              if (url = ENV["DATABASE_URL"]?)
                ActiveRecord::Base.establish_connection(url)
              elsif File.exists?("config/database.yml")
                ActiveRecord::Base.establish_connection_from_yaml(
                  "config/database.yml", CRails.env.to_s.downcase)
              end
            rescue ex : ActiveRecord::ConnectionNotEstablished
              abort "Database connection failed: \#{ex.message}\\n" \\
                    "Run `bin/crails db:create` and `bin/crails db:migrate` first."
            end

            CODE
          src = src.sub(anchor, block + anchor)
          changed = true
        end

        return unless changed
        gen.say("patch", path)
        File.write(path, src) unless gen.pretend?
      end

      # Framework shards used by the leaf generators (job/channel/mailbox/
      # mailer): added to the app's shard.yml as GitHub deps and resolved
      # by `shards install`, plus the require in src/app.cr. Values carry
      # transitive framework deps (mailbox compiles active_storage).
      SHARDS = {
        "active_job_cr"     => {"active_job_cr"},
        "action_cable_cr"   => {"action_cable_cr"},
        "action_mailer_cr"  => {"action_mailer_cr"},
        "action_mailbox_cr" => {"action_mailbox_cr", "active_storage_cr"},
      }

      # The framework shards published on GitHub (the Gemfile analog):
      # generated apps are standalone — dependencies resolve from tags
      # via `shards install`, exactly like `bundle install` in Rails.
      # Mirrors the distribution shard.yml at the crails repo root; bump
      # the constraints here when releasing new framework tags.
      FRAMEWORK_DEPS = {
        "railties_cr"       => {"OrelSokolov/railties.cr",       "~> 0.1.19"},
        "active_record_cr"  => {"OrelSokolov/active_record.cr",  "~> 0.1.0"},
        "active_job_cr"     => {"OrelSokolov/active_job.cr",     "~> 0.1.1"},
        "action_cable_cr"   => {"OrelSokolov/action_cable.cr",   "~> 0.1.6"},
        "action_mailer_cr"  => {"OrelSokolov/action_mailer.cr",  "~> 0.1.0"},
        "action_mailbox_cr" => {"OrelSokolov/action_mailbox.cr", "~> 0.1.0"},
        "active_storage_cr" => {"OrelSokolov/active_storage.cr", "~> 0.1.5"},
        "action_bot_cr"     => {"OrelSokolov/action_bot.cr",     "~> 0.1.0"},
      }

      # YAML entries (two-space indented) for a set of framework deps —
      # used by the shard.yml templates the generators write.
      def self.framework_dep_yaml(shards : Enumerable(String)) : String
        shards.map { |s|
          github, version = FRAMEWORK_DEPS[s]
          %(  #{s}:\n    github: #{github}\n    version: #{version})
        }.join('\n')
      end

      # Add a framework shard to ./shard.yml (no-op when already present
      # or the file is missing — barebones app skeletons). Returns true
      # when the file changed.
      def self.add_dependency(shard : String) : Bool
        github, version = FRAMEWORK_DEPS[shard]? ||
          abort("ERROR: unknown framework shard #{shard}")
        return false unless File.exists?("shard.yml")
        src = File.read("shard.yml")
        return false if src.lines.any? { |l| l == "  #{shard}:" }

        entry = %(  #{shard}:\n    github: #{github}\n    version: #{version})
        lines = src.lines(chomp: true)
        if idx = lines.index { |l| l == "dependencies:" }
          # Insert at the end of the dependencies block: right before
          # the next top-level key (or EOF).
          insert_at = ((idx + 1)...lines.size).each
            .find { |i| !lines[i].blank? && !lines[i].starts_with?(' ') } ||
            lines.size
          lines.insert(insert_at, entry)
        else
          lines << "" << "dependencies:" << entry
        end
        File.write("shard.yml", lines.join('\n') + "\n")
        true
      end

      # `shards install` — the bundle-install analog; generators run it
      # after touching shard.yml. A failure is a warning, not an abort:
      # the generated files are in place, the user can re-run manually.
      def self.install_shards : Nil
        status = Process.run("shards", ["install"])
        unless status.success?
          STDERR.puts "WARNING: `shards install` failed (exit #{status.exit_code}) — " \
                      "run it manually inside the app"
        end
      end

      # Extra glue beyond the bare require: the mailers previews UI
      # (/rails/mailers, the analog of ActionMailer::Railtie's routes —
      # railties_cr does not depend on action_mailer_cr, so the endpoint
      # self-registers in CRails.dev_endpoints). Preview classes live in
      # spec/mailers/previews/ (glob require is a no-op until created).
      SNIPPETS = {
        "action_mailer_cr" => %(require "action_mailer_cr"
require "../spec/mailers/previews/**"
CRails.dev_endpoints["/rails/mailers"] = ->(ctx : HTTP::Server::Context) { ActionMailer::PreviewServer.serve?(ctx) }),
      }

      def self.ensure_shard(gen : Base, shard : String) : Nil
        return unless deps = SHARDS[shard]?

        # Framework shards land in the app's shard.yml as GitHub deps
        # and resolve via shards install — the app stays standalone.
        if deps.any? { |dep| add_dependency(dep) }
          gen.say("patch", "shard.yml")
          unless gen.pretend?
            gen.say("run", "shards install")
            install_shards
          end
        end

        path = File.join("src", "app.cr")
        return unless File.exists?(path)
        src = File.read(path)
        req = SNIPPETS[shard]? || %(require "#{shard}")
        return if src.includes?(req)
        anchor = %(require "railties_cr"\n)
        return unless src.includes?(anchor)
        src = src.sub(anchor, %(require "railties_cr"\n#{req}\n))
        gen.say("patch", path)
        File.write(path, src) unless gen.pretend?

        ensure_active_storage_config(gen) if deps.includes?("active_storage_cr")
      end

      # Применяет config.active_storage.variant_processor приложения к
      # ActiveStorage.variant_processor до boot — то, что в Rails делает
      # ActiveStorage::Engine в after_initialize (`app.config.
      # active_storage.variant_processor || :mini_magick`). Вызывается,
      # когда генератор вайрит active_storage (mailbox); railties_cr сам
      # не зависит от active_storage_cr, поэтому присваивание живёт в
      # коде приложения.
      def self.ensure_active_storage_config(gen : Base) : Nil
        path = File.join("src", "app.cr")
        return unless File.exists?(path)
        src = File.read(path)
        glue = %(ActiveStorage.variant_processor = CRails.application.config.active_storage.variant_processor)
        return if src.includes?(glue)
        anchor = "CRails.application.initialize!"
        return unless src.includes?(anchor)
        src = src.sub(anchor, "# config.active_storage.variant_processor — как ActiveStorage::Engine\n" \
                          "# after_initialize в Rails (8.1.4: :mini_magick | :vips | :disabled).\n" \
                          "#{glue}\n\n#{anchor}")
        gen.say("patch", path)
        File.write(path, src) unless gen.pretend?
      end
    end
  end
end
