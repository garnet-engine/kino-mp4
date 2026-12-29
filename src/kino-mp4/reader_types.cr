module Kino::MP4
  # An entry from an ISO BMFF `edts`/`elst` edit list box.
  #
  # `segment_duration` is expressed in the movie timescale (`mvhd.timescale`),
  # while `media_time` is expressed in the track media timescale
  # (`mdhd.timescale`). A `media_time` of `-1` indicates an empty edit (dwell).
  # A positive `media_time` on an audio track typically represents the encoder
  # priming delay in samples.
  struct EditEntry
    getter segment_duration : UInt64
    getter media_time : Int64
    getter media_rate_integer : Int16
    getter media_rate_fraction : Int16

    def initialize(
      @segment_duration : UInt64,
      @media_time : Int64,
      @media_rate_integer : Int16 = 1_i16,
      @media_rate_fraction : Int16 = 0_i16,
    )
    end

    def empty? : Bool
      @media_time < 0
    end
  end

  # Metadata describing a single media track parsed from `moov`/`trak`.
  struct TrackInfo
    getter id : UInt32
    getter handler_type : String
    getter handler_name : String
    getter codec : String
    getter timescale : UInt32
    getter duration : UInt64
    getter language : String
    getter width : Int32
    getter height : Int32
    getter sample_rate : Int32
    getter channels : Int32
    getter bits_per_sample : Int32
    getter bitrate : UInt32
    getter object_type_indication : UInt8?
    getter codec_config : Bytes
    getter edits : Array(EditEntry)
    getter edit_media_time : Int64
    getter encoder_delay : Int64
    getter pcm_flags : UInt32
    getter sample_count : Int32

    def initialize(
      @id : UInt32,
      @handler_type : String,
      @handler_name : String = "",
      @codec : String = "",
      @timescale : UInt32 = 0_u32,
      @duration : UInt64 = 0_u64,
      @language : String = "und",
      @width : Int32 = 0,
      @height : Int32 = 0,
      @sample_rate : Int32 = 0,
      @channels : Int32 = 0,
      @bits_per_sample : Int32 = 0,
      @bitrate : UInt32 = 0_u32,
      @object_type_indication : UInt8? = nil,
      @codec_config : Bytes = Bytes.empty,
      @edits : Array(EditEntry) = [] of EditEntry,
      @edit_media_time : Int64 = 0_i64,
      @encoder_delay : Int64 = 0_i64,
      @pcm_flags : UInt32 = 0_u32,
      @sample_count : Int32 = 0,
    )
    end

    def audio? : Bool
      @handler_type == "soun"
    end

    def video? : Bool
      @handler_type == "vide"
    end

    def subtitle? : Bool
      @handler_type == "sbtl" || @handler_type == "text" || @handler_type == "subt"
    end

    def duration_seconds : Float64
      return 0.0 if @timescale == 0
      @duration.to_f64 / @timescale.to_f64
    end
  end

  # A single demuxed media sample (frame / access unit) with timing and payload.
  struct Sample
    getter track_id : UInt32
    getter index : Int32
    getter data : Bytes
    getter dts : Int64
    getter pts : Int64
    getter cts_offset : Int64
    getter duration : UInt32
    getter? keyframe : Bool
    getter offset : UInt64

    def initialize(
      @track_id : UInt32,
      @index : Int32,
      @data : Bytes,
      @dts : Int64,
      @pts : Int64,
      @cts_offset : Int64,
      @duration : UInt32,
      @keyframe : Bool,
      @offset : UInt64,
    )
    end
  end

  # :nodoc:
  module Internal
    record BoxHeader,
      type : String,
      offset : UInt64,
      header_size : UInt64,
      size : UInt64? do
      def payload_size : UInt64?
        @size.try { |total| total - @header_size }
      end

      def end_offset : UInt64?
        @size.try { |total| @offset + total }
      end
    end

    record SampleMeta,
      track_id : UInt32,
      index : Int32,
      offset : UInt64,
      size : UInt32,
      dts : Int64,
      cts_offset : Int64,
      duration : UInt32,
      keyframe : Bool do
      def pts : Int64
        @dts + @cts_offset
      end
    end

    record TrexDefaults,
      track_id : UInt32,
      default_sample_description_index : UInt32,
      default_sample_duration : UInt32,
      default_sample_size : UInt32,
      default_sample_flags : UInt32

    record SttsEntry, count : UInt32, delta : UInt32
    record CttsEntry, count : UInt32, offset : Int64
    record StscEntry, first_chunk : UInt32, samples_per_chunk : UInt32, sample_description_index : UInt32

    class ParsedSampleEntry
      property codec : String = ""
      property width : Int32 = 0
      property height : Int32 = 0
      property sample_rate : Int32 = 0
      property channels : Int32 = 0
      property bits_per_sample : Int32 = 0
      property bitrate : UInt32 = 0_u32
      property object_type_indication : UInt8? = nil
      property codec_config : Bytes = Bytes.empty
      property pre_skip : Int64 = 0_i64
      property pcm_flags : UInt32 = 0_u32
    end

    class SampleTableData
      property entry : ParsedSampleEntry = ParsedSampleEntry.new
      property stts : Array(SttsEntry) = [] of SttsEntry
      property ctts : Array(CttsEntry) = [] of CttsEntry
      property stsc : Array(StscEntry) = [] of StscEntry
      property sample_sizes : Array(UInt32) = [] of UInt32
      property chunk_offsets : Array(UInt64) = [] of UInt64
      property sync_samples : Set(Int32)? = nil
    end

    class ParsedTrack
      property id : UInt32 = 0_u32
      property tkhd_width : Int32 = 0
      property tkhd_height : Int32 = 0
      property timescale : UInt32 = 0_u32
      property duration : UInt64 = 0_u64
      property language : String = "und"
      property handler_type : String = ""
      property handler_name : String = ""
      property edits : Array(EditEntry) = [] of EditEntry
      property stbl : SampleTableData = SampleTableData.new
    end

    class ParsedMoov
      property timescale : UInt32 = 0_u32
      property duration : UInt64 = 0_u64
      property tracks : Array(TrackInfo) = [] of TrackInfo
      property track_samples : Hash(UInt32, Array(SampleMeta)) = {} of UInt32 => Array(SampleMeta)
      property trex : Hash(UInt32, TrexDefaults) = {} of UInt32 => TrexDefaults
      property? has_mvex : Bool = false
      property udta : Bytes? = nil
      property meta : Bytes? = nil
    end

    class TfhdData
      property track_id : UInt32 = 0_u32
      property base_data_offset : UInt64? = nil
      property default_sample_duration : UInt32? = nil
      property default_sample_size : UInt32? = nil
      property default_sample_flags : UInt32? = nil
      property? duration_is_empty : Bool = false
      property? default_base_is_moof : Bool = false
    end
  end
end
