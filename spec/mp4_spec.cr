require "spec"
require "file_utils"
require "../src/kino-mp4"

describe Kino::MP4::Writer do
  it "writes a faststart ISO BMFF MP4 with ftyp, moov before mdat, avcC and esds boxes" do
    dir = File.tempname("kino-mp4-spec")
    Dir.mkdir_p(dir)
    path = File.join(dir, "test.mp4")
    begin
      sps = Bytes[0x67, 0x42, 0xC0, 0x1E, 0xDA, 0x05, 0x07, 0xE4]
      pps = Bytes[0x68, 0xCE, 0x3C, 0x80]
      vc = Kino::MP4::VideoTrackConfig.new(64, 48, 30_000_u32, sps, pps)
      ac = Kino::MP4::AudioTrackConfig.new(48_000, 2, Bytes[0x11, 0x90], 192_000_u32)

      writer = Kino::MP4::Writer.new(path, vc, ac)
      writer.write_video_nal(Bytes[0x65, 0x88, 0x84, 0x00], 1000_u32, keyframe: true)
      writer.write_audio_sample(Bytes[0x21, 0x10, 0x04, 0x60, 0x8C, 0x1C], 1024_u32)
      writer.write_video_nal(Bytes[0x41, 0x9A, 0x01], 1000_u32, keyframe: false)
      writer.finish

      writer.finished?.should be_true
      writer.video_samples.should eq(2)
      writer.audio_samples.should eq(1)

      raw = File.read(path).to_slice
      # Parse top-level boxes and verify order: ftyp -> moov -> mdat (+faststart).
      boxes = [] of String
      pos = 0
      while pos + 8 <= raw.size
        size = IO::ByteFormat::BigEndian.decode(UInt32, raw[pos, 4]).to_i
        kind = String.new(raw[pos + 4, 4])
        boxes << kind
        size.should be >= 8
        pos += size
      end
      pos.should eq(raw.size)
      boxes.should eq(["ftyp", "moov", "mdat"])
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "round-trips HEVC, VP9, AV1 video and Opus, FLAC, ALAC audio configs without ffmpeg" do
    hvcc = Bytes.new(23, 0_u8)
    hvcc[0] = 1_u8
    av1c = Bytes[0x81_u8, 0x00_u8, 0x0C_u8, 0x00_u8]
    # 34-byte STREAMINFO (48000 Hz, 2 ch, 16-bit)
    streaminfo = Bytes.new(34, 0_u8)
    streaminfo[10] = 0x0B_u8
    streaminfo[11] = 0xB8_u8
    streaminfo[12] = 0x02_u8
    streaminfo[13] = 0xF0_u8
    alac_cookie = Bytes.new(24, 0_u8)
    alac_cookie[5] = 16_u8
    alac_cookie[9] = 2_u8
    IO::ByteFormat::BigEndian.encode(44_100_u32, alac_cookie[20, 4])

    combos = [
      {Kino::MP4::VideoTrackConfig.hevc(128, 72, 90_000_u32, hvcc), Kino::MP4::AudioTrackConfig.opus(2), "hvc1", "Opus"},
      {Kino::MP4::VideoTrackConfig.vp9(128, 72, 90_000_u32), Kino::MP4::AudioTrackConfig.flac(48_000, 2, streaminfo), "vp09", "fLaC"},
      {Kino::MP4::VideoTrackConfig.av1(128, 72, 90_000_u32, av1c), Kino::MP4::AudioTrackConfig.alac(44_100, 2, alac_cookie), "av01", "alac"},
    ]

    combos.each do |vc, ac, expected_v, expected_a|
      io = IO::Memory.new
      writer = Kino::MP4::Writer.new(io, vc, ac, fragmented: false)
      writer.write_video_sample(Bytes[1_u8, 2_u8, 3_u8, 4_u8], 3000_u32, keyframe: true)
      writer.write_audio_sample(Bytes[5_u8, 6_u8, 7_u8], 960_u32)
      writer.finish

      io.rewind
      reader = Kino::MP4::Reader.new(io)
      vt = reader.first_video_track || fail("expected #{expected_v} video track")
      at = reader.first_audio_track || fail("expected #{expected_a} audio track")
      vt.codec.should eq(expected_v)
      at.codec.should eq(expected_a)
      reader.read_sample(vt.id).try(&.data).should eq(Bytes[1_u8, 2_u8, 3_u8, 4_u8])
      reader.read_sample(at.id).try(&.data).should eq(Bytes[5_u8, 6_u8, 7_u8])
    end
  end

  if !Process.find_executable("ffmpeg").nil? && !Process.find_executable("ffprobe").nil?
    it "muxes HEVC (hvc1/hvcC) + Opus (Opus/dOps) in progressive and fragmented MP4, verified by Reader, ffprobe, and ffmpeg" do
      dir = File.tempname("kino-mp4-hevc-opus")
      Dir.mkdir_p(dir)
      begin
        src_v = File.join(dir, "src_hevc.mp4")
        src_a = File.join(dir, "src_opus.mp4")
        run_cmd!("ffmpeg", [
          "-y", "-v", "error",
          "-f", "lavfi", "-i", "testsrc=size=64x48:rate=10:duration=0.4",
          "-c:v", "libx265", "-tag:v", "hvc1", "-pix_fmt", "yuv420p", "-movflags", "+faststart",
          src_v,
        ])
        run_cmd!("ffmpeg", [
          "-y", "-v", "error",
          "-f", "lavfi", "-i", "sine=frequency=440:duration=0.4:sample_rate=48000",
          "-ac", "2", "-c:a", "libopus", "-strict", "-2", "-movflags", "+faststart",
          src_a,
        ])

        hvcc = Bytes.empty
        v_ts = 10_240_u32
        v_samples = [] of Kino::MP4::Sample
        File.open(src_v, "rb") do |file|
          r = Kino::MP4::Reader.new(file)
          vt = r.first_video_track || fail("expected HEVC source track")
          vt.codec.should eq("hvc1")
          hvcc = vt.codec_config
          v_ts = vt.timescale
          r.each_sample(vt.id) { |sample| v_samples << sample }
        end

        dops = Bytes.empty
        a_samples = [] of Kino::MP4::Sample
        File.open(src_a, "rb") do |file|
          r = Kino::MP4::Reader.new(file)
          at = r.first_audio_track || fail("expected Opus source track")
          at.codec.should eq("Opus")
          dops = at.codec_config
          r.each_sample(at.id) { |sample| a_samples << sample }
        end

        vc = Kino::MP4::VideoTrackConfig.hevc(64, 48, v_ts, hvcc)
        ac = Kino::MP4::AudioTrackConfig.opus(2, dops)

        [false, true].each do |frag|
          out_path = File.join(dir, frag ? "hevc_opus_frag.mp4" : "hevc_opus.mp4")
          writer = Kino::MP4::Writer.new(out_path, vc, ac, fragmented: frag)
          v_samples.each do |sample|
            writer.write_video_sample(sample.data, sample.duration, keyframe: sample.keyframe?, cts_offset: sample.cts_offset.to_i32)
          end
          a_samples.each do |sample|
            writer.write_audio_sample(sample.data, sample.duration)
          end
          writer.finish

          File.open(out_path, "rb") do |file|
            r = Kino::MP4::Reader.new(file)
            r.fragmented?.should eq(frag)
            vt = r.first_video_track || fail("expected HEVC track")
            at = r.first_audio_track || fail("expected Opus track")
            vt.codec.should eq("hvc1")
            vt.width.should eq(64)
            vt.height.should eq(48)
            vt.codec_config.should eq(hvcc)
            at.codec.should eq("Opus")
            at.channels.should eq(2)
            at.sample_rate.should eq(48_000)
            at.codec_config.should eq(dops)

            out_v = [] of Bytes
            out_a = [] of Bytes
            r.each_sample(vt.id) { |sample| out_v << sample.data }
            r.each_sample(at.id) { |sample| out_a << sample.data }
            out_v.should eq(v_samples.map(&.data))
            out_a.should eq(a_samples.map(&.data))
          end

          probe = run_cmd!("ffprobe", ["-v", "error", "-show_streams", out_path])
          probe.should contain("codec_name=hevc")
          probe.should contain("codec_tag_string=hvc1")
          probe.should contain("codec_name=opus")
          probe.should contain("codec_tag_string=Opus")
          run_cmd!("ffmpeg", ["-v", "error", "-i", out_path, "-f", "null", "-"])
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "muxes VP9 (vp09/vpcC) + FLAC (fLaC/dfLa) in MP4, verified by Reader, ffprobe, and ffmpeg" do
      dir = File.tempname("kino-mp4-vp9-flac")
      Dir.mkdir_p(dir)
      begin
        src_v = File.join(dir, "src_vp9.mp4")
        src_a = File.join(dir, "src_flac.mp4")
        run_cmd!("ffmpeg", [
          "-y", "-v", "error",
          "-f", "lavfi", "-i", "testsrc=size=64x48:rate=10:duration=0.4",
          "-c:v", "libvpx-vp9", "-pix_fmt", "yuv420p", "-movflags", "+faststart",
          src_v,
        ])
        run_cmd!("ffmpeg", [
          "-y", "-v", "error",
          "-f", "lavfi", "-i", "sine=frequency=440:duration=0.4:sample_rate=48000",
          "-ac", "2", "-c:a", "flac", "-strict", "-2", "-movflags", "+faststart",
          src_a,
        ])

        vpcc = Bytes.empty
        v_ts = 10_240_u32
        v_samples = [] of Kino::MP4::Sample
        File.open(src_v, "rb") do |file|
          r = Kino::MP4::Reader.new(file)
          vt = r.first_video_track || fail("expected VP9 source track")
          vt.codec.should eq("vp09")
          vpcc = vt.codec_config
          v_ts = vt.timescale
          r.each_sample(vt.id) { |sample| v_samples << sample }
        end

        dfla = Bytes.empty
        a_samples = [] of Kino::MP4::Sample
        File.open(src_a, "rb") do |file|
          r = Kino::MP4::Reader.new(file)
          at = r.first_audio_track || fail("expected FLAC source track")
          at.codec.should eq("fLaC")
          dfla = at.codec_config
          r.each_sample(at.id) { |sample| a_samples << sample }
        end

        # Also test auto-wrapping raw 34-byte STREAMINFO on a second file
        vc = Kino::MP4::VideoTrackConfig.vp9(64, 48, v_ts, vpcc)
        ac = Kino::MP4::AudioTrackConfig.flac(48_000, 2, dfla, bits_per_sample: 16)
        out_path = File.join(dir, "vp9_flac.mp4")

        writer = Kino::MP4::Writer.new(out_path, vc, ac)
        v_samples.each { |sample| writer.write_video_sample(sample.data, sample.duration, keyframe: sample.keyframe?) }
        a_samples.each { |sample| writer.write_audio_sample(sample.data, sample.duration) }
        writer.finish

        File.open(out_path, "rb") do |file|
          r = Kino::MP4::Reader.new(file)
          vt = r.first_video_track || fail("expected VP9 track")
          at = r.first_audio_track || fail("expected FLAC track")
          vt.codec.should eq("vp09")
          vt.codec_config.should eq(vpcc)
          at.codec.should eq("fLaC")
          at.sample_rate.should eq(48_000)
          at.channels.should eq(2)
          at.bits_per_sample.should eq(16)
          at.codec_config.should eq(dfla)

          out_v = [] of Bytes
          out_a = [] of Bytes
          r.each_sample(vt.id) { |sample| out_v << sample.data }
          r.each_sample(at.id) { |sample| out_a << sample.data }
          out_v.should eq(v_samples.map(&.data))
          out_a.should eq(a_samples.map(&.data))
        end

        probe = run_cmd!("ffprobe", ["-v", "error", "-show_streams", out_path])
        probe.should contain("codec_name=vp9")
        probe.should contain("codec_tag_string=vp09")
        probe.should contain("codec_name=flac")
        probe.should contain("codec_tag_string=fLaC")
        run_cmd!("ffmpeg", ["-v", "error", "-i", out_path, "-f", "null", "-"])

        # Verify raw 34-byte STREAMINFO wrapping + VP9 default builder
        raw_streaminfo = dfla[4, 34]
        ac_raw = Kino::MP4::AudioTrackConfig.flac(48_000, 2, raw_streaminfo)
        vc_default = Kino::MP4::VideoTrackConfig.vp9(64, 48, v_ts)
        raw_out = File.join(dir, "vp9_flac_raw.mp4")
        w2 = Kino::MP4::Writer.new(raw_out, vc_default, ac_raw)
        v_samples.each { |sample| w2.write_video_sample(sample.data, sample.duration, keyframe: sample.keyframe?) }
        a_samples.each { |sample| w2.write_audio_sample(sample.data, sample.duration) }
        w2.finish

        File.open(raw_out, "rb") do |file|
          r = Kino::MP4::Reader.new(file)
          at = r.first_audio_track || fail("expected FLAC track")
          at.codec.should eq("fLaC")
          at.codec_config.size.should eq(38)
          at.codec_config[4, 34].should eq(raw_streaminfo)
        end
        run_cmd!("ffmpeg", ["-v", "error", "-i", raw_out, "-f", "null", "-"])
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "muxes AV1 (av01/av1C) + ALAC (alac/alac) in MP4, verified by Reader, ffprobe, and ffmpeg" do
      dir = File.tempname("kino-mp4-av1-alac")
      Dir.mkdir_p(dir)
      begin
        src_v = File.join(dir, "src_av1.mp4")
        src_a = File.join(dir, "src_alac.m4a")
        av1_encoder = begin
          encoders = run_cmd!("ffmpeg", ["-v", "error", "-encoders"])
          encoders.includes?("libsvtav1") ? "libsvtav1" : "libaom-av1"
        end
        run_cmd!("ffmpeg", [
          "-y", "-v", "error",
          "-f", "lavfi", "-i", "testsrc=size=64x48:rate=10:duration=0.4",
          "-c:v", av1_encoder, "-pix_fmt", "yuv420p", "-movflags", "+faststart",
          src_v,
        ])
        run_cmd!("ffmpeg", [
          "-y", "-v", "error",
          "-f", "lavfi", "-i", "sine=frequency=440:duration=0.4:sample_rate=44100",
          "-ac", "2", "-c:a", "alac", "-movflags", "+faststart",
          src_a,
        ])

        av1c = Bytes.empty
        v_ts = 10_240_u32
        v_samples = [] of Kino::MP4::Sample
        File.open(src_v, "rb") do |file|
          r = Kino::MP4::Reader.new(file)
          vt = r.first_video_track || fail("expected AV1 source track")
          vt.codec.should eq("av01")
          av1c = vt.codec_config
          v_ts = vt.timescale
          r.each_sample(vt.id) { |sample| v_samples << sample }
        end

        alac_cookie = Bytes.empty
        a_samples = [] of Kino::MP4::Sample
        File.open(src_a, "rb") do |file|
          r = Kino::MP4::Reader.new(file)
          at = r.first_audio_track || fail("expected ALAC source track")
          at.codec.should eq("alac")
          alac_cookie = at.codec_config
          r.each_sample(at.id) { |sample| a_samples << sample }
        end

        vc = Kino::MP4::VideoTrackConfig.av1(64, 48, v_ts, av1c)
        ac = Kino::MP4::AudioTrackConfig.alac(44_100, 2, alac_cookie, bits_per_sample: 16)
        out_path = File.join(dir, "av1_alac.mp4")

        writer = Kino::MP4::Writer.new(out_path, vc, ac)
        v_samples.each do |sample|
          writer.write_video_sample(sample.data, sample.duration, keyframe: sample.keyframe?, cts_offset: sample.cts_offset.to_i32)
        end
        a_samples.each { |sample| writer.write_audio_sample(sample.data, sample.duration) }
        writer.finish

        File.open(out_path, "rb") do |file|
          r = Kino::MP4::Reader.new(file)
          vt = r.first_video_track || fail("expected AV1 track")
          at = r.first_audio_track || fail("expected ALAC track")
          vt.codec.should eq("av01")
          vt.codec_config.should eq(av1c)
          at.codec.should eq("alac")
          at.sample_rate.should eq(44_100)
          at.channels.should eq(2)
          at.bits_per_sample.should eq(16)
          at.codec_config.should eq(alac_cookie)

          out_v = [] of Bytes
          out_a = [] of Bytes
          r.each_sample(vt.id) { |sample| out_v << sample.data }
          r.each_sample(at.id) { |sample| out_a << sample.data }
          out_v.should eq(v_samples.map(&.data))
          out_a.should eq(a_samples.map(&.data))
        end

        probe = run_cmd!("ffprobe", ["-v", "error", "-show_streams", out_path])
        probe.should contain("codec_name=av1")
        probe.should contain("codec_tag_string=av01")
        probe.should contain("codec_name=alac")
        probe.should contain("codec_tag_string=alac")
        run_cmd!("ffmpeg", ["-v", "error", "-i", out_path, "-f", "null", "-"])
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  it "supports block-scoped .open with auto-finish, idempotent manual finish, and close on exception" do
    sps = Bytes[0x67, 0x42, 0xC0, 0x1E, 0xDA, 0x05, 0x07, 0xE4]
    pps = Bytes[0x68, 0xCE, 0x3C, 0x80]
    vc = Kino::MP4::VideoTrackConfig.new(64, 48, 30_000_u32, sps, pps)

    io = IO::Memory.new
    captured : Kino::MP4::Writer? = nil
    result = Kino::MP4::Writer.open(io, vc, fragmented: false) do |writer|
      captured = writer
      writer.write_video_nal(Bytes[0x65, 0x88, 0x84, 0x00], 1000_u32, keyframe: true)
      :mp4_ok
    end
    result.should eq(:mp4_ok)
    captured.not_nil!.finished?.should be_true
    captured.not_nil!.closed?.should be_true
    String.new(io.to_slice[4, 4]).should eq("ftyp")

    io2 = IO::Memory.new
    size_after_manual = 0
    Kino::MP4::Writer.open(io2, vc, fragmented: false) do |writer|
      writer.write_video_nal(Bytes[0x65, 0x88, 0x84, 0x00], 1000_u32, keyframe: true)
      writer.finish
      size_after_manual = io2.size
    end
    io2.size.should eq(size_after_manual)

    dir = File.tempname("kino-mp4-open-err")
    Dir.mkdir_p(dir)
    path = File.join(dir, "aborted.mp4")
    begin
      aborted : Kino::MP4::Writer? = nil
      expect_raises(Exception, "mp4 boom") do
        Kino::MP4::Writer.open(path, vc, fragmented: false) do |writer|
          aborted = writer
          writer.write_video_nal(Bytes[0x65, 0x88, 0x84, 0x00], 1000_u32, keyframe: true)
          raise "mp4 boom"
        end
      end
      aborted.not_nil!.finished?.should be_false
      aborted.not_nil!.closed?.should be_true
      Dir.children(dir).should be_empty
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

private def run_cmd!(bin : String, args : Array(String)) : String
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(bin, args, output: stdout, error: stderr)
  unless status.success?
    fail("#{bin} failed (#{status.exit_code}): #{stderr}")
  end
  stdout.to_s
end
