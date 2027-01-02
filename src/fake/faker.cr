# CRails::Fake::Faker — детерминированный генератор правдоподобных значений
# для fake-режима (CRAILS_FAKE=1 / `bin/<app> fake`): сидер наполняет
# throwaway-базу строками, значения выводятся из имён/типов колонок схемы.
#
# Детерминизм: PRNG с фиксированным seed (CRAILS_FAKE_SEED, дефолт
# 20260102) — одинаковые данные на каждом буте, скриншоты вёрстки не
# «пляшут» между перезапусками. Времена — «живые» (прошлое от сейчас):
# today-фильтры («закрыта сегодня», календарь продуктивности) работают
# как на настоящих данных.

module CRails
  module Fake
    # mulberry32 — компактный быстрый PRNG; арифметика wrap-around (&+/&*),
    # диапазон 0..UInt32::MAX.
    class Rng
      @state : UInt32

      def initialize(seed : Int64 | Int32 | String | Nil)
        raw = case seed
              when String          then seed.hash
              when Int64           then seed
              when Int32           then seed.to_i64
              else                     20260102_i64
              end
        @state = (raw & 0xFFFFFFFF).to_u32!
      end

      def next_u32 : UInt32
        @state = @state &+ 0x6D2B79F5_u32
        t = @state
        t = (t ^ (t >> 15)) &* (t | 1_u32)
        t = t ^ (t &+ ((t ^ (t >> 7)) &* (t | 61_u32)))
        t ^ (t >> 14)
      end

      def next_float : Float64
        next_u32.to_f64 / UInt32::MAX.to_f64
      end

      def int(min : Int, max : Int) : Int64
        span = (max - min + 1).to_i64
        min.to_i64 + (next_u32.to_u64 % span.to_u64).to_i64
      end

      def bool(bias : Float64 = 0.85) : Bool
        next_float < bias
      end

      def pick_index(size : Int) : Int32
        return 0 if size <= 0
        (next_u32.to_u64 % size.to_u64).to_i32
      end

      def pick(values : Array(String)) : String
        values.empty? ? "" : values[pick_index(values.size)]
      end
    end

    # Генератор значений поверх Rng + память уникальности: колонки с
    # unique-индексом (email, name, key…) не должны дублироваться —
    # fixed-строки конфига тоже попадают в множество (mark_used).
    class Faker
      FIRST_NAMES = %w(
        Alex Anna Boris Clara Dmitry Elena Felix Greta Henry Inna Julia
        Kirill Lena Maria Nora Oleg Polina Roman Sofia Tara Ulf Vera Wren
        Xenia Yara Zora Ivy Kian Lada Miro Nadia Otto Petra Quinn Rada
      )
      LAST_NAMES = %w(
        Antonov Belov Chernov Dmitriev Egorov Fadeev Gusev Ilyin Jurjev
        Kalinin Lebedev Morozov Nikitin Orlov Pavlov Rodin Sidorov Timofeev
        Utkin Volkov Wilson Young Zaitsev Harper Marlow Novak Sterling
        Alder Bristow Lang Mercer
      )
      LOREM = %w(
        adapt agile amber anchor audit batch bitmap branch breeze bridge
        canvas cascade cedar clean clear cobalt commit config cortex craft
        crystal delta deploy draft drift ember engine fabric filter forge
        frame glacier golden granite green harbor index input lambda
        lantern lattice ledger legacy linear lucid maple marble meadow
        merge meteor mirror nimbus nexus nomad north nova orbit order
        ozone panel patch pearl pivot plasma prism quartz quasar quill
        relay ripple river robust saddle saffron sage signal silver
        simple slate solar spice stable summit tandem tender thrift
        timber topaz ultra unity vector vertex vivid walnut willow zephyr
      )

      getter rng : Rng
      @unique = {} of String => Set(String)

      def initialize(@rng : Rng)
      end

      def word : String
        rng.pick(LOREM)
      end

      def words(n : Int32 = 3) : String
        n.times.map { word }.join(" ")
      end

      def title : String
        words(rng.int(2, 4).to_i32).capitalize
      end

      def sentence : String
        words(rng.int(6, 14).to_i32).capitalize + "."
      end

      def paragraph : String
        rng.int(2, 5).times.map { sentence }.join(" ")
      end

      def name : String
        "#{rng.pick(FIRST_NAMES)} #{rng.pick(LAST_NAMES)}"
      end

      def hex(n : Int32) : String
        chars = "0123456789abcdef"
        String.build(n) { |io| n.times { io << chars[rng.pick_index(16)] } }
      end

      def sha : String
        hex(40)
      end

      def token(prefix : String = "tok_") : String
        "#{prefix}#{hex(20)}"
      end

      def url : String
        "https://#{word}.example.com/#{word}"
      end

      def path : String
        "/tmp/#{word}/#{hex(4)}"
      end

      # Уникальный email: детерминированный счётчик поверх множества.
      def unique_email(scope : String) : String
        used = unique_set(scope)
        n = used.size + 1
        loop do
          candidate = "#{rng.pick(FIRST_NAMES).downcase}#{n}@example.com"
          unless used.includes?(candidate)
            used << candidate
            return candidate
          end
          n += 1
        end
      end

      # Уникальная строка для name-подобных колонок: title, при коллизии
      # числовой суффикс.
      def unique_string(scope : String) : String
        used = unique_set(scope)
        base = title
        candidate = base
        n = 1
        while used.includes?(candidate)
          n += 1
          candidate = "#{base} #{n}"
        end
        used << candidate
        candidate
      end

      def mark_used(scope : String, value : ::DB::Any) : Nil
        unique_set(scope) << value.to_s unless value.nil?
      end

      private def unique_set(scope : String) : Set(String)
        @unique[scope] ||= Set(String).new
      end

      # Прошедшее время: до max_days назад (created_at-подобные).
      def time_back(max_days : Int32 = 180) : Time
        Time.utc - rng.int(0, max_days * 24).to_i32.hours
      end

      # Банк вопросов/ответов для сборки переписок (Seeder#assemble_dialogue):
      # нейтральные формулировки без предметики конкретного приложения.
      DIALOG = [
        {"Как устроен этот экран?",
         "Экран собирается из панелей: слева навигация, по центру лента. Данные приходят через живой стрим, без перезагрузки."},
        {"Как добавить новую запись?",
         "Форма внизу страницы: заполняются поля и отправляется запрос — запись появляется в списке сразу."},
        {"Почему список обновляется сам?",
         "Изменения доставляются событиями по открытому соединению; стрим закрывается только при уходе со страницы."},
        {"Можно посмотреть детали?",
         "Да, клик по элементу открывает страницу с полным описанием, историей и связанными записями."},
        {"Как отфильтровать по статусу?",
         "Фильтры в боковой панели: выбор секции обновляет ленту, счётчики пересчитываются на лету."},
      ] of {String, String}
    end
  end
end
