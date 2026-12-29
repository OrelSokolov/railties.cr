# CRails::VirtualFS — встраивание ассетов в бинарник приложения.
#
# Release-флоу: `bin/<app> assets:pack` пишет tmp/assets.pack (brotli-
# архив прекомпайл-выхлопа + public-файлов, формат — PackSource) и
# регенерирует src/embedded_pack.cr приложения; пересборка бинарника
# вшивает пак через {{ read_file? }} (nil = не вшит, ноль накладных).
# В рантайме Middleware::Static раздаёт /assets/* и public-файлы из
# памяти (PackSource), резолвер хелперов — PackResolver
# (EmbeddedAssetsAssembly, выбирается Application#assets).
#
# Гейт standalone-режима — pack_active?: пак вшит И app/assets на диске
# отсутствует. Дев-чекаут с исходниками: пак инертен (staleness-защита —
# запаковал один раз и продолжил дев, watch не подсунет устаревший
# ассет); релиз в пустом каталоге — работает. CRails-расширение (в
# propshaft гема ничего подобного нет).

require "./virtual_fs/pack_source"
require "./virtual_fs/packer"
require "./virtual_fs/embedded_assembly"

module CRails
  module VirtualFS
    # Вшитый пак (сырые байты формата PackSource). nil = не вшит.
    # Присваивается генерируемым src/embedded_pack.cr на загрузке
    # (require из config/environment.cr); спеки — руками.
    class_property embedded_pack : String? = nil

    # Standalone-режим: пак вшит и исходников ассетов рядом нет.
    def self.pack_active?(assets_root : String = "app/assets") : Bool
      !embedded_pack.nil? && !Dir.exists?(assets_root)
    end

    # Мемо-источник по embedded_pack. Битый header — ворнинг в STDERR и
    # nil: сервер продолжает по диску, как будто пака нет.
    def self.pack_source? : PackSource?
      return nil unless data = embedded_pack
      return @@pack_source if @@pack_source
      return nil if @@pack_broken
      begin
        @@pack_source = PackSource.new(data)
      rescue e : PackSource::FormatError
        @@pack_broken = true
        STDERR.puts "CRails::VirtualFS: ignoring embedded pack (#{e.message})"
        nil
      end
    end

    # Спеки: сброс мемо-состояния после подмены embedded_pack.
    def self.reset! : Nil
      self.embedded_pack = nil
      @@pack_source = nil
      @@pack_broken = false
    end

    @@pack_source : PackSource?
    @@pack_broken = false
  end
end
