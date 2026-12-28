# `crails annotate` spec: the annotate-gem behavior analog — schema
# comment blocks at the top of app/models from db/schema.cr.
#
# Documented deviations from the Ruby gem (same as the codegen's):
# - Crystal literal syntax in defaults: default("pending"), not default('pending')
# - types are the db/schema.cr DSL vocabulary (integer/bigint/datetime/…)
# - the serial pk is absent from the DSL (schema.rb style) and is
#   synthesized back at render time
# - model discovery is a text scan of app/models (no class loading):
#   `class X < ApplicationRecord` chains, one-level STI table sharing

require "spec"
require "file_utils"
require "../src/railties_cr"
require "../src/annotate"

def in_annotate_app(name : String, &)
  dir = File.join("tmp", "spec_apps", name)
  FileUtils.rm_rf(dir)
  FileUtils.mkdir_p(File.join(dir, "app", "models"))
  FileUtils.mkdir_p(File.join(dir, "db"))
  FileUtils.mkdir_p(File.join(dir, "src"))
  File.write(File.join(dir, "shard.yml"), "name: tmp_app\n")
  File.write(File.join(dir, "src", "app.cr"), "# tmp\n")
  old = Dir.current
  Dir.cd(dir)
  begin
    yield dir
  ensure
    Dir.cd(old)
    FileUtils.rm_rf(dir)
  end
end

def run_annotate : String
  io = IO::Memory.new
  CRails::CLI::Annotate.run([] of String, io)
  io.to_s
end

describe CRails::CLI::Annotate do
  it "writes the schema block at the top of a model" do
    in_annotate_app("annotate_basic") do
      File.write("db/schema.cr", <<-CODE)
        # This file is auto-generated from the current state of the database.
        ActiveRecord::Schema[8.1].define(version: 2026_12_28_000000) do
          create_table "projects", force: :cascade do |t|
            t.string "name", null: false
            t.string "ci_status", default: "pending"
            t.float "score", default: 0.5
            t.datetime "created_at", null: false
            t.index ["name"], name: "index_projects_on_name", unique: true
          end
        end
        CODE
      File.write("app/models/project.cr",
        "class Project < ApplicationRecord\n  validates :name, presence: true\nend\n")

      run_annotate.should contain("Annotated app/models/project.cr")

      expected = <<-BLOCK
        # == Schema Information
        #
        # Table name: projects
        #
        #  id         :bigint    not null, primary key
        #  name       :string    not null
        #  ci_status  :string    default("pending")
        #  score      :float     default(0.5)
        #  created_at :datetime  not null
        #
        # Indexes
        #
        #  index_projects_on_name  (name) UNIQUE
        #
        BLOCK
      File.read("app/models/project.cr").should eq(
        expected + "\n\nclass Project < ApplicationRecord\n  validates :name, presence: true\nend\n")
    end
  end

  it "is idempotent and refreshes the block on schema changes" do
    in_annotate_app("annotate_refresh") do
      File.write("db/schema.cr", <<-CODE)
        ActiveRecord::Schema[8.1].define(version: 2026_12_28_000000) do
          create_table "tasks", force: :cascade do |t|
            t.string "title", null: false
            t.index ["title"], name: "index_tasks_on_title"
          end
        end
        CODE
      model = "class Task < ApplicationRecord\nend\n"
      File.write("app/models/task.cr", model)

      run_annotate.should contain("Annotated app/models/task.cr")
      annotated = File.read("app/models/task.cr")

      run_annotate.should contain("Unchanged app/models/task.cr")
      File.read("app/models/task.cr").should eq(annotated)

      File.write("db/schema.cr", <<-CODE)
        ActiveRecord::Schema[8.1].define(version: 2026_12_28_000001) do
          create_table "tasks", force: :cascade do |t|
            t.string "title", null: false
            t.text "goal"
          end
        end
        CODE
      run_annotate.should contain("Annotated app/models/task.cr")

      refreshed = File.read("app/models/task.cr")
      refreshed.should contain("#  goal  :text")
      refreshed.should_not contain("index_tasks_on_title") # stale index dropped
      refreshed.scan(CRails::CLI::Annotate::START_MARKER).size.should eq(1) # single block
      refreshed.should end_with("\n\n" + model)
    end
  end

  it "resolves conventions, overrides and STI; skips non-models" do
    in_annotate_app("annotate_resolve") do
      File.write("db/schema.cr", <<-CODE)
        ActiveRecord::Schema[8.1].define(version: 2026_12_28_000000) do
          create_table "inbox_entries", force: :cascade do |t|
            t.text "payload"
          end
          create_table "tasks", force: :cascade do |t|
            t.string "title", null: false
          end
          create_table "legacy_posts", id: false, force: :cascade do |t|
            t.string "code", null: false
            t.text "body"
          end
        end
        CODE

      File.write("app/models/application_record.cr",
        "abstract class ApplicationRecord < ActiveRecord::Base\nend\n")
      File.write("app/models/inbox_entry.cr",
        "class InboxEntry < ApplicationRecord\nend\n")
      File.write("app/models/task.cr",
        "class Task < ApplicationRecord\nend\n")
      File.write("app/models/special_task.cr",
        "class SpecialTask < Task\nend\n")
      File.write("app/models/legacy_thing.cr",
        %(class LegacyThing < ApplicationRecord\n  set_table_name "legacy_posts"\n  set_primary_key "code"\nend\n))
      File.write("app/models/helper.cr", "module ModelHelper\nend\n")
      File.write("app/models/widget.cr",
        "class Widget < ApplicationRecord\nend\n")

      out = run_annotate

      File.read("app/models/inbox_entry.cr").should contain("# Table name: inbox_entries")
      File.read("app/models/special_task.cr").should contain("# Table name: tasks")
      File.read("app/models/legacy_thing.cr").should contain("# Table name: legacy_posts")
      File.read("app/models/legacy_thing.cr").should contain(
        "#  code :string  not null, primary key")

      out.should contain("Annotated app/models/inbox_entry.cr")
      out.should contain(%(Unable to annotate app/models/widget.cr: table "widgets" not found in db/schema.cr))

      # abstract base / plain module: not annotation targets, untouched
      File.read("app/models/application_record.cr").should eq(
        "abstract class ApplicationRecord < ActiveRecord::Base\nend\n")
      File.read("app/models/helper.cr").should eq("module ModelHelper\nend\n")
      File.read("app/models/widget.cr").should eq("class Widget < ApplicationRecord\nend\n")
    end
  end

  it "keeps leading user comments below the annotation" do
    in_annotate_app("annotate_comments") do
      File.write("db/schema.cr", <<-CODE)
        ActiveRecord::Schema[8.1].define(version: 2026_12_28_000000) do
          create_table "posts", force: :cascade do |t|
            t.string "title"
          end
        end
        CODE
      File.write("app/models/post.cr",
        "# My precious comment\nclass Post < ApplicationRecord\nend\n")

      run_annotate
      content = File.read("app/models/post.cr")
      content.should start_with("# == Schema Information")
      content.should end_with("\n\n# My precious comment\nclass Post < ApplicationRecord\nend\n")
    end
  end
end
