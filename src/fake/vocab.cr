# CRails::Fake::Vocab — пулы значений из КОНСТАНТ моделей приложения,
# без единой строки конфига: Rails-конвенция объявлять словари
# константами (STATUSES/KINDS/TYPES/CLOSE_REASONS/…) на модели —
# регистрируем их в рантайм-реестр, сидер подбирает пул по имени колонки
# (status → STATUSES, task_type → TYPES по суффиксу, close_reason →
# CLOSE_REASONS). Регистрация — кодген конца программы по реестру
# ActiveRecord::MODELS (паттерн Devise.mapping_for: к этому моменту все
# модели приложения известны); значения фильтруются на Array(String),
# table_name у моделей без кодегена (rescue) пропускается.
#
# Приложение может ДОПОЛНИТЬ/перекрыть пулы через CRails::Fake.configure
# (c.values) — автономный словарь имеет более низкий приоритет.

module CRails
  module Fake
    @@app_vocab = {} of String => Hash(String, Array(String))

    # table → имя константы → пул значений.
    def self.app_vocab : Hash(String, Hash(String, Array(String)))
      __register_app_vocab if @@app_vocab.empty?
      @@app_vocab
    end

    # Вызывается кодгеном macro finished ниже; ручные вызовы в тестах.
    # Значения — Array(String) ИЛИ кортеж строк ({...}-литерал — половина
    # Rails-приложений объявляет словари именно так); прочие типы
    # (Hash-лэйблы, int-константы) отфильтровываются.
    def self.register_vocab(table : String, const_name : String, values) : Nil
      pool : Array(String)? = nil
      case values
      when Array(String)
        pool = values
      when Tuple
        arr = values.to_a
        strings = arr.select(String)
        pool = strings if !strings.empty? && strings.size == arr.size
      end
      return unless pool
      (@@app_vocab[table] ||= {} of String => Array(String))[const_name] = pool
    end

    def self.__register_app_vocab : Nil
    end
  end
end

# Все классы известны к концу программы (ActiveRecord::MODELS
# заполняется macro inherited во время компиляции моделей приложения):
# для каждой модели регистрируем её константы. `table_name` у моделей
# без кодегена поднимает NotImplementedError — rescue nil, begin/rescue
# вокруг всей регистрации страхует от экзотических констант.
macro finished
  def CRails::Fake.__register_app_vocab : Nil
    {% for m in ActiveRecord::MODELS %}
      {% unless m.abstract? %}
        {% for c in m.constants %}
          begin
            if (tbl = ({{ m }}.table_name rescue nil))
              CRails::Fake.register_vocab(tbl, {{ c.stringify }}, {{ m }}::{{ c }})
            end
          rescue
          end
        {% end %}
      {% end %}
    {% end %}
  end
end
