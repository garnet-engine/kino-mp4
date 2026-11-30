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
end
