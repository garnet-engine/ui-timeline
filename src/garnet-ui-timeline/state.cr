require "./document"

module Garnet::UI::Timeline
  # The selected item ids. Selection isn't part of the document or its undo
  # history; `#revision` advances whenever it changes.
  class Selection
    getter revision : UInt64 = 0_u64
    @ids = Set(String).new

    # The selected ids, sorted.
    def ids : Array(String)
      @ids.to_a.sort!
    end

    def size : Int32
      @ids.size
    end

    def empty? : Bool
      @ids.empty?
    end

    def includes?(id : String) : Bool
      @ids.includes?(id)
    end

    # Replaces the selection.
    def set(ids : Enumerable(String)) : Nil
      update(ids.to_set)
    end

    # Adds *ids* to the selection.
    def add(ids : Enumerable(String)) : Nil
      update(@ids | ids.to_set)
    end

    # Adds *id* if it isn't selected and removes it if it is.
    def toggle(id : String) : Nil
      copy = @ids.dup
      copy.add?(id) || copy.delete(id)
      update(copy)
    end

    def clear : Nil
      update(Set(String).new)
    end

    # Drops ids that no longer exist in *document*.
    def prune(document : Document) : Nil
      update(@ids.select { |id| document.item?(id) }.to_set)
    end

    private def update(ids : Set(String)) : Nil
      return if ids == @ids
      @ids = ids
      @revision += 1
    end
  end

  # The current time. The host reads `#time` each frame (and can compare
  # `#revision`) to show that moment; the widgets set it when the user
  # scrubs. `#scrubbing?` is true while a scrub drag is in progress.
  class Playhead
    getter time : Float64 = 0.0
    getter revision : UInt64 = 0_u64
    getter? scrubbing : Bool = false

    def time=(value : Float64) : Float64
      value = 0.0 unless value.finite?
      value = {value, 0.0}.max
      unless value == @time
        @time = value
        @revision += 1
      end
      value
    end

    def scrubbing=(value : Bool) : Bool
      unless value == @scrubbing
        @scrubbing = value
        @revision += 1
      end
      value
    end
  end

  # Maps time to horizontal pixels: `x = (time - start) * pixels_per_second`.
  class TimeAxis
    MIN_SCALE =      1e-3
    MAX_SCALE = 100_000.0

    getter pixels_per_second : Float64
    getter start : Float64
    getter revision : UInt64 = 0_u64
    # The earliest time the view may start at (`nil` for no limit).
    getter min_start : Float64?

    def initialize(@pixels_per_second = 100.0, @start = 0.0, *, @min_start : Float64? = 0.0)
    end

    def x(time : Float64) : Float64
      (time - start) * pixels_per_second
    end

    def time(x : Float64) : Float64
      start + x / pixels_per_second
    end

    # Zooms by *factor* keeping the time under *anchor_x* in place.
    def zoom(factor : Float64, anchor_x : Float64 = 0.0) : Nil
      return unless factor.finite? && factor > 0
      anchor = time(anchor_x)
      scale = (pixels_per_second * factor).clamp(MIN_SCALE, MAX_SCALE)
      set(scale, anchor - anchor_x / scale)
    end

    # Scrolls by *dx* pixels; the view never starts before `min_start`.
    def scroll(dx : Float64) : Nil
      set(pixels_per_second, start + dx / pixels_per_second)
    end

    # Shows *from*..*to* across *width* pixels with *margin* pixels each side.
    def fit(from : Float64, to : Float64, width : Float64, margin : Float64 = 16.0) : Nil
      span = {to - from, 1e-6}.max
      usable = {width - 2 * margin, 1.0}.max
      scale = (usable / span).clamp(MIN_SCALE, MAX_SCALE)
      set(scale, from - margin / scale)
    end

    private def set(scale : Float64, origin : Float64) : Nil
      min_start.try { |limit| origin = {origin, limit}.max }
      return if scale == @pixels_per_second && origin == @start
      @pixels_per_second = scale
      @start = origin
      @revision += 1
    end
  end

  # Maps values to vertical pixels for the curve editor, with larger values
  # higher up: `y = (top - value) * pixels_per_unit`.
  class ValueAxis
    getter pixels_per_unit : Float64
    getter top : Float64
    getter revision : UInt64 = 0_u64

    def initialize(@pixels_per_unit = 40.0, @top = 1.0)
    end

    def y(value : Float64) : Float64
      (top - value) * pixels_per_unit
    end

    def value(y : Float64) : Float64
      top - y / pixels_per_unit
    end

    # Zooms by *factor* keeping the value under *anchor_y* in place.
    def zoom(factor : Float64, anchor_y : Float64 = 0.0) : Nil
      return unless factor.finite? && factor > 0
      anchor = value(anchor_y)
      scale = (pixels_per_unit * factor).clamp(1e-6, 1e9)
      set(scale, anchor + anchor_y / scale)
    end

    # Scrolls by *dy* pixels (positive moves the view down).
    def scroll(dy : Float64) : Nil
      set(pixels_per_unit, top - dy / pixels_per_unit)
    end

    # Shows *low*..*high* across *height* pixels with *margin* each side.
    def fit(low : Float64, high : Float64, height : Float64, margin : Float64 = 16.0) : Nil
      if high - low < 1e-9
        low -= 0.5
        high += 0.5
      end
      usable = {height - 2 * margin, 1.0}.max
      scale = usable / (high - low)
      set(scale, high + margin / scale)
    end

    private def set(scale : Float64, top : Float64) : Nil
      return if scale == @pixels_per_unit && top == @top
      @pixels_per_unit = scale
      @top = top
      @revision += 1
    end
  end
end
