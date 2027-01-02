require "spec"
require "../src/kino-mp4"

# Non-seekable read-only IO that yields small chunks to exercise streaming paths
# (simulating pipes, sockets, and chunked HTTP responses).
private class NonSeekableIO < IO
  def initialize(@data : Bytes, @max_chunk : Int32 = 17)
    @pos = 0
  end

  def read(slice : Bytes) : Int32
    return 0 if @pos >= @data.size
    count = {slice.size, @data.size - @pos, @max_chunk}.min
    slice[0, count].copy_from(@data[@pos, count])
    @pos += count
    count
  end

  def write(slice : Bytes) : Nil
    raise IO::Error.new("NonSeekableIO is read-only")
  end
end

# IO that defines `seek` and `pos` but raises `IO::Error` (like a pipe FileDescriptor).
private class RaisingSeekIO < IO
  def initialize(@data : Bytes)
    @pos = 0
  end

  def read(slice : Bytes) : Int32
    return 0 if @pos >= @data.size
    count = {slice.size, @data.size - @pos}.min
    slice[0, count].copy_from(@data[@pos, count])
    @pos += count
    count
  end

  def write(slice : Bytes) : Nil
    raise IO::Error.new("RaisingSeekIO is read-only")
  end

  def pos : Int64
    raise IO::Error.new("Illegal seek")
  end

  def seek(offset : Int, whence : IO::Seek = IO::Seek::Set) : Int64
    raise IO::Error.new("Illegal seek")
  end
end

