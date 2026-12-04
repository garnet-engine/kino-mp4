# kino-mp4

Audio-only AAC M4A writing is available through `Kino::MP4.write_audio(io, packets, audio_config)`. Supply AAC access units and `AudioTrackConfig` from any encoder. Packet duration is 1024 samples for AAC-LC. The shard requires no codec or Kino umbrella dependencies.

Run `crystal spec` to run the shard specs.
