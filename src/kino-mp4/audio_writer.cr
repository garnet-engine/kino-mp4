module Kino::MP4
  def self.write_audio(io : IO, frames : Array(Bytes), config : AudioTrackConfig, *, sample_duration : UInt32? = nil) : Nil
    dur = sample_duration || case config.codec
    when AudioCodec::ALAC, AudioCodec::FLAC then 4096_u32
    when AudioCodec::Opus                   then 960_u32
    when AudioCodec::MP3                    then config.sample_rate >= 32_000 ? 1152_u32 : 576_u32
    when AudioCodec::AC3, AudioCodec::EAC3  then 1536_u32
    when AudioCodec::TrueHD
      case config.sample_rate
      when 176_400, 192_000 then 160_u32
      when 88_200, 96_000   then 80_u32
      else                       40_u32
      end
    else 1024_u32
    end
    be = IO::ByteFormat::BigEndian
    ftyp = mp4_box("ftyp") do |box|
      box.write("M4A ".to_slice)
      box.write_bytes(0_u32, be)
      box.write("M4A mp42isom".to_slice)
    end

    mdat_size = frames.sum(&.size)
    # Build moov first with placeholder chunk offset to compute exact mdat data offset (+faststart)
    moov_probe = build_m4a_moov(frames, config, dur, 0_u32)
    mdat_data_offset = (ftyp.size + moov_probe.size + 8).to_u32
    moov = build_m4a_moov(frames, config, dur, mdat_data_offset)

    io.write(ftyp)
    io.write(moov)
    io.write_bytes((mdat_size + 8).to_u32, be)
    io.write("mdat".to_slice)
    frames.each { |frame| io.write(frame) }
  end

  private def self.build_m4a_moov(
    frames : Array(Bytes),
    config : AudioTrackConfig,
    sample_duration : UInt32,
    chunk_offset : UInt32,
  ) : Bytes
    sample_rate = config.sample_rate
    be = IO::ByteFormat::BigEndian
    total_samples = (frames.size.to_u32 * sample_duration)
    mvhd = mp4_full_box("mvhd", 0_u8, 0_u32) do |box|
      box.write_bytes(0_u32, be) # creation
      box.write_bytes(0_u32, be) # modification
      box.write_bytes(sample_rate.to_u32, be)
      box.write_bytes(total_samples, be)
      box.write_bytes(0x0001_0000_u32, be) # rate 1.0
      box.write_bytes(0x0100_u16, be)      # volume 1.0
      box.write(Bytes.new(10, 0_u8))
      # Identity matrix
      [0x0001_0000_u32, 0_u32, 0_u32, 0_u32, 0x0001_0000_u32, 0_u32, 0_u32, 0_u32, 0x4000_0000_u32].each { |val| box.write_bytes(val, be) }
      box.write(Bytes.new(24, 0_u8))
      box.write_bytes(2_u32, be) # next_track_id
    end

    tkhd = mp4_full_box("tkhd", 0_u8, 3_u32) do |box|
      box.write_bytes(0_u32, be)
      box.write_bytes(0_u32, be)
      box.write_bytes(1_u32, be) # track_id
      box.write_bytes(0_u32, be)
      box.write_bytes(total_samples, be)
      box.write(Bytes.new(12, 0_u8))
      box.write_bytes(0x0100_u16, be) # audio volume
      box.write_bytes(0_u16, be)
      [0x0001_0000_u32, 0_u32, 0_u32, 0_u32, 0x0001_0000_u32, 0_u32, 0_u32, 0_u32, 0x4000_0000_u32].each { |val| box.write_bytes(val, be) }
      box.write_bytes(0_u32, be)
      box.write_bytes(0_u32, be)
    end

    mdhd = mp4_full_box("mdhd", 0_u8, 0_u32) do |box|
      box.write_bytes(0_u32, be)
      box.write_bytes(0_u32, be)
      box.write_bytes(sample_rate.to_u32, be)
      box.write_bytes(total_samples, be)
      box.write_bytes(0x55C4_u16, be) # und
      box.write_bytes(0_u16, be)
    end

    hdlr = mp4_full_box("hdlr", 0_u8, 0_u32) do |box|
      box.write_bytes(0_u32, be)
      box.write("soun".to_slice)
      box.write(Bytes.new(12, 0_u8))
      box.write("SoundHandler\0".to_slice)
    end

    stbl = build_m4a_stbl(frames, config, sample_duration, chunk_offset)
    smhd = mp4_full_box("smhd", 0_u8, 0_u32) { |box| box.write(Bytes.new(4, 0_u8)) }
    dref = mp4_full_box("dref", 0_u8, 0_u32) do |box|
      box.write_bytes(1_u32, be)
      box.write(mp4_full_box("url ", 0_u8, 1_u32) { })
    end
    dinf = mp4_box("dinf", &.write(dref))
    minf = mp4_box("minf") do |box|
      box.write(smhd)
      box.write(dinf)
      box.write(stbl)
    end
    mdia = mp4_box("mdia") do |box|
      box.write(mdhd)
      box.write(hdlr)
      box.write(minf)
    end
    trak = mp4_box("trak") do |box|
      box.write(tkhd)
      box.write(mdia)
    end
    mp4_box("moov") do |box|
      box.write(mvhd)
      box.write(trak)
    end
  end

  private def self.build_m4a_stbl(
    frames : Array(Bytes),
    config : AudioTrackConfig,
    sample_duration : UInt32,
    chunk_offset : UInt32,
  ) : Bytes
    be = IO::ByteFormat::BigEndian
    sample_rate = config.sample_rate
    channels = config.channels
    bitrate = config.bitrate.to_i
    cfg = config.codec_config
    entry = case config.codec
            when AudioCodec::ALAC
              mp4_box("alac") do |box|
                box.write(Bytes.new(6, 0_u8))
                box.write_bytes(1_u16, be)
                box.write(Bytes.new(8, 0_u8))
                box.write_bytes(channels.to_u16, be)
                box.write_bytes(16_u16, be)
                box.write_bytes(0_u32, be)
                box.write_bytes(sample_rate <= 65_535 ? (sample_rate.to_u32 << 16) : 0_u32, be)
                box.write(mp4_full_box("alac", 0_u8, 0_u32, &.write(cfg)))
              end
            when AudioCodec::Opus
              mp4_box("Opus") do |box|
                box.write(Bytes.new(6, 0_u8))
                box.write_bytes(1_u16, be)
                box.write(Bytes.new(8, 0_u8))
                box.write_bytes(channels.to_u16, be)
                box.write_bytes(16_u16, be)
                box.write_bytes(0_u32, be)
                box.write_bytes(48_000_u32 << 16, be)
                box.write(mp4_box("dOps", &.write(cfg)))
              end
            when AudioCodec::FLAC
              dfla_payload = if cfg.size == 34
                               b = Bytes.new(38)
                               b[0] = 0x80_u8
                               b[3] = 34_u8
                               b[4, 34].copy_from(cfg)
                               b
                             else
                               cfg
                             end
              mp4_box("fLaC") do |box|
                box.write(Bytes.new(6, 0_u8))
                box.write_bytes(1_u16, be)
                box.write(Bytes.new(8, 0_u8))
                box.write_bytes(channels.to_u16, be)
                box.write_bytes(16_u16, be)
                box.write_bytes(0_u32, be)
                box.write_bytes(sample_rate <= 65_535 ? (sample_rate.to_u32 << 16) : 0_u32, be)
                box.write(mp4_full_box("dfLa", 0_u8, 0_u32, &.write(dfla_payload)))
              end
            when AudioCodec::AC3
              dac3 = if !cfg.empty?
                       cfg
                     else
                       frames.first?.try { |f| CodecConfig.parse_dac3(f) } ||
                         CodecConfig.default_dac3(sample_rate, channels, config.bitrate)
                     end
              mp4_box("ac-3") do |box|
                box.write(Bytes.new(6, 0_u8))
                box.write_bytes(1_u16, be)
                box.write(Bytes.new(8, 0_u8))
                box.write_bytes(channels.to_u16, be)
                box.write_bytes(16_u16, be)
                box.write_bytes(0_u32, be)
                box.write_bytes(sample_rate <= 65_535 ? (sample_rate.to_u32 << 16) : 0_u32, be)
                box.write(mp4_box("dac3", &.write(dac3)))
              end
            when AudioCodec::EAC3
              dec3 = if !cfg.empty?
                       cfg
                     else
                       frames.first?.try { |f| CodecConfig.parse_dec3(f) } ||
                         CodecConfig.default_dec3(sample_rate, channels, config.bitrate)
                     end
              mp4_box("ec-3") do |box|
                box.write(Bytes.new(6, 0_u8))
                box.write_bytes(1_u16, be)
                box.write(Bytes.new(8, 0_u8))
                box.write_bytes(channels.to_u16, be)
                box.write_bytes(16_u16, be)
                box.write_bytes(0_u32, be)
                box.write_bytes(sample_rate <= 65_535 ? (sample_rate.to_u32 << 16) : 0_u32, be)
                box.write(mp4_box("dec3", &.write(dec3)))
              end
            when AudioCodec::TrueHD
              dmlp = if !cfg.empty?
                       cfg
                     else
                       parsed = nil
                       frames.each do |f|
                         if p = CodecConfig.parse_dmlp(f)
                           parsed = p
                           break
                         end
                       end
                       parsed || CodecConfig.default_dmlp(sample_rate, channels)
                     end
              mp4_box("mlpa") do |box|
                box.write(Bytes.new(6, 0_u8))
                box.write_bytes(1_u16, be)
                box.write(Bytes.new(8, 0_u8))
                box.write_bytes(channels.to_u16, be)
                box.write_bytes(16_u16, be)
                box.write_bytes(0_u32, be)
                box.write_bytes(sample_rate.to_u32, be)
                box.write(mp4_box("dmlp", &.write(dmlp)))
              end
            when AudioCodec::MP3
              oti = config.object_type_indication || (sample_rate >= 32_000 ? 0x6B_u8 : 0x69_u8)
              esds = build_esds_box(cfg, bitrate, oti)
              mp4_box("mp4a") do |box|
                box.write(Bytes.new(6, 0_u8))
                box.write_bytes(1_u16, be)
                box.write(Bytes.new(8, 0_u8))
                box.write_bytes(channels.to_u16, be)
                box.write_bytes(16_u16, be)
                box.write_bytes(0_u32, be)
                box.write_bytes(sample_rate <= 65_535 ? (sample_rate.to_u32 << 16) : 0_u32, be)
                box.write(esds)
              end
            else
              esds = build_esds_box(cfg, bitrate, 0x40_u8)
              mp4_box("mp4a") do |box|
                box.write(Bytes.new(6, 0_u8))
                box.write_bytes(1_u16, be) # data_reference_index
                box.write(Bytes.new(8, 0_u8))
                box.write_bytes(channels.to_u16, be)
                box.write_bytes(16_u16, be)
                box.write_bytes(0_u32, be)
                box.write_bytes(sample_rate <= 65_535 ? (sample_rate.to_u32 << 16) : 0_u32, be)
                box.write(esds)
              end
            end
    stsd = mp4_full_box("stsd", 0_u8, 0_u32) do |box|
      box.write_bytes(1_u32, be)
      box.write(entry)
    end
    stts = mp4_full_box("stts", 0_u8, 0_u32) do |box|
      box.write_bytes(1_u32, be)
      box.write_bytes(frames.size.to_u32, be)
      box.write_bytes(sample_duration, be)
    end
    stss : Bytes? = nil
    if config.codec == AudioCodec::TrueHD && !frames.empty?
      sync_indices = [] of UInt32
      frames.each_with_index do |frame, idx|
        sync_indices << (idx + 1).to_u32 if CodecConfig.truehd_major_sync?(frame)
      end
      if !sync_indices.empty? && sync_indices.size < frames.size
        stss = mp4_full_box("stss", 0_u8, 0_u32) do |box|
          box.write_bytes(sync_indices.size.to_u32, be)
          sync_indices.each { |num| box.write_bytes(num, be) }
        end
      end
    end
    stsc = mp4_full_box("stsc", 0_u8, 0_u32) do |box|
      box.write_bytes(1_u32, be)
      box.write_bytes(1_u32, be)
      box.write_bytes(frames.size.to_u32, be)
      box.write_bytes(1_u32, be)
    end
    stsz = mp4_full_box("stsz", 0_u8, 0_u32) do |box|
      box.write_bytes(0_u32, be)
      box.write_bytes(frames.size.to_u32, be)
      frames.each { |frame| box.write_bytes(frame.size.to_u32, be) }
    end
    stco = mp4_full_box("stco", 0_u8, 0_u32) do |box|
      box.write_bytes(1_u32, be)
      box.write_bytes(chunk_offset, be)
    end
    mp4_box("stbl") do |box|
      box.write(stsd)
      box.write(stts)
      box.write(stss) if stss
      box.write(stsc)
      box.write(stsz)
      box.write(stco)
    end
  end

  private def self.build_esds_box(asc : Bytes, bitrate : Int32, object_type_indication : UInt8 = 0x40_u8) : Bytes
    be = IO::ByteFormat::BigEndian
    dcd = mp4_descriptor(0x04_u8) do |desc|
      desc.write_byte(object_type_indication)
      desc.write_byte(0x15_u8) # Audio stream
      desc.write(Bytes[0_u8, 0_u8, 0_u8])
      desc.write_bytes(bitrate.to_u32, be)
      desc.write_bytes(bitrate.to_u32, be)
      unless asc.empty?
        desc.write(mp4_descriptor(0x05_u8, &.write(asc)))
      end
    end
    sl = mp4_descriptor(0x06_u8, &.write_byte(0x02_u8))
    es = mp4_descriptor(0x03_u8) do |desc|
      desc.write_bytes(1_u16, be)
      desc.write_byte(0_u8)
      desc.write(dcd)
      desc.write(sl)
    end
    mp4_full_box("esds", 0_u8, 0_u32, &.write(es))
  end

  private def self.mp4_descriptor(tag : UInt8, & : IO::Memory ->) : Bytes
    body = IO::Memory.new
    yield body
    payload = body.to_slice
    out_io = IO::Memory.new
    out_io.write_byte(tag)
    out_io.write_byte(payload.size.to_u8)
    out_io.write(payload)
    out_io.to_slice
  end

  private def self.mp4_box(fourcc : String, & : IO::Memory ->) : Bytes
    body = IO::Memory.new
    yield body
    payload = body.to_slice
    out_io = IO::Memory.new
    out_io.write_bytes((payload.size + 8).to_u32, IO::ByteFormat::BigEndian)
    out_io.write(fourcc.to_slice)
    out_io.write(payload)
    out_io.to_slice
  end

  private def self.mp4_full_box(fourcc : String, version : UInt8, flags : UInt32, & : IO::Memory ->) : Bytes
    mp4_box(fourcc) do |box|
      box.write_bytes(((version.to_u32 << 24) | (flags & 0x00FF_FFFF_u32)), IO::ByteFormat::BigEndian)
      yield box
    end
  end
end
