    # CRails::VirtualFS::PackResolver / EmbeddedAssetsAssembly — резолвер
    # вью-хелперов (compute_asset_path) поверх вшитого пака: logical →
    # prefix + digested из манифеста пака, без диска. Assembly#resolver
    # перекрыт сабклассом (сила паку): дев и прекомпайл продолжают
    # строить обычную сборку (выбор класса — Application#assets).

module CRails
  module VirtualFS
    # Propshaft::Resolver поверх PackSource (паритет Resolver::Static:
    # prefix + digested из манифеста; read — из пака, а не с диска).
    class PackResolver
      include Propshaft::Resolver

      def initialize(@pack : PackSource, @prefix : String)
      end

      def resolve(logical_path : String) : String?
        if (entry = @pack.manifest_entry(logical_path))
          File.join(@prefix, entry.digested_path)
        end
      end

      def integrity(logical_path : String) : String?
        @pack.manifest_entry(logical_path).try(&.integrity)
      end

      def read(logical_path : String) : String?
        if (entry = @pack.manifest_entry(logical_path))
          # files-индекс паки ключуется URL-путями с prefix сборки
          # («/assets/<digested>») — Assembly#prefix приходит с хвостовым
          # слэшем. Bytes → String — только String.new (to_s даёт
          # inspect-представление срезов).
          @pack.read("#{@prefix}#{entry.digested_path}").try { |b| String.new(b) }
        end
      end
    end

    # Сборка в standalone-режиме: load_path/processor наследуются (в
    # рантайме не используются — исходников рядом нет), резолвер — из пака.
    class EmbeddedAssetsAssembly < Propshaft::Assembly
      def initialize(config : Propshaft::Config, @pack : PackSource)
        super(config)
      end

      @pack_resolver : PackResolver?

      def resolver : Propshaft::Resolver
        @pack_resolver ||= PackResolver.new(@pack, prefix)
      end
    end
  end
end
