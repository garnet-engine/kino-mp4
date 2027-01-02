module Kino::MP4
  # Encodes *text* as a `tx3g` timed-text subtitle sample payload
  # (2-byte big-endian byte length prefix followed by UTF-8 bytes).
  def self.encode_tx3g_sample(text : String) : Bytes
    utf8 = text.to_slice
    if utf8.size > UInt16::MAX
      raise Error.new("tx3g subtitle text payload exceeds 65535 bytes (#{utf8.size})")
    end
    buf = Bytes.new(2 + utf8.size)
    IO::ByteFormat::BigEndian.encode(utf8.size.to_u16, buf[0, 2])
    buf[2, utf8.size].copy_from(utf8) unless utf8.empty?
    buf
  end

  # Extracts the UTF-8 text payload from a `tx3g` timed-text subtitle sample
  # (2-byte big-endian length prefix followed by UTF-8 text and optional
  # trailing modifier boxes such as `styl`).
  def self.decode_tx3g_sample(bytes : Bytes) : String
    return "" if bytes.size < 2
    text_len = IO::ByteFormat::BigEndian.decode(UInt16, bytes[0, 2]).to_i32
    return "" if text_len == 0
    actual_len = {text_len, bytes.size - 2}.min
    String.new(bytes[2, actual_len])
  end

  # Encodes a WebVTT subtitle cue as an ISO/IEC 14496-30 `wvtt` sample:
  # - Empty *text* produces an 8-byte `vtte` (`VTTEmptyCueBox`).
  # - Non-empty *text* produces a `vttc` (`VTTCueBox`) containing optional
  #   `iden` (*cue_id*), optional `sttg` (*settings*), and `payl` (*text*).
  def self.encode_wvtt_sample(
    text : String,
    *,
    cue_id : String? = nil,
    settings : String? = nil,
  ) : Bytes
    be = IO::ByteFormat::BigEndian
    if text.empty?
      buf = Bytes.new(8)
      be.encode(8_u32, buf[0, 4])
      buf[4, 4].copy_from("vtte".to_slice)
      return buf
    end

    inner = IO::Memory.new
    if id = cue_id
      unless id.empty?
        id_bytes = id.to_slice
        inner.write_bytes((id_bytes.size + 8).to_u32, be)
        inner.write("iden".to_slice)
        inner.write(id_bytes)
      end
    end
    if sttg = settings
      unless sttg.empty?
        sttg_bytes = sttg.to_slice
        inner.write_bytes((sttg_bytes.size + 8).to_u32, be)
        inner.write("sttg".to_slice)
        inner.write(sttg_bytes)
      end
    end
    payl_bytes = text.to_slice
    inner.write_bytes((payl_bytes.size + 8).to_u32, be)
    inner.write("payl".to_slice)
    inner.write(payl_bytes)

    payload = inner.to_slice
    result = Bytes.new(8 + payload.size)
    be.encode((8 + payload.size).to_u32, result[0, 4])
    result[4, 4].copy_from("vttc".to_slice)
    result[8, payload.size].copy_from(payload)
    result
  end

  # Extracts the UTF-8 cue payload text from an ISO/IEC 14496-30 `wvtt` sample
  # (`vttc` -> `payl`). Returns `""` for `vtte` (empty cue) or missing `payl`.
  def self.decode_wvtt_sample(bytes : Bytes) : String
    be = IO::ByteFormat::BigEndian
    pos = 0
    while pos + 8 <= bytes.size
      size = be.decode(UInt32, bytes[pos, 4]).to_i32
      box_type = String.new(bytes[pos + 4, 4])
      break if size < 8 || pos + size > bytes.size
      if box_type == "vtte"
        return ""
      elsif box_type == "vttc"
        inner_pos = pos + 8
        inner_end = pos + size
        while inner_pos + 8 <= inner_end
          child_size = be.decode(UInt32, bytes[inner_pos, 4]).to_i32
          child_type = String.new(bytes[inner_pos + 4, 4])
          break if child_size < 8 || inner_pos + child_size > inner_end
          if child_type == "payl"
            return String.new(bytes[inner_pos + 8, child_size - 8])
          end
          inner_pos += child_size
        end
      end
      pos += size
    end
    ""
  end

  # Parsers and builders for Dolby (`dac3`, `dec3`, `dmlp`) ISOBMFF codec
  # configuration boxes from raw audio frames.
  module CodecConfig
    extend self

    private AC3_BITRATES_KBPS = [
      32_u32, 40_u32, 48_u32, 56_u32, 64_u32, 80_u32, 96_u32, 112_u32,
      128_u32, 160_u32, 192_u32, 224_u32, 256_u32, 320_u32, 384_u32,
      448_u32, 512_u32, 576_u32, 640_u32,
    ]

    private AC3_SAMPLE_RATES  = [48_000, 44_100, 32_000]
    private EAC3_SAMPLE_RATES = [24_000, 22_050, 16_000]
    private EAC3_BLOCKS       = [1, 2, 3, 6]

    private class Dec3Substream
      property fscod : UInt8
      property bsid : UInt8
      property asvc : UInt8
      property bsmod : UInt8
      property acmod : UInt8
      property lfeon : UInt8
      property num_dep_sub : UInt8
      property chan_loc : UInt16

      def initialize(
        @fscod : UInt8,
        @bsid : UInt8,
        @acmod : UInt8,
        @lfeon : UInt8,
        @asvc : UInt8 = 0_u8,
        @bsmod : UInt8 = 0_u8,
        @num_dep_sub : UInt8 = 0_u8,
        @chan_loc : UInt16 = 0_u16,
      )
      end
    end

    # Parses a 3-byte `dac3` (`AC3SpecificBox`) payload from an AC-3 syncframe
    # header per ETSI TS 102 366 Annex F.4. Returns `nil` if *frame* is not a
    # valid AC-3 syncframe.
    def parse_dac3(frame : Bytes) : Bytes?
      return if frame.size < 7
      return unless frame[0] == 0x0B_u8 && frame[1] == 0x77_u8

      fscod = (frame[4] >> 6) & 0x03_u8
      return if fscod == 3_u8

      frmsizecod = frame[4] & 0x3F_u8
      bit_rate_code = (frmsizecod >> 1) & 0x1F_u8
      bsid = (frame[5] >> 3) & 0x1F_u8
      return if bsid > 10_u8

      bsmod = frame[5] & 0x07_u8

      bit_pos = 48
      acmod = read_bits(frame, bit_pos, 3).to_u8
      bit_pos += 3
      bit_pos += 2 if (acmod & 0x01_u8) != 0 && acmod != 0x01_u8 # cmixlev
      bit_pos += 2 if (acmod & 0x04_u8) != 0                     # surmixlev
      bit_pos += 2 if acmod == 0x02_u8                           # dsurmod
      lfeon = read_bits(frame, bit_pos, 1).to_u8

      pack_dac3(fscod, bsid, bsmod, acmod, lfeon, bit_rate_code)
    end

    # Builds a fallback 3-byte `dac3` payload from track parameters when no
    # AC-3 frame has been supplied yet.
    def default_dac3(sample_rate : Int32, channels : Int32, bitrate : UInt32 = 192_000_u32) : Bytes
      fscod = ac3_fscod(sample_rate)
      acmod, lfeon = ac3_channel_coding(channels)
      kbps = bitrate > 0 ? bitrate // 1000_u32 : 192_u32
      bit_rate_code = 10_u8
      AC3_BITRATES_KBPS.each_with_index do |rate, idx|
        bit_rate_code = idx.to_u8
        break if rate >= kbps
      end
      pack_dac3(fscod, 8_u8, 0_u8, acmod, lfeon, bit_rate_code)
    end

    # Parses a `dec3` (`EC3SpecificBox`) payload from an E-AC-3 access unit
    # per ETSI TS 102 366 Annex F.6. Returns `nil` if *frame* is not a valid
    # E-AC-3 syncframe.
    def parse_dec3(frame : Bytes) : Bytes?
      return if frame.size < 6
      return unless frame[0] == 0x0B_u8 && frame[1] == 0x77_u8

      ind_subs = [] of Dec3Substream
      sub_by_id = {} of UInt8 => Dec3Substream
      total_bytes = 0_u64
      total_samples = 0_u64
      sample_rate = 48_000
      pos = 0

      while pos + 6 <= frame.size
        break unless frame[pos] == 0x0B_u8 && frame[pos + 1] == 0x77_u8

        strmtyp = (frame[pos + 2] >> 6) & 0x03_u8
        substreamid = (frame[pos + 2] >> 3) & 0x07_u8
        frmsiz = (((frame[pos + 2] & 0x07_u8).to_i32 << 8) | frame[pos + 3].to_i32)
        frame_bytes = (frmsiz + 1) * 2
        break if frame_bytes < 6 || pos + frame_bytes > frame.size

        fscod = (frame[pos + 4] >> 6) & 0x03_u8
        numblkscod = fscod == 3_u8 ? 3_u8 : ((frame[pos + 4] >> 4) & 0x03_u8)
        fscod2 = fscod == 3_u8 ? ((frame[pos + 4] >> 4) & 0x03_u8) : 0_u8
        acmod = (frame[pos + 4] >> 1) & 0x07_u8
        lfeon = frame[pos + 4] & 0x01_u8
        bsid = (frame[pos + 5] >> 3) & 0x1F_u8
        return if ind_subs.empty? && (bsid <= 10_u8 || bsid > 16_u8)
        break if bsid <= 10_u8 || bsid > 16_u8

        sr = if fscod < 3_u8
               AC3_SAMPLE_RATES[fscod]
             elsif fscod2 < 3_u8
               EAC3_SAMPLE_RATES[fscod2]
             else
               48_000
             end
        sample_rate = sr if ind_subs.empty?

        total_bytes += frame_bytes.to_u64
        if strmtyp == 0_u8 || strmtyp == 2_u8
          if substreamid == 0_u8
            total_samples += (EAC3_BLOCKS[numblkscod] * 256).to_u64
          end
          unless sub_by_id.has_key?(substreamid)
            sub = Dec3Substream.new(fscod, bsid, acmod, lfeon)
            ind_subs << sub
            sub_by_id[substreamid] = sub
          end
        elsif strmtyp == 1_u8 && !ind_subs.empty?
          parent = sub_by_id[substreamid]? || ind_subs.last
          parent.num_dep_sub += 1_u8 if parent.num_dep_sub < 15_u8
          parent.chan_loc |= parse_eac3_dep_chan_loc(frame, pos, acmod)
        end

        pos += frame_bytes
      end

      return if ind_subs.empty?
      total_samples = 1536_u64 if total_samples == 0_u64
      data_rate = ((total_bytes * 8_u64 * sample_rate.to_u64 + total_samples * 1000_u64 - 1_u64) //
                   (total_samples * 1000_u64)).clamp(1_u64, 0x1FFF_u64).to_u16

      encode_dec3(data_rate, ind_subs)
    end

    # Builds a fallback 5-byte `dec3` payload from track parameters when no
    # E-AC-3 frame has been supplied yet.
    def default_dec3(sample_rate : Int32, channels : Int32, bitrate : UInt32 = 192_000_u32) : Bytes
      fscod = ac3_fscod(sample_rate)
      acmod, lfeon = ac3_channel_coding(channels)
      data_rate = (bitrate > 0 ? bitrate // 1000_u32 : 192_u32).clamp(1_u32, 0x1FFF_u32).to_u16
      encode_dec3(data_rate, [Dec3Substream.new(fscod, 16_u8, acmod, lfeon)])
    end

    # Returns `true` if *frame* starts with a Dolby TrueHD major sync header
    # (`0xF8726FBA` at byte offset 4).
    def truehd_major_sync?(frame : Bytes) : Bool
      frame.size >= 20 &&
        frame[4] == 0xF8_u8 &&
        frame[5] == 0x72_u8 &&
        frame[6] == 0x6F_u8 &&
        frame[7] == 0xBA_u8
    end

    # Parses a 10-byte `dmlp` (`MLPSpecificBox`) payload from a Dolby TrueHD
    # major sync frame per the Dolby TrueHD ISOBMFF specification. Returns
    # `nil` if *frame* does not contain a TrueHD major sync header.
    def parse_dmlp(frame : Bytes) : Bytes?
      return unless truehd_major_sync?(frame)

      dmlp = Bytes.new(10, 0_u8)
      # format_info (32 bits) verbatim from major sync bytes 8..11
      dmlp[0, 4].copy_from(frame[8, 4])
      # peak_data_rate (15 bits, low 15 bits of bytes 18..19) + 1 reserved bit (0)
      vbr_and_rate = IO::ByteFormat::BigEndian.decode(UInt16, frame[18, 2])
      peak_data_rate = vbr_and_rate & 0x7FFF_u16
      IO::ByteFormat::BigEndian.encode(peak_data_rate << 1, dmlp[4, 2])
      # reserved2 (32 bits) = 0
      dmlp
    end

    # Builds a fallback 10-byte `dmlp` payload from track parameters when no
    # TrueHD major sync frame has been supplied yet.
    def default_dmlp(sample_rate : Int32, channels : Int32) : Bytes
      rate_code = case sample_rate
                  when  48_000 then 0_u32
                  when  96_000 then 1_u32
                  when 192_000 then 2_u32
                  when  44_100 then 8_u32
                  when  88_200 then 9_u32
                  when 176_400 then 10_u32
                  else              0_u32
                  end
      ch_info = case channels
                when 1 then 0x00102001_u32
                when 2 then 0x0050A001_u32
                when 6 then 0x0007800F_u32
                when 8 then 0x000F801F_u32
                else        0x0050A001_u32
                end
      format_info = (rate_code << 28) | (ch_info & 0x0FFFFFFF_u32)
      dmlp = Bytes.new(10, 0_u8)
      IO::ByteFormat::BigEndian.encode(format_info, dmlp[0, 4])
      IO::ByteFormat::BigEndian.encode(0x0C7F_u16 << 1, dmlp[4, 2])
      dmlp
    end

    private def pack_dac3(
      fscod : UInt8,
      bsid : UInt8,
      bsmod : UInt8,
      acmod : UInt8,
      lfeon : UInt8,
      bit_rate_code : UInt8,
    ) : Bytes
      val = (fscod.to_u32 << 22) |
            (bsid.to_u32 << 17) |
            (bsmod.to_u32 << 14) |
            (acmod.to_u32 << 11) |
            (lfeon.to_u32 << 10) |
            (bit_rate_code.to_u32 << 5)
      Bytes[
        ((val >> 16) & 0xFF_u32).to_u8,
        ((val >> 8) & 0xFF_u32).to_u8,
        (val & 0xFF_u32).to_u8,
      ]
    end

    private def encode_dec3(data_rate : UInt16, subs : Array(Dec3Substream)) : Bytes
      io = IO::Memory.new
      num_ind = ({subs.size, 8}.min - 1).to_u16
      header = ((data_rate & 0x1FFF_u16) << 3) | (num_ind & 0x0007_u16)
      io.write_bytes(header, IO::ByteFormat::BigEndian)

      subs.first(8).each do |sub|
        io.write_byte(((sub.fscod & 0x03_u8) << 6) | ((sub.bsid & 0x1F_u8) << 1))
        io.write_byte(((sub.asvc & 0x01_u8) << 7) | ((sub.bsmod & 0x07_u8) << 4) |
                      ((sub.acmod & 0x07_u8) << 1) | (sub.lfeon & 0x01_u8))
        if sub.num_dep_sub > 0
          dep_word = ((sub.num_dep_sub.to_u16 & 0x000F_u16) << 9) | (sub.chan_loc & 0x01FF_u16)
          io.write_bytes(dep_word, IO::ByteFormat::BigEndian)
        else
          io.write_byte(0_u8)
        end
      end
      io.to_slice
    end

    private def parse_eac3_dep_chan_loc(frame : Bytes, offset : Int32, acmod : UInt8) : UInt16
      bit_pos = offset * 8 + 40
      bit_pos += 5 # bsid
      bit_pos += 5 # dialnorm
      compre = read_bits(frame, bit_pos, 1)
      bit_pos += 1
      bit_pos += 8 if compre == 1_u32
      if acmod == 0_u8
        bit_pos += 5 # dialnorm2
        compr2e = read_bits(frame, bit_pos, 1)
        bit_pos += 1
        bit_pos += 8 if compr2e == 1_u32
      end
      chanmape = read_bits(frame, bit_pos, 1)
      bit_pos += 1
      return 0_u16 unless chanmape == 1_u32
      chanmap = read_bits(frame, bit_pos, 16)
      # Map chanmap bits 10..2 (Lc/Rc..LFE2) to 9-bit chan_loc (ETSI TS 102 366 Table F.6.1)
      ((chanmap >> 2) & 0x01FF_u32).to_u16
    end

    private def ac3_fscod(sample_rate : Int32) : UInt8
      case sample_rate
      when 48_000 then 0_u8
      when 44_100 then 1_u8
      when 32_000 then 2_u8
      else             0_u8
      end
    end

    private def ac3_channel_coding(channels : Int32) : Tuple(UInt8, UInt8)
      case channels
      when 1 then {1_u8, 0_u8}
      when 2 then {2_u8, 0_u8}
      when 3 then {3_u8, 0_u8}
      when 4 then {6_u8, 0_u8}
      when 5 then {7_u8, 0_u8}
      when 6 then {7_u8, 1_u8}
      else        {2_u8, 0_u8}
      end
    end

    private def read_bits(data : Bytes, bit_pos : Int32, count : Int32) : UInt32
      val = 0_u32
      count.times do |i|
        pos = bit_pos + i
        byte_idx = pos >> 3
        break if byte_idx >= data.size
        bit_idx = 7 - (pos & 7)
        val = (val << 1) | ((data[byte_idx] >> bit_idx) & 1_u8).to_u32
      end
      val
    end
  end
end
