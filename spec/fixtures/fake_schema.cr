# Спеки фейк-данных для fake-режима (lib/railties_cr/src/fake.cr):
# фикстура в жёстком построчном формате дампера schema.cr (create_table …
# / t.<type> "name", default: …, null: false / t.index …, unique: true) —
# тот же формат, который парсит и кодеген active_record_cr.

ActiveRecord::Schema[8.1].define(version: 2027_01_02_040000) do

  create_table "widgets", force: :cascade do |t|
    t.string "name", null: false
    t.string "email"
    t.string "status", default: "queued", null: false
    t.text "description"
    t.integer "gadget_id"
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["name"], name: "index_widgets_on_name", unique: true
    t.index ["email"], name: "index_widgets_on_email", unique: true
    t.index ["gadget_id"], name: "index_widgets_on_gadget_id"
  end

  create_table "gadgets", force: :cascade do |t|
    t.string "title", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  # Переписка: role (default "user" — «чатовый») + body + FK на тред
  # с title — сидер собирает диалог чередованием user → agent и
  # выносит title треда из первого вопроса.
  create_table "threads", force: :cascade do |t|
    t.string "title", default: "New thread", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "thread_messages", force: :cascade do |t|
    t.integer "thread_id", null: false
    t.string "role", default: "user", null: false
    t.text "body"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["thread_id"], name: "index_thread_messages_on_thread_id"
  end

  # Роль-журнал: default "agent" — НЕ переписка, сидер не пере собирал.
  create_table "logs", force: :cascade do |t|
    t.string "role", default: "agent", null: false
    t.text "body"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "schema_migrations", id: false, force: :cascade do |t|
    t.string "version", null: false
  end
end
