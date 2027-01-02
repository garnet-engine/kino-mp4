require "./codec_config"

module Kino::MP4
  # Raised when MP4 muxing fails or receives invalid input.
  class Error < Exception
  end

  # Video codecs supported by `Kino::MP4::Writer`.
  enum VideoCodec
    # H.264 / AVC (`avc1` with `avcC`)
    H264
    # H.265 / HEVC (`hvc1` with `hvcC`)
    HEVC
    # VP9 (`vp09` with `vpcC`)
    VP9
    # AV1 (`av01` with `av1C`)
    AV1
    # MPEG-1 Video (`mp4v` with `esds`, objectTypeIndication `0x6A`)
    MPEG1
    # MPEG-2 Video (`mp4v` with `esds`, objectTypeIndication `0x60`..`0x65`, default `0x61`)
    MPEG2

    def fourcc : String
      case self
      when H264         then "avc1"
      when HEVC         then "hvc1"
      when VP9          then "vp09"
      when AV1          then "av01"
      when MPEG1, MPEG2 then "mp4v"
      else                   raise Error.new("Unsupported video codec: #{self}")
      end
    end
  end

  # Audio codecs supported by `Kino::MP4::Writer` and `Kino::MP4.write_audio`.
  enum AudioCodec
    # MPEG-4 AAC (`mp4a` with `esds` AudioSpecificConfig)
    AAC
    # Opus (`Opus` with `dOps` OpusSpecificBox)
    Opus
    # FLAC (`fLaC` with `dfLa` FLACSpecificBox)
    FLAC
    # Apple Lossless (`alac` with 24-byte `alac` magic cookie)
    ALAC
    # MPEG-1/2 Audio Layer III (`mp4a` with `esds` objectTypeIndication `0x6B` / `0x69`)
    MP3
    # Dolby Digital AC-3 (`ac-3` with `dac3` AC3SpecificBox)
    AC3
    # Dolby Digital Plus E-AC-3 (`ec-3` with `dec3` EC3SpecificBox)
    EAC3
    # Dolby TrueHD (`mlpa` with `dmlp` MLPSpecificBox)
    TrueHD

    def fourcc : String
      case self
      when AAC, MP3 then "mp4a"
      when Opus     then "Opus"
      when FLAC     then "fLaC"
      when ALAC     then "alac"
      when AC3      then "ac-3"
      when EAC3     then "ec-3"
      when TrueHD   then "mlpa"
      else               raise Error.new("Unsupported audio codec: #{self}")
      end
    end
  end

  # Subtitle codecs supported by `Kino::MP4::Writer`.
  enum SubtitleCodec
    # 3GPP Timed Text (`tx3g`, `sbtl` handler)
    TX3G
    # ISO/IEC 14496-30 WebVTT (`wvtt`, `text` handler with `vttC`)
    WebVTT

    def fourcc : String
      case self
      when TX3G   then "tx3g"
      when WebVTT then "wvtt"
      else             raise Error.new("Unsupported subtitle codec: #{self}")
      end
    end

    def handler_type : String
      case self
      when TX3G   then "sbtl"
      when WebVTT then "text"
      else             raise Error.new("Unsupported subtitle codec: #{self}")
      end
    end
  end

  # Configuration for an ISO BMFF video track (`avc1`, `hvc1`, `vp09`, `av01`,
  # or MPEG-1/MPEG-2 `mp4v`).
  #
  # For H.264 via the 5-argument constructor, *sps* and *pps* must be raw NAL
  # unit bytes without Annex-B start codes (starting with `0x67` / `0x68` or
  # equivalent NAL header byte).
  struct VideoTrackConfig
    getter codec : VideoCodec
    getter width : Int32
    getter height : Int32
    getter timescale : UInt32
    getter sps : Bytes
    getter pps : Bytes
    getter codec_config : Bytes
    getter object_type_indication : UInt8?
    getter bitrate : UInt32

    # Backwards-compatible H.264/AVC (`avc1`) constructor taking raw SPS and PPS NAL units.
    def initialize(@width : Int32, @height : Int32, @timescale : UInt32, @sps : Bytes, @pps : Bytes)
      raise ArgumentError.new("Video dimensions must be positive") unless @width > 0 && @height > 0
      raise ArgumentError.new("Video timescale must be positive") unless @timescale > 0
      raise ArgumentError.new("H.264 SPS must be at least 4 bytes") if @sps.size < 4
      raise ArgumentError.new("H.264 PPS cannot be empty") if @pps.empty?
      @codec = VideoCodec::H264
      @codec_config = Bytes.empty
      @object_type_indication = nil
      @bitrate = 0_u32
    end

    # Multi-codec video track constructor accepting raw codec configuration box payload:
    # - `VideoCodec::H264`: raw `avcC` record (at least 7 bytes)
    # - `VideoCodec::HEVC`: raw `hvcC` `HEVCDecoderConfigurationRecord` (at least 23 bytes)
    # - `VideoCodec::VP9`: raw `vpcC` v1 `VPCodecConfigurationRecord` (at least 8 bytes,
    #   without the 4-byte full-box version/flags header)
    # - `VideoCodec::AV1`: raw `av1C` `AV1CodecConfigurationRecord` (at least 4 bytes)
    # - `VideoCodec::MPEG1`: optional sequence header for `esds` (`objectTypeIndication = 0x6A`)
    # - `VideoCodec::MPEG2`: optional sequence header for `esds` (`objectTypeIndication` in `0x60..0x65`, default `0x61`)
    def initialize(
      @codec : VideoCodec,
      @width : Int32,
      @height : Int32,
      @timescale : UInt32,
      @codec_config : Bytes = Bytes.empty,
      *,
      @object_type_indication : UInt8? = nil,
      @bitrate : UInt32 = 0_u32,
    )
      raise ArgumentError.new("Video dimensions must be positive") unless @width > 0 && @height > 0
      raise ArgumentError.new("Video timescale must be positive") unless @timescale > 0
      case @codec
      when VideoCodec::H264
        raise ArgumentError.new("H.264 avcC config must be at least 7 bytes") if @codec_config.size < 7
      when VideoCodec::HEVC
        raise ArgumentError.new("HEVC hvcC config must be at least 23 bytes") if @codec_config.size < 23
      when VideoCodec::VP9
        raise ArgumentError.new("VP9 vpcC config must be at least 8 bytes") if @codec_config.size < 8
      when VideoCodec::AV1
        raise ArgumentError.new("AV1 av1C config must be at least 4 bytes") if @codec_config.size < 4
      when VideoCodec::MPEG1
        @object_type_indication ||= 0x6A_u8
      when VideoCodec::MPEG2
        oti = @object_type_indication || 0x61_u8
        unless oti.in?(0x60_u8..0x65_u8)
          raise ArgumentError.new("MPEG-2 objectTypeIndication must be in 0x60..0x65 (got 0x#{oti.to_s(16)})")
        end
        @object_type_indication = oti
      end
      @sps = Bytes.empty
      @pps = Bytes.empty
    end

    def self.h264(width : Int32, height : Int32, timescale : UInt32, sps : Bytes, pps : Bytes) : self
      new(width, height, timescale, sps, pps)
    end

    def self.hevc(width : Int32, height : Int32, timescale : UInt32, hvcc : Bytes) : self
      new(VideoCodec::HEVC, width, height, timescale, hvcc)
    end

    def self.vp9(width : Int32, height : Int32, timescale : UInt32, vpcc : Bytes) : self
      new(VideoCodec::VP9, width, height, timescale, vpcc)
    end

    def self.vp9(
      width : Int32,
      height : Int32,
      timescale : UInt32,
      *,
      profile : UInt8 = 0_u8,
      level : UInt8 = 10_u8,
      bit_depth : UInt8 = 8_u8,
      chroma_subsampling : UInt8 = 1_u8,
      full_range : Bool = false,
      colour_primaries : UInt8 = 2_u8,
      transfer_characteristics : UInt8 = 2_u8,
      matrix_coefficients : UInt8 = 2_u8,
    ) : self
      vpcc = Bytes.new(8)
      vpcc[0] = profile
      vpcc[1] = level
      vpcc[2] = ((bit_depth & 0x0F_u8) << 4) | ((chroma_subsampling & 0x07_u8) << 1) | (full_range ? 1_u8 : 0_u8)
      vpcc[3] = colour_primaries
      vpcc[4] = transfer_characteristics
      vpcc[5] = matrix_coefficients
      vpcc[6] = 0_u8
      vpcc[7] = 0_u8
      new(VideoCodec::VP9, width, height, timescale, vpcc)
    end

    def self.av1(width : Int32, height : Int32, timescale : UInt32, av1c : Bytes) : self
      new(VideoCodec::AV1, width, height, timescale, av1c)
    end

    def self.mpeg1(width : Int32, height : Int32, timescale : UInt32, codec_config : Bytes = Bytes.empty,
                   *, bitrate : UInt32 = 0_u32) : self
      new(VideoCodec::MPEG1, width, height, timescale, codec_config,
        object_type_indication: 0x6A_u8, bitrate: bitrate)
    end

    def self.mpeg2(width : Int32, height : Int32, timescale : UInt32, codec_config : Bytes = Bytes.empty,
                   *, object_type_indication : UInt8 = 0x61_u8, bitrate : UInt32 = 0_u32) : self
      new(VideoCodec::MPEG2, width, height, timescale, codec_config,
        object_type_indication: object_type_indication, bitrate: bitrate)
    end
  end

  # Configuration for an ISO BMFF audio track (`mp4a`, `Opus`, `fLaC`, `alac`,
  # `ac-3`, `ec-3`, or `mlpa`).
  struct AudioTrackConfig
    getter codec : AudioCodec
    getter sample_rate : Int32
    getter channels : Int32
    getter codec_config : Bytes
    getter bits_per_sample : Int32
    getter bitrate : UInt32
    getter object_type_indication : UInt8?

    # Backwards-compatible alias for `codec_config` (MPEG-4 AudioSpecificConfig for AAC).
    def audio_specific_config : Bytes
      @codec_config
    end

    # Backwards-compatible MPEG-4 AAC (`mp4a`) constructor.
    def initialize(@sample_rate : Int32, @channels : Int32, audio_specific_config : Bytes,
                   @bitrate : UInt32 = 192_000_u32)
      raise ArgumentError.new("Audio sample rate must be positive") unless @sample_rate > 0
      raise ArgumentError.new("Audio channels must be positive") unless @channels > 0
      raise ArgumentError.new("AudioSpecificConfig cannot be empty") if audio_specific_config.empty?
      @codec = AudioCodec::AAC
      @codec_config = audio_specific_config
      @bits_per_sample = 16
      @object_type_indication = 0x40_u8
    end

    # Multi-codec audio track constructor:
    # - `AudioCodec::AAC`: raw MPEG-4 `AudioSpecificConfig` (for `esds`)
    # - `AudioCodec::Opus`: raw `dOps` `OpusSpecificBox` payload (at least 11 bytes)
    # - `AudioCodec::FLAC`: `dfLa` metadata blocks (at least 38 bytes, starting with a
    #   4-byte FLAC metadata block header) or raw 34-byte STREAMINFO (wrapped automatically)
    # - `AudioCodec::ALAC`: 24-byte `ALACSpecificConfig` magic cookie (for `alac` config box)
    # - `AudioCodec::MP3`: optional config; `esds` uses `0x6B` (MPEG-1, >= 32 kHz) or `0x69` (MPEG-2)
    # - `AudioCodec::AC3`: optional 3-byte `dac3` payload (auto-parsed from first AC-3 frame when empty)
    # - `AudioCodec::EAC3`: optional `dec3` payload >= 5 bytes (auto-parsed from first E-AC-3 frame when empty)
    # - `AudioCodec::TrueHD`: optional 10-byte `dmlp` payload (auto-parsed from first major sync when empty)
    def initialize(
      @codec : AudioCodec,
      @sample_rate : Int32,
      @channels : Int32,
      @codec_config : Bytes = Bytes.empty,
      @bits_per_sample : Int32 = 16,
      @bitrate : UInt32 = 192_000_u32,
      *,
      @object_type_indication : UInt8? = nil,
    )
      raise ArgumentError.new("Audio sample rate must be positive") unless @sample_rate > 0
      raise ArgumentError.new("Audio channels must be positive") unless @channels > 0
      raise ArgumentError.new("Audio bits_per_sample must be positive") unless @bits_per_sample > 0
      case @codec
      when AudioCodec::AAC
        raise ArgumentError.new("AudioSpecificConfig cannot be empty") if @codec_config.empty?
        @object_type_indication ||= 0x40_u8
      when AudioCodec::Opus
        raise ArgumentError.new("Opus dOps config must be at least 11 bytes") if @codec_config.size < 11
      when AudioCodec::FLAC
        unless @codec_config.size == 34 || @codec_config.size >= 38
          raise ArgumentError.new("FLAC dfLa config must be 34-byte STREAMINFO or at least 38 bytes")
        end
      when AudioCodec::ALAC
        raise ArgumentError.new("ALAC config must be at least 24 bytes") if @codec_config.size < 24
      when AudioCodec::MP3
        oti = @object_type_indication || (@sample_rate >= 32_000 ? 0x6B_u8 : 0x69_u8)
        unless oti == 0x6B_u8 || oti == 0x69_u8
          raise ArgumentError.new("MP3 objectTypeIndication must be 0x6B (MPEG-1) or 0x69 (MPEG-2)")
        end
        @object_type_indication = oti
      when AudioCodec::AC3
        if !@codec_config.empty? && @codec_config.size != 3
          raise ArgumentError.new("AC-3 dac3 config must be 3 bytes")
        end
      when AudioCodec::EAC3
        if !@codec_config.empty? && @codec_config.size < 5
          raise ArgumentError.new("E-AC-3 dec3 config must be at least 5 bytes")
        end
      when AudioCodec::TrueHD
        if !@codec_config.empty? && @codec_config.size < 10
          raise ArgumentError.new("TrueHD dmlp config must be at least 10 bytes")
        end
      end
    end

    def self.aac(sample_rate : Int32, channels : Int32, audio_specific_config : Bytes,
                 bitrate : UInt32 = 192_000_u32) : self
      new(sample_rate, channels, audio_specific_config, bitrate)
    end

    def self.opus(channels : Int32, dops : Bytes, sample_rate : Int32 = 48_000,
                  bitrate : UInt32 = 128_000_u32) : self
      new(AudioCodec::Opus, sample_rate, channels, dops, 16, bitrate)
    end

    def self.opus(
      channels : Int32,
      *,
      pre_skip : UInt16 = 312_u16,
      input_sample_rate : UInt32 = 48_000_u32,
      output_gain : Int16 = 0_i16,
      bitrate : UInt32 = 128_000_u32,
    ) : self
      dops = Bytes.new(11)
      dops[0] = 0_u8
      dops[1] = channels.to_u8
      IO::ByteFormat::BigEndian.encode(pre_skip, dops[2, 2])
      IO::ByteFormat::BigEndian.encode(input_sample_rate, dops[4, 4])
      IO::ByteFormat::BigEndian.encode(output_gain, dops[8, 2])
      dops[10] = 0_u8
      new(AudioCodec::Opus, 48_000, channels, dops, 16, bitrate)
    end

    def self.flac(sample_rate : Int32, channels : Int32, dfla : Bytes,
                  bits_per_sample : Int32 = 16, bitrate : UInt32 = 0_u32) : self
      new(AudioCodec::FLAC, sample_rate, channels, dfla, bits_per_sample, bitrate)
    end

    def self.alac(sample_rate : Int32, channels : Int32, magic_cookie : Bytes,
                  bits_per_sample : Int32 = 16, bitrate : UInt32 = 0_u32) : self
      new(AudioCodec::ALAC, sample_rate, channels, magic_cookie, bits_per_sample, bitrate)
    end

    def self.mp3(sample_rate : Int32, channels : Int32, *,
                 object_type_indication : UInt8? = nil, bitrate : UInt32 = 128_000_u32) : self
      new(AudioCodec::MP3, sample_rate, channels, Bytes.empty, 16, bitrate,
        object_type_indication: object_type_indication)
    end

    def self.ac3(sample_rate : Int32, channels : Int32, dac3 : Bytes = Bytes.empty,
                 *, bitrate : UInt32 = 192_000_u32) : self
      new(AudioCodec::AC3, sample_rate, channels, dac3, 16, bitrate)
    end

    def self.eac3(sample_rate : Int32, channels : Int32, dec3 : Bytes = Bytes.empty,
                  *, bitrate : UInt32 = 192_000_u32) : self
      new(AudioCodec::EAC3, sample_rate, channels, dec3, 16, bitrate)
    end

    def self.truehd(sample_rate : Int32, channels : Int32, dmlp : Bytes = Bytes.empty,
                    *, bits_per_sample : Int32 = 24, bitrate : UInt32 = 0_u32) : self
      new(AudioCodec::TrueHD, sample_rate, channels, dmlp, bits_per_sample, bitrate)
    end

    def self.parse_dac3(frame : Bytes) : Bytes?
      CodecConfig.parse_dac3(frame)
    end

    def self.parse_dec3(frame : Bytes) : Bytes?
      CodecConfig.parse_dec3(frame)
    end

    def self.parse_dmlp(frame : Bytes) : Bytes?
      CodecConfig.parse_dmlp(frame)
    end
  end

  # Configuration for an ISO BMFF subtitle track (`tx3g` or WebVTT `wvtt`).
  struct SubtitleTrackConfig
    getter codec : SubtitleCodec
    getter timescale : UInt32
    getter language : String
    getter width : Int32
    getter height : Int32
    getter config : String

    def initialize(
      @codec : SubtitleCodec = SubtitleCodec::TX3G,
      @timescale : UInt32 = 1000_u32,
      @language : String = "und",
      @width : Int32 = 0,
      @height : Int32 = 0,
      @config : String = "WEBVTT",
    )
      raise ArgumentError.new("Subtitle timescale must be positive") unless @timescale > 0
      if @codec == SubtitleCodec::WebVTT && @config.empty?
        raise ArgumentError.new("WebVTT vttC config cannot be empty")
      end
    end

    def self.tx3g(timescale : UInt32 = 1000_u32, language : String = "und",
                  width : Int32 = 0, height : Int32 = 0) : self
      new(SubtitleCodec::TX3G, timescale, language, width, height)
    end

    def self.webvtt(timescale : UInt32 = 1000_u32, language : String = "und",
                    config : String = "WEBVTT", width : Int32 = 0, height : Int32 = 0) : self
      new(SubtitleCodec::WebVTT, timescale, language, width, height, config)
    end
  end

  # Pure-Crystal ISO BMFF / MP4 muxer supporting both:
  #
  # - **Progressive `+faststart` MP4** (`fragmented: false`, default for file
  #   paths): writes `ftyp` + `moov` + `mdat` on `#finish` with exact chunk
  #   offsets for universal playback and AI video-vision ingest.
  # - **Fragmented MP4 (`fMP4`)** (`fragmented: true`, default for arbitrary
  #   `IO` targets): writes `ftyp` + initialization `moov(mvex)` immediately,
  #   then streams `moof` + `mdat` fragments directly into any non-seekable
  #   `IO` (sockets, HTTP chunked responses, pipes, `IO::Memory`, or files)
  #   with zero seeking and zero temporary files — ideal for continuous live
  #   video streaming!
  class Writer
    private record SampleEntry, offset : UInt64, size : UInt32, duration : UInt32, keyframe : Bool, cts_offset : Int32 = 0
    private record FragSample, payload : Bytes, duration : UInt32, keyframe : Bool, cts_offset : Int32 = 0

    getter path : String?
    getter video_config : VideoTrackConfig
    getter audio_config : AudioTrackConfig?
    getter subtitle_config : SubtitleTrackConfig?
    getter? fragmented : Bool
    getter video_samples = 0
    getter audio_samples = 0
    getter subtitle_samples = 0
    getter fragments_written = 0
    getter? finished = false
    getter? closed = false

    @io : IO?
    @owns_io : Bool
    @mdat_path : String? = nil
    @mdat_io : IO? = nil
    @mdat_bytes = 0_u64
    @video_entries = [] of SampleEntry
    @audio_entries = [] of SampleEntry
    @subtitle_entries = [] of SampleEntry
    @parsed_audio_config : Bytes? = nil

    # Fragmented streaming state
    @init_written = false
    @frag_seq = 0_u32
    @video_base_dts = 0_u64
    @audio_base_dts = 0_u64
    @subtitle_base_dts = 0_u64
    @frag_video = [] of FragSample
    @frag_audio = [] of FragSample
    @frag_subtitle = [] of FragSample

    # Opens a `Kino::MP4::Writer`, yields it to the block, finishes it on normal
    # completion, and always closes it when the block exits. Returns the
    # block's value.
    def self.open(*args, **kwargs, &)
      writer = new(*args, **kwargs)
      begin
        result = yield writer
        writer.finish unless writer.finished? || writer.closed?
        result
      ensure
        writer.close
      end
    end

    # Creates an MP4 writer targeting a file at *path*.
    # Defaults to progressive `+faststart` (`fragmented: false`).
    def initialize(path : String, @video_config : VideoTrackConfig,
                   @audio_config : AudioTrackConfig? = nil,
                   @subtitle_config : SubtitleTrackConfig? = nil, *, @fragmented : Bool = false)
      raise ArgumentError.new("MP4 output path cannot be empty") if path.empty?
      @path = path
      Dir.mkdir_p(File.dirname(path))
      if @fragmented
        @io = File.open(path, "wb")
        @owns_io = true
      else
        @io = nil
        @owns_io = false
        mdat_path = "#{path}.#{Process.pid}.#{object_id}.mdat"
        @mdat_path = mdat_path
        @mdat_io = File.open(mdat_path, "wb")
      end
    end

    # Creates an MP4 writer backed by any Crystal `IO` (file, `IO::Memory`,
    # socket, pipe, HTTP response). Defaults to `fragmented: true` so continuous
    # live streaming works without seeking or temporary files.
    def initialize(io : IO, @video_config : VideoTrackConfig,
                   @audio_config : AudioTrackConfig? = nil,
                   @subtitle_config : SubtitleTrackConfig? = nil, *, @fragmented : Bool = true)
      @path = nil
      @io = io
      @owns_io = false
      unless @fragmented
        @mdat_io = IO::Memory.new
      end
    end

    # Sets or replaces the audio track configuration before the init segment or
    # `#finish` is written.
    def audio_config=(config : AudioTrackConfig?) : AudioTrackConfig?
      raise Error.new("MP4 writer is already finalized") if @finished || @closed
      raise Error.new("Cannot change audio_config after fragmented init segment was written") if @init_written
      @parsed_audio_config = nil
      @audio_config = config
    end

    # Sets or replaces the subtitle track configuration before the init segment
    # or `#finish` is written.
    def subtitle_config=(config : SubtitleTrackConfig?) : SubtitleTrackConfig?
      raise Error.new("MP4 writer is already finalized") if @finished || @closed
      raise Error.new("Cannot change subtitle_config after fragmented init segment was written") if @init_written
      @subtitle_config = config
    end

    # Writes one raw H.264/HEVC NAL unit (no Annex-B start code or length prefix).
    # Automatically prepends the 4-byte big-endian length prefix.
    def write_video_nal(nal : Bytes, duration : UInt32, *, keyframe : Bool, cts_offset : Int32 = 0) : Nil
      raise ArgumentError.new("Video NAL unit cannot be empty") if nal.empty?
      avcc = Bytes.new(4 + nal.size)
      IO::ByteFormat::BigEndian.encode(nal.size.to_u32, avcc[0, 4])
      avcc[4, nal.size].copy_from(nal)
      write_video_sample(avcc, duration, keyframe: keyframe, cts_offset: cts_offset)
    end

    # Writes one encoded video sample (length-prefixed AVCC/HVCC access unit,
    # VP9 frame, AV1 temporal unit, or MPEG-1/2 picture).
    def write_video_sample(avcc_payload : Bytes, duration : UInt32, *, keyframe : Bool, cts_offset : Int32 = 0) : Nil
      raise Error.new("MP4 writer is already closed") if @closed || @finished
      raise ArgumentError.new("Video sample cannot be empty") if avcc_payload.empty?
      raise ArgumentError.new("Sample duration must be positive") unless duration > 0
      if @fragmented
        # Flush previous fragment on each new keyframe so every fragment starts cleanly on IDR.
        has_buffered = !@frag_video.empty? || !@frag_audio.empty? || !@frag_subtitle.empty?
        flush_fragment if keyframe && has_buffered && audio_init_ready?
        @frag_video << FragSample.new(avcc_payload.dup, duration, keyframe, cts_offset)
      else
        mdat = @mdat_io || raise Error.new("MP4 staging stream is closed")
        offset = @mdat_bytes
        mdat.write(avcc_payload)
        sample_size = avcc_payload.size.to_u32
        @mdat_bytes += sample_size.to_u64
        @video_entries << SampleEntry.new(offset, sample_size, duration, keyframe, cts_offset)
      end
      @video_samples += 1
    end

    # Writes one encoded audio sample (raw AAC frame, Opus packet, FLAC frame,
    # ALAC packet, MP3 frame, AC-3 syncframe, E-AC-3 access unit, or TrueHD
    # access unit).
    def write_audio_sample(aac_frame : Bytes, duration : UInt32) : Nil
      raise Error.new("MP4 writer is already closed") if @closed || @finished
      ac = @audio_config || raise Error.new("Audio track configuration must be set before writing audio samples")
      raise ArgumentError.new("Audio sample cannot be empty") if aac_frame.empty?
      raise ArgumentError.new("Sample duration must be positive") unless duration > 0

      capture_audio_frame_config(ac, aac_frame)
      is_sync = ac.codec == AudioCodec::TrueHD ? CodecConfig.truehd_major_sync?(aac_frame) : true

      if @fragmented
        @frag_audio << FragSample.new(aac_frame.dup, duration, is_sync)
      else
        mdat = @mdat_io || raise Error.new("MP4 staging stream is closed")
        offset = @mdat_bytes
        mdat.write(aac_frame)
        sample_size = aac_frame.size.to_u32
        @mdat_bytes += sample_size.to_u64
        @audio_entries << SampleEntry.new(offset, sample_size, duration, is_sync)
      end
      @audio_samples += 1
    end

    # Writes one UTF-8 subtitle cue encoded for the configured subtitle codec
    # (`tx3g` 2-byte length-prefixed UTF-8 or WebVTT `vttc`/`payl` cue box).
    def write_subtitle_sample(
      text : String,
      duration : UInt32,
      *,
      cue_id : String? = nil,
      settings : String? = nil,
    ) : Nil
      sc = @subtitle_config || raise Error.new("Subtitle track configuration must be set before writing subtitle samples")
      payload = case sc.codec
                when SubtitleCodec::TX3G
                  Kino::MP4.encode_tx3g_sample(text)
                when SubtitleCodec::WebVTT
                  Kino::MP4.encode_wvtt_sample(text, cue_id: cue_id, settings: settings)
                else
                  raise Error.new("Unsupported subtitle codec: #{sc.codec}")
                end
      write_raw_subtitle_sample(payload, duration)
    end

    # Writes one pre-encoded subtitle sample payload (`tx3g` or `wvtt`).
    def write_raw_subtitle_sample(payload : Bytes, duration : UInt32) : Nil
      raise Error.new("MP4 writer is already closed") if @closed || @finished
      raise Error.new("Subtitle track configuration must be set before writing subtitle samples") unless @subtitle_config
      raise ArgumentError.new("Subtitle sample cannot be empty") if payload.empty?
      raise ArgumentError.new("Sample duration must be positive") unless duration > 0

      if @fragmented
        @frag_subtitle << FragSample.new(payload.dup, duration, true)
      else
        mdat = @mdat_io || raise Error.new("MP4 staging stream is closed")
        offset = @mdat_bytes
        mdat.write(payload)
        sample_size = payload.size.to_u32
        @mdat_bytes += sample_size.to_u64
        @subtitle_entries << SampleEntry.new(offset, sample_size, duration, true)
      end
      @subtitle_samples += 1
    end

    # In `fragmented: true` mode, immediately writes the initialization segment
    # (if not yet written) and flushes all buffered video/audio/subtitle samples
    # as one self-contained `moof` + `mdat` fragment directly to the backing `IO`.
    # Call this periodically (or per-frame) for low-latency live streaming.
    def flush_fragment : Nil
      return unless @fragmented
      raise Error.new("MP4 writer is already closed") if @closed || @finished
      return if @frag_video.empty? && @frag_audio.empty? && @frag_subtitle.empty?
      out_io = @io || raise Error.new("MP4 output IO is closed")

      unless @init_written
        out_io.write(build_ftyp)
        out_io.write(build_fragmented_init_moov)
        @init_written = true
      end

      @frag_seq += 1_u32
      moof, mdat_payload = build_fragment(@frag_seq, @frag_video, @frag_audio, @frag_subtitle)
      out_io.write(moof)
      write_u32(out_io, (mdat_payload.size + 8).to_u32)
      out_io << "mdat"
      out_io.write(mdat_payload)
      out_io.flush

      @frag_video.each { |s| @video_base_dts += s.duration.to_u64 }
      @frag_audio.each { |s| @audio_base_dts += s.duration.to_u64 }
      @frag_subtitle.each { |s| @subtitle_base_dts += s.duration.to_u64 }
      @frag_video.clear
      @frag_audio.clear
      @frag_subtitle.clear
      @fragments_written += 1
    end

    # Finalizes the MP4 output:
    # - In progressive mode: writes `ftyp` + `moov` + `mdat` (`+faststart`).
    # - In fragmented mode: flushes any remaining buffered fragment.
    def finish : Nil
      return if @finished
      raise Error.new("MP4 writer was aborted") if @closed

      if @fragmented
        flush_fragment
        if @owns_io
          @io.try &.close
          @io = nil
        end
        @finished = true
        return
      end

      close_mdat_staging
      if @video_entries.empty?
        cleanup_temp
        @finished = true
        return
      end

      ftyp = build_ftyp
      mdat_header_size = (@mdat_bytes + 8_u64 <= UInt32::MAX) ? 8_u64 : 16_u64

      probe_moov = build_progressive_moov(0_u64, use_co64: false)
      data_offset = ftyp.size.to_u64 + probe_moov.size.to_u64 + mdat_header_size
      use_co64 = (data_offset + @mdat_bytes) > UInt32::MAX
      if use_co64
        probe_moov = build_progressive_moov(0_u64, use_co64: true)
        data_offset = ftyp.size.to_u64 + probe_moov.size.to_u64 + mdat_header_size
      end
      moov = build_progressive_moov(data_offset, use_co64: use_co64)

      write_progressive = ->(out_io : IO) do
        out_io.write(ftyp)
        out_io.write(moov)
        if mdat_header_size == 8_u64
          write_u32(out_io, (@mdat_bytes + 8_u64).to_u32)
          out_io << "mdat"
        else
          write_u32(out_io, 1_u32)
          out_io << "mdat"
          write_u64(out_io, @mdat_bytes + 16_u64)
        end
        if mp = @mdat_path
          File.open(mp, "rb") { |src_io| IO.copy(src_io, out_io) }
        elsif mem = @mdat_io.as?(IO::Memory)
          out_io.write(mem.to_slice)
        end
        out_io.flush
        nil
      end

      if p = @path
        File.open(p, "wb") { |out_io| write_progressive.call(out_io) }
      elsif out_io = @io
        write_progressive.call(out_io)
      end

      @finished = true
    ensure
      cleanup_temp
    end

    # Aborts an unfinished capture and cleans up owned handles and temp files.
    def close : Nil
      return if @closed
      @closed = true
      close_mdat_staging
      if @owns_io
        @io.try &.close rescue nil
        @io = nil
      end
      cleanup_temp
    end

    private def close_mdat_staging : Nil
      if io = @mdat_io
        if io.is_a?(File)
          @mdat_io = nil
          io.flush rescue nil
          io.close rescue nil
        end
      end
    end

    private def cleanup_temp : Nil
      if mp = @mdat_path
        File.delete?(mp)
        @mdat_path = nil
      end
    end

    private def build_ftyp : Bytes
      box("ftyp") do |io|
        io << "isom"
        write_u32(io, 0x00000200_u32)
        io << "isom"
        io << (@fragmented ? "iso5" : "iso2")
        io << @video_config.codec.fourcc
        io << "mp41"
      end
    end

    private def audio_init_ready? : Bool
      ac = @audio_config
      return true unless ac
      case ac.codec
      when AudioCodec::AC3, AudioCodec::EAC3, AudioCodec::TrueHD
        !ac.codec_config.empty? || !@parsed_audio_config.nil?
      else
        true
      end
    end

    private def capture_audio_frame_config(ac : AudioTrackConfig, frame : Bytes) : Nil
      return unless ac.codec_config.empty? && @parsed_audio_config.nil?
      parsed = case ac.codec
               when AudioCodec::AC3    then CodecConfig.parse_dac3(frame)
               when AudioCodec::EAC3   then CodecConfig.parse_dec3(frame)
               when AudioCodec::TrueHD then CodecConfig.parse_dmlp(frame)
               else                         nil
               end
      @parsed_audio_config = parsed if parsed
    end

    private def subtitle_track_id(has_audio : Bool) : UInt32
      has_audio ? 3_u32 : 2_u32
    end

    # Initialization `moov` for fragmented MP4 (empty sample tables + `mvex`).
    private def build_fragmented_init_moov : Bytes
      has_audio = !@audio_config.nil?
      has_sub = !@subtitle_config.nil?
      sub_id = subtitle_track_id(has_audio)
      next_track_id = (has_sub ? sub_id + 1_u32 : (has_audio ? 3_u32 : 2_u32))

      box("moov") do |io|
        io.write(build_mvhd(0_u32, next_track_id))
        io.write(build_video_trak(0_u32, 0_u64, 0_u64, use_co64: false, entries: [] of SampleEntry))
        if ac = @audio_config
          io.write(build_audio_trak(ac, 0_u32, 0_u64, 0_u64, use_co64: false, entries: [] of SampleEntry))
        end
        if sc = @subtitle_config
          io.write(build_subtitle_trak(sub_id, sc, 0_u32, 0_u64, 0_u64, use_co64: false, entries: [] of SampleEntry))
        end
        io.write(box("mvex") do |mvex|
          mvex.write(build_trex(1_u32))
          mvex.write(build_trex(2_u32)) if has_audio
          mvex.write(build_trex(sub_id)) if has_sub
        end)
      end
    end

    private def build_trex(track_id : UInt32) : Bytes
      full_box("trex", 0_u8, 0_u32) do |io|
        write_u32(io, track_id)
        write_u32(io, 1_u32) # default_sample_description_index
        write_u32(io, 0_u32) # default_sample_duration
        write_u32(io, 0_u32) # default_sample_size
        write_u32(io, 0_u32) # default_sample_flags
      end
    end

    # Builds one `moof` box and concatenated `mdat` payload for a fragment.
    private def build_fragment(seq : UInt32, v_samples : Array(FragSample),
                               a_samples : Array(FragSample),
                               s_samples : Array(FragSample)) : Tuple(Bytes, Bytes)
      v_bytes = v_samples.sum(&.payload.size)
      a_bytes = a_samples.sum(&.payload.size)
      s_bytes = s_samples.sum(&.payload.size)
      mdat = Bytes.new(v_bytes + a_bytes + s_bytes)
      cursor = 0
      v_samples.each do |s|
        mdat[cursor, s.payload.size].copy_from(s.payload)
        cursor += s.payload.size
      end
      audio_rel_offset = cursor
      a_samples.each do |s|
        mdat[cursor, s.payload.size].copy_from(s.payload)
        cursor += s.payload.size
      end
      sub_rel_offset = cursor
      s_samples.each do |s|
        mdat[cursor, s.payload.size].copy_from(s.payload)
        cursor += s.payload.size
      end

      # Two-pass moof sizing so trun data_offsets point past moof + mdat header (8 bytes).
      probe = build_moof(seq, v_samples, a_samples, s_samples, 0, 0, 0)
      mdat_data_off = probe.size + 8
      moof = build_moof(seq, v_samples, a_samples, s_samples, mdat_data_off,
        mdat_data_off + audio_rel_offset, mdat_data_off + sub_rel_offset)
      {moof, mdat}
    end

    private def build_moof(seq : UInt32, v_samples : Array(FragSample), a_samples : Array(FragSample),
                           s_samples : Array(FragSample), v_data_offset : Int32, a_data_offset : Int32,
                           s_data_offset : Int32) : Bytes
      sub_id = subtitle_track_id(!@audio_config.nil?)
      box("moof") do |io|
        io.write(full_box("mfhd", 0_u8, 0_u32) { |m| write_u32(m, seq) })
        unless v_samples.empty?
          io.write(build_traf(1_u32, @video_base_dts, v_samples, v_data_offset))
        end
        unless a_samples.empty?
          io.write(build_traf(2_u32, @audio_base_dts, a_samples, a_data_offset))
        end
        unless s_samples.empty?
          io.write(build_traf(sub_id, @subtitle_base_dts, s_samples, s_data_offset))
        end
      end
    end

    private def build_traf(track_id : UInt32, base_dts : UInt64, samples : Array(FragSample),
                           data_offset : Int32) : Bytes
      box("traf") do |io|
        # tfhd: default-base-is-moof (0x020000)
        io.write(full_box("tfhd", 0_u8, 0x020000_u32) { |t| write_u32(t, track_id) })
        # tfdt v1 (64-bit baseMediaDecodeTime)
        io.write(full_box("tfdt", 1_u8, 0_u32) { |t| write_u64(t, base_dts) })
        # trun: data-offset-present (0x001) | sample-duration (0x100) | sample-size (0x200) | sample-flags (0x400)
        has_cts = samples.any? { |s| s.cts_offset != 0 }
        version = has_cts ? 1_u8 : 0_u8
        flags = has_cts ? 0x000F01_u32 : 0x000701_u32
        io.write(full_box("trun", version, flags) do |t|
          write_u32(t, samples.size.to_u32)
          t.write_bytes(data_offset.to_i32, IO::ByteFormat::BigEndian)
          samples.each do |s|
            write_u32(t, s.duration)
            write_u32(t, s.payload.size.to_u32)
            # ISO 14496-12 sample_flags: sync sample = 0x02000000, non-sync = 0x01010000
            sample_flags = s.keyframe ? 0x02000000_u32 : 0x01010000_u32
            write_u32(t, sample_flags)
            t.write_bytes(s.cts_offset, IO::ByteFormat::BigEndian) if has_cts
          end
        end)
      end
    end

    private def build_progressive_moov(mdat_data_offset : UInt64, *, use_co64 : Bool) : Bytes
      has_audio = !@audio_entries.empty? && !@audio_config.nil?
      has_sub = !@subtitle_entries.empty? && !@subtitle_config.nil?
      video_ticks = @video_entries.sum(&.duration.to_u64)
      video_ms = ((video_ticks * 1000_u64) // @video_config.timescale.to_u64).to_u32

      audio_ticks = 0_u64
      audio_ms = 0_u32
      if has_audio && (ac = @audio_config)
        audio_ticks = @audio_entries.sum(&.duration.to_u64)
        audio_ms = ((audio_ticks * 1000_u64) // ac.sample_rate.to_u64).to_u32
      end

      sub_ticks = 0_u64
      sub_ms = 0_u32
      if has_sub && (sc = @subtitle_config)
        sub_ticks = @subtitle_entries.sum(&.duration.to_u64)
        sub_ms = ((sub_ticks * 1000_u64) // sc.timescale.to_u64).to_u32
      end

      movie_ms = {video_ms, audio_ms, sub_ms}.max
      sub_id = subtitle_track_id(has_audio)
      next_track_id = (has_sub ? sub_id + 1_u32 : (has_audio ? 3_u32 : 2_u32))

      box("moov") do |io|
        io.write(build_mvhd(movie_ms, next_track_id))
        io.write(build_video_trak(video_ms, video_ticks, mdat_data_offset, use_co64: use_co64, entries: @video_entries))
        if has_audio && (ac = @audio_config)
          io.write(build_audio_trak(ac, audio_ms, audio_ticks, mdat_data_offset, use_co64: use_co64, entries: @audio_entries))
        end
        if has_sub && (sc = @subtitle_config)
          io.write(build_subtitle_trak(sub_id, sc, sub_ms, sub_ticks, mdat_data_offset, use_co64: use_co64, entries: @subtitle_entries))
        end
      end
    end

    private def build_mvhd(duration_ms : UInt32, next_track_id : UInt32) : Bytes
      full_box("mvhd", 0_u8, 0_u32) do |io|
        write_u32(io, 0_u32)          # creation_time
        write_u32(io, 0_u32)          # modification_time
        write_u32(io, 1000_u32)       # timescale (ms)
        write_u32(io, duration_ms)    # duration
        write_u32(io, 0x00010000_u32) # rate 1.0
        write_u16(io, 0x0100_u16)     # volume 1.0
        write_zeros(io, 10)           # reserved
        write_unity_matrix(io)
        write_zeros(io, 24) # pre_defined
        write_u32(io, next_track_id)
      end
    end

    private def build_video_trak(duration_ms : UInt32, duration_ticks : UInt64,
                                 mdat_data_offset : UInt64, *, use_co64 : Bool,
                                 entries : Array(SampleEntry)) : Bytes
      vc = @video_config
      box("trak") do |io|
        io.write(build_tkhd(1_u32, duration_ms, volume: 0_u16, width: vc.width, height: vc.height))
        io.write(box("mdia") do |mdia|
          mdia.write(build_mdhd(vc.timescale, duration_ticks))
          mdia.write(build_hdlr("vide", "VideoHandler"))
          mdia.write(box("minf") do |minf|
            minf.write(full_box("vmhd", 0_u8, 1_u32) { |v| write_zeros(v, 8) })
            minf.write(build_dinf)
            minf.write(box("stbl") do |stbl|
              stbl.write(build_video_stsd(vc))
              stbl.write(build_stts(entries))
              stbl.write(build_ctts(entries)) if entries.any? { |e| e.cts_offset != 0 }
              stbl.write(build_stss(entries)) unless entries.empty?
              stbl.write(build_stsc(entries.empty?))
              stbl.write(build_stsz(entries))
              stbl.write(build_chunk_offsets(entries, mdat_data_offset, use_co64: use_co64))
            end)
          end)
        end)
      end
    end

    private def build_audio_trak(ac : AudioTrackConfig, duration_ms : UInt32, duration_ticks : UInt64,
                                 mdat_data_offset : UInt64, *, use_co64 : Bool,
                                 entries : Array(SampleEntry)) : Bytes
      box("trak") do |io|
        io.write(build_tkhd(2_u32, duration_ms, volume: 0x0100_u16, width: 0, height: 0))
        io.write(box("mdia") do |mdia|
          mdia.write(build_mdhd(ac.sample_rate.to_u32, duration_ticks))
          mdia.write(build_hdlr("soun", "SoundHandler"))
          mdia.write(box("minf") do |minf|
            minf.write(full_box("smhd", 0_u8, 0_u32) { |s| write_zeros(s, 4) })
            minf.write(build_dinf)
            minf.write(box("stbl") do |stbl|
              stbl.write(build_audio_stsd(ac))
              stbl.write(build_stts(entries))
              if ac.codec == AudioCodec::TrueHD && !entries.empty? && entries.any? { |e| !e.keyframe }
                stbl.write(build_stss(entries))
              end
              stbl.write(build_stsc(entries.empty?))
              stbl.write(build_stsz(entries))
              stbl.write(build_chunk_offsets(entries, mdat_data_offset, use_co64: use_co64))
            end)
          end)
        end)
      end
    end

    private def build_subtitle_trak(
      track_id : UInt32,
      sc : SubtitleTrackConfig,
      duration_ms : UInt32,
      duration_ticks : UInt64,
      mdat_data_offset : UInt64,
      *,
      use_co64 : Bool,
      entries : Array(SampleEntry),
    ) : Bytes
      sub_w = sc.width > 0 ? sc.width : @video_config.width
      sub_h = sc.height > 0 ? sc.height : @video_config.height
      box("trak") do |io|
        io.write(build_tkhd(track_id, duration_ms, volume: 0_u16, width: sub_w, height: sub_h))
        io.write(box("mdia") do |mdia|
          mdia.write(build_mdhd(sc.timescale, duration_ticks, sc.language))
          mdia.write(build_hdlr(sc.codec.handler_type, "SubtitleHandler"))
          mdia.write(box("minf") do |minf|
            minf.write(full_box("nmhd", 0_u8, 0_u32) { })
            minf.write(build_dinf)
            minf.write(box("stbl") do |stbl|
              stbl.write(build_subtitle_stsd(sc))
              stbl.write(build_stts(entries))
              stbl.write(build_stsc(entries.empty?))
              stbl.write(build_stsz(entries))
              stbl.write(build_chunk_offsets(entries, mdat_data_offset, use_co64: use_co64))
            end)
          end)
        end)
      end
    end

    private def build_tkhd(track_id : UInt32, duration_ms : UInt32, *, volume : UInt16,
                           width : Int32, height : Int32) : Bytes
      full_box("tkhd", 0_u8, 3_u32) do |io|
        write_u32(io, 0_u32)
        write_u32(io, 0_u32)
        write_u32(io, track_id)
        write_u32(io, 0_u32)
        write_u32(io, duration_ms)
        write_zeros(io, 8)
        write_u16(io, 0_u16)
        write_u16(io, 0_u16)
        write_u16(io, volume)
        write_u16(io, 0_u16)
        write_unity_matrix(io)
        write_u32(io, width.to_u32 << 16)
        write_u32(io, height.to_u32 << 16)
      end
    end

    private def build_mdhd(timescale : UInt32, duration : UInt64, language : String = "und") : Bytes
      lang_bits = encode_iso639_language(language)
      if duration <= UInt32::MAX
        full_box("mdhd", 0_u8, 0_u32) do |io|
          write_u32(io, 0_u32)
          write_u32(io, 0_u32)
          write_u32(io, timescale)
          write_u32(io, duration.to_u32)
          write_u16(io, lang_bits)
          write_u16(io, 0_u16)
        end
      else
        full_box("mdhd", 1_u8, 0_u32) do |io|
          write_u64(io, 0_u64)
          write_u64(io, 0_u64)
          write_u32(io, timescale)
          write_u64(io, duration)
          write_u16(io, lang_bits)
          write_u16(io, 0_u16)
        end
      end
    end

    private def encode_iso639_language(lang : String) : UInt16
      code = lang.downcase
      return 0x55C4_u16 unless code.bytesize == 3
      b0 = code.byte_at(0)
      b1 = code.byte_at(1)
      b2 = code.byte_at(2)
      return 0x55C4_u16 unless b0.in?(0x61_u8..0x7A_u8) && b1.in?(0x61_u8..0x7A_u8) && b2.in?(0x61_u8..0x7A_u8)
      (((b0 - 0x60_u8).to_u16 << 10) | ((b1 - 0x60_u8).to_u16 << 5) | (b2 - 0x60_u8).to_u16)
    end

    private def build_hdlr(handler_type : String, name : String) : Bytes
      full_box("hdlr", 0_u8, 0_u32) do |io|
        write_u32(io, 0_u32)
        io << handler_type
        write_zeros(io, 12)
        io << name
        io.write_byte(0_u8)
      end
    end

    private def build_dinf : Bytes
      box("dinf") do |io|
        io.write(full_box("dref", 0_u8, 0_u32) do |dref|
          write_u32(dref, 1_u32)
          dref.write(full_box("url ", 0_u8, 1_u32) { })
        end)
      end
    end

    private def build_video_stsd(vc : VideoTrackConfig) : Bytes
      full_box("stsd", 0_u8, 0_u32) do |io|
        write_u32(io, 1_u32)
        io.write(box(vc.codec.fourcc) do |entry|
          write_zeros(entry, 6)
          write_u16(entry, 1_u16)
          write_zeros(entry, 16)
          write_u16(entry, vc.width.to_u16)
          write_u16(entry, vc.height.to_u16)
          write_u32(entry, 0x00480000_u32)
          write_u32(entry, 0x00480000_u32)
          write_u32(entry, 0_u32)
          write_u16(entry, 1_u16)
          write_zeros(entry, 32)
          write_u16(entry, 0x0018_u16)
          write_u16(entry, 0xFFFF_u16)
          entry.write(build_video_config_box(vc))
        end)
      end
    end

    private def build_video_config_box(vc : VideoTrackConfig) : Bytes
      case vc.codec
      when VideoCodec::H264
        vc.codec_config.empty? ? build_avcc(vc.sps, vc.pps) : box("avcC", &.write(vc.codec_config))
      when VideoCodec::HEVC
        box("hvcC", &.write(vc.codec_config))
      when VideoCodec::VP9
        full_box("vpcC", 1_u8, 0_u32, &.write(vc.codec_config))
      when VideoCodec::AV1
        box("av1C", &.write(vc.codec_config))
      when VideoCodec::MPEG1, VideoCodec::MPEG2
        build_video_esds(vc)
      else
        raise Error.new("Unsupported video codec: #{vc.codec}")
      end
    end

    private def build_video_esds(vc : VideoTrackConfig) : Bytes
      oti = vc.object_type_indication || (vc.codec == VideoCodec::MPEG1 ? 0x6A_u8 : 0x61_u8)
      dec_config = descriptor(0x04_u8) do |io|
        io.write_byte(oti)
        io.write_byte(0x11_u8) # VisualStream (0x04 << 2 | 1)
        io.write_byte(0x00_u8)
        io.write_byte(0x00_u8)
        io.write_byte(0x00_u8)
        write_u32(io, vc.bitrate)
        write_u32(io, vc.bitrate)
        unless vc.codec_config.empty?
          io.write(descriptor(0x05_u8) { |dsi| dsi.write(vc.codec_config) })
        end
      end
      sl_config = descriptor(0x06_u8) { |io| io.write_byte(0x02_u8) }
      es_descr = descriptor(0x03_u8) do |io|
        write_u16(io, 1_u16)
        io.write_byte(0_u8)
        io.write(dec_config)
        io.write(sl_config)
      end
      full_box("esds", 0_u8, 0_u32) { |io| io.write(es_descr) }
    end

    private def build_avcc(sps : Bytes, pps : Bytes) : Bytes
      box("avcC") do |io|
        io.write_byte(1_u8)
        io.write_byte(sps[1])
        io.write_byte(sps[2])
        io.write_byte(sps[3])
        io.write_byte(0xFF_u8)
        io.write_byte(0xE1_u8)
        write_u16(io, sps.size.to_u16)
        io.write(sps)
        io.write_byte(1_u8)
        write_u16(io, pps.size.to_u16)
        io.write(pps)
      end
    end

    private def build_audio_stsd(ac : AudioTrackConfig) : Bytes
      full_box("stsd", 0_u8, 0_u32) do |io|
        write_u32(io, 1_u32)
        case ac.codec
        when AudioCodec::AAC, AudioCodec::MP3
          io.write(build_esds_audio_entry(ac))
        when AudioCodec::Opus
          io.write(build_opus_entry(ac))
        when AudioCodec::FLAC
          io.write(build_flac_entry(ac))
        when AudioCodec::ALAC
          io.write(build_alac_entry(ac))
        when AudioCodec::AC3
          io.write(build_ac3_entry(ac))
        when AudioCodec::EAC3
          io.write(build_eac3_entry(ac))
        when AudioCodec::TrueHD
          io.write(build_truehd_entry(ac))
        else
          raise Error.new("Unsupported audio codec: #{ac.codec}")
        end
      end
    end

    private def build_esds_audio_entry(ac : AudioTrackConfig) : Bytes
      box("mp4a") do |mp4a|
        write_zeros(mp4a, 6)
        write_u16(mp4a, 1_u16)
        write_zeros(mp4a, 8)
        write_u16(mp4a, ac.channels.to_u16)
        write_u16(mp4a, 16_u16)
        write_u16(mp4a, 0_u16)
        write_u16(mp4a, 0_u16)
        write_u32(mp4a, ac.sample_rate <= 65_535 ? (ac.sample_rate.to_u32 << 16) : 0_u32)
        mp4a.write(build_esds(ac))
      end
    end

    private def build_ac3_entry(ac : AudioTrackConfig) : Bytes
      dac3 = if !ac.codec_config.empty?
               ac.codec_config
             elsif parsed = @parsed_audio_config
               parsed
             else
               CodecConfig.default_dac3(ac.sample_rate, ac.channels, ac.bitrate)
             end
      box("ac-3") do |entry|
        write_zeros(entry, 6)
        write_u16(entry, 1_u16)
        write_zeros(entry, 8)
        write_u16(entry, ac.channels.to_u16)
        write_u16(entry, 16_u16)
        write_u16(entry, 0_u16)
        write_u16(entry, 0_u16)
        write_u32(entry, ac.sample_rate <= 65_535 ? (ac.sample_rate.to_u32 << 16) : 0_u32)
        entry.write(box("dac3", &.write(dac3)))
      end
    end

    private def build_eac3_entry(ac : AudioTrackConfig) : Bytes
      dec3 = if !ac.codec_config.empty?
               ac.codec_config
             elsif parsed = @parsed_audio_config
               parsed
             else
               CodecConfig.default_dec3(ac.sample_rate, ac.channels, ac.bitrate)
             end
      box("ec-3") do |entry|
        write_zeros(entry, 6)
        write_u16(entry, 1_u16)
        write_zeros(entry, 8)
        write_u16(entry, ac.channels.to_u16)
        write_u16(entry, 16_u16)
        write_u16(entry, 0_u16)
        write_u16(entry, 0_u16)
        write_u32(entry, ac.sample_rate <= 65_535 ? (ac.sample_rate.to_u32 << 16) : 0_u32)
        entry.write(box("dec3", &.write(dec3)))
      end
    end

    private def build_truehd_entry(ac : AudioTrackConfig) : Bytes
      dmlp = if !ac.codec_config.empty?
               ac.codec_config
             elsif parsed = @parsed_audio_config
               parsed
             else
               CodecConfig.default_dmlp(ac.sample_rate, ac.channels)
             end
      box("mlpa") do |entry|
        write_zeros(entry, 6)
        write_u16(entry, 1_u16)
        write_zeros(entry, 8)
        write_u16(entry, ac.channels.to_u16)
        write_u16(entry, 16_u16)
        write_u16(entry, 0_u16)
        write_u16(entry, 0_u16)
        # Per Dolby TrueHD ISOBMFF spec, MLPSampleEntry.samplerate is a 32-bit unsigned integer
        write_u32(entry, ac.sample_rate.to_u32)
        entry.write(box("dmlp", &.write(dmlp)))
      end
    end

    private def build_subtitle_stsd(sc : SubtitleTrackConfig) : Bytes
      full_box("stsd", 0_u8, 0_u32) do |io|
        write_u32(io, 1_u32)
        case sc.codec
        when SubtitleCodec::TX3G
          io.write(build_tx3g_entry)
        when SubtitleCodec::WebVTT
          io.write(build_wvtt_entry(sc))
        else
          raise Error.new("Unsupported subtitle codec: #{sc.codec}")
        end
      end
    end

    private def build_tx3g_entry : Bytes
      box("tx3g") do |tx3g|
        write_zeros(tx3g, 6)
        write_u16(tx3g, 1_u16)          # data_reference_index
        write_u32(tx3g, 0_u32)          # display_flags
        tx3g.write_byte(1_u8)           # horizontal_justification (center)
        tx3g.write_byte(0xFF_u8)        # vertical_justification (bottom = -1)
        write_zeros(tx3g, 4)            # background_color_rgba
        write_zeros(tx3g, 8)            # default_text_box (top, left, bottom, right)
        write_u16(tx3g, 0_u16)          # start_char
        write_u16(tx3g, 0_u16)          # end_char
        write_u16(tx3g, 1_u16)          # font_id
        tx3g.write_byte(0_u8)           # face_style_flags
        tx3g.write_byte(18_u8)          # font_size
        write_u32(tx3g, 0xFFFFFFFF_u32) # text_color_rgba (white)
        tx3g.write(box("ftab") do |ftab|
          write_u16(ftab, 1_u16)
          write_u16(ftab, 1_u16)
          ftab.write_byte(5_u8)
          ftab << "Serif"
        end)
      end
    end

    private def build_wvtt_entry(sc : SubtitleTrackConfig) : Bytes
      box("wvtt") do |wvtt|
        write_zeros(wvtt, 6)
        write_u16(wvtt, 1_u16) # data_reference_index
        wvtt.write(box("vttC") { |vttc| vttc << sc.config })
      end
    end

    private def build_opus_entry(ac : AudioTrackConfig) : Bytes
      box("Opus") do |entry|
        write_zeros(entry, 6)
        write_u16(entry, 1_u16)
        write_zeros(entry, 8)
        write_u16(entry, ac.channels.to_u16)
        write_u16(entry, 16_u16)
        write_u16(entry, 0_u16)
        write_u16(entry, 0_u16)
        write_u32(entry, 48_000_u32 << 16)
        entry.write(box("dOps", &.write(ac.codec_config)))
      end
    end

    private def build_flac_entry(ac : AudioTrackConfig) : Bytes
      box("fLaC") do |entry|
        write_zeros(entry, 6)
        write_u16(entry, 1_u16)
        write_zeros(entry, 8)
        write_u16(entry, ac.channels.to_u16)
        write_u16(entry, ac.bits_per_sample.to_u16)
        write_u16(entry, 0_u16)
        write_u16(entry, 0_u16)
        write_u32(entry, ac.sample_rate <= 65_535 ? (ac.sample_rate.to_u32 << 16) : 0_u32)
        entry.write(build_dfla(ac.codec_config))
      end
    end

    private def build_dfla(config : Bytes) : Bytes
      full_box("dfLa", 0_u8, 0_u32) do |io|
        if config.size == 34
          io.write(Bytes[0x80_u8, 0x00_u8, 0x00_u8, 0x22_u8])
        end
        io.write(config)
      end
    end

    private def build_alac_entry(ac : AudioTrackConfig) : Bytes
      box("alac") do |entry|
        write_zeros(entry, 6)
        write_u16(entry, 1_u16)
        write_zeros(entry, 8)
        write_u16(entry, ac.channels.to_u16)
        write_u16(entry, ac.bits_per_sample.to_u16)
        write_u16(entry, 0_u16)
        write_u16(entry, 0_u16)
        write_u32(entry, ac.sample_rate <= 65_535 ? (ac.sample_rate.to_u32 << 16) : 0_u32)
        entry.write(full_box("alac", 0_u8, 0_u32, &.write(ac.codec_config)))
      end
    end

    private def build_esds(ac : AudioTrackConfig) : Bytes
      oti = ac.object_type_indication || (ac.codec == AudioCodec::MP3 ? (ac.sample_rate >= 32_000 ? 0x6B_u8 : 0x69_u8) : 0x40_u8)
      asc = ac.codec_config
      dec_config = descriptor(0x04_u8) do |io|
        io.write_byte(oti)
        io.write_byte(0x15_u8) # AudioStream
        io.write_byte(0x00_u8)
        io.write_byte(0x18_u8)
        io.write_byte(0x00_u8)
        write_u32(io, ac.bitrate)
        write_u32(io, ac.bitrate)
        unless asc.empty?
          io.write(descriptor(0x05_u8) { |dsi| dsi.write(asc) })
        end
      end
      sl_config = descriptor(0x06_u8) { |io| io.write_byte(0x02_u8) }
      es_descr = descriptor(0x03_u8) do |io|
        write_u16(io, 2_u16)
        io.write_byte(0_u8)
        io.write(dec_config)
        io.write(sl_config)
      end
      full_box("esds", 0_u8, 0_u32) { |io| io.write(es_descr) }
    end

    private def descriptor(tag : UInt8, & : IO ->) : Bytes
      body = IO::Memory.new
      yield body
      payload = body.to_slice
      out_io = IO::Memory.new(payload.size + 5)
      out_io.write_byte(tag)
      size = payload.size
      if size < 128
        out_io.write_byte(size.to_u8)
      else
        bytes = [] of UInt8
        loop do
          bytes << (size & 0x7F).to_u8
          size >>= 7
          break if size == 0
        end
        bytes.reverse_each.with_index do |b, idx|
          out_io.write_byte(idx < bytes.size - 1 ? (b | 0x80_u8) : b)
        end
      end
      out_io.write(payload)
      out_io.to_slice
    end

    private def build_stts(entries : Array(SampleEntry)) : Bytes
      runs = [] of Tuple(UInt32, UInt32)
      entries.each do |entry|
        if !runs.empty? && runs.last[1] == entry.duration
          runs[-1] = {runs.last[0] + 1_u32, entry.duration}
        else
          runs << {1_u32, entry.duration}
        end
      end
      full_box("stts", 0_u8, 0_u32) do |io|
        write_u32(io, runs.size.to_u32)
        runs.each do |(count, delta)|
          write_u32(io, count)
          write_u32(io, delta)
        end
      end
    end

    private def build_ctts(entries : Array(SampleEntry)) : Bytes
      runs = [] of Tuple(UInt32, Int32)
      entries.each do |entry|
        if !runs.empty? && runs.last[1] == entry.cts_offset
          runs[-1] = {runs.last[0] + 1_u32, entry.cts_offset}
        else
          runs << {1_u32, entry.cts_offset}
        end
      end
      full_box("ctts", 1_u8, 0_u32) do |io|
        write_u32(io, runs.size.to_u32)
        runs.each do |(count, offset)|
          write_u32(io, count)
          io.write_bytes(offset, IO::ByteFormat::BigEndian)
        end
      end
    end

    private def build_stss(entries : Array(SampleEntry)) : Bytes
      sync = [] of UInt32
      entries.each_with_index do |entry, idx|
        sync << (idx + 1).to_u32 if entry.keyframe
      end
      full_box("stss", 0_u8, 0_u32) do |io|
        write_u32(io, sync.size.to_u32)
        sync.each { |num| write_u32(io, num) }
      end
    end

    private def build_stsc(empty : Bool) : Bytes
      full_box("stsc", 0_u8, 0_u32) do |io|
        if empty
          write_u32(io, 0_u32)
        else
          write_u32(io, 1_u32)
          write_u32(io, 1_u32)
          write_u32(io, 1_u32)
          write_u32(io, 1_u32)
        end
      end
    end

    private def build_stsz(entries : Array(SampleEntry)) : Bytes
      full_box("stsz", 0_u8, 0_u32) do |io|
        write_u32(io, 0_u32)
        write_u32(io, entries.size.to_u32)
        entries.each { |entry| write_u32(io, entry.size) }
      end
    end

    private def build_chunk_offsets(entries : Array(SampleEntry), mdat_data_offset : UInt64, *, use_co64 : Bool) : Bytes
      if use_co64
        full_box("co64", 0_u8, 0_u32) do |io|
          write_u32(io, entries.size.to_u32)
          entries.each { |entry| write_u64(io, mdat_data_offset + entry.offset) }
        end
      else
        full_box("stco", 0_u8, 0_u32) do |io|
          write_u32(io, entries.size.to_u32)
          entries.each { |entry| write_u32(io, (mdat_data_offset + entry.offset).to_u32) }
        end
      end
    end

    private def box(type : String, & : IO ->) : Bytes
      body = IO::Memory.new
      yield body
      payload = body.to_slice
      out_io = IO::Memory.new(payload.size + 8)
      write_u32(out_io, (payload.size + 8).to_u32)
      out_io << type
      out_io.write(payload)
      out_io.to_slice
    end

    private def full_box(type : String, version : UInt8, flags : UInt32, & : IO ->) : Bytes
      box(type) do |io|
        write_u32(io, (version.to_u32 << 24) | (flags & 0x00FFFFFF_u32))
        yield io
      end
    end

    private def write_unity_matrix(io : IO) : Nil
      write_u32(io, 0x00010000_u32)
      write_u32(io, 0_u32)
      write_u32(io, 0_u32)
      write_u32(io, 0_u32)
      write_u32(io, 0x00010000_u32)
      write_u32(io, 0_u32)
      write_u32(io, 0_u32)
      write_u32(io, 0_u32)
      write_u32(io, 0x40000000_u32)
    end

    private def write_u16(io : IO, value : UInt16) : Nil
      io.write_bytes(value, IO::ByteFormat::BigEndian)
    end

    private def write_u32(io : IO, value : UInt32) : Nil
      io.write_bytes(value, IO::ByteFormat::BigEndian)
    end

    private def write_u64(io : IO, value : UInt64) : Nil
      io.write_bytes(value, IO::ByteFormat::BigEndian)
    end

    private def write_zeros(io : IO, count : Int32) : Nil
      count.times { io.write_byte(0_u8) }
    end
  end
end
