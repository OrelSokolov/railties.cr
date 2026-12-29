# CRails::VirtualFS::PackSource — чтение вшитого в бинарник пака ассетов
# (формат пишет VirtualFS::Packer): MAGIC + Int32 LE (длина header JSON) +
# header (манифест propshaft + files-индекс) + brotli-блобы.
#
# Доступ — по URL-пути («/assets/application-3f2a1b.css», «/favicon.ico»):
# read_br отдаёт сырой блоб (br-ответы мидлваря — без декомпрессии), read —
# ленивый decode с мемо-кэшем. MT-примечание — как у @body_cache в
# static.cr: кэш без блокировки, однопоточно-кооперативная модель;
# preview_mt потребует Mutex.

require "json"
require "brotli"

module CRails
  module VirtualFS
    class PackSource
      class FormatError < Exception
      end

      MAGIC         = "CRPACK1\0"
      HEADER_OFFSET = MAGIC.bytesize + 4 # magic + Int32 LE header_len

      # files-запись header: где лежит brotli-блоб и сколько он весит.
      struct FileEntry
        getter offset : Int64
        getter br_len : Int32
        getter raw_len : Int32
        getter etag : String

        def initialize(@offset : Int64, @br_len : Int32, @raw_len : Int32,
                       @etag : String)
        end
      end

      # Манифест-запись (logical → digested, формат .manifest.json).
      struct ManifestEntry
        getter logical_path : String
        getter digested_path : String
        getter integrity : String?

        def initialize(@logical_path : String, @digested_path : String,
                       @integrity : String?)
        end
      end

      # Весь пак: read_file? вшивает String с сырыми байтами — to_slice
      # даёт view без копии.
      getter bytes : Bytes

      @files = {} of String => FileEntry
      @manifest = {} of String => ManifestEntry
      @decoded = {} of String => Bytes

      def initialize(data : String)
        @bytes = data.to_slice
        parse!
      end

      def entry(path : String) : FileEntry?
        @files[path]?
      end

      def file_count : Int32
        @files.size
      end

      # Распакованное тело (мемо на процесс). nil — пути нет в паке или
      # блоб не декодируется (fail-soft: мидлварь уходит в диск-фолбэк).
      def read(path : String) : Bytes?
        return nil unless @files[path]?
        if (cached = @decoded[path]?)
          return cached
        end
        begin
          body = Brotli::Decoder.new.decode(read_br(path).not_nil!)
        rescue e : Brotli::DecodeError
          STDERR.puts "CRails::VirtualFS: brotli decode failed for #{path} (#{e.message})"
          return nil
        end
        @decoded[path] = body
        body
      end

      # Сырой brotli-блоб — view в @bytes, без копии и декомпрессии.
      def read_br(path : String) : Bytes?
        if (entry = @files[path]?)
          @bytes[entry.offset, entry.br_len]
        end
      end

      def manifest_entry(logical_path : String) : ManifestEntry?
        @manifest[logical_path]?
      end

      private def parse! : Nil
        size = @bytes.size
        raise FormatError.new("pack too small (#{size}B)") if size < HEADER_OFFSET
        magic = String.new(@bytes[0, MAGIC.bytesize])
        raise FormatError.new("bad magic #{magic.inspect}") unless magic == MAGIC

        header_len = IO::ByteFormat::LittleEndian.decode(
          Int32, @bytes[MAGIC.bytesize, 4])
        raise FormatError.new("bad header length #{header_len}") if header_len <= 0
        header_end = HEADER_OFFSET + header_len
        if header_end > size
          raise FormatError.new("header overruns pack (#{header_end} > #{size})")
        end

        header = JSON.parse(String.new(@bytes[HEADER_OFFSET, header_len]))
        blobs_start = header_end
        header["files"].as_h.each do |path, raw|
          obj = raw.as_h
          offset = blobs_start + obj["o"].as_i64
          br_len = obj["b"].as_i
          if offset + br_len > size
            raise FormatError.new("blob #{path} overruns pack (#{offset + br_len} > #{size})")
          end
          @files[path] = FileEntry.new(offset, br_len, obj["r"].as_i, obj["e"].as_s)
        end

        # Простой (значение-строка) и объектный форматы манифеста —
        # как Propshaft::Manifest.from_path.
        header["manifest"].as_h.each do |logical, raw|
          if (simple = raw.as_s?)
            @manifest[logical] = ManifestEntry.new(logical, simple, nil)
          else
            obj = raw.as_h
            @manifest[logical] = ManifestEntry.new(logical,
              obj["digested_path"].as_s,
              obj["integrity"]?.try(&.as_s?))
          end
        end
      end
    end
  end
end
