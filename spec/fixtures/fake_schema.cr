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

  create_table "schema_migrations", id: false, force: :cascade do |t|
    t.string "version", null: false
  end
end
