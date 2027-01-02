module Kino::MP4
  # :nodoc:
  module Internal
    AUDIO_CODECS = Set{
      "mp4a", "fLaC", "Opus", "alac", "lpcm", "twos", "sowt",
      "raw ", "fl32", "fl64", "in24", "in32", "ulaw", "alaw", ".mp3",
      "ac-3", "ec-3", "dtsc", "dtsh", "dtsl", "dtse", "dts+", "dts-",
      "mlpa", "wvpk",
    }

    VIDEO_CODECS = Set{
      "avc1", "avc3", "hvc1", "hev1", "vp09", "av01",
      "apch", "apcn", "apcs", "apco", "ap4h", "ap4x",
      "mjpa", "jpeg", "mp4v", "mp2v", "m2v1",
    }

    SUBTITLE_CODECS = Set{
      "tx3g", "wvtt", "text", "stpp",
    }

    # Big-endian bounds-checked binary reader over an in-memory `Bytes` slice.
    class ByteReader
      getter bytes : Bytes
      property pos : Int32

      def initialize(@bytes : Bytes, @pos : Int32 = 0)
      end

      def remaining : Int32
        @bytes.size - @pos
      end

      def eof? : Bool
        @pos >= @bytes.size
      end

      def skip(count : Int32) : Nil
        ensure_available(count)
        @pos += count
      end

      def read_u8 : UInt8
        ensure_available(1)
        value = @bytes[@pos]
        @pos += 1
        value
      end

      def read_u16 : UInt16
        ensure_available(2)
        value = IO::ByteFormat::BigEndian.decode(UInt16, @bytes[@pos, 2])
        @pos += 2
        value
      end

      def read_i16 : Int16
        ensure_available(2)
        value = IO::ByteFormat::BigEndian.decode(Int16, @bytes[@pos, 2])
        @pos += 2
        value
      end

      def read_u32 : UInt32
        ensure_available(4)
        value = IO::ByteFormat::BigEndian.decode(UInt32, @bytes[@pos, 4])
        @pos += 4
        value
      end

      def read_i32 : Int32
        ensure_available(4)
        value = IO::ByteFormat::BigEndian.decode(Int32, @bytes[@pos, 4])
        @pos += 4
        value
      end

      def read_u64 : UInt64
        ensure_available(8)
        value = IO::ByteFormat::BigEndian.decode(UInt64, @bytes[@pos, 8])
        @pos += 8
        value
      end

      def read_i64 : Int64
        ensure_available(8)
        value = IO::ByteFormat::BigEndian.decode(Int64, @bytes[@pos, 8])
        @pos += 8
        value
      end

      def read_f64 : Float64
        ensure_available(8)
        value = IO::ByteFormat::BigEndian.decode(Float64, @bytes[@pos, 8])
        @pos += 8
        value
      end

      def read_fourcc : String
        ensure_available(4)
        fourcc = String.new(@bytes[@pos, 4])
        @pos += 4
        fourcc
      end

      def read_full_box_header : Tuple(UInt8, UInt32)
        ver_flags = read_u32
        {(ver_flags >> 24).to_u8, ver_flags & 0x00FFFFFF_u32}
      end

      def read_remaining_dup : Bytes
        return Bytes.empty if remaining <= 0
        slice = @bytes[@pos, remaining].dup
        @pos = @bytes.size
        slice
      end

      def sub_reader(count : Int32) : ByteReader
        ensure_available(count)
        sub = ByteReader.new(@bytes[@pos, count])
        @pos += count
        sub
      end

      def each_child_box(& : String, ByteReader ->) : Nil
        while remaining >= 8
          box_info = read_child_box_header
          break unless box_info
          box_type, payload_size, to_end = box_info
          child = sub_reader(payload_size)
          yield box_type, child
          break if to_end
        end
      end

      private def read_child_box_header : Tuple(String, Int32, Bool)?
        box_start = @pos
        raw_size = read_u32.to_u64
        box_type = read_fourcc
        header_size = 8_u64

        total_size = resolve_child_size(raw_size, box_start)
        return unless total_size
        header_size = 16_u64 if raw_size == 1_u64
        return if total_size < header_size

        if box_type == "uuid"
          return if remaining < 16 || total_size < header_size + 16_u64
          skip(16)
          header_size += 16_u64
        end

        payload_u64 = total_size - header_size
        avail = remaining.to_u64
        payload_size = payload_u64 <= avail ? payload_u64.to_i32 : avail.to_i32
        {box_type, payload_size, raw_size == 0_u64}
      end

      private def resolve_child_size(raw_size : UInt64, box_start : Int32) : UInt64?
        case raw_size
        when 0_u64
          (@bytes.size - box_start).to_u64
        when 1_u64
          return if remaining < 8
          read_u64
        else
          raw_size
        end
      end

      private def ensure_available(count : Int32) : Nil
        if count < 0 || @pos + count > @bytes.size
          raise Error.new("Unexpected end of MP4 box (needed #{count} bytes, #{remaining} available)")
        end
      end
    end

    module BoxParser
      extend self

      def parse_ftyp(payload : Bytes) : Tuple(String, UInt32, Array(String))
        reader = ByteReader.new(payload)
        raise Error.new("Truncated ftyp box") if reader.remaining < 8
        major = reader.read_fourcc
        minor = reader.read_u32
        brands = [] of String
        while reader.remaining >= 4
          brands << reader.read_fourcc
        end
        {major, minor, brands}
      end

      def parse_moov(payload : Bytes) : ParsedMoov
        moov = ParsedMoov.new
        reader = ByteReader.new(payload)
        reader.each_child_box do |box_type, child|
          case box_type
          when "mvhd"
            parse_mvhd(child, moov)
          when "trak"
            track_info, samples = parse_trak(child)
            moov.tracks << track_info
            moov.track_samples[track_info.id] = samples
          when "mvex"
            moov.has_mvex = true
            parse_mvex(child, moov)
          when "udta"
            moov.udta = child.read_remaining_dup
          when "meta"
            moov.meta = child.read_remaining_dup
          end
        end
        moov
      end

      def parse_moof(
        payload : Bytes,
        moof_offset : UInt64,
        tracks_by_id : Hash(UInt32, TrackInfo),
        trex_map : Hash(UInt32, TrexDefaults),
        track_next_dts : Hash(UInt32, Int64),
        track_next_index : Hash(UInt32, Int32),
      ) : Array(SampleMeta)
        samples = [] of SampleMeta
        prev_traf_end = moof_offset
        reader = ByteReader.new(payload)
        reader.each_child_box do |box_type, child|
          next unless box_type == "traf"
          prev_traf_end = parse_traf(
            child,
            moof_offset,
            prev_traf_end,
            tracks_by_id,
            trex_map,
            track_next_dts,
            track_next_index,
            samples
          )
        end
        samples
      end

      private def parse_mvhd(reader : ByteReader, moov : ParsedMoov) : Nil
        return if reader.remaining < 4
        version, _ = reader.read_full_box_header
        if version == 1_u8
          return if reader.remaining < 28
          reader.skip(16)
          moov.timescale = reader.read_u32
          moov.duration = reader.read_u64
        else
          return if reader.remaining < 16
          reader.skip(8)
          moov.timescale = reader.read_u32
          moov.duration = reader.read_u32.to_u64
        end
      end

      private def parse_mvex(reader : ByteReader, moov : ParsedMoov) : Nil
        reader.each_child_box do |box_type, child|
          next unless box_type == "trex"
          trex = parse_trex(child)
          moov.trex[trex.track_id] = trex if trex
        end
      end

      private def parse_trex(reader : ByteReader) : TrexDefaults?
        return if reader.remaining < 24
        reader.read_full_box_header
        TrexDefaults.new(
          track_id: reader.read_u32,
          default_sample_description_index: reader.read_u32,
          default_sample_duration: reader.read_u32,
          default_sample_size: reader.read_u32,
          default_sample_flags: reader.read_u32
        )
      end

      private def parse_trak(reader : ByteReader) : Tuple(TrackInfo, Array(SampleMeta))
        track = ParsedTrack.new
        reader.each_child_box do |box_type, child|
          case box_type
          when "tkhd"
            parse_tkhd(child, track)
          when "edts"
            parse_edts(child, track)
          when "mdia"
            parse_mdia(child, track)
          end
        end
        samples = build_progressive_samples(track.id, track.stbl)
        {build_track_info(track, samples.size), samples}
      end

      private def parse_tkhd(reader : ByteReader, track : ParsedTrack) : Nil
        return if reader.remaining < 4
        version, _ = reader.read_full_box_header
        if version == 1_u8
          return if reader.remaining < 92
          reader.skip(16)
          track.id = reader.read_u32
          reader.skip(64)
        else
          return if reader.remaining < 80
          reader.skip(8)
          track.id = reader.read_u32
          reader.skip(60)
        end
        track.tkhd_width = (reader.read_u32 >> 16).to_i32
        track.tkhd_height = (reader.read_u32 >> 16).to_i32
      end

      private def parse_edts(reader : ByteReader, track : ParsedTrack) : Nil
        reader.each_child_box do |box_type, child|
          parse_elst(child, track) if box_type == "elst"
        end
      end

      private def parse_elst(reader : ByteReader, track : ParsedTrack) : Nil
        return if reader.remaining < 8
        version, _ = reader.read_full_box_header
        count = reader.read_u32
        entry_size = version == 1_u8 ? 20 : 12
        count.times do
          break if reader.remaining < entry_size
          if version == 1_u8
            seg_dur = reader.read_u64
            media_time = reader.read_i64
          else
            seg_dur = reader.read_u32.to_u64
            media_time = reader.read_i32.to_i64
          end
          rate_int = reader.read_i16
          rate_frac = reader.read_i16
          track.edits << EditEntry.new(seg_dur, media_time, rate_int, rate_frac)
        end
      end

      private def parse_mdia(reader : ByteReader, track : ParsedTrack) : Nil
        reader.each_child_box do |box_type, child|
          case box_type
          when "mdhd"
            parse_mdhd(child, track)
          when "hdlr"
            parse_hdlr(child, track)
          when "minf"
            parse_minf(child, track)
          end
        end
      end

      private def parse_mdhd(reader : ByteReader, track : ParsedTrack) : Nil
        return if reader.remaining < 4
        version, _ = reader.read_full_box_header
        if version == 1_u8
          return if reader.remaining < 32
          reader.skip(16)
          track.timescale = reader.read_u32
          track.duration = reader.read_u64
        else
          return if reader.remaining < 20
          reader.skip(8)
          track.timescale = reader.read_u32
          track.duration = reader.read_u32.to_u64
        end
        lang_bits = reader.read_u16
        track.language = decode_iso639_language(lang_bits)
      end

      private def decode_iso639_language(bits : UInt16) : String
        c1 = ((bits >> 10) & 0x1F_u16)
        c2 = ((bits >> 5) & 0x1F_u16)
        c3 = (bits & 0x1F_u16)
        return "und" if c1 == 0 || c2 == 0 || c3 == 0
        String.build(3) do |str|
          str << (c1 + 0x60_u16).chr
          str << (c2 + 0x60_u16).chr
          str << (c3 + 0x60_u16).chr
        end
      end

      private def parse_hdlr(reader : ByteReader, track : ParsedTrack) : Nil
        return if reader.remaining < 24
        reader.read_full_box_header
        reader.skip(4) # pre_defined
        track.handler_type = reader.read_fourcc
        reader.skip(12) # reserved
        raw_name = reader.read_remaining_dup
        if raw_name.size > 1 && raw_name[-1] != 0_u8 && raw_name[0].to_i32 == raw_name.size - 1
          # QuickTime Pascal string (length-prefixed)
          track.handler_name = String.new(raw_name[1, raw_name[0].to_i32])
        else
          # ISO BMFF NUL-terminated C string
          trimmed_size = raw_name.size
          while trimmed_size > 0 && raw_name[trimmed_size - 1] == 0_u8
            trimmed_size -= 1
          end
          track.handler_name = String.new(raw_name[0, trimmed_size])
        end
      end

      private def parse_minf(reader : ByteReader, track : ParsedTrack) : Nil
        reader.each_child_box do |box_type, child|
          parse_stbl(child, track) if box_type == "stbl"
        end
      end

      private def parse_stbl(reader : ByteReader, track : ParsedTrack) : Nil
        stbl = track.stbl
        reader.each_child_box do |box_type, child|
          parse_stbl_box(box_type, child, track, stbl)
        end
      end

      private def parse_stbl_box(
        box_type : String,
        child : ByteReader,
        track : ParsedTrack,
        stbl : SampleTableData,
      ) : Nil
        case box_type
        when "stsd" then parse_stsd(child, track.handler_type, stbl)
        when "stts" then parse_stts(child, stbl)
        when "ctts" then parse_ctts(child, stbl)
        when "stsc" then parse_stsc(child, stbl)
        when "stsz" then parse_stsz(child, stbl)
        when "stz2" then parse_stz2(child, stbl)
        when "stco" then parse_stco(child, stbl)
        when "co64" then parse_co64(child, stbl)
        when "stss" then parse_stss(child, stbl)
        end
      end

      private def parse_stsd(reader : ByteReader, handler_type : String, stbl : SampleTableData) : Nil
        return if reader.remaining < 8
        reader.read_full_box_header
        entry_count = reader.read_u32
        return if entry_count == 0
        parsed_first = false
        reader.each_child_box do |codec, child|
          next if parsed_first
          stbl.entry = parse_sample_entry(codec, child, handler_type)
          parsed_first = true
        end
      end

      private def parse_sample_entry(
        codec : String,
        reader : ByteReader,
        handler_type : String,
      ) : ParsedSampleEntry
        entry = ParsedSampleEntry.new
        entry.codec = codec
        return entry if reader.remaining < 8
        reader.skip(8) # reserved(6) + data_reference_index(2)

        if SUBTITLE_CODECS.includes?(codec) || handler_type.in?("sbtl", "text", "subt")
          parse_subtitle_sample_entry(codec, reader, entry)
        elsif VIDEO_CODECS.includes?(codec) || (!AUDIO_CODECS.includes?(codec) && handler_type == "vide")
          parse_video_sample_entry(codec, reader, entry)
        elsif AUDIO_CODECS.includes?(codec) || handler_type == "soun"
          parse_audio_sample_entry(codec, reader, entry)
        end
        entry
      end

      private def parse_subtitle_sample_entry(
        codec : String,
        reader : ByteReader,
        entry : ParsedSampleEntry,
      ) : Nil
        entry.codec_config = reader.read_remaining_dup if reader.remaining > 0
      end

      private def parse_video_sample_entry(
        codec : String,
        reader : ByteReader,
        entry : ParsedSampleEntry,
      ) : Nil
        return if reader.remaining < 70
        reader.skip(16) # pre_defined + reserved + pre_defined
        entry.width = reader.read_u16.to_i32
        entry.height = reader.read_u16.to_i32
        reader.skip(50) # horiz/vert res, reserved, frame_count, compressorname, depth, pre_defined

        reader.each_child_box do |box_type, child|
          parse_video_config_box(codec, box_type, child, entry)
        end
      end

      private def parse_video_config_box(
        codec : String,
        box_type : String,
        child : ByteReader,
        entry : ParsedSampleEntry,
      ) : Nil
        case box_type
        when "avcC"
          entry.codec_config = child.read_remaining_dup if codec.in?("avc1", "avc3")
        when "hvcC"
          entry.codec_config = child.read_remaining_dup if codec.in?("hvc1", "hev1")
        when "vpcC"
          if codec == "vp09" && child.remaining >= 4
            child.read_full_box_header
            entry.codec_config = child.read_remaining_dup
          end
        when "av1C"
          entry.codec_config = child.read_remaining_dup if codec == "av01"
        when "esds"
          parse_mp4v_esds(child, entry) if codec == "mp4v"
        end
      end

      private def parse_mp4v_esds(child : ByteReader, entry : ParsedSampleEntry) : Nil
        parse_esds(child, entry)
        oti = entry.object_type_indication
        return unless oti
        if oti.in?(0x60_u8..0x65_u8) || oti == 0x6A_u8
          entry.codec = "mp2v"
        end
      end

      private def parse_audio_sample_entry(
        codec : String,
        reader : ByteReader,
        entry : ParsedSampleEntry,
      ) : Nil
        return if reader.remaining < 20
        qt_version = reader.read_u16
        reader.skip(6) # revision_level(2) + vendor(4)

        if qt_version == 2_u16
          parse_audio_entry_v2(reader, entry)
        else
          parse_audio_entry_v0_v1(reader, qt_version, entry)
        end

        apply_default_pcm_bit_depth(codec, qt_version, entry)
        parse_audio_child_boxes(codec, reader, entry)
      end

      private def parse_audio_entry_v0_v1(
        reader : ByteReader,
        qt_version : UInt16,
        entry : ParsedSampleEntry,
      ) : Nil
        return if reader.remaining < 12
        entry.channels = reader.read_u16.to_i32
        entry.bits_per_sample = reader.read_u16.to_i32
        reader.skip(4) # pre_defined/compression_id(2) + reserved/packet_size(2)
        entry.sample_rate = (reader.read_u32 >> 16).to_i32
        if qt_version == 1_u16 && reader.remaining >= 16
          reader.skip(16)
        end
      end

      private def parse_audio_entry_v2(reader : ByteReader, entry : ParsedSampleEntry) : Nil
        return if reader.remaining < 48
        reader.skip(12) # always3(2), always16(2), alwaysMinus2(2), always0(2), always65536(4)
        struct_size = reader.read_u32
        entry.sample_rate = reader.read_f64.round.to_i32
        entry.channels = reader.read_u32.to_i32
        reader.skip(4) # always7F000000
        entry.bits_per_sample = reader.read_u32.to_i32
        entry.pcm_flags = reader.read_u32
        reader.skip(8) # const_bytes_per_audio_packet(4) + const_lpcm_frames_per_audio_packet(4)
        extra = struct_size.to_i32 - 72
        reader.skip(extra) if extra > 0 && extra <= reader.remaining
      end

      private def apply_default_pcm_bit_depth(codec : String, qt_version : UInt16, entry : ParsedSampleEntry) : Nil
        case codec
        when "fl32"
          entry.bits_per_sample = 32
          entry.pcm_flags |= 3_u32 if qt_version != 2_u16 # float (1) | big-endian (2) by default until overridden by 'enda'
        when "fl64"
          entry.bits_per_sample = 64
          entry.pcm_flags |= 3_u32 if qt_version != 2_u16
        when "in24"
          entry.bits_per_sample = 24
          entry.pcm_flags |= 2_u32 if qt_version != 2_u16
        when "in32"
          entry.bits_per_sample = 32
          entry.pcm_flags |= 2_u32 if qt_version != 2_u16
        when "twos"
          entry.pcm_flags |= 2_u32 if qt_version != 2_u16
        when "raw ", "ulaw", "alaw"
          entry.bits_per_sample = 8
        end
      end

      private def parse_audio_child_boxes(
        codec : String,
        reader : ByteReader,
        entry : ParsedSampleEntry,
      ) : Nil
        reader.each_child_box do |box_type, child|
          case box_type
          when "esds"
            parse_esds(child, entry)
          when "dfLa"
            parse_dfla(child, entry) if codec == "fLaC"
          when "dOps"
            parse_dops(child, entry) if codec == "Opus"
          when "alac"
            parse_alac_config(child, entry) if codec == "alac"
          when "dac3"
            parse_dac3(child, entry) if codec == "ac-3"
          when "dec3"
            parse_dec3(child, entry) if codec == "ec-3"
          when "dmlp"
            parse_dmlp(child, entry) if codec == "mlpa"
          when "enda"
            if child.remaining >= 2
              little_endian = child.read_u16 != 0_u16
              if little_endian
                entry.pcm_flags &= ~2_u32
              else
                entry.pcm_flags |= 2_u32
              end
            end
          when "wave"
            parse_audio_child_boxes(codec, child, entry)
          end
        end
      end

      private def parse_esds(reader : ByteReader, entry : ParsedSampleEntry) : Nil
        return if reader.remaining < 4
        reader.read_full_box_header
        parse_esds_descriptors(reader, entry)
      end

      private def parse_esds_descriptors(reader : ByteReader, entry : ParsedSampleEntry) : Nil
        while reader.remaining >= 2
          tag = reader.read_u8
          length = read_descriptor_length(reader)
          length = reader.remaining if length > reader.remaining
          desc = reader.sub_reader(length)
          case tag
          when 0x03_u8
            parse_es_descriptor(desc, entry)
          when 0x04_u8
            parse_decoder_config_descriptor(desc, entry)
          when 0x05_u8
            entry.codec_config = desc.read_remaining_dup
          end
        end
      end

      private def parse_es_descriptor(desc : ByteReader, entry : ParsedSampleEntry) : Nil
        return if desc.remaining < 3
        desc.skip(2) # es_id
        flags = desc.read_u8
        desc.skip(2) if (flags & 0x80_u8) != 0 && desc.remaining >= 2
        if (flags & 0x40_u8) != 0 && !desc.eof?
          url_len = desc.read_u8.to_i32
          desc.skip(url_len) if url_len <= desc.remaining
        end
        desc.skip(2) if (flags & 0x20_u8) != 0 && desc.remaining >= 2
        parse_esds_descriptors(desc, entry)
      end

      private def parse_decoder_config_descriptor(desc : ByteReader, entry : ParsedSampleEntry) : Nil
        return if desc.remaining < 13
        entry.object_type_indication = desc.read_u8
        desc.skip(4) # stream_type(1) + buffer_size_db(3)
        max_bitrate = desc.read_u32
        avg_bitrate = desc.read_u32
        entry.bitrate = avg_bitrate > 0 ? avg_bitrate : max_bitrate
        parse_esds_descriptors(desc, entry)
      end

      private def read_descriptor_length(reader : ByteReader) : Int32
        size = 0
        4.times do
          break if reader.eof?
          byte = reader.read_u8
          size = (size << 7) | (byte & 0x7F_u8).to_i32
          break if (byte & 0x80_u8) == 0
        end
        size
      end

      private def parse_dfla(reader : ByteReader, entry : ParsedSampleEntry) : Nil
        return if reader.remaining < 4
        reader.read_full_box_header
        config = reader.read_remaining_dup
        entry.codec_config = config
        return if config.size < 38 || (config[0] & 0x7F_u8) != 0_u8
        b14 = config[14].to_i32
        b15 = config[15].to_i32
        b16 = config[16].to_i32
        b17 = config[17].to_i32
        rate = (b14 << 12) | (b15 << 4) | (b16 >> 4)
        channels = ((b16 >> 1) & 0x07) + 1
        bps = (((b16 & 0x01) << 4) | (b17 >> 4)) + 1
        entry.sample_rate = rate if rate > 0
        entry.channels = channels if channels > 0
        entry.bits_per_sample = bps if bps > 0
      end

      private def parse_dops(reader : ByteReader, entry : ParsedSampleEntry) : Nil
        config = reader.read_remaining_dup
        entry.codec_config = config
        return if config.size < 11
        channels = config[1].to_i32
        entry.channels = channels if channels > 0
        entry.pre_skip = IO::ByteFormat::BigEndian.decode(UInt16, config[2, 2]).to_i64
        entry.sample_rate = 48_000 if entry.sample_rate == 0
      end

      private def parse_alac_config(reader : ByteReader, entry : ParsedSampleEntry) : Nil
        if reader.remaining >= 28
          reader.read_full_box_header
        end
        config = reader.read_remaining_dup
        entry.codec_config = config
        return if config.size < 24
        bps = config[5].to_i32
        channels = config[9].to_i32
        rate = IO::ByteFormat::BigEndian.decode(UInt32, config[20, 4]).to_i32
        entry.bits_per_sample = bps if bps > 0
        entry.channels = channels if channels > 0
        entry.sample_rate = rate if rate > 0
      end

      private def parse_dac3(reader : ByteReader, entry : ParsedSampleEntry) : Nil
        config = reader.read_remaining_dup
        entry.codec_config = config
        return if config.size < 3
        fscod = (config[0] >> 6) & 0x03_u8
        rate = case fscod
               when 0_u8 then 48_000
               when 1_u8 then 44_100
               when 2_u8 then 32_000
               else           0
               end
        entry.sample_rate = rate if rate > 0 && entry.sample_rate == 0
      end

      private def parse_dec3(reader : ByteReader, entry : ParsedSampleEntry) : Nil
        config = reader.read_remaining_dup
        entry.codec_config = config
        return if config.size < 5
        fscod = (config[2] >> 6) & 0x03_u8
        rate = case fscod
               when 0_u8 then 48_000
               when 1_u8 then 44_100
               when 2_u8 then 32_000
               else           0
               end
        entry.sample_rate = rate if rate > 0 && entry.sample_rate == 0
      end

      private def parse_dmlp(reader : ByteReader, entry : ParsedSampleEntry) : Nil
        config = reader.read_remaining_dup
        entry.codec_config = config
        return if config.size < 4
        rate_code = (config[0] >> 4) & 0x0F_u8
        rate = case rate_code
               when  0_u8 then 48_000
               when  1_u8 then 96_000
               when  2_u8 then 192_000
               when  8_u8 then 44_100
               when  9_u8 then 88_200
               when 10_u8 then 176_400
               else            0
               end
        entry.sample_rate = rate if rate > 0
      end

      private def parse_stts(reader : ByteReader, stbl : SampleTableData) : Nil
        return if reader.remaining < 8
        reader.read_full_box_header
        count = reader.read_u32
        count.times do
          break if reader.remaining < 8
          stbl.stts << SttsEntry.new(reader.read_u32, reader.read_u32)
        end
      end

      private def parse_ctts(reader : ByteReader, stbl : SampleTableData) : Nil
        return if reader.remaining < 8
        version, _ = reader.read_full_box_header
        count = reader.read_u32
        count.times do
          break if reader.remaining < 8
          sample_count = reader.read_u32
          offset = version == 1_u8 ? reader.read_i32.to_i64 : reader.read_u32.to_i64
          stbl.ctts << CttsEntry.new(sample_count, offset)
        end
      end

      private def parse_stsc(reader : ByteReader, stbl : SampleTableData) : Nil
        return if reader.remaining < 8
        reader.read_full_box_header
        count = reader.read_u32
        count.times do
          break if reader.remaining < 12
          stbl.stsc << StscEntry.new(reader.read_u32, reader.read_u32, reader.read_u32)
        end
      end

      private def parse_stsz(reader : ByteReader, stbl : SampleTableData) : Nil
        return if reader.remaining < 12
        reader.read_full_box_header
        constant_size = reader.read_u32
        sample_count = reader.read_u32
        if constant_size > 0
          stbl.sample_sizes = Array(UInt32).new(sample_count.to_i32, constant_size)
        else
          sizes = Array(UInt32).new(sample_count.to_i32)
          sample_count.times do
            break if reader.remaining < 4
            sizes << reader.read_u32
          end
          stbl.sample_sizes = sizes
        end
      end

      private def parse_stz2(reader : ByteReader, stbl : SampleTableData) : Nil
        return if reader.remaining < 12
        reader.read_full_box_header
        reader.skip(3) # reserved
        field_size = reader.read_u8
        sample_count = reader.read_u32.to_i32
        sizes = Array(UInt32).new(sample_count)
        case field_size
        when 4_u8
          read_stz2_4bit(reader, sample_count, sizes)
        when 8_u8
          sample_count.times do
            break if reader.eof?
            sizes << reader.read_u8.to_u32
          end
        when 16_u8
          sample_count.times do
            break if reader.remaining < 2
            sizes << reader.read_u16.to_u32
          end
        end
        stbl.sample_sizes = sizes
      end

      private def read_stz2_4bit(reader : ByteReader, sample_count : Int32, sizes : Array(UInt32)) : Nil
        index = 0
        while index < sample_count && !reader.eof?
          byte = reader.read_u8
          sizes << (byte >> 4).to_u32
          index += 1
          if index < sample_count
            sizes << (byte & 0x0F_u8).to_u32
            index += 1
          end
        end
      end

      private def parse_stco(reader : ByteReader, stbl : SampleTableData) : Nil
        return if reader.remaining < 8
        reader.read_full_box_header
        count = reader.read_u32
        offsets = Array(UInt64).new(count.to_i32)
        count.times do
          break if reader.remaining < 4
          offsets << reader.read_u32.to_u64
        end
        stbl.chunk_offsets = offsets
      end

      private def parse_co64(reader : ByteReader, stbl : SampleTableData) : Nil
        return if reader.remaining < 8
        reader.read_full_box_header
        count = reader.read_u32
        offsets = Array(UInt64).new(count.to_i32)
        count.times do
          break if reader.remaining < 8
          offsets << reader.read_u64
        end
        stbl.chunk_offsets = offsets
      end

      private def parse_stss(reader : ByteReader, stbl : SampleTableData) : Nil
        return if reader.remaining < 8
        reader.read_full_box_header
        count = reader.read_u32
        sync = Set(Int32).new
        count.times do
          break if reader.remaining < 4
          sample_num = reader.read_u32
          sync << (sample_num - 1_u32).to_i32 if sample_num > 0
        end
        stbl.sync_samples = sync
      end

      private def build_track_info(track : ParsedTrack, sample_count : Int32) : TrackInfo
        entry = track.stbl.entry
        width = entry.width > 0 ? entry.width : track.tkhd_width
        height = entry.height > 0 ? entry.height : track.tkhd_height
        sample_rate = resolve_audio_sample_rate(track, entry)
        edit_media_time = resolve_edit_media_time(track.edits)
        encoder_delay = edit_media_time > 0 ? edit_media_time : entry.pre_skip

        TrackInfo.new(
          id: track.id,
          handler_type: track.handler_type,
          handler_name: track.handler_name,
          codec: entry.codec,
          timescale: track.timescale,
          duration: track.duration,
          language: track.language,
          width: width,
          height: height,
          sample_rate: sample_rate,
          channels: entry.channels,
          bits_per_sample: entry.bits_per_sample,
          bitrate: entry.bitrate,
          object_type_indication: entry.object_type_indication,
          codec_config: entry.codec_config,
          edits: track.edits,
          edit_media_time: edit_media_time,
          encoder_delay: encoder_delay,
          pcm_flags: entry.pcm_flags,
          sample_count: sample_count
        )
      end

      private def resolve_audio_sample_rate(track : ParsedTrack, entry : ParsedSampleEntry) : Int32
        return 0 unless track.handler_type == "soun" || AUDIO_CODECS.includes?(entry.codec)
        return entry.sample_rate if entry.sample_rate > 0
        track.timescale.to_i32
      end

      private def resolve_edit_media_time(edits : Array(EditEntry)) : Int64
        edits.each do |edit|
          return edit.media_time if edit.media_time >= 0
        end
        0_i64
      end

      private def build_progressive_samples(track_id : UInt32, stbl : SampleTableData) : Array(SampleMeta)
        sizes = stbl.sample_sizes
        return [] of SampleMeta if sizes.empty?

        offsets = expand_sample_offsets(sizes, stbl.stsc, stbl.chunk_offsets)
        return [] of SampleMeta if offsets.empty?

        dts_and_dur = expand_stts(stbl.stts, offsets.size)
        cts_offsets = expand_ctts(stbl.ctts, offsets.size)
        sync_set = stbl.sync_samples

        samples = Array(SampleMeta).new(offsets.size)
        offsets.each_with_index do |offset, idx|
          dts, duration = dts_and_dur[idx]
          cts_offset = cts_offsets[idx]
          keyframe = sync_set ? sync_set.includes?(idx) : true
          samples << SampleMeta.new(
            track_id: track_id,
            index: idx,
            offset: offset,
            size: sizes[idx],
            dts: dts,
            cts_offset: cts_offset,
            duration: duration,
            keyframe: keyframe
          )
        end
        samples
      end

      private def expand_sample_offsets(
        sizes : Array(UInt32),
        stsc : Array(StscEntry),
        chunks : Array(UInt64),
      ) : Array(UInt64)
        return [] of UInt64 if stsc.empty? || chunks.empty?
        offsets = Array(UInt64).new(sizes.size)
        sample_idx = 0

        stsc.each_with_index do |run, run_idx|
          start_chunk = run.first_chunk
          next_first = run_idx + 1 < stsc.size ? stsc[run_idx + 1].first_chunk : (chunks.size + 1).to_u32
          end_chunk = next_first > 0 ? next_first - 1_u32 : chunks.size.to_u32
          sample_idx = append_chunk_run_offsets(
            start_chunk, end_chunk, run.samples_per_chunk, chunks, sizes, sample_idx, offsets
          )
          break if sample_idx >= sizes.size
        end
        offsets
      end

      private def append_chunk_run_offsets(
        start_chunk : UInt32,
        end_chunk : UInt32,
        samples_per_chunk : UInt32,
        chunks : Array(UInt64),
        sizes : Array(UInt32),
        sample_idx : Int32,
        offsets : Array(UInt64),
      ) : Int32
        chunk_num = start_chunk
        while chunk_num <= end_chunk && sample_idx < sizes.size
          break if chunk_num == 0 || chunk_num.to_i32 > chunks.size
          cursor = chunks[chunk_num.to_i32 - 1]
          samples_per_chunk.times do
            break if sample_idx >= sizes.size
            offsets << cursor
            cursor += sizes[sample_idx].to_u64
            sample_idx += 1
          end
          chunk_num += 1_u32
        end
        sample_idx
      end

      private def expand_stts(stts : Array(SttsEntry), total : Int32) : Array(Tuple(Int64, UInt32))
        result = Array(Tuple(Int64, UInt32)).new(total)
        dts = 0_i64
        stts.each do |entry|
          entry.count.times do
            break if result.size >= total
            result << {dts, entry.delta}
            dts += entry.delta.to_i64
          end
          break if result.size >= total
        end
        while result.size < total
          result << {dts, 0_u32}
        end
        result
      end

      private def expand_ctts(ctts : Array(CttsEntry), total : Int32) : Array(Int64)
        return Array(Int64).new(total, 0_i64) if ctts.empty?
        result = Array(Int64).new(total)
        ctts.each do |entry|
          entry.count.times do
            break if result.size >= total
            result << entry.offset
          end
          break if result.size >= total
        end
        while result.size < total
          result << 0_i64
        end
        result
      end

      private def parse_traf(
        reader : ByteReader,
        moof_offset : UInt64,
        prev_traf_end : UInt64,
        tracks_by_id : Hash(UInt32, TrackInfo),
        trex_map : Hash(UInt32, TrexDefaults),
        track_next_dts : Hash(UInt32, Int64),
        track_next_index : Hash(UInt32, Int32),
        samples : Array(SampleMeta),
      ) : UInt64
        tfhd, base_dts, trun_readers = collect_traf_boxes(reader)
        return prev_traf_end unless tfhd
        return prev_traf_end if tfhd.duration_is_empty?

        track_id = tfhd.track_id
        is_audio = tracks_by_id[track_id]?.try(&.audio?) || false
        default_dur, default_size, default_flags = resolve_traf_defaults(tfhd, trex_map[track_id]?)

        base_offset = resolve_traf_base_offset(tfhd, moof_offset, prev_traf_end)
        current_dts = base_dts || track_next_dts.fetch(track_id, 0_i64)
        current_idx = track_next_index.fetch(track_id, 0)
        run_end_offset = base_offset

        trun_readers.each do |trun_reader|
          run_end_offset, current_dts, current_idx = parse_trun(
            trun_reader,
            track_id,
            is_audio,
            base_offset,
            run_end_offset,
            current_dts,
            current_idx,
            default_dur,
            default_size,
            default_flags,
            samples
          )
        end

        track_next_dts[track_id] = current_dts
        track_next_index[track_id] = current_idx
        run_end_offset
      end

      private def collect_traf_boxes(reader : ByteReader) : Tuple(TfhdData?, Int64?, Array(ByteReader))
        tfhd : TfhdData? = nil
        base_dts : Int64? = nil
        trun_readers = [] of ByteReader

        reader.each_child_box do |box_type, child|
          case box_type
          when "tfhd"
            tfhd = parse_tfhd(child)
          when "tfdt"
            base_dts = parse_tfdt(child)
          when "trun"
            trun_readers << child
          end
        end

        {tfhd, base_dts, trun_readers}
      end

      private def resolve_traf_defaults(tfhd : TfhdData, trex : TrexDefaults?) : Tuple(UInt32, UInt32, UInt32)
        default_dur = tfhd.default_sample_duration || trex.try(&.default_sample_duration) || 0_u32
        default_size = tfhd.default_sample_size || trex.try(&.default_sample_size) || 0_u32
        default_flags = tfhd.default_sample_flags || trex.try(&.default_sample_flags) || 0_u32
        {default_dur, default_size, default_flags}
      end

      private def resolve_traf_base_offset(
        tfhd : TfhdData,
        moof_offset : UInt64,
        prev_traf_end : UInt64,
      ) : UInt64
        if explicit = tfhd.base_data_offset
          explicit
        elsif tfhd.default_base_is_moof?
          moof_offset
        else
          prev_traf_end
        end
      end

      private def parse_tfhd(reader : ByteReader) : TfhdData?
        return if reader.remaining < 8
        _, flags = reader.read_full_box_header
        tfhd = TfhdData.new
        tfhd.track_id = reader.read_u32
        tfhd.duration_is_empty = (flags & 0x010000_u32) != 0
        tfhd.default_base_is_moof = (flags & 0x020000_u32) != 0
        tfhd.base_data_offset = reader.read_u64 if (flags & 0x000001_u32) != 0
        reader.skip(4) if (flags & 0x000002_u32) != 0 # sample_description_index
        tfhd.default_sample_duration = reader.read_u32 if (flags & 0x000008_u32) != 0
        tfhd.default_sample_size = reader.read_u32 if (flags & 0x000010_u32) != 0
        tfhd.default_sample_flags = reader.read_u32 if (flags & 0x000020_u32) != 0
        tfhd
      end

      private def parse_tfdt(reader : ByteReader) : Int64?
        return if reader.remaining < 8
        version, _ = reader.read_full_box_header
        if version == 1_u8
          return if reader.remaining < 8
          reader.read_u64.to_i64
        else
          reader.read_u32.to_i64
        end
      end

      private def parse_trun(
        reader : ByteReader,
        track_id : UInt32,
        is_audio : Bool,
        base_offset : UInt64,
        prev_end_offset : UInt64,
        current_dts : Int64,
        current_idx : Int32,
        default_dur : UInt32,
        default_size : UInt32,
        default_flags : UInt32,
        samples : Array(SampleMeta),
      ) : Tuple(UInt64, Int64, Int32)
        return {prev_end_offset, current_dts, current_idx} if reader.remaining < 8
        version, flags = reader.read_full_box_header
        sample_count = reader.read_u32

        data_cursor = if (flags & 0x000001_u32) != 0
                        data_offset = reader.read_i32.to_i64
                        (base_offset.to_i64 + data_offset).to_u64
                      else
                        prev_end_offset
                      end

        first_sample_flags = (flags & 0x000004_u32) != 0 ? reader.read_u32 : nil

        sample_count.times do |sample_in_run|
          dur = (flags & 0x000100_u32) != 0 ? reader.read_u32 : default_dur
          size = (flags & 0x000200_u32) != 0 ? reader.read_u32 : default_size
          sflags = resolve_trun_sample_flags(reader, flags, sample_in_run, first_sample_flags, default_flags)
          cts = read_trun_cts_offset(reader, version, flags)

          samples << SampleMeta.new(
            track_id: track_id,
            index: current_idx,
            offset: data_cursor,
            size: size,
            dts: current_dts,
            cts_offset: cts,
            duration: dur,
            keyframe: sample_flags_sync?(sflags, is_audio)
          )

          data_cursor += size.to_u64
          current_dts += dur.to_i64
          current_idx += 1
        end

        {data_cursor, current_dts, current_idx}
      end

      private def resolve_trun_sample_flags(
        reader : ByteReader,
        flags : UInt32,
        sample_in_run : UInt32,
        first_sample_flags : UInt32?,
        default_flags : UInt32,
      ) : UInt32
        return reader.read_u32 if (flags & 0x000400_u32) != 0
        return first_sample_flags if sample_in_run == 0 && first_sample_flags
        default_flags
      end

      private def read_trun_cts_offset(reader : ByteReader, version : UInt8, flags : UInt32) : Int64
        return 0_i64 if (flags & 0x000800_u32) == 0
        version == 1_u8 ? reader.read_i32.to_i64 : reader.read_u32.to_i64
      end

      private def sample_flags_sync?(sample_flags : UInt32, is_audio : Bool) : Bool
        return true if sample_flags == 0
        non_sync = (sample_flags & 0x00010000_u32) != 0
        return false if non_sync
        return true if is_audio
        depends_on = (sample_flags >> 24) & 0x03_u32
        depends_on != 1_u32
      end
    end
  end
end
