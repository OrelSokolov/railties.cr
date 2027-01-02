# CRails::Fake::Config — тюнинг фейк-данных под конкретное приложение
# (механика fake-режима работает и без него, на одних эвристиках).
#
# Конвенция: config/initializers/fake.cr приложения вызывает
#   CRails::Fake.configure do |c|
#     c.count "tasks", 30
#     c.values "tasks", "status", Task::STATUSES   # пул вместо эвристики
#     c.proc "tasks", "title", ->(rng, i) { "…#{i}" }
#     c.row "users", {"email" => "fake@example.com", …}  # фиксированные
#     c.skip "session_events"                        # дополнительно к дефолту
#     c.after_seed { …SQL-доводка… }
#   end

module CRails
  module Fake
    class Config
      @after_seed_hook : Proc(Nil)? = nil

      def initialize
        @counts = {} of String => Int32
        @value_pools = {} of Tuple(String, String) => Array(String)
        @procs = {} of Tuple(String, String) => Proc(Rng, Int32, ::DB::Any)
        @rows = {} of String => Array(Hash(String, ::DB::Any))
        @skip = ["schema_migrations"] of String
      end

      getter counts
      getter value_pools
      getter procs
      getter rows
      getter skip
      getter after_seed_hook

      # Строк на таблицу (помимо фиксированных c.row). 25 — борд/ленты
      # вёрстки получают наполнение, не разрывая лимиты колонок.
      property default_count : Int32 = 25

      # Доля FK на таблицу юзеров, указывающих на залогиненного
      # фейк-юзера (id 1). Дефолт 1.0 — детерминированно: страницы,
      # скоупящиеся current_user (проекты/чаты/уведомления/машины),
      # заполнены ВСЕ, а не «на 80%» — записи чужих юзеров приложению
      # всё равно не видны (весь показ скоупится владельцем).
      property user_fk_bias : Float64 = 1.0

      def count(table : String, n : Int32) : Nil
        @counts[table] = n
      end

      def values(table : String, column : String, pool : Array(String)) : Nil
        @value_pools[{table, column}] = pool
      end

      def proc(table : String, column : String, block : Proc(Rng, Int32, ::DB::Any)) : Nil
        @procs[{table, column}] = block
      end

      # Proc-литералы с String-телом типизируются как Proc(..., String) —
      # возврат Proc инвариантен, поэтому перегрузка оборачивает в
      # DB::Any-прок (покрывает обычные текстовые генераторы).
      def proc(table : String, column : String, block : Proc(Rng, Int32, String)) : Nil
        proc(table, column, ->(rng : Rng, i : Int32) { block.call(rng, i).as(::DB::Any) })
      end

      def row(table : String, values : Hash(String, ::DB::Any)) : Nil
        @rows[table] ||= [] of Hash(String, ::DB::Any)
        @rows[table] << values
      end

      def skip(*tables : String) : Nil
        @skip.concat(tables.to_a)
      end

      def after_seed(&block : -> Nil) : Nil
        @after_seed_hook = block
      end
    end
  end
end
