# CRails::PropshaftHelper — порт Propshaft::Helper (propshaft 1.3.2,
# lib/propshaft/helper.rb): compute_asset_path через resolver сборки
# (Static по манифесту — только prod; вне prod force_dynamic → Dynamic,
# см. Application#assets).
#
# Подключается в ApplicationController приложения (`crails new` делает
# это по умолчанию; аналог ActiveSupport.on_load(:action_view) гема).
# Отсутствующий ассет → Propshaft::MissingAssetError — паритет с гемом.
#
# SRI (asset_integrity) — sha256/sha384/sha512 от compiled_content.

module CRails
  module PropshaftHelper
    # Оверрайд ActionView::Helpers::AssetTagHelper#compute_asset_path.
    #
    # NB: сигнатура обязана принимать блок (&block). stylesheet_link_tag
    # вызывает compute_asset_path С блоком (dir-конвенция
    # "stylesheets/<s>.css"), а Crystal при вызове с блоком предпочитает
    # перегрузку, умеющую блок принять. Блочная версия из AssetTagHelper
    # без этого выигрывает разрешение перегрузок у любой безблочной
    # перегрузки здесь, и весь этот хелпер молча затеняется: href
    # уезжает в /stylesheets/<s>.css, который никто не раздаёт
    # (propshaft монтируется на /assets/*) → 404 text/html → браузер
    # отбрасывает CSS.
    #
    # Расширение: хелперы передают логическое имя без расширения
    # ("application"), а resolver.resolve ищет по полному logical path
    # ("application.css"). Для безрасширных имён логический путь
    # выводится из фолбэк-блока (File.basename от "stylesheets/x.css").
    def compute_asset_path(source : String, & : String -> String) : String
      logical = source.includes?(".") ? source : File.basename(yield source)
      CRails.application.assets.resolver.resolve(logical) ||
        raise(Propshaft::MissingAssetError.new(source))
    end

    # Subresource Integrity для тега (integrity: true в хелперах — P2
    # из importmap_cr/PLAN.md, теперь реализуемо):
    #   stylesheet_link_tag "application" — integrity отдельным вызовом.
    def asset_integrity(path : String, hash_algorithm : String = "sha384") : String
      CRails.application.assets.load_path.find(path)
        .try(&.integrity(hash_algorithm)) ||
        raise(Propshaft::MissingAssetError.new(path))
    end
  end
end
