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
end
