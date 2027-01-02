require "spec"
require "../src/kino-mp4"

describe Kino::MP4 do
  it "writes an audio-only M4A from externally supplied AAC packets" do
    packets = [Bytes[1, 2, 3], Bytes[4, 5]]
    config = Kino::MP4::AudioTrackConfig.new(44100, 2, Bytes[0x12, 0x10])
    io = IO::Memory.new
    Kino::MP4.write_audio(io, packets, config)
    io.rewind
    reader = Kino::MP4::Reader.new(io)
    track = reader.first_audio_track || raise "missing audio track"
    track.sample_rate.should eq(44100)
    track.channels.should eq(2)
    actual = [] of Bytes
    reader.each_sample(track.id) { |sample| actual << sample.data }
    actual.should eq(packets)
  end

  if !Process.find_executable("ffmpeg").nil? && !Process.find_executable("ffprobe").nil?
    it "writes MP3, AC-3, E-AC-3, and TrueHD audio-only MP4 files verified by Reader, ffprobe, and ffmpeg" do
      dir = File.tempname("kino-mp4-write-audio")
      Dir.mkdir_p(dir)
      begin
        cases = [
          {"mp3", "mp4a", "mp3", 48_000, 2, ["-ac", "2", "-c:a", "libmp3lame", "-b:a", "128k"]},
          {"ac3", "ac-3", "ac3", 48_000, 2, ["-ac", "2", "-c:a", "ac3", "-b:a", "192k"]},
          {"eac3", "ec-3", "eac3", 48_000, 2, ["-ac", "2", "-c:a", "eac3", "-b:a", "192k"]},
          {"truehd", "mlpa", "truehd", 48_000, 2, ["-ac", "2", "-c:a", "truehd", "-strict", "-2"]},
        ]

        cases.each do |name, fourcc, ff_codec, sr, ch, enc_args|
          src = File.join(dir, "src_#{name}.mp4")
          stderr = IO::Memory.new
          status = Process.run("ffmpeg", [
            "-y", "-v", "error",
            "-f", "lavfi", "-i", "sine=frequency=440:duration=0.3:sample_rate=#{sr}",
          ] + enc_args + ["-movflags", "+faststart", src], error: stderr)
          status.success?.should be_true, "ffmpeg failed for #{name}: #{stderr}"

          frames = [] of Bytes
          File.open(src, "rb") do |file|
            r = Kino::MP4::Reader.new(file)
            at = r.first_audio_track || fail("expected #{name} source track")
            r.each_sample(at.id) { |sample| frames << sample.data }
          end

          cfg = case name
                when "mp3"    then Kino::MP4::AudioTrackConfig.mp3(sr, ch, bitrate: 128_000_u32)
                when "ac3"    then Kino::MP4::AudioTrackConfig.ac3(sr, ch)
                when "eac3"   then Kino::MP4::AudioTrackConfig.eac3(sr, ch)
                when "truehd" then Kino::MP4::AudioTrackConfig.truehd(sr, ch)
                else               raise "unexpected"
                end

          out_path = File.join(dir, "out_#{name}.mp4")
          File.open(out_path, "wb") { |io| Kino::MP4.write_audio(io, frames, cfg) }

          File.open(out_path, "rb") do |file|
            r = Kino::MP4::Reader.new(file)
            at = r.first_audio_track || fail("expected #{name} output track")
            at.codec.should eq(fourcc)
            at.sample_rate.should eq(sr)
            at.channels.should eq(ch)
            out_frames = [] of Bytes
            r.each_sample(at.id) { |sample| out_frames << sample.data }
            out_frames.should eq(frames)
          end

          probe_out = IO::Memory.new
          probe_err = IO::Memory.new
          probe_status = Process.run("ffprobe", ["-v", "error", "-show_streams", out_path], output: probe_out, error: probe_err)
          probe_status.success?.should be_true, "ffprobe failed for #{name}: #{probe_err}"
          probe_out.to_s.should contain("codec_name=#{ff_codec}")
          probe_out.to_s.should contain("codec_tag_string=#{fourcc}")

          dec_err = IO::Memory.new
          dec_status = Process.run("ffmpeg", ["-v", "error", "-i", out_path, "-f", "null", "-"], error: dec_err)
          dec_status.success?.should be_true, "ffmpeg decode failed for #{name}: #{dec_err}"
          dec_err.to_s.should be_empty
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end
end
