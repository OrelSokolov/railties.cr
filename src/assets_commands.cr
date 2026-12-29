# Выполнение `assets:TASK` поверх готовой Propshaft::Assembly.
# Вызывается из двух мест:
# - Application#boot (`bin/<app> assets:*`) — окружение приложения:
#   кастомный config.assets.paths виден (паритет с rake-тасками
#   propshaft, грузящими environment);
# - CLI `crails assets:*` в bare-FS режиме (нет исходников
#   приложения, напр. Docker-стадия) — load path только из ФС.

module CRails
  module AssetsCommands
    def self.execute(assembly : Propshaft::Assembly, task : String,
                     argv : Array(String) = [] of String) : Nil
      merge_env_paths(assembly)
      case task
      when "precompile" then precompile(assembly)
      when "pack" then pack(assembly)
      when "pack:clean" then pack_clean(assembly)
      when "clean"
        count = count_arg(argv)
        assembly.processor.clean(count, 1.hour)
        puts "cleaned #{assembly.config.output_path} (kept #{count} version(s) per asset)"
      when "clobber"
        assembly.processor.clobber
        puts "removed #{assembly.config.output_path}"
      when "reveal"
        assembly.load_path.assets.each { |asset| puts asset.logical_path }
      when "help", "-h"
        help
      else
        STDERR.puts "Unknown assets task: #{task}"
        help
        exit 1
      end
    end

    # Дополнительные load path через CRAILS_ASSETS_PATHS
    # (colon-separated) — работают в обоих режимах. Должно быть
    # вызвано до первого обращения к assembly.load_path (пути
    # снапшотятся при его создании).
    private def self.merge_env_paths(assembly : Propshaft::Assembly) : Nil
      extra = (ENV["CRAILS_ASSETS_PATHS"]? || "")
        .split(':').map(&.strip).reject(&.empty?)
      return if extra.empty?
      assembly.config.paths = (assembly.config.paths + extra).uniq
    end

    private def self.precompile(assembly : Propshaft::Assembly) : Nil
      assets = assembly.load_path.assets
      if assets.empty?
        STDERR.puts "No assets found in #{assembly.config.paths.join(", ")}"
        return
      end
      output = assembly.config.output_path
      skipped = assets.count { |a| File.exists?(File.join(output, a.digested_path)) }
      manifest = assembly.processor.process
      puts "#{assets.size} assets, #{assets.size - skipped} written, " \
           "#{skipped} skipped (#{manifest.to_json.bytesize}B manifest)"
    end

    # Путь пака по умолчанию — на него ссылается read_file? в
    # генерируемом src/embedded_pack.cr приложения; CRAILS_ASSETS_PACK —
    # переопределение для нестандартной структуры каталогов.
    PACK_OUTPUT = "tmp/assets.pack"

    private def self.pack(assembly : Propshaft::Assembly) : Nil
      output = ENV["CRAILS_ASSETS_PACK"]? || PACK_OUTPUT
      stats = CRails::VirtualFS::Packer.pack(assembly, output)
      write_embedded_pack_source(output)
      puts "#{stats.files} files, #{stats.raw_bytes}B raw → " \
           "#{stats.pack_bytes}B pack (#{output})"
      puts "rebuild the binary (crystal build src/app.cr -o bin/<app>) to embed"
    end

    private def self.pack_clean(assembly : Propshaft::Assembly) : Nil
      output = ENV["CRAILS_ASSETS_PACK"]? || PACK_OUTPUT
      File.delete(output) if File.exists?(output)
      write_embedded_pack_source(output)
      puts "removed #{output}; rebuild the binary to drop the embedded pack"
    end

    # (Пере)генерирует src/embedded_pack.cr приложения: присваивание
    # CRails::VirtualFS.embedded_pack через read_file? — байты вшиваются
    # НА КОМПИЛЯЦИИ (nil при отсутствии пака), файл содержит макрос, а не
    # данные, поэтому устойчив между упаковками. bare-FS CLI (нет src/)
    # пропускает — пак останется файлом без вшивания.
    private def self.write_embedded_pack_source(pack_output : String) : Nil
      return unless File.directory?("src")
      # путь пака относительно самого файла (src/ → ../tmp/assets.pack);
      # абсолютный кастом — как есть. \#{__DIR__} — литерал для
      # генерируемого файла (интерполяция heredoc выключена бэкслэшем):
      # __DIR__ резолвится в src/ на компиляции ПРИЛОЖЕНИЯ.
      rel = pack_output.starts_with?('/') ? pack_output : File.join("..", pack_output)
      File.write("src/embedded_pack.cr", <<-CR)
        # Сгенерировано `bin/<app> assets:pack` (CRails::VirtualFS) — руками
        # не редактировать. Вшивает пак ассетов в бинарник: read_file?
        # читывает байты на компиляции (nil = пака нет — обычный dev,
        # раздача с диска). Пересборка после assets:pack / assets:pack:clean
        # подхватывает состояние автоматически.
        CRails::VirtualFS.embedded_pack = {{ read_file?("\#{__DIR__}/#{rel}") }}
        CR
    end

    private def self.count_arg(argv : Array(String)) : Int32
      argv.each_with_index do |a, i|
        if a == "COUNT"
          return argv[i + 1]?.try(&.to_i) || 2
        elsif a.starts_with?("COUNT=")
          return a.split('=', 2)[1].to_i
        end
      end
      2
    end

    private def self.help : Nil
      puts <<-TEXT
        Usage: bin/<app name> assets:TASK   (from an app root: crails assets:TASK)

        Tasks:
          precompile   Compile all assets from the load path into the output path
                       (digest names, .manifest.json, .gz/.br precompression)
          pack         Precompile + pack output & public/ into an embedded pack
                       (tmp/assets.pack) and regenerate src/embedded_pack.cr;
                       rebuild the binary to embed assets (CRails::VirtualFS)
          pack:clean   Remove the pack and regenerate the stub (nil = off)
          clean        Remove old versions in the output path (keep COUNT, default 2)
          clobber      Remove the output path entirely
          reveal       Print all logical asset paths in the load path
        TEXT
    end
  end
end
