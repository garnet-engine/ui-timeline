require "json"

module Garnet::UI::Timeline
  # A problem with a timeline document or operation. `code` is stable for
  # tools (`invalid_value`, `unknown_track`, `unknown_item`, `duplicate_id`,
  # `invalid_operation`, `revision_conflict`, …) and `path` points at the
  # offending value, such as `items/k3/time`.
  class Error < Exception
    getter code : String
    getter path : String?

    def initialize(@code : String, message : String, @path : String? = nil)
      super(message)
    end
  end

  # How the ruler labels time.
  enum TimeDisplay
    Seconds
    Frames
    # Bars and beats at the ruler's tempo, as `bar.beat` (both from 1).
    Bars
  end

  # One ruler graduation. Major ticks carry a label.
  record Tick, time : Float64, major : Bool, label : String?

  # The time base of a timeline: frame rate, tempo and meter, how time is
  # shown, and the document's duration. All times are seconds.
  struct Ruler
    getter frame_rate : Float64
    getter tempo : Float64
    getter beats_per_bar : Int32
    getter display : TimeDisplay
    getter duration : Float64

    def initialize(@frame_rate = 30.0, @tempo = 120.0, @beats_per_bar = 4, @display = TimeDisplay::Seconds, @duration = 10.0)
      raise Error.new("invalid_value", "Frame rate must be positive", "ruler/frame_rate") unless @frame_rate.finite? && @frame_rate > 0
      raise Error.new("invalid_value", "Tempo must be positive", "ruler/tempo") unless @tempo.finite? && @tempo > 0
      raise Error.new("invalid_value", "Beats per bar must be at least 1", "ruler/beats_per_bar") unless @beats_per_bar >= 1
      raise Error.new("invalid_value", "Duration must be positive", "ruler/duration") unless @duration.finite? && @duration > 0
    end

    # Seconds per frame.
    def frame_length : Float64
      1.0 / frame_rate
    end

    # Seconds per beat.
    def beat_length : Float64
      60.0 / tempo
    end

    # Seconds per bar.
    def bar_length : Float64
      beat_length * beats_per_bar
    end

    # The nearest frame number to *time*.
    def frame(time : Float64) : Int64
      (time * frame_rate).round.to_i64
    end

    # The time of frame *number*.
    def frame_time(number : Int) : Float64
      number / frame_rate
    end

    # *time* rounded to the nearest frame.
    def snap_frame(time : Float64) : Float64
      frame_time(frame(time))
    end

    # *time* rounded to the nearest beat, or to a fraction of one when
    # *subdivision* is above 1 (4 snaps to sixteenths in 4/4).
    def snap_beat(time : Float64, subdivision : Int32 = 1) : Float64
      step = beat_length / {subdivision, 1}.max
      (time / step).round * step
    end

    # *time* formatted for the current `display`.
    def label(time : Float64) : String
      case display
      in .seconds?
        whole = time.abs < 1e-9 ? 0.0 : time
        "#{whole.round(3)}s"
      in .frames?
        frame(time).to_s
      in .bars?
        beats = (time / beat_length + 1e-9).floor.to_i64
        bar, beat = beats.divmod(beats_per_bar.to_i64)
        "#{bar + 1}.#{beat + 1}"
      end
    end

    # Graduations between *from* and *to* at *pixels_per_second*. Minor ticks
    # are at least *minor_spacing* pixels apart and labelled major ticks at
    # least *major_spacing*; steps follow the display (seconds, whole frames,
    # or beats and bars).
    def ticks(from : Float64, to : Float64, pixels_per_second : Float64, *,
              minor_spacing : Float64 = 8.0, major_spacing : Float64 = 64.0) : Array(Tick)
      result = [] of Tick
      return result unless to > from && pixels_per_second > 0
      steps = candidate_steps
      major = steps.find { |step| step * pixels_per_second >= major_spacing } || steps.last
      minor = steps.find do |step|
        step <= major && step * pixels_per_second >= minor_spacing && multiple?(major, step)
      end || major
      first = (from / minor).ceil.to_i64
      last = (to / minor).floor.to_i64
      return result if last - first > 20_000
      (first..last).each do |index|
        time = index * minor
        next if time < 0
        is_major = multiple?(time, major)
        result << Tick.new(time, is_major, is_major ? label(time) : nil)
      end
      result
    end

    def to_json_any : JSON::Any
      JSON::Any.new({
        "frame_rate"    => JSON::Any.new(frame_rate),
        "tempo"         => JSON::Any.new(tempo),
        "beats_per_bar" => JSON::Any.new(beats_per_bar.to_i64),
        "display"       => JSON::Any.new(display.to_s.underscore),
        "duration"      => JSON::Any.new(duration),
      })
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h? || raise Error.new("invalid_value", "Ruler must be an object", "ruler")
      display = obj["display"]?.try do |raw|
        text = raw.as_s? || raise Error.new("invalid_value", "Display must be a string", "ruler/display")
        TimeDisplay.parse?(text) || raise Error.new("invalid_value", "Unknown display #{text.inspect}", "ruler/display")
      end
      beats = obj["beats_per_bar"]?.try { |raw| raw.as_i? || raise Error.new("invalid_value", "Beats per bar must be an integer", "ruler/beats_per_bar") }
      new(Fields.number(obj, "frame_rate", "ruler", 30.0), Fields.number(obj, "tempo", "ruler", 120.0),
        beats || 4, display || TimeDisplay::Seconds, Fields.number(obj, "duration", "ruler", 10.0))
    end

    private def candidate_steps : Array(Float64)
      case display
      in .seconds?
        [0.001, 0.002, 0.005, 0.01, 0.02, 0.05, 0.1, 0.2, 0.5, 1.0, 2.0, 5.0, 10.0, 15.0, 30.0, 60.0, 120.0, 300.0, 600.0, 1800.0, 3600.0]
      in .frames?
        [1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000, 10_000, 20_000, 50_000].map { |count| count * frame_length }
      in .bars?
        beats = [0.0625, 0.125, 0.25, 0.5, 1.0].map { |fraction| fraction * beat_length }
        beats + [1, 2, 4, 8, 16, 32, 64, 128, 256, 512].map { |count| count * bar_length }
      end
    end

    private def multiple?(value : Float64, step : Float64) : Bool
      ratio = value / step
      (ratio - ratio.round).abs < 1e-6
    end
  end

  # :nodoc:
  module Fields
    def self.number(obj : Hash(String, JSON::Any), name : String, path : String, default : Float64? = nil) : Float64
      if raw = obj[name]?
        value = raw.as_f? || raw.as_i64?.try(&.to_f64) || raise Error.new("invalid_value", "#{name} must be a number", "#{path}/#{name}")
        raise Error.new("invalid_value", "#{name} must be finite", "#{path}/#{name}") unless value.finite?
        value
      else
        default || raise Error.new("invalid_value", "Missing #{name}", "#{path}/#{name}")
      end
    end

    def self.string(obj : Hash(String, JSON::Any), name : String, path : String, default : String? = nil) : String
      if raw = obj[name]?
        raw.as_s? || raise Error.new("invalid_value", "#{name} must be a string", "#{path}/#{name}")
      else
        default || raise Error.new("invalid_value", "Missing #{name}", "#{path}/#{name}")
      end
    end

    def self.optional_string(obj : Hash(String, JSON::Any), name : String, path : String) : String?
      raw = obj[name]?
      return if raw.nil? || raw.raw.nil?
      raw.as_s? || raise Error.new("invalid_value", "#{name} must be a string or null", "#{path}/#{name}")
    end

    def self.bool(obj : Hash(String, JSON::Any), name : String, path : String, default : Bool = false) : Bool
      raw = obj[name]?
      return default unless raw
      value = raw.as_bool?
      raise Error.new("invalid_value", "#{name} must be a boolean", "#{path}/#{name}") if value.nil?
      value
    end

    def self.enum(type : T.class, obj : Hash(String, JSON::Any), name : String, path : String, default : T) : T forall T
      raw = obj[name]?
      return default unless raw
      text = raw.as_s? || raise Error.new("invalid_value", "#{name} must be a string", "#{path}/#{name}")
      type.parse?(text) || raise Error.new("invalid_value", "Unknown #{name} #{text.inspect}", "#{path}/#{name}")
    end
  end
end
