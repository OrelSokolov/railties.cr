# CRails::VirtualFS::Packer — сборка пака из прекомпайл-выхлопа +
# файлов public-корня (задача `assets:pack`, AssetsCommands). Каждый файл
# brotli-сжат независимо (quality 11 — паритет с versions-прекомпрессией
# пропшфта): br-ответы Static-мидлваря отдают блоб пака как есть,
# identity — ленивый decode в PackSource.
#
# Ключи files-индекса — URL-пути: "#{prefix}<digested>" для ассетов
# («/assets/application-3f2a1b.css», prefix сборки) и «/<name>» для
# файлов public-корня («/favicon.ico»). Манифест вшивается дословно
# (.manifest.json) — PackResolver резолвит logical → digested без диска.
#
# Данные НЕ вшиваются здесь: в бинарник их кладёт {{ read_file? }} в
# генерируемом src/embedded_pack.cr приложения (пишет задача assets:pack).

require "json"
require "digest/sha1"
require "file_utils"
require "brotli"

module CRails
  module VirtualFS
    module Packer
      struct Stats
        getter files : Int32
        getter raw_bytes : Int64
        getter pack_bytes : Int64

        def initialize(@files : Int32, @raw_bytes : Int64, @pack_bytes : Int64)
        end
      end

      # output — путь пака (tmp/assets.pack); public_root — каталог, чьи
      # файлы верхнего уровня (без дотфайлов) вшиваются корневыми URL
      # (favicon.ico, icon.svg).
      def self.pack(assembly : Propshaft::Assembly, output : String = "tmp/assets.pack",
                    public_root : String = "public") : Stats
        # Прекомпайл идемпотентен (существующие digest-файлы не
        # переписываются); process возвращает манифест и пишет его на диск.
        assembly.processor.process
        output_dir = assembly.config.output_path
        prefix = assembly.prefix # "/assets/" (нормализован Assembly#prefix)

        blobs = IO::Memory.new
        blob_bytes = 0_i64
        raw_bytes = 0_i64
        entries = [] of {String, PackSource::FileEntry}

        append = ->(path : String, data : Bytes) do
          etag = Propshaft::Asset.extract_path_and_digest(path)[1] ||
                 Digest::SHA1.hexdigest(data)[0, 8]
          br = Brotli.encode(data)
          entries << {path, PackSource::FileEntry.new(
            blob_bytes, br.size, data.size, etag)}
          blobs.write(br)
          blob_bytes += br.size
          raw_bytes += data.size
        end

        # 1) прекомпайл-ассеты по манифесту (manifest.to_json читает
        # Manifest без публичной итерации — парсим записанный файл).
        manifest = JSON.parse(File.read(assembly.config.manifest_path)).as_h
        manifest.keys.sort.each do |logical|
          value = manifest[logical]
          digested = value.as_s? || value.as_h["digested_path"].as_s
          file = File.join(output_dir, digested)
          unless File.exists?(file)
            STDERR.puts "CRails::VirtualFS::Packer: missing precompiled asset #{digested}"
            next
          end
          append.call("#{prefix}#{digested}", File.read(file).to_slice)
        end

        # 2) public-корень: файлы верхнего уровня, дотфайлы (.gitkeep) — мимо.
        if Dir.exists?(public_root)
          Dir.children(public_root).sort.each do |name|
            next if name.starts_with?('.')
            full = File.join(public_root, name)
            next unless File.file?(full)
            append.call("/#{name}", File.read(full).to_slice)
          end
        end

        manifest_json = File.read(assembly.config.manifest_path)
        header = String.build do |io|
          io << %({"manifest":)
          io << manifest_json # сырой JSON-объект манифеста, не to_json (строка)
          io << %(,"files":{)
          entries.each_with_index do |(path, entry), i|
            io << "," if i > 0
            path.to_json(io)
            io << ":"
            io << %({"o":#{entry.offset},"b":#{entry.br_len},"r":#{entry.raw_len},"e":)
            io << entry.etag.inspect
            io << "}"
          end
          io << "}}"
        end

        FileUtils.mkdir_p(File.dirname(output))
        pack_bytes = PackSource::HEADER_OFFSET + header.bytesize + blob_bytes
        File.open(output, "w") do |io|
          io.write(PackSource::MAGIC.to_slice)
          io.write_bytes(header.bytesize, IO::ByteFormat::LittleEndian)
          io.write(header.to_slice)
          io.write(blobs.to_slice)
        end

        Stats.new(entries.size, raw_bytes, pack_bytes)
      end
    end
  end
end
