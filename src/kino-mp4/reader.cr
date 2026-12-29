require "./reader_types"
require "./box_parser"

module Kino::MP4
  # Pure-Crystal streaming ISO BMFF / MP4 / M4A / fMP4 demuxer operating on any
  # Crystal `IO`.
  #
  # - On **seekable `IO`s** (`File`, `IO::Memory`), demuxes any MP4 layout
  #   including standard (`moov`-at-end), `+faststart` (`moov`-before-`mdat`),
  #   and fragmented MP4 (`fMP4`), with full random-access `#seek`.
  # - On **non-seekable `IO`s** (pipes, sockets, HTTP streams), streams
  #   `+faststart` MP4s and fragmented `fMP4` streams with zero seeking via
  #   `#read_next_sample` (and `#read_sample` when reading forward).
  class Reader
    private MAX_METADATA_BOX_SIZE = 256_u64 * 1024_u64 * 1024_u64
    private SKIP_BUFFER_SIZE      = 8192

    getter major_brand : String? = nil
    getter minor_version : UInt32 = 0_u32
    getter compatible_brands : Array(String) = [] of String
    getter timescale : UInt32 = 0_u32
    getter duration : UInt64 = 0_u64
    getter tracks : Array(TrackInfo) = [] of TrackInfo
    getter udta : Bytes? = nil
    getter meta : Bytes? = nil
    getter? fragmented : Bool = false
    getter? seekable : Bool = false

    @io : IO
    @stream_pos : UInt64 = 0_u64
    @fragment_scan_pos : UInt64 = 0_u64
    @current_mdat_end : UInt64? = nil
    @can_have_fragments : Bool = false
    @eof_reached : Bool = false

    @tracks_by_id = {} of UInt32 => TrackInfo
    @track_samples = {} of UInt32 => Array(Internal::SampleMeta)
    @track_cursors = {} of UInt32 => Int32
    @track_next_dts = {} of UInt32 => Int64
    @track_next_index = {} of UInt32 => Int32
    @trex = {} of UInt32 => Internal::TrexDefaults
    @file_order_samples = [] of Internal::SampleMeta
    @global_cursor : Int32 = 0
    @skip_buf = Bytes.new(SKIP_BUFFER_SIZE)

    def initialize(@io : IO)
      @seekable = probe_seekable(@io)
      @stream_pos = initial_io_pos
      parse_header_boxes
    end

    def duration_seconds : Float64
      return 0.0 if @timescale == 0
      @duration.to_f64 / @timescale.to_f64
    end

    def audio_tracks : Array(TrackInfo)
      @tracks.select(&.audio?)
    end

    def first_audio_track : TrackInfo?
      @tracks.find(&.audio?)
    end

    def video_tracks : Array(TrackInfo)
      @tracks.select(&.video?)
    end

    def first_video_track : TrackInfo?
      @tracks.find(&.video?)
    end

    def subtitle_tracks : Array(TrackInfo)
      @tracks.select(&.subtitle?)
    end

    def first_subtitle_track : TrackInfo?
      @tracks.find(&.subtitle?)
    end

    def track(track_id : UInt32) : TrackInfo?
      @tracks_by_id[track_id]?
    end

    # Reads the next sample belonging to *track_id*, or `nil` at end of track.
    def read_sample(track_id : UInt32) : Sample?
      return unless @tracks_by_id.has_key?(track_id)

      loop do
        samples = @track_samples[track_id]
        cursor = @track_cursors[track_id]
        if cursor < samples.size
          meta = samples[cursor]
          @track_cursors[track_id] = cursor + 1
          return materialize_sample(meta)
        end
        break unless load_next_fragment
      end
      nil
    end

    # Reads the next sample across all tracks in ascending file-offset order,
    # or `nil` at EOF. Works on non-seekable `+faststart` and `fMP4` streams.
    def read_next_sample : Sample?
      loop do
        if @global_cursor < @file_order_samples.size
          meta = @file_order_samples[@global_cursor]
          @global_cursor += 1
          return materialize_sample(meta)
        end
        break unless load_next_fragment
      end
      nil
    end

    # Seeks *track_id* to the sync sample at or before *timestamp* (expressed
    # in the track's `timescale`). Returns `true` on success, or `false` if the
    # underlying `IO` is not seekable, the track does not exist, or it has no
    # samples.
    def seek(track_id : UInt32, timestamp : Int64) : Bool
      return false unless @seekable
      return false unless @tracks_by_id.has_key?(track_id)

      index_all_fragments if @can_have_fragments && !@eof_reached
      samples = @track_samples[track_id]
      return false if samples.empty?

      target_idx = find_seek_index(samples, timestamp)
      @track_cursors[track_id] = target_idx
      sync_global_cursor(samples[target_idx].offset)
      true
    end

    # Yields each remaining sample for *track_id*.
    def each_sample(track_id : UInt32, & : Sample ->) : Nil
      while sample = read_sample(track_id)
        yield sample
      end
    end

    # Yields each remaining sample across all tracks in file-offset order.
    def each_sample(& : Sample ->) : Nil
      while sample = read_next_sample
        yield sample
      end
    end

    private def probe_seekable(io : IO) : Bool
      if io.responds_to?(:seek) && io.responds_to?(:pos)
        io.seek(0, IO::Seek::Current)
        true
      else
        false
      end
    rescue IO::Error | NotImplementedError
      false
    end

    private def initial_io_pos : UInt64
      return 0_u64 unless @seekable
      io = @io
      if io.responds_to?(:pos)
        io.pos.to_u64
      else
        0_u64
      end
    rescue IO::Error
      0_u64
    end

    private def parse_header_boxes : Nil
      moov_found = false

      while header = read_box_header
        case header.type
        when "ftyp"
          payload = read_box_payload(header)
          @major_brand, @minor_version, @compatible_brands = Internal::BoxParser.parse_ftyp(payload)
        when "moov"
          payload = read_box_payload(header)
          apply_parsed_moov(Internal::BoxParser.parse_moov(payload))
          @fragment_scan_pos = @stream_pos
          moov_found = true
          break
        when "mdat"
          handle_pre_moov_mdat(header)
          break if header.size.nil?
        else
          break unless skip_top_level_box(header)
        end
      end

      raise Error.new("Missing moov box in MP4 stream") unless moov_found
    end

    private def handle_pre_moov_mdat(header : Internal::BoxHeader) : Nil
      unless @seekable
        raise Error.new("Cannot demux non-faststart MP4 (mdat precedes moov) on a non-seekable IO")
      end
      if end_offset = header.end_offset
        seek_to(end_offset)
      end
    end

    private def skip_top_level_box(header : Internal::BoxHeader) : Bool
      if payload_size = header.payload_size
        skip_bytes(payload_size)
        true
      else
        false
      end
    end

    private def apply_parsed_moov(moov : Internal::ParsedMoov) : Nil
      @timescale = moov.timescale
      @duration = moov.duration
      @tracks = moov.tracks
      @trex = moov.trex
      @udta = moov.udta
      @meta = moov.meta
      @fragmented = moov.has_mvex?

      @tracks.each do |info|
        @tracks_by_id[info.id] = info
        samples = moov.track_samples[info.id]? || [] of Internal::SampleMeta
        @track_samples[info.id] = samples
        @track_cursors[info.id] = 0
        @track_next_index[info.id] = samples.size
        @track_next_dts[info.id] = next_dts_after(samples)
        @file_order_samples.concat(samples)
      end

      @file_order_samples.sort_by! { |meta| {meta.offset, meta.track_id, meta.index} }
      @can_have_fragments = @fragmented || @file_order_samples.empty?
    end

    private def next_dts_after(samples : Array(Internal::SampleMeta)) : Int64
      return 0_i64 if samples.empty?
      last = samples.last
      last.dts + last.duration.to_i64
    end

    private def load_next_fragment : Bool
      return false if !@can_have_fragments || @eof_reached
      @seekable ? load_next_fragment_seekable : load_next_fragment_streaming
    end

    private def load_next_fragment_seekable : Bool
      seek_to(@fragment_scan_pos)

      while header = read_box_header
        if header.type == "moof"
          payload = read_box_payload(header)
          @fragment_scan_pos = @stream_pos
          frag_samples = parse_and_index_moof(payload, header.offset)
          return true unless frag_samples.empty?
        elsif end_offset = header.end_offset
          seek_to(end_offset)
          @fragment_scan_pos = end_offset
        else
          break
        end
      end

      @eof_reached = true
      false
    end

    private def load_next_fragment_streaming : Bool
      skip_remaining_mdat

      while header = read_box_header
        if header.type == "moof"
          payload = read_box_payload(header)
          frag_samples = parse_and_index_moof(payload, header.offset)
          next if frag_samples.empty?
          position_at_fragment_mdat
          return true
        elsif !skip_top_level_box(header)
          break
        end
      end

      @eof_reached = true
      false
    end

    private def skip_remaining_mdat : Nil
      if mdat_end = @current_mdat_end
        skip_bytes(mdat_end - @stream_pos) if @stream_pos < mdat_end
        @current_mdat_end = nil
      end
    end

    private def position_at_fragment_mdat : Nil
      while header = read_box_header
        if header.type == "mdat"
          @current_mdat_end = header.end_offset
          return
        end
        break unless skip_top_level_box(header)
      end
    end

    private def parse_and_index_moof(payload : Bytes, moof_offset : UInt64) : Array(Internal::SampleMeta)
      frag_samples = Internal::BoxParser.parse_moof(
        payload,
        moof_offset,
        @tracks_by_id,
        @trex,
        @track_next_dts,
        @track_next_index
      )
      return frag_samples if frag_samples.empty?

      @fragmented = true
      frag_samples.each do |meta|
        if list = @track_samples[meta.track_id]?
          list << meta
        end
      end

      sorted = frag_samples.sort_by { |meta| {meta.offset, meta.track_id, meta.index} }
      @file_order_samples.concat(sorted)
      sorted
    end

    private def index_all_fragments : Nil
      while load_next_fragment_seekable
      end
    end

    private def materialize_sample(meta : Internal::SampleMeta) : Sample
      if !@seekable && (mdat_end = @current_mdat_end) && meta.offset >= mdat_end
        skip_remaining_mdat
        position_at_fragment_mdat
      end

      advance_to(meta.offset)
      data = Bytes.new(meta.size.to_i32)
      unless data.empty?
        read_fully!(data)
        @stream_pos += meta.size.to_u64
      end

      Sample.new(
        track_id: meta.track_id,
        index: meta.index,
        data: data,
        dts: meta.dts,
        pts: meta.pts,
        cts_offset: meta.cts_offset,
        duration: meta.duration,
        keyframe: meta.keyframe,
        offset: meta.offset
      )
    end

    private def find_seek_index(samples : Array(Internal::SampleMeta), timestamp : Int64) : Int32
      return 0 if timestamp <= samples.first.dts

      low = 0
      high = samples.size - 1
      while low < high
        mid = low + ((high - low + 1) // 2)
        if samples[mid].dts <= timestamp
          low = mid
        else
          high = mid - 1
        end
      end

      key_idx = low
      while key_idx > 0 && !samples[key_idx].keyframe
        key_idx -= 1
      end
      key_idx
    end

    private def sync_global_cursor(target_offset : UInt64) : Nil
      idx = @file_order_samples.bsearch_index { |meta| meta.offset >= target_offset }
      @global_cursor = idx || @file_order_samples.size
    end

    private def read_box_header : Internal::BoxHeader?
      box_offset = @stream_pos
      header_buf = uninitialized StaticArray(UInt8, 8)
      bytes_read = read_up_to(header_buf.to_slice)
      return if bytes_read < 8

      @stream_pos += 8_u64
      raw_size = IO::ByteFormat::BigEndian.decode(UInt32, header_buf.to_slice[0, 4]).to_u64
      box_type = String.new(header_buf.to_slice[4, 4])
      header_size, total_size = resolve_top_box_size(raw_size, box_type)

      if box_type == "uuid"
        skip_uuid_extension(total_size, header_size)
        header_size += 16_u64
      end

      Internal::BoxHeader.new(box_type, box_offset, header_size, total_size)
    end

    private def resolve_top_box_size(raw_size : UInt64, box_type : String) : Tuple(UInt64, UInt64?)
      case raw_size
      when 0_u64
        {8_u64, nil}
      when 1_u64
        large_buf = uninitialized StaticArray(UInt8, 8)
        read_fully!(large_buf.to_slice)
        @stream_pos += 8_u64
        large_size = IO::ByteFormat::BigEndian.decode(UInt64, large_buf.to_slice)
        raise Error.new("Invalid 64-bit box size #{large_size} for '#{box_type}'") if large_size < 16_u64
        {16_u64, large_size}
      else
        raise Error.new("Invalid MP4 box size #{raw_size} for '#{box_type}'") if raw_size < 8_u64
        {8_u64, raw_size}
      end
    end

    private def skip_uuid_extension(total_size : UInt64?, header_size : UInt64) : Nil
      if total_size && total_size < header_size + 16_u64
        raise Error.new("Invalid uuid box size #{total_size}")
      end
      uuid_buf = uninitialized StaticArray(UInt8, 16)
      read_fully!(uuid_buf.to_slice)
      @stream_pos += 16_u64
    end

    private def read_box_payload(header : Internal::BoxHeader) : Bytes
      if payload_size = header.payload_size
        if payload_size > MAX_METADATA_BOX_SIZE
          raise Error.new("MP4 box '#{header.type}' exceeds maximum metadata size (#{payload_size} bytes)")
        end
        buf = Bytes.new(payload_size.to_i32)
        unless buf.empty?
          read_fully!(buf)
          @stream_pos += payload_size
        end
        buf
      else
        read_until_eof
      end
    end

    private def read_until_eof : Bytes
      mem = IO::Memory.new
      chunk = Bytes.new(SKIP_BUFFER_SIZE)
      loop do
        bytes_read = @io.read(chunk)
        break if bytes_read == 0
        mem.write(chunk[0, bytes_read])
        @stream_pos += bytes_read.to_u64
        if mem.size.to_u64 > MAX_METADATA_BOX_SIZE
          raise Error.new("MP4 unbounded box exceeds maximum metadata size")
        end
      end
      mem.to_slice
    end

    private def advance_to(target_offset : UInt64) : Nil
      if @seekable
        seek_to(target_offset) if @stream_pos != target_offset
      elsif target_offset < @stream_pos
        raise Error.new("Cannot seek backwards from #{@stream_pos} to #{target_offset} on a non-seekable IO")
      else
        skip_bytes(target_offset - @stream_pos)
      end
    end

    private def seek_to(offset : UInt64) : Nil
      io = @io
      if io.responds_to?(:seek)
        io.seek(offset.to_i64, IO::Seek::Set)
        @stream_pos = offset
      else
        raise Error.new("IO does not support seeking")
      end
    end

    private def skip_bytes(count : UInt64) : Nil
      return if count == 0
      if @seekable
        seek_to(@stream_pos + count)
        return
      end

      remaining = count
      while remaining > 0
        to_read = remaining < @skip_buf.size ? remaining.to_i32 : @skip_buf.size
        bytes_read = @io.read(@skip_buf[0, to_read])
        raise Error.new("Unexpected EOF while skipping MP4 stream data") if bytes_read == 0
        remaining -= bytes_read.to_u64
        @stream_pos += bytes_read.to_u64
      end
    end

    private def read_up_to(slice : Bytes) : Int32
      total = 0
      while total < slice.size
        bytes_read = @io.read(slice[total, slice.size - total])
        break if bytes_read == 0
        total += bytes_read
      end
      total
    end

    private def read_fully!(slice : Bytes) : Nil
      bytes_read = read_up_to(slice)
      if bytes_read < slice.size
        raise Error.new("Unexpected EOF reading MP4 data (expected #{slice.size} bytes, got #{bytes_read})")
      end
    end
  end
end
