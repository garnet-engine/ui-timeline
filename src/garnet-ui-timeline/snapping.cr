require "./state"

module Garnet::UI::Timeline
  # What a time snapped to.
  enum SnapTarget
    None
    Frame
    Beat
    Item
    Marker
    Playhead
  end

  # A snapped time and what it snapped to.
  record SnapResult, time : Float64, target : SnapTarget do
    def snapped? : Bool
      !target.none?
    end
  end

  # Snapping options shared by the timeline and the curve editor.
  #
  # Edges (item starts and ends, markers, the playhead) attract a time within
  # `threshold` pixels. Otherwise the time is quantized to frames or beats
  # when those are on. In the curve editor, `value_step` quantizes values.
  class SnapSettings
    property? enabled : Bool
    property? frames : Bool
    property? beats : Bool
    property beat_subdivision : Int32
    property? items : Bool
    property? markers : Bool
    property? playhead : Bool
    property threshold : Float64
    property value_step : Float64

    def initialize(@enabled = true, @frames = true, @beats = false, @beat_subdivision = 1, @items = true,
                   @markers = true, @playhead = true, @threshold = 8.0, @value_step = 0.0)
    end

    # *time* snapped for *document* at *pixels_per_second*, ignoring the
    # items in *exclude* (the ones being dragged).
    def snap(time : Float64, document : Document, pixels_per_second : Float64, *,
             playhead : Float64? = nil, exclude : Enumerable(String) = [] of String) : SnapResult
      return SnapResult.new(time, :none) unless enabled?
      skip = exclude.to_set
      best = nil.as(SnapResult?)
      reach = threshold / {pixels_per_second, 1e-9}.max
      consider = ->(candidate : Float64, target : SnapTarget) do
        distance = (candidate - time).abs
        current = best
        if distance <= reach && (current.nil? || distance < (current.time - time).abs)
          best = SnapResult.new(candidate, target)
        end
        nil
      end
      document.each_snap_candidate(time - reach, time + reach) do |item|
        next if skip.includes?(item.id)
        if item.kind.marker? || item.kind.region?
          next unless markers?
          target = SnapTarget::Marker
        else
          next unless items?
          target = SnapTarget::Item
        end
        consider.call(item.time, target)
        consider.call(item.end_time, target) if item.length > 0
      end
      if playhead? && (current = playhead)
        consider.call(current, SnapTarget::Playhead)
      end
      if found = best
        return found
      end
      return SnapResult.new(document.ruler.snap_frame(time), :frame) if frames?
      return SnapResult.new(document.ruler.snap_beat(time, beat_subdivision), :beat) if beats?
      SnapResult.new(time, :none)
    end

    # *value* rounded to `value_step` when snapping is on and the step is set.
    def snap_value(value : Float64) : Float64
      return value unless enabled? && value_step > 0
      (value / value_step).round * value_step
    end
  end
end