private module SyntheticMP4
  extend self

  def box(type : String, & : IO::Memory ->) : Bytes
    body = IO::Memory.new
    yield body
    payload = body.to_slice
    out_io = IO::Memory.new(payload.size + 8)
    out_io.write_bytes((payload.size + 8).to_u32, IO::ByteFormat::BigEndian)
    out_io << type
    out_io.write(payload)
    out_io.to_slice
  end

  def large_box(type : String, & : IO ->) : Bytes
    body = IO::Memory.new
    yield body
    payload = body.to_slice
    out_io = IO::Memory.new(payload.size + 16)
    out_io.write_bytes(1_u32, IO::ByteFormat::BigEndian)
    out_io << type
    out_io.write_bytes((payload.size + 16).to_u64, IO::ByteFormat::BigEndian)
    out_io.write(payload)
    out_io.to_slice
  end

  def eof_box(type : String, & : IO ->) : Bytes
    body = IO::Memory.new
    yield body
    payload = body.to_slice
    out_io = IO::Memory.new(payload.size + 8)
    out_io.write_bytes(0_u32, IO::ByteFormat::BigEndian)
    out_io << type
    out_io.write(payload)
    out_io.to_slice
  end

  def full_box(type : String, version : UInt8, flags : UInt32, & : IO::Memory ->) : Bytes
    box(type) do |io|
      io.write_bytes((version.to_u32 << 24) | (flags & 0x00FFFFFF_u32), IO::ByteFormat::BigEndian)
      yield io
    end
  end

  def write_u16(io : IO, value : UInt16) : Nil
    io.write_bytes(value, IO::ByteFormat::BigEndian)
  end

  def write_u32(io : IO, value : UInt32) : Nil
    io.write_bytes(value, IO::ByteFormat::BigEndian)
  end

  def write_i32(io : IO, value : Int32) : Nil
    io.write_bytes(value, IO::ByteFormat::BigEndian)
  end

  def write_u64(io : IO, value : UInt64) : Nil
    io.write_bytes(value, IO::ByteFormat::BigEndian)
  end

  def write_i64(io : IO, value : Int64) : Nil
    io.write_bytes(value, IO::ByteFormat::BigEndian)
  end

  def write_zeros(io : IO, count : Int32) : Nil
    count.times { io.write_byte(0_u8) }
  end

  def build_mvhd(timescale : UInt32, duration : UInt32) : Bytes
    full_box("mvhd", 0_u8, 0_u32) do |io|
      write_u32(io, 0_u32)
      write_u32(io, 0_u32)
      write_u32(io, timescale)
      write_u32(io, duration)
      write_u32(io, 0x00010000_u32)
      write_u16(io, 0x0100_u16)
      write_zeros(io, 70)
      write_u32(io, 2_u32)
    end
  end

  def build_tkhd(track_id : UInt32, duration : UInt32, width : Int32 = 0, height : Int32 = 0) : Bytes
    full_box("tkhd", 0_u8, 3_u32) do |io|
      write_u32(io, 0_u32)
      write_u32(io, 0_u32)
      write_u32(io, track_id)
      write_u32(io, 0_u32)
      write_u32(io, duration)
      write_zeros(io, 52)
      write_u32(io, width.to_u32 << 16)
      write_u32(io, height.to_u32 << 16)
    end
  end

  def build_mdhd(timescale : UInt32, duration : UInt32) : Bytes
    full_box("mdhd", 0_u8, 0_u32) do |io|
      write_u32(io, 0_u32)
      write_u32(io, 0_u32)
      write_u32(io, timescale)
      write_u32(io, duration)
      write_u16(io, 0x15C7_u16) # "eng"
      write_u16(io, 0_u16)
    end
  end

  def build_hdlr(handler_type : String, name : String) : Bytes
    full_box("hdlr", 0_u8, 0_u32) do |io|
      write_u32(io, 0_u32)
      io << handler_type
      write_zeros(io, 12)
      io << name
      io.write_byte(0_u8)
    end
  end

  def build_audio_entry(
    codec : String,
    channels : UInt16,
    bits : UInt16,
    sample_rate : UInt32,
    extra : Bytes = Bytes.empty,
  ) : Bytes
    box(codec) do |io|
      write_zeros(io, 6)
      write_u16(io, 1_u16)
      write_zeros(io, 8)
      write_u16(io, channels)
      write_u16(io, bits)
      write_u16(io, 0_u16)
      write_u16(io, 0_u16)
      write_u32(io, sample_rate << 16)
      io.write(extra)
    end
  end

  def build_lpcm_v2_entry(sample_rate : Float64, channels : UInt32, bits : UInt32, flags : UInt32) : Bytes
    box("lpcm") do |io|
      write_zeros(io, 6)
      write_u16(io, 1_u16)
      write_u16(io, 2_u16) # version 2
      write_u16(io, 0_u16)
      write_u32(io, 0_u32)
      write_u16(io, 3_u16)
      write_u16(io, 16_u16)
      write_u16(io, 0xFFFE_u16)
      write_u16(io, 0_u16)
      write_u32(io, 0x00010000_u32)
      write_u32(io, 72_u32) # sizeOfStructOnly
      io.write_bytes(sample_rate, IO::ByteFormat::BigEndian)
      write_u32(io, channels)
      write_u32(io, 0x7F000000_u32)
      write_u32(io, bits)
      write_u32(io, flags)
      write_u32(io, (channels * (bits // 8)).to_u32)
      write_u32(io, 1_u32)
    end
  end

  def build_video_entry(codec : String, width : UInt16, height : UInt16, config_box : Bytes) : Bytes
    box(codec) do |io|
      write_zeros(io, 6)
      write_u16(io, 1_u16)
      write_zeros(io, 16)
      write_u16(io, width)
      write_u16(io, height)
      write_zeros(io, 50)
      io.write(config_box)
    end
  end

  def wrap_single_track_mp4(
    handler_type : String,
    sample_entry : Bytes,
    timescale : UInt32,
    sample_data : Bytes,
    *,
    edits_box : Bytes = Bytes.empty,
    ctts_box : Bytes = Bytes.empty,
    use_co64 : Bool = false,
    use_stz2_4bit : Bool = false,
    use_large_mdat : Bool = false,
    moov_eof_box : Bool = false,
  ) : Bytes
    ftyp = box("ftyp") do |io|
      io << "isom"
      write_u32(io, 0_u32)
      io << "isom"
    end

    mdat = if use_large_mdat
             large_box("mdat", &.write(sample_data))
           else
             box("mdat", &.write(sample_data))
           end
    mdat_header = use_large_mdat ? 16_u64 : 8_u64
    data_offset = ftyp.size.to_u64 + mdat_header

    stbl_builder = ->(io : IO) do
      io.write(full_box("stsd", 0_u8, 0_u32) do |stsd|
        write_u32(stsd, 1_u32)
        stsd.write(sample_entry)
      end)
      io.write(full_box("stts", 0_u8, 0_u32) do |stts|
        write_u32(stts, 1_u32)
        write_u32(stts, use_stz2_4bit ? 2_u32 : 1_u32)
        write_u32(stts, 1024_u32)
      end)
      io.write(ctts_box) unless ctts_box.empty?
      io.write(full_box("stsc", 0_u8, 0_u32) do |stsc|
        write_u32(stsc, 1_u32)
        write_u32(stsc, 1_u32)
        write_u32(stsc, use_stz2_4bit ? 2_u32 : 1_u32)
        write_u32(stsc, 1_u32)
      end)
      if use_stz2_4bit
        io.write(full_box("stz2", 0_u8, 0_u32) do |stz2|
          write_zeros(stz2, 3)
          stz2.write_byte(4_u8)
          write_u32(stz2, 2_u32)
          stz2.write_byte(0x35_u8) # sample 0 = 3 bytes, sample 1 = 5 bytes
        end)
      else
        io.write(full_box("stsz", 0_u8, 0_u32) do |stsz|
          write_u32(stsz, sample_data.size.to_u32) # constant sample size
          write_u32(stsz, 1_u32)
        end)
      end
      if use_co64
        io.write(full_box("co64", 0_u8, 0_u32) do |co64|
          write_u32(co64, 1_u32)
          write_u64(co64, data_offset)
        end)
      else
        io.write(full_box("stco", 0_u8, 0_u32) do |stco|
          write_u32(stco, 1_u32)
          write_u32(stco, data_offset.to_u32)
        end)
      end
    end

    moov_body = ->(io : IO) do
      io.write(build_mvhd(1000_u32, 1000_u32))
      io.write(box("trak") do |trak|
        trak.write(build_tkhd(1_u32, 1000_u32))
        trak.write(edits_box) unless edits_box.empty?
        trak.write(box("mdia") do |mdia|
          mdia.write(build_mdhd(timescale, 1024_u32))
          mdia.write(build_hdlr(handler_type, "TestHandler"))
          mdia.write(box("minf") do |minf|
            minf.write(box("stbl") { |stbl| stbl_builder.call(stbl) })
          end)
        end)
      end)
    end

    moov = moov_eof_box ? eof_box("moov", &moov_body) : box("moov", &moov_body)

    out_io = IO::Memory.new
    out_io.write(ftyp)
    out_io.write(mdat)
    out_io.write(moov)
    out_io.to_slice
  end
end

private def ffmpeg_available? : Bool
  !Process.find_executable("ffmpeg").nil?
end

private def with_ffmpeg_file(ext : String, args : Array(String), & : String ->) : Nil
  tempfile = File.tempfile("kino-mp4-reader-spec", ext)
  path = tempfile.path
  tempfile.close
  begin
    stderr = IO::Memory.new
    status = Process.run("ffmpeg", ["-y", "-v", "error"] + args + [path], error: stderr)
    unless status.success?
      raise "ffmpeg failed (#{status.exit_code}): #{stderr}"
    end
    yield path
  ensure
    File.delete?(path)
  end
end

describe Kino::MP4::Reader do
  describe "round-trip with Kino::MP4::Writer" do
    it "demuxes a progressive +faststart MP4 on both seekable IO and NonSeekableIO" do
      sps = Bytes[0x67, 0x42, 0xC0, 0x1E, 0xDA, 0x05, 0x07, 0xE4]
      pps = Bytes[0x68, 0xCE, 0x3C, 0x80]
      asc = Bytes[0x11, 0x90]
      vc = Kino::MP4::VideoTrackConfig.new(64, 48, 30_000_u32, sps, pps)
      ac = Kino::MP4::AudioTrackConfig.new(48_000, 2, asc, 192_000_u32)

      mp4_io = IO::Memory.new
      writer = Kino::MP4::Writer.new(mp4_io, vc, ac, fragmented: false)
      v0 = Bytes[0x00, 0x00, 0x00, 0x04, 0x65, 0x88, 0x84, 0x00]
      a0 = Bytes[0x21, 0x10, 0x04, 0x60, 0x8C, 0x1C]
      v1 = Bytes[0x00, 0x00, 0x00, 0x03, 0x41, 0x9A, 0x01]
      a1 = Bytes[0x21, 0x10, 0x04, 0x70, 0x8D, 0x1D]
      v2 = Bytes[0x00, 0x00, 0x00, 0x04, 0x65, 0x99, 0xAA, 0xBB]

      writer.write_video_sample(v0, 1000_u32, keyframe: true)
      writer.write_audio_sample(a0, 1024_u32)
      writer.write_video_sample(v1, 1000_u32, keyframe: false)
      writer.write_audio_sample(a1, 1024_u32)
      writer.write_video_sample(v2, 1000_u32, keyframe: true)
      writer.finish

      raw = mp4_io.to_slice

      # 1. Verify streaming on NonSeekableIO (zero seeking, tiny read chunks)
      stream_reader = Kino::MP4::Reader.new(NonSeekableIO.new(raw, max_chunk: 13))
      stream_reader.seekable?.should be_false
      stream_reader.fragmented?.should be_false
      stream_reader.major_brand.should eq("isom")
      stream_reader.compatible_brands.should contain("mp41")
      stream_reader.tracks.size.should eq(2)
      stream_reader.video_tracks.size.should eq(1)
      stream_reader.audio_tracks.size.should eq(1)

      video = stream_reader.first_video_track || fail("expected video track")
      video.id.should eq(1_u32)
      video.codec.should eq("avc1")
      video.width.should eq(64)
      video.height.should eq(48)
      video.timescale.should eq(30_000_u32)
      video.codec_config.empty?.should be_false

      audio = stream_reader.first_audio_track || fail("expected audio track")
      audio.id.should eq(2_u32)
      audio.codec.should eq("mp4a")
      audio.sample_rate.should eq(48_000)
      audio.channels.should eq(2)
      audio.bitrate.should eq(192_000_u32)
      audio.object_type_indication.should eq(0x40_u8)
      audio.codec_config.should eq(asc)

      streamed = [] of Kino::MP4::Sample
      while sample = stream_reader.read_next_sample
        streamed << sample
      end
      streamed.size.should eq(5)
      streamed.map(&.data).should eq([v0, a0, v1, a1, v2])
      streamed.map(&.track_id).should eq([1_u32, 2_u32, 1_u32, 2_u32, 1_u32])
      streamed.map(&.keyframe?).should eq([true, true, false, true, true])
      stream_reader.seek(video.id, 0_i64).should be_false

      # 2. Verify seekable IO per-track reads + seeking
      seek_reader = Kino::MP4::Reader.new(IO::Memory.new(raw))
      seek_reader.seekable?.should be_true

      audio_samples = [] of Kino::MP4::Sample
      seek_reader.each_sample(audio.id) { |audio_sample| audio_samples << audio_sample }
      audio_samples.map(&.data).should eq([a0, a1])
      audio_samples.map(&.dts).should eq([0_i64, 1024_i64])

      # Seek to non-keyframe video sample at dts=1000 -> aligns back to keyframe at dts=0
      seek_reader.seek(video.id, 1000_i64).should be_true
      s_after = seek_reader.read_sample(video.id) || fail("expected video sample after seek")
      s_after.dts.should eq(0_i64)
      s_after.data.should eq(v0)

      # Seek to keyframe video sample at dts=2000 -> lands directly on v2
      seek_reader.seek(video.id, 2000_i64).should be_true
      s_key = seek_reader.read_sample(video.id) || fail("expected keyframe video sample")
      s_key.dts.should eq(2000_i64)
      s_key.keyframe?.should be_true
      s_key.data.should eq(v2)
    end

    it "demuxes a fragmented fMP4 stream on both NonSeekableIO and seekable IO" do
      sps = Bytes[0x67, 0x42, 0xC0, 0x1E, 0xDA, 0x05, 0x07, 0xE4]
      pps = Bytes[0x68, 0xCE, 0x3C, 0x80]
      asc = Bytes[0x11, 0x90]
      vc = Kino::MP4::VideoTrackConfig.new(32, 32, 30_000_u32, sps, pps)
      ac = Kino::MP4::AudioTrackConfig.new(48_000, 2, asc, 128_000_u32)

      mp4_io = IO::Memory.new
      writer = Kino::MP4::Writer.new(mp4_io, vc, ac, fragmented: true)

      v0 = Bytes[0x00, 0x00, 0x00, 0x03, 0x65, 0x01, 0x02]
      v1 = Bytes[0x00, 0x00, 0x00, 0x03, 0x41, 0x03, 0x04]
      a0 = Bytes[0xAA, 0x01, 0x02, 0x03]
      v2 = Bytes[0x00, 0x00, 0x00, 0x03, 0x65, 0x05, 0x06]
      a1 = Bytes[0xBB, 0x04, 0x05, 0x06]

      writer.write_video_sample(v0, 1000_u32, keyframe: true)
      writer.write_video_sample(v1, 1000_u32, keyframe: false)
      writer.write_audio_sample(a0, 1024_u32)
      # Second keyframe flushes fragment 1 and begins fragment 2
      writer.write_video_sample(v2, 1000_u32, keyframe: true)
      writer.write_audio_sample(a1, 1024_u32)
      writer.finish

      raw = mp4_io.to_slice

      # 1. Stream all samples in file-offset order on NonSeekableIO
      stream_reader = Kino::MP4::Reader.new(NonSeekableIO.new(raw, max_chunk: 11))
      stream_reader.fragmented?.should be_true
      stream_reader.tracks.size.should eq(2)

      all = [] of Kino::MP4::Sample
      while sample = stream_reader.read_next_sample
        all << sample
      end
      all.size.should eq(5)
      all.map(&.data).should eq([v0, v1, a0, v2, a1])
      all.map(&.dts).should eq([0_i64, 1000_i64, 0_i64, 2000_i64, 1024_i64])
      all.map(&.keyframe?).should eq([true, false, true, true, true])

      # 2. Stream ONLY audio track across multiple fragments on NonSeekableIO
      audio_only_reader = Kino::MP4::Reader.new(NonSeekableIO.new(raw, max_chunk: 19))
      audio_track = audio_only_reader.first_audio_track || fail("expected audio track")
      audio_id = audio_track.id
      audio_only = [] of Kino::MP4::Sample
      audio_only_reader.each_sample(audio_id) { |audio_sample| audio_only << audio_sample }
      audio_only.map(&.data).should eq([a0, a1])
      audio_only.map(&.dts).should eq([0_i64, 1024_i64])

      # 3. Seekable fMP4 random-access seeking
      seek_reader = Kino::MP4::Reader.new(IO::Memory.new(raw))
      video_track = seek_reader.first_video_track || fail("expected video track")
      video_id = video_track.id
      seek_reader.seek(video_id, 2000_i64).should be_true
      s2 = seek_reader.read_sample(video_id) || fail("expected seeked video sample")
      s2.data.should eq(v2)
      s2.dts.should eq(2000_i64)
      s2.keyframe?.should be_true

      seek_reader.seek(audio_id, 1024_i64).should be_true
      sa1 = seek_reader.read_sample(audio_id) || fail("expected seeked audio sample")
      sa1.data.should eq(a1)
      sa1.dts.should eq(1024_i64)
    end
  end

  describe "box parsing and codec entries" do
    it "parses 64-bit largesize boxes, co64, stz2 4-bit sizes, size==0 moov, elst, and ctts v1" do
      elst = SyntheticMP4.box("edts") do |edts|
        edts.write(SyntheticMP4.full_box("elst", 1_u8, 0_u32) do |elst_io|
          SyntheticMP4.write_u32(elst_io, 2_u32)
          # Entry 0: empty edit
          SyntheticMP4.write_u64(elst_io, 50_u64)
          SyntheticMP4.write_i64(elst_io, -1_i64)
          SyntheticMP4.write_u16(elst_io, 1_u16)
          SyntheticMP4.write_u16(elst_io, 0_u16)
          # Entry 1: positive media_time (encoder delay = 2112)
          SyntheticMP4.write_u64(elst_io, 1000_u64)
          SyntheticMP4.write_i64(elst_io, 2112_i64)
          SyntheticMP4.write_u16(elst_io, 1_u16)
          SyntheticMP4.write_u16(elst_io, 0_u16)
        end)
      end

      ctts = SyntheticMP4.full_box("ctts", 1_u8, 0_u32) do |io|
        SyntheticMP4.write_u32(io, 2_u32)
        SyntheticMP4.write_u32(io, 1_u32)
        SyntheticMP4.write_i32(io, -512)
        SyntheticMP4.write_u32(io, 1_u32)
        SyntheticMP4.write_i32(io, 256)
      end

      entry = SyntheticMP4.build_audio_entry("sowt", 2_u16, 16_u16, 44_100_u32)
      payload = Bytes[0x01, 0x02, 0x03, 0x10, 0x20, 0x30, 0x40, 0x50]
      raw = SyntheticMP4.wrap_single_track_mp4(
        "soun",
        entry,
        44_100_u32,
        payload,
        edits_box: elst,
        ctts_box: ctts,
        use_co64: true,
        use_stz2_4bit: true,
        use_large_mdat: true,
        moov_eof_box: true
      )

      reader = Kino::MP4::Reader.new(IO::Memory.new(raw))
      track = reader.first_audio_track || fail("expected audio track")
      track.codec.should eq("sowt")
      track.language.should eq("eng")
      track.edits.size.should eq(2)
      track.edits[0].empty?.should be_true
      track.edits[1].media_time.should eq(2112_i64)
      track.edit_media_time.should eq(2112_i64)
      track.encoder_delay.should eq(2112_i64)

      s0 = reader.read_sample(track.id) || fail("expected sample 0")
      s0.data.should eq(Bytes[0x01, 0x02, 0x03])
      s0.dts.should eq(0_i64)
      s0.cts_offset.should eq(-512_i64)
      s0.pts.should eq(-512_i64)

      s1 = reader.read_sample(track.id) || fail("expected sample 1")
      s1.data.should eq(Bytes[0x10, 0x20, 0x30, 0x40, 0x50])
      s1.dts.should eq(1024_i64)
      s1.cts_offset.should eq(256_i64)
      s1.pts.should eq(1280_i64)
      reader.read_sample(track.id).should be_nil
    end

    it "parses lpcm v2, PCM/G.711/mp3 audio entries, and hvc1/vp09/av01 video entries" do
      # QuickTime v2 lpcm
      lpcm_raw = SyntheticMP4.wrap_single_track_mp4(
        "soun",
        SyntheticMP4.build_lpcm_v2_entry(96_000.0, 2_u32, 24_u32, 0x0C_u32),
        96_000_u32,
        Bytes[0x01, 0x02, 0x03, 0x04, 0x05, 0x06]
      )
      lpcm_track = Kino::MP4::Reader.new(IO::Memory.new(lpcm_raw)).first_audio_track || fail("expected lpcm track")
      lpcm_track.codec.should eq("lpcm")
      lpcm_track.sample_rate.should eq(96_000)
      lpcm_track.channels.should eq(2)
      lpcm_track.bits_per_sample.should eq(24)
      lpcm_track.pcm_flags.should eq(0x0C_u32)

      # PCM / G.711 / .mp3 codecs
      {
        {"twos", 16}, {"raw ", 8}, {"fl32", 32}, {"fl64", 64},
        {"ulaw", 8}, {"alaw", 8}, {".mp3", 16},
      }.each do |codec, expected_bits|
        raw = SyntheticMP4.wrap_single_track_mp4(
          "soun",
          SyntheticMP4.build_audio_entry(codec, 1_u16, 16_u16, 48_000_u32),
          48_000_u32,
          Bytes[0xAA, 0xBB, 0xCC, 0xDD]
        )
        track = Kino::MP4::Reader.new(IO::Memory.new(raw)).first_audio_track || fail("expected #{codec} track")
        track.codec.should eq(codec)
        track.bits_per_sample.should eq(expected_bits)
      end

      # Video codecs: avc3, hvc1, hev1, vp09, av01
      video_cases = [
        {"avc3", SyntheticMP4.box("avcC", &.write(Bytes[0x01, 0x64, 0x00, 0x1F])), Bytes[0x01, 0x64, 0x00, 0x1F]},
        {"hvc1", SyntheticMP4.box("hvcC", &.write(Bytes[0x01, 0x02, 0x03, 0x04])), Bytes[0x01, 0x02, 0x03, 0x04]},
        {"hev1", SyntheticMP4.box("hvcC", &.write(Bytes[0x01, 0x05, 0x06, 0x07])), Bytes[0x01, 0x05, 0x06, 0x07]},
        {"vp09", SyntheticMP4.full_box("vpcC", 1_u8, 0_u32, &.write(Bytes[0x00, 0x0A, 0x80, 0x01])), Bytes[0x00, 0x0A, 0x80, 0x01]},
        {"av01", SyntheticMP4.box("av1C", &.write(Bytes[0x81, 0x04, 0x0C, 0x00])), Bytes[0x81, 0x04, 0x0C, 0x00]},
      ]
      video_cases.each do |codec, cfg_box, expected_cfg|
        raw = SyntheticMP4.wrap_single_track_mp4(
          "vide",
          SyntheticMP4.build_video_entry(codec, 1280_u16, 720_u16, cfg_box),
          90_000_u32,
          Bytes[0xDE, 0xAD, 0xBE, 0xEF]
        )
        track = Kino::MP4::Reader.new(IO::Memory.new(raw)).first_video_track || fail("expected #{codec} track")
        track.codec.should eq(codec)
        track.width.should eq(1280)
        track.height.should eq(720)
        track.codec_config.should eq(expected_cfg)
      end
    end

    it "parses mp4v video sample entries with esds objectTypeIndication (MPEG-1/2 -> mp2v, MPEG-4 -> mp4v)" do
      build_mp4v_esds = ->(oti : UInt8, dsi : Bytes) do
        dsi_desc = IO::Memory.new
        unless dsi.empty?
          dsi_desc.write_byte(0x05_u8)
          dsi_desc.write_byte(dsi.size.to_u8)
          dsi_desc.write(dsi)
        end
        dsi_bytes = dsi_desc.to_slice

        dcd = IO::Memory.new
        dcd.write_byte(0x04_u8)
        dcd.write_byte((13 + dsi_bytes.size).to_u8)
        dcd.write_byte(oti)
        dcd.write_byte(0x11_u8) # VisualStream
        dcd.write(Bytes[0_u8, 0_u8, 0_u8])
        SyntheticMP4.write_u32(dcd, 200_000_u32)
        SyntheticMP4.write_u32(dcd, 150_000_u32)
        dcd.write(dsi_bytes)
        dcd_bytes = dcd.to_slice

        esd = IO::Memory.new
        esd.write_byte(0x03_u8)
        esd.write_byte((3 + dcd_bytes.size).to_u8)
        SyntheticMP4.write_u16(esd, 1_u16)
        esd.write_byte(0_u8)
        esd.write(dcd_bytes)

        SyntheticMP4.full_box("esds", 0_u8, 0_u32, &.write(esd.to_slice))
      end

      {
        {0x60_u8, "mp2v"},
        {0x61_u8, "mp2v"},
        {0x65_u8, "mp2v"},
        {0x6A_u8, "mp2v"},
        {0x20_u8, "mp4v"},
      }.each do |oti, expected_codec|
        dsi = Bytes[0x00, 0x00, 0x01, 0xB3]
        raw = SyntheticMP4.wrap_single_track_mp4(
          "vide",
          SyntheticMP4.build_video_entry("mp4v", 320_u16, 240_u16, build_mp4v_esds.call(oti, dsi)),
          90_000_u32,
          Bytes[0x00, 0x00, 0x01, 0x00]
        )
        track = Kino::MP4::Reader.new(IO::Memory.new(raw)).first_video_track || fail("expected mp4v track")
        track.codec.should eq(expected_codec)
        track.object_type_indication.should eq(oti)
        track.width.should eq(320)
        track.height.should eq(240)
        track.codec_config.should eq(dsi)
      end
    end

    it "detects RaisingSeekIO as non-seekable and rejects moov-at-end on non-seekable IO" do
      raw = SyntheticMP4.wrap_single_track_mp4(
        "soun",
        SyntheticMP4.build_audio_entry("sowt", 2_u16, 16_u16, 48_000_u32),
        48_000_u32,
        Bytes[0x01, 0x02, 0x03, 0x04]
      )
      expect_raises(Kino::MP4::Error, /non-faststart/i) do
        Kino::MP4::Reader.new(RaisingSeekIO.new(raw))
      end
    end
  end

  if ffmpeg_available?
    describe "real ffmpeg-generated MP4/M4A files" do
      it "demuxes a standard moov-at-end .m4a and supports seeking" do
        with_ffmpeg_file(".m4a", [
          "-f", "lavfi", "-i", "sine=frequency=440:duration=0.5:sample_rate=48000",
          "-ac", "2", "-c:a", "aac", "-b:a", "128k",
        ]) do |path|
          raw = File.read(path).to_slice
          # Standard ffmpeg .m4a places mdat before moov -> NonSeekableIO must raise
          expect_raises(Kino::MP4::Error, /non-faststart/i) do
            Kino::MP4::Reader.new(NonSeekableIO.new(raw))
          end

          File.open(path, "rb") do |file|
            reader = Kino::MP4::Reader.new(file)
            reader.seekable?.should be_true
            audio = reader.first_audio_track || fail("expected audio track")
            audio.codec.should eq("mp4a")
            audio.sample_rate.should eq(48_000)
            audio.channels.should eq(2)
            audio.object_type_indication.should eq(0x40_u8)
            audio.codec_config.empty?.should be_false
            audio.edit_media_time.should be > 0
            audio.encoder_delay.should eq(audio.edit_media_time)

            samples = [] of Kino::MP4::Sample
            reader.each_sample(audio.id) { |sample| samples << sample }
            samples.size.should be > 10
            samples.all? { |sample| sample.data.size > 0 }.should be_true

            # Seek to midpoint (~0.25s = 12_000 ticks at 48 kHz)
            reader.seek(audio.id, 12_000_i64).should be_true
            mid = reader.read_sample(audio.id) || fail("expected mid sample")
            mid.dts.should be <= 12_000_i64
            (mid.dts + mid.duration.to_i64).should be > 12_000_i64
            mid.data.should eq(samples[mid.index].data)

            # Seek back to start
            reader.seek(audio.id, 0_i64).should be_true
            first = reader.read_sample(audio.id) || fail("expected first sample")
            first.index.should eq(0)
            first.data.should eq(samples[0].data)
          end
        end
      end

      it "streams a +faststart .m4a via NonSeekableIO identically to seekable File" do
        with_ffmpeg_file(".m4a", [
          "-f", "lavfi", "-i", "sine=frequency=440:duration=0.4:sample_rate=48000",
          "-ac", "2", "-c:a", "aac", "-b:a", "128k", "-movflags", "+faststart",
        ]) do |path|
          raw = File.read(path).to_slice

          stream_reader = Kino::MP4::Reader.new(NonSeekableIO.new(raw, max_chunk: 31))
          stream_reader.seekable?.should be_false
          stream_samples = [] of Kino::MP4::Sample
          while sample = stream_reader.read_next_sample
            stream_samples << sample
          end

          file_samples = [] of Kino::MP4::Sample
          File.open(path, "rb") do |file|
            file_reader = Kino::MP4::Reader.new(file)
            while sample = file_reader.read_next_sample
              file_samples << sample
            end
          end

          stream_samples.size.should be > 10
          stream_samples.size.should eq(file_samples.size)
          stream_samples.map(&.dts).should eq(file_samples.map(&.dts))
          stream_samples.map(&.data).should eq(file_samples.map(&.data))
        end
      end

      it "streams a fragmented frag_keyframe+empty_moov .m4a via NonSeekableIO and seeks on File" do
        with_ffmpeg_file(".m4a", [
          "-f", "lavfi", "-i", "sine=frequency=440:duration=0.4:sample_rate=48000",
          "-ac", "2", "-c:a", "aac", "-b:a", "128k",
          "-movflags", "frag_keyframe+empty_moov", "-frag_duration", "100000",
        ]) do |path|
          raw = File.read(path).to_slice

          stream_reader = Kino::MP4::Reader.new(NonSeekableIO.new(raw, max_chunk: 29))
          stream_reader.fragmented?.should be_true
          stream_reader.seekable?.should be_false
          audio = stream_reader.first_audio_track || fail("expected audio track")
          audio.codec.should eq("mp4a")
          audio.object_type_indication.should eq(0x40_u8)
          audio.codec_config.empty?.should be_false

          stream_samples = [] of Kino::MP4::Sample
          while sample = stream_reader.read_next_sample
            stream_samples << sample
          end
          stream_samples.size.should be > 10

          File.open(path, "rb") do |file|
            file_reader = Kino::MP4::Reader.new(file)
            file_samples = [] of Kino::MP4::Sample
            while sample = file_reader.read_next_sample
              file_samples << sample
            end
            file_samples.map(&.data).should eq(stream_samples.map(&.data))
            file_samples.map(&.dts).should eq(stream_samples.map(&.dts))

            # Seek inside fragmented file
            target_sample = file_samples[file_samples.size // 2]
            file_reader.seek(audio.id, target_sample.dts).should be_true
            seeked = file_reader.read_sample(audio.id) || fail("expected seeked sample")
            seeked.dts.should eq(target_sample.dts)
            seeked.data.should eq(target_sample.data)
          end
        end
      end

      it "demuxes FLAC-in-MP4 (fLaC / dfLa)" do
        with_ffmpeg_file(".mp4", [
          "-f", "lavfi", "-i", "sine=frequency=440:duration=0.3:sample_rate=48000",
          "-ac", "2", "-c:a", "flac", "-strict", "-2", "-movflags", "+faststart",
        ]) do |path|
          reader = Kino::MP4::Reader.new(NonSeekableIO.new(File.read(path).to_slice, max_chunk: 37))
          audio = reader.first_audio_track || fail("expected FLAC track")
          audio.codec.should eq("fLaC")
          audio.sample_rate.should eq(48_000)
          audio.channels.should eq(2)
          audio.bits_per_sample.should eq(16)
          audio.codec_config.size.should be >= 38

          first = reader.read_next_sample || fail("expected first FLAC sample")
          first.data.size.should be > 4
          # FLAC frame sync code is 0xFFF8 (fixed) or 0xFFF9 (variable)
          first.data[0].should eq(0xFF_u8)
          (first.data[1] & 0xFE_u8).should eq(0xF8_u8)
        end
      end

      it "demuxes Opus-in-MP4 (Opus / dOps)" do
        with_ffmpeg_file(".mp4", [
          "-f", "lavfi", "-i", "sine=frequency=440:duration=0.3:sample_rate=48000",
          "-ac", "2", "-c:a", "libopus", "-strict", "-2", "-movflags", "+faststart",
        ]) do |path|
          reader = Kino::MP4::Reader.new(NonSeekableIO.new(File.read(path).to_slice, max_chunk: 37))
          audio = reader.first_audio_track || fail("expected Opus track")
          audio.codec.should eq("Opus")
          audio.sample_rate.should eq(48_000)
          audio.channels.should eq(2)
          audio.codec_config.size.should be >= 11
          audio.encoder_delay.should be > 0

          samples = [] of Kino::MP4::Sample
          while sample = reader.read_next_sample
            samples << sample
          end
          samples.size.should be >= 10
        end
      end

      it "demuxes ALAC-in-M4A (alac)" do
        with_ffmpeg_file(".m4a", [
          "-f", "lavfi", "-i", "sine=frequency=440:duration=0.3:sample_rate=44100",
          "-ac", "2", "-c:a", "alac", "-movflags", "+faststart",
        ]) do |path|
          reader = Kino::MP4::Reader.new(NonSeekableIO.new(File.read(path).to_slice, max_chunk: 37))
          audio = reader.first_audio_track || fail("expected ALAC track")
          audio.codec.should eq("alac")
          audio.sample_rate.should eq(44_100)
          audio.channels.should eq(2)
          audio.bits_per_sample.should eq(16)
          audio.codec_config.size.should eq(24)

          samples = [] of Kino::MP4::Sample
          while sample = reader.read_next_sample
            samples << sample
          end
          samples.size.should be >= 3
        end
      end

      it "demuxes a multi-track H.264 + AAC +faststart MP4 with keyframes and B-frames" do
        with_ffmpeg_file(".mp4", [
          "-f", "lavfi", "-i", "testsrc=size=64x48:rate=25:duration=0.6",
          "-f", "lavfi", "-i", "sine=frequency=440:duration=0.6:sample_rate=48000",
          "-c:v", "libx264", "-g", "5", "-bf", "2", "-pix_fmt", "yuv420p",
          "-c:a", "aac", "-b:a", "96k",
          "-movflags", "+faststart",
        ]) do |path|
          raw = File.read(path).to_slice
          stream_reader = Kino::MP4::Reader.new(NonSeekableIO.new(raw, max_chunk: 53))
          video = stream_reader.first_video_track || fail("expected video track")
          audio = stream_reader.first_audio_track || fail("expected audio track")
          video.codec.should eq("avc1")
          video.width.should eq(64)
          video.height.should eq(48)
          video.codec_config.empty?.should be_false
          audio.codec.should eq("mp4a")

          stream_video = [] of Kino::MP4::Sample
          stream_audio = [] of Kino::MP4::Sample
          while sample = stream_reader.read_next_sample
            if sample.track_id == video.id
              stream_video << sample
            elsif sample.track_id == audio.id
              stream_audio << sample
            end
          end

          stream_video.size.should eq(15)
          stream_video.count(&.keyframe?).should be >= 2
          stream_video.any? { |frame| frame.cts_offset != 0 }.should be_true
          stream_audio.size.should be > 10

          # Verify keyframe-aligned video seeking on seekable File
          File.open(path, "rb") do |file|
            seek_reader = Kino::MP4::Reader.new(file)
            non_key = stream_video.find { |frame| !frame.keyframe? } || fail("expected non-keyframe")
            seek_reader.seek(video.id, non_key.dts).should be_true
            resumed = seek_reader.read_sample(video.id) || fail("expected sample after seek")
            resumed.keyframe?.should be_true
            resumed.dts.should be <= non_key.dts
          end
        end
      end

      it "recognizes subtitle tracks (sbtl/text/subt) and tx3g/wvtt/text/stpp codecs" do
        sub_payload = Bytes[0x00, 0x05, 'H'.ord.to_u8, 'e'.ord.to_u8, 'l'.ord.to_u8, 'l'.ord.to_u8, 'o'.ord.to_u8]
        ftyp = SyntheticMP4.box("ftyp") do |io|
          io << "qt  "
          SyntheticMP4.write_u32(io, 0x00000200_u32)
          io << "qt  "
        end
        wide = SyntheticMP4.box("wide") { |_io| }
        mdat_offset = ftyp.size + wide.size + 8
        mdat = SyntheticMP4.box("mdat", &.write(sub_payload))

        sub_specs = [
          {1_u32, "sbtl", "tx3g"},
          {2_u32, "text", "wvtt"},
          {3_u32, "subt", "stpp"},
          {4_u32, "text", "text"},
        ]

        traks = sub_specs.map do |track_id, handler, codec|
          SyntheticMP4.box("trak") do |trak|
            trak.write(SyntheticMP4.full_box("tkhd", 0_u8, 3_u32) do |tkhd|
              SyntheticMP4.write_u32(tkhd, 0_u32)
              SyntheticMP4.write_u32(tkhd, 0_u32)
              SyntheticMP4.write_u32(tkhd, track_id)
              SyntheticMP4.write_u32(tkhd, 0_u32)
              SyntheticMP4.write_u32(tkhd, 1000_u32)
              tkhd.write(Bytes.new(60, 0_u8))
              SyntheticMP4.write_u32(tkhd, 0_u32)
              SyntheticMP4.write_u32(tkhd, 0_u32)
            end)
            trak.write(SyntheticMP4.box("mdia") do |mdia|
              mdia.write(SyntheticMP4.full_box("mdhd", 0_u8, 0_u32) do |mdhd|
                SyntheticMP4.write_u32(mdhd, 0_u32)
                SyntheticMP4.write_u32(mdhd, 0_u32)
                SyntheticMP4.write_u32(mdhd, 1000_u32)
                SyntheticMP4.write_u32(mdhd, 1000_u32)
                SyntheticMP4.write_u16(mdhd, 0x15C7_u16) # "eng"
                SyntheticMP4.write_u16(mdhd, 0_u16)
              end)
              mdia.write(SyntheticMP4.full_box("hdlr", 0_u8, 0_u32) do |hdlr|
                SyntheticMP4.write_u32(hdlr, 0_u32)
                hdlr << handler
                hdlr.write(Bytes.new(12, 0_u8))
                hdlr << "SubtitleHandler"
                hdlr.write_byte(0_u8)
              end)
              mdia.write(SyntheticMP4.box("minf") do |minf|
                minf.write(SyntheticMP4.box("stbl") do |stbl|
                  stbl.write(SyntheticMP4.full_box("stsd", 0_u8, 0_u32) do |stsd|
                    SyntheticMP4.write_u32(stsd, 1_u32)
                    stsd.write(SyntheticMP4.box(codec) do |entry|
                      entry.write(Bytes.new(6, 0_u8))
                      SyntheticMP4.write_u16(entry, 1_u16)
                      SyntheticMP4.write_u32(entry, 0_u32)
                    end)
                  end)
                  stbl.write(SyntheticMP4.full_box("stts", 0_u8, 0_u32) do |stts|
                    SyntheticMP4.write_u32(stts, 1_u32)
                    SyntheticMP4.write_u32(stts, 1_u32)
                    SyntheticMP4.write_u32(stts, 1000_u32)
                  end)
                  stbl.write(SyntheticMP4.full_box("stsc", 0_u8, 0_u32) do |stsc|
                    SyntheticMP4.write_u32(stsc, 1_u32)
                    SyntheticMP4.write_u32(stsc, 1_u32)
                    SyntheticMP4.write_u32(stsc, 1_u32)
                    SyntheticMP4.write_u32(stsc, 1_u32)
                  end)
                  stbl.write(SyntheticMP4.full_box("stsz", 0_u8, 0_u32) do |stsz|
                    SyntheticMP4.write_u32(stsz, 0_u32)
                    SyntheticMP4.write_u32(stsz, 1_u32)
                    SyntheticMP4.write_u32(stsz, sub_payload.size.to_u32)
                  end)
                  stbl.write(SyntheticMP4.full_box("stco", 0_u8, 0_u32) do |stco|
                    SyntheticMP4.write_u32(stco, 1_u32)
                    SyntheticMP4.write_u32(stco, mdat_offset.to_u32)
                  end)
                end)
              end)
            end)
          end
        end

        moov = SyntheticMP4.box("moov") do |moov_io|
          moov_io.write(SyntheticMP4.full_box("mvhd", 0_u8, 0_u32) do |mvhd|
            SyntheticMP4.write_u32(mvhd, 0_u32)
            SyntheticMP4.write_u32(mvhd, 0_u32)
            SyntheticMP4.write_u32(mvhd, 1000_u32)
            SyntheticMP4.write_u32(mvhd, 1000_u32)
            mvhd.write(Bytes.new(80, 0_u8))
          end)
          traks.each { |trak_bytes| moov_io.write(trak_bytes) }
        end

        buf = IO::Memory.new
        buf.write(ftyp)
        buf.write(wide)
        buf.write(mdat)
        buf.write(moov)
        buf.rewind

        reader = Kino::MP4::Reader.new(buf)
        reader.major_brand.should eq("qt  ")
        reader.subtitle_tracks.size.should eq(4)
        reader.subtitle_tracks.map(&.codec).should eq(["tx3g", "wvtt", "stpp", "text"])
        reader.subtitle_tracks.all?(&.subtitle?).should be_true
        first = reader.first_subtitle_track || fail("expected subtitle track")
        first.id.should eq(1_u32)
        first.language.should eq("eng")
        sample = reader.read_sample(first.id) || fail("expected subtitle sample")
        sample.data.should eq(sub_payload)
      end

      it "demuxes ffmpeg-generated MPEG-2 and MPEG-1 video in MP4 as mp2v" do
        {
          {"mpeg2video", 0x60_u8..0x65_u8},
          {"mpeg1video", 0x6A_u8..0x6A_u8},
        }.each do |encoder, expected_oti_range|
          with_ffmpeg_file(".mp4", [
            "-f", "lavfi", "-i", "testsrc=size=64x48:rate=25:duration=0.4",
            "-c:v", encoder, "-pix_fmt", "yuv420p", "-movflags", "+faststart",
          ]) do |path|
            reader = Kino::MP4::Reader.new(NonSeekableIO.new(File.read(path).to_slice, max_chunk: 41))
            video = reader.first_video_track || fail("expected #{encoder} video track")
            video.codec.should eq("mp2v")
            video.width.should eq(64)
            video.height.should eq(48)
            oti = video.object_type_indication || fail("expected object_type_indication")
            expected_oti_range.includes?(oti).should be_true

            samples = [] of Kino::MP4::Sample
            reader.each_sample(video.id) { |sample| samples << sample }
            samples.size.should eq(10)
            samples.all? { |sample| sample.data.size > 0 }.should be_true
          end
        end
      end

      it "parses QuickTime 'fl32' endianness from wave/enda atom" do
        build_fl32_mov = ->(little_endian : Bool?) do
          sample_data = Bytes[0x00, 0x00, 0x80, 0x3F]
          sample_entry = SyntheticMP4.box("fl32") do |se|
            SyntheticMP4.write_zeros(se, 6)
            SyntheticMP4.write_u16(se, 1_u16) # data_reference_index
            SyntheticMP4.write_u16(se, 1_u16) # qt_version = 1
            SyntheticMP4.write_zeros(se, 6)   # revision + vendor
            SyntheticMP4.write_u16(se, 1_u16) # channels
            SyntheticMP4.write_u16(se, 16_u16)
            SyntheticMP4.write_zeros(se, 4)
            SyntheticMP4.write_u32(se, 48_000_u32 << 16)
            SyntheticMP4.write_zeros(se, 16) # v1 extension
            unless little_endian.nil?
              se.write(SyntheticMP4.box("wave") do |w|
                w.write(SyntheticMP4.box("enda") do |e|
                  SyntheticMP4.write_u16(e, little_endian ? 1_u16 : 0_u16)
                end)
              end)
            end
          end
          SyntheticMP4.wrap_single_track_mp4("soun", sample_entry, 48_000_u32, sample_data)
        end

        le_reader = Kino::MP4::Reader.new(IO::Memory.new(build_fl32_mov.call(true)))
        le_track = le_reader.first_audio_track.not_nil!
        le_track.codec.should eq("fl32")
        le_track.bits_per_sample.should eq(32)
        (le_track.pcm_flags & 2_u32).should eq(0_u32) # little-endian

        be_reader = Kino::MP4::Reader.new(IO::Memory.new(build_fl32_mov.call(false)))
        (be_reader.first_audio_track.not_nil!.pcm_flags & 2_u32).should eq(2_u32) # big-endian

        default_reader = Kino::MP4::Reader.new(IO::Memory.new(build_fl32_mov.call(nil)))
        (default_reader.first_audio_track.not_nil!.pcm_flags & 2_u32).should eq(2_u32) # default big-endian
      end
    end
  end
end
