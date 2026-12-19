module Garnet::UI::Timeline
  # A curve editor over the curve tracks of a `Document`: it plots each
  # track's keys as an `Animation::Curve`, with per-key interpolation and
  # tangent handles. It shares the document, `Selection` and `Playhead`
  # with a `TimelineView`, so switching between them keeps the selection.
  #
  # Drag keys to move them in time and value (snapped by `snap`, including
  # `SnapSettings#value_step`), drag the handles of selected Bezier keys to
  # set tangents, and drag empty space to box select. Toolbar buttons set
  # interpolation and tangent modes on the selection and frame the view.
  # Shift- or ⌘/Ctrl-click toggles a key and adds a box selection;
  # ⌘/Ctrl-wheel zooms both axes. Modifiers come with the pointer events.
  #
  # Keyboard (when the plot has focus, as a `UI::KeyInputHandler`; other keys
  # reach the application): ←/→ nudge keys by a frame (Shift: 10), ↑/↓ nudge
  # values by `value_step` (or 8 pixels' worth); Tab selects the next key;
  # Home frames everything and End the selection; Delete and Backspace
  # remove; ⌘/Ctrl-A selects all, -Z undoes and -Shift-Z or -Y redoes;
  # Escape clears the selection.
  #
  # Test ids: `curve-editor`, `curve-editor-plot`, `curve-editor-frame-all`,
  # `curve-editor-frame-selection`, `curve-editor-interpolation-<mode>`
  # (constant, linear, bezier) and `curve-editor-tangent-<mode>` (auto,
  # flat, linear, aligned, free).
  class CurveEditor
    include KeyInputHandler
    include HostEdits
    alias L = Garnet::Layout

    private enum DragKind
      Keys
      InHandle
      OutHandle
      Box
    end

    private class Drag
      getter kind : DragKind
      getter anchor : String?
      getter origin : Tuple(Float64, Float64)
      property current : Tuple(Float64, Float64)
      property? moved = false
      property ops = [] of Operation
      property changed = {} of String => Item

      def initialize(@kind, @anchor, @origin)
        @current = @origin
      end
    end

    # Half the size, in pixels, of the area that grabs a key or handle.
    GRAB = 6.0

    getter entity : Entity
    getter document : Document
    getter selection : Selection
    getter playhead : Playhead
    getter time_axis : TimeAxis
    getter value_axis : ValueAxis
    getter snap : SnapSettings
    getter palette : Palette

    getter? normalized = false
    @ranges = {} of String => Tuple(Float64, Float64)
    @ghosts = {} of String => Animation::Curve

    # Freeze scales during a drag so the edited key stays under the pointer.
    def normalized=(enabled : Bool)
      @normalized = enabled
      @ranges.clear
      @plot_cache_key = nil
      frame_all
    end

    def ghost? : Bool
      !@ghosts.empty?
    end

    def capture_ghost(source : Document = document) : Nil
      @ghosts.clear
      tracks.each do |id|
        next unless source.track?(id).try(&.curve)
        @ghosts[id] = Animation::Curve.new(source.curve(id).keys.dup)
      end
      @plot_cache_key = nil
    end

    def clear_ghost : Nil
      @ghosts.clear
      @plot_cache_key = nil
    end

    private def scale_for(id : String?) : Tuple(Float64, Float64)
      return {0.0, 1.0} unless @normalized && id
      @ranges[id] ||= begin
        low, high = document.curve(id).value_range || {0.0, 1.0}
        high - low < 1e-9 ? {low - 0.5, 1.0} : {low, high - low}
      end
    end

    private def axis_for(id : String?) : ValueAxis
      return value_axis unless @normalized
      offset, scale = scale_for(id)
      ValueAxis.new(value_axis.pixels_per_unit / scale, value_axis.top * scale + offset)
    end

    @plot : Entity
    @drag : Drag? = nil
    @width = 600.0
    @height = 300.0
    @pointer = {0.0, 0.0}
    # Modifiers of the latest plot pointer event.
    @modifiers = Garnet::Input::Modifiers::None
    @tracks : Array(String)? = nil
    @labels : Chrome::TextCache
    @drag_revision = 0_u64
    @plot_cache : Graphics::Drawing? = nil
    @plot_cache_key : UInt64? = nil

    def initialize(@document : Document, family : Text::FontFamily, *,
                   @selection : Selection = Selection.new, @playhead : Playhead = Playhead.new,
                   @time_axis : TimeAxis = TimeAxis.new(min_start: nil), @value_axis : ValueAxis = ValueAxis.new,
                   @snap : SnapSettings = SnapSettings.new, @palette : Palette = Palette.dark,
                   show_toolbar : Bool = true)
      @labels = Chrome::TextCache.new(family, 10_f32, @palette.dim_text)
      @entity = Widgets.panel(Style.new(layout: L::Style.new(direction: :column, grow: 1, min_width: 0, min_height: 0),
        background: @palette.background, clip: true))
      @entity << Semantics.new(:navigation, "Curve editor", test_id: "curve-editor")
      if show_toolbar
        toolbar = Chrome.toolbar(@palette)
        toolbar << Chrome.button("Fit All", family, @palette, "curve-editor-frame-all", width: 46) { frame_all }
        toolbar << Chrome.button("Fit Sel", family, @palette, "curve-editor-frame-selection", width: 46) { frame_selection }
        toolbar << toolbar_caption("Interp:", family)
        Animation::CurveInterpolation.each do |mode|
          name = mode.to_s.underscore
          caption = mode.constant? ? "Step" : name.capitalize
          toolbar << Chrome.button(caption, family, @palette, "curve-editor-interpolation-#{name}", width: 48) do
            apply_interpolation(mode)
          end
        end
        toolbar << toolbar_caption("Handle:", family)
        Animation::TangentMode.each do |mode|
          name = mode.to_s.underscore
          caption = mode.linear? ? "Straight" : name.capitalize
          toolbar << Chrome.button(caption, family, @palette, "curve-editor-tangent-#{name}", width: 52) do
            apply_tangent_mode(mode)
          end
        end
        @entity << toolbar
      end
      @plot = Widgets.panel(Style.new(layout: L::Style.new(grow: 1, min_height: 0, basis: 0), clip: true))
      @plot << Interactive.new
      @plot << KeyInputHost.new(self)
      @plot << CursorHint.new(:crosshair)
      @plot << Semantics.new(:image, "Curves", test_id: "curve-editor-plot")
      @plot << WheelHandler.event { |wheel| wheel(wheel) }
      @plot << ContentPaint.new { |canvas, width, height| paint(canvas, width, height) }
      @entity << @plot
      wire
    end

    # The curve tracks shown: those set with `#tracks=`, or every curve
    # track in the document.
    def tracks : Array(String)
      @tracks || document.tracks.select(&.curve).map(&.id)
    end

    def tracks=(ids : Array(String)?) : Array(String)?
      @tracks = ids
    end

    # Frames every key (and the curves between them) of the shown tracks.
    def frame_all : Nil
      frame(shown_keys)
    end

    # Frames the selected keys, or everything when nothing is selected.
    def frame_selection : Nil
      keys = shown_keys.select { |item| selection.includes?(item.id) }
      frame(keys.empty? ? shown_keys : keys)
    end

    # Sets curve interpolation mode on the selected keys.
    def apply_interpolation(mode : Animation::CurveInterpolation) : Bool
      apply(Edits.interpolation(document, selection.ids, mode))
    end

    # Sets tangent handle mode on the selected keys.
    def apply_tangent_mode(mode : Animation::TangentMode) : Bool
      apply(Edits.tangent_mode(document, selection.ids, mode))
    end

    # The plot-local position of key *id*, or `nil` if it isn't shown.
    def key_position(id : String) : Tuple(Float64, Float64)?
      item = document.item?(id) || return
      return unless item.kind.key? && tracks.includes?(item.track)
      item = display(item)
      {time_axis.x(item.time), axis_for(item.track).y(item.value)}
    end

    # The plot-local position of key *id*'s `:in` or `:out` handle, if it has one.
    def handle_position(id : String, side : Symbol) : Tuple(Float64, Float64)?
      item = document.item?(id) || return
      track = item.track || return
      curve = preview_curve(track)
      index = curve.keys.index { |key| key.time == display(item).time } || return
      point = side == :in ? curve.in_handle(index) : curve.out_handle(index)
      point.try { |(time, value)| {time_axis.x(time), axis_for(track).y(value)} }
    end

    def value_text : String?
      "#{shown_keys.count { |item| selection.includes?(item.id) }} keys selected"
    end

    def handle_escape : Bool
      return false if selection.empty?
      selection.clear
      true
    end

    def handle_tab(reverse : Bool) : Bool
      keys = shown_keys.sort_by { |item| {item.time, item.id} }
      return false if keys.empty?
      current = keys.each_index.select { |position| selection.includes?(keys[position].id) }.to_a
      index = if current.empty?
                reverse ? keys.size - 1 : 0
              else
                (reverse ? current.min - 1 : current.max + 1) % keys.size
              end
      selection.set([keys[index].id])
      playhead.time = keys[index].time
      true
    end

    def handle_key(stroke : KeyStroke) : Bool
      return false if stroke.release?
      stroke.primary? ? command_key(stroke) : plain_key(stroke)
    end

    # ⌘/Ctrl shortcuts.
    private def command_key(stroke : KeyStroke) : Bool
      case stroke.key
      when .a? then selection.set(shown_keys.reject { |item| document.locked?(item.track) }.map(&.id))
      when .z? then stroke.shift? ? send_redo : send_undo
      when .y? then send_redo
      else          return false
      end
      true
    end

    private def plain_key(stroke : KeyStroke) : Bool
      ids = selected_keys.map(&.id)
      case stroke.key
      when .left?, .right?
        step = document.ruler.frame_length * (stroke.shift? ? 10 : 1)
        apply(Edits.move(document, ids, stroke.key.left? ? -step : step))
      when .up?, .down?          then nudge_values(stroke.key.up?, stroke.shift?)
      when .home?                then frame_all
      when .end?                 then frame_selection
      when .backspace?, .delete? then apply(Edits.remove(document, ids))
      when .tab?                 then return handle_tab(stroke.shift?)
      when .escape?              then return handle_escape
      else                            return false
      end
      true
    end

    private def nudge_values(up : Bool, large : Bool) : Nil
      step = snap.value_step > 0 ? snap.value_step : 8.0 / value_axis.pixels_per_unit
      step *= 10 if large
      apply(selected_keys.map do |item|
        Operation::SetItem.new(item.id, {"value" => JSON::Any.new(item.value + (up ? step : -step))}).as(Operation)
      end)
    end

    private def apply(ops : Array(Operation)) : Bool
      send_edit(ops)
    end

    private def shown_keys : Array(Item)
      tracks.flat_map { |id| document.items_on(id).select(&.kind.key?) }
    end

    private def selected_keys : Array(Item)
      shown_keys.select { |item| selection.includes?(item.id) && !document.locked?(item.track) }
    end

    private def display(item : Item) : Item
      @drag.try(&.changed[item.id]?) || item
    end

    # The track's curve as the current drag would leave it.
    private def preview_curve(track : String) : Animation::Curve
      drag = @drag
      return document.curve(track) if drag.nil? || drag.changed.empty?
      Animation::Curve.new(document.items_on(track).select(&.kind.key?).map { |item| display(item).curve_key })
    rescue ArgumentError
      document.curve(track)
    end

    private def frame(keys : Array(Item)) : Nil
      return if keys.empty?
      start, finish = keys.min_of(&.time), keys.max_of(&.time)
      @ranges.clear if @normalized
      low, high = @normalized ? {0.0, 1.0} : {keys.min_of(&.value), keys.max_of(&.value)}
      keys.map(&.track).uniq!.each do |track|
        next unless track
        if range = document.curve(track).value_range(start, finish)
          offset, scale = scale_for(track)
          low, high = {low, (range[0] - offset) / scale}.min, {high, (range[1] - offset) / scale}.max
        end
      end
      if finish - start < 1e-9
        start -= 0.5
        finish += 0.5
      end
      time_axis.fit(start, finish, @width, 24.0)
      value_axis.fit(low, high, @height, 24.0)
    end

    private def wheel(wheel : Wheel) : Tuple(Float32, Float32)
      dx, dy = wheel.delta_x, wheel.delta_y
      if wheel.primary?
        factor = ::Math.exp(-dy * 0.01)
        time_axis.zoom(factor, @pointer[0])
        value_axis.zoom(factor, @pointer[1])
      else
        time_axis.scroll(dx.to_f64)
        value_axis.scroll(dy.to_f64)
      end
      {dx, dy}
    end

    private def wire : Nil
      state = @plot[Interactive].state
      state.on(:context_menu) do |event|
        context_actions(event) { |x, y| hit(x, y)[1] }
      end
      state.on(:pointer_down) do |event|
        @modifiers = event.modifiers
        point = event.local_position || next
        x, y = point[0].to_f64, point[1].to_f64
        @pointer = {x, y}
        kind, id = hit(x, y)
        if id && kind.keys?
          if extend_selection?
            selection.toggle(id)
          elsif !selection.includes?(id)
            selection.set([id])
          end
          @drag = Drag.new(kind, id, {x, y}) if selection.includes?(id)
        elsif id
          @drag = Drag.new(kind, id, {x, y})
        else
          @drag = Drag.new(DragKind::Box, nil, {x, y})
        end
      end
      state.on(:pointer_move) do |event|
        @modifiers = event.modifiers
        point = event.local_position || next
        x, y = point[0].to_f64, point[1].to_f64
        @pointer = {x, y}
        drag = @drag || next
        drag.current = {x, y}
        drag.moved = true if (x - drag.origin[0]).abs >= 3 || (y - drag.origin[1]).abs >= 3
        next unless drag.moved?
        case drag.kind
        when .keys?                    then update_keys(drag)
        when .in_handle?, .out_handle? then update_handle(drag)
        end
      end
      state.on(:pointer_up) do |event|
        @modifiers = event.modifiers
        event.defer { finish; nil }
      end
      state.on(:pointer_cancel) { |_event| @drag = nil }
      state.on(:blur) { |_event| @drag = nil }
    end

    # Handles of selected keys win over keys, which win over empty space.
    private def hit(x : Float64, y : Float64) : Tuple(DragKind, String?)
      selected_keys.each do |item|
        next unless item.interpolation.bezier? || previous_bezier?(item)
        {DragKind::InHandle, DragKind::OutHandle}.each do |kind|
          if (point = handle_position(item.id, kind.in_handle? ? :in : :out)) && near?(point, x, y)
            return {kind, item.id}
          end
        end
      end
      shown_keys.reverse_each do |item|
        next if document.locked?(item.track)
        if (point = key_position(item.id)) && near?(point, x, y)
          return {DragKind::Keys, item.id}
        end
      end
      {DragKind::Box, nil}
    end

    private def previous_bezier?(item : Item) : Bool
      track = item.track || return false
      keys = document.items_on(track).select(&.kind.key?)
      index = keys.index { |key| key.id == item.id } || return false
      index > 0 && keys[index - 1].interpolation.bezier?
    end

    private def near?(point : Tuple(Float64, Float64), x : Float64, y : Float64) : Bool
      (point[0] - x).abs <= GRAB && (point[1] - y).abs <= GRAB
    end

    private def update_keys(drag : Drag) : Nil
      anchor = drag.anchor.try { |id| document.item?(id) } || return
      keys = selected_keys
      raw_time = (drag.current[0] - drag.origin[0]) / time_axis.pixels_per_second
      raw_value = (drag.origin[1] - drag.current[1]) / value_axis.pixels_per_unit
      time = snap.snap(anchor.time + raw_time, document, time_axis.pixels_per_second,
        playhead: playhead.time, exclude: keys.map(&.id)).time
      delta_time = {time - anchor.time, -keys.min_of(&.time)}.max
      scale = scale_for(anchor.track)[1]
      delta_value = (snap.snap_value(anchor.value + raw_value * scale) - anchor.value) / scale
      ops = keys.map do |item|
        Operation::SetItem.new(item.id, {
          "time"  => JSON::Any.new(item.time + delta_time),
          "value" => JSON::Any.new(item.value + delta_value * scale_for(item.track)[1]),
        }).as(Operation)
      end
      drag.ops = ops
      drag.changed = Chrome.preview(document, ops)[0]
      @drag_revision &+= 1
    end

    private def update_handle(drag : Drag) : Nil
      anchor = drag.anchor.try { |id| document.item?(id) } || return
      dt = time_axis.time(drag.current[0]) - anchor.time
      dv = axis_for(anchor.track).value(drag.current[1]) - anchor.value
      ops = Edits.tangent(document, anchor.id, drag.kind.in_handle? ? :in : :out, dt, dv)
      drag.ops = ops
      drag.changed = Chrome.preview(document, ops)[0]
      @drag_revision &+= 1
    end

    private def finish : Nil
      drag = @drag || return
      @drag = nil
      @drag_revision &+= 1
      case drag.kind
      when .box?
        if drag.moved?
          select_box(drag.origin, drag.current)
        elsif !extend_selection?
          selection.clear
        end
      else
        if drag.moved?
          apply(drag.ops)
        elsif drag.kind.keys? && (anchor = drag.anchor) && !extend_selection?
          selection.set([anchor])
        end
      end
    end

    # Shift or the command modifier toggles keys and adds box selections.
    private def extend_selection? : Bool
      @modifiers.shift? || @modifiers.includes?(UI.primary_modifier)
    end

    private def select_box(from : Tuple(Float64, Float64), to : Tuple(Float64, Float64)) : Nil
      left, right = {from[0], to[0]}.minmax
      top, bottom = {from[1], to[1]}.minmax
      found = shown_keys.select do |item|
        next false if document.locked?(item.track)
        x, y = key_position(item.id) || next false
        left <= x <= right && top <= y <= bottom
      end.map(&.id)
      extend_selection? ? selection.add(found) : selection.set(found)
    end

    private def toolbar_caption(text : String, family : Text::FontFamily) : Entity
      Widgets.label(Label.new(text, family, 10_f32, @palette.dim_text),
        Style.new(layout: L::Style.new(shrink: 0, padding: 3_f32)))
    end

    private def paint(canvas : Graphics::Recorder, width : Float32, height : Float32) : Nil
      @width, @height = width.to_f64, height.to_f64
      key = plot_cache_key(width, height)
      cached = @plot_cache
      if cached.nil? || @plot_cache_key != key
        cached = build_static_plot(width, height)
        @plot_cache = cached
        @plot_cache_key = key
      end
      canvas.draw(cached)

      if (drag = @drag) && drag.kind.box? && drag.moved?
        x0, y0 = drag.origin
        x1, y1 = drag.current
        Chrome.fill_rect(canvas, {x0, x1}.min, {y0, y1}.min, (x1 - x0).abs, (y1 - y0).abs, palette.box)
      end
      x = time_axis.x(playhead.time)
      Chrome.fill_rect(canvas, x - 0.75, 0, 1.5, height, palette.playhead)
    end

    private def plot_cache_key(width : Float32, height : Float32) : UInt64
      {
        width.round(1),
        height.round(1),
        document.revision,
        selection.revision,
        @drag_revision,
        (time_axis.start * 1000.0).round.to_i64,
        (time_axis.pixels_per_second * 100.0).round.to_i64,
        (value_axis.top * 1000.0).round.to_i64,
        (value_axis.pixels_per_unit * 100.0).round.to_i64,
        @tracks,
      }.hash
    end

    private def build_static_plot(width : Float32, height : Float32) : Graphics::Drawing
      rec = Graphics::Recorder.new
      Chrome.fill_rect(rec, 0, 0, width, height, palette.background)
      paint_grid(rec, width, height)
      paint_curves(rec)
      rec.take
    end

    private def paint_grid(canvas : Graphics::Recorder, width : Float32, height : Float32) : Nil
      major_lines = [] of Tuple(Float32, Float32, Float32, Float32)
      minor_lines = [] of Tuple(Float32, Float32, Float32, Float32)
      labels = [] of Tuple(String, Float64, Float64)

      from, to = time_axis.time(0.0), time_axis.time(@width)
      document.ruler.ticks(from, to, time_axis.pixels_per_second).each do |tick|
        x = time_axis.x(tick.time).to_f32
        (tick.major ? major_lines : minor_lines) << {x - 0.5_f32, 0_f32, 1_f32, height}
        tick.label.try { |label| labels << {label, x.to_f64 + 3.0, @height - 14.0} }
      end

      top, bottom = value_axis.value(0.0), value_axis.value(@height)
      step = value_step(top - bottom)
      value = (bottom / step).ceil * step
      while value <= top
        y = value_axis.y(value).to_f32
        major = ((value / step).round.to_i64 % 5).zero?
        (major ? major_lines : minor_lines) << {0_f32, y - 0.5_f32, width, 1_f32}
        labels << {value.round(6).to_s, 3.0, y.to_f64 - 12.0} if major
        value += step
      end

      Chrome.draw_quads(canvas, minor_lines, palette.grid_minor)
      Chrome.draw_quads(canvas, major_lines, palette.grid_major)
      zero = value_axis.y(0.0)
      Chrome.fill_rect(canvas, 0, zero - 0.5, width, 1.0, palette.dim_text) if 0 <= zero <= @height
      labels.each { |(text, lx, ly)| draw_label(canvas, text, lx, ly) }
    end

    private def paint_curves(canvas : Graphics::Recorder) : Nil
      tracks.each_with_index do |id, index|
        track = document.track?(id) || next
        color = palette.track_color(track, index)
        color = Chrome.dim(color) unless document.active?(id)
        curve = preview_curve(id)
        next if curve.empty?
        axis = axis_for(id)
        if ghost = @ghosts[id]?
          Chrome.draw_polyline(canvas, sample_curve_points(ghost, axis), 1.25_f32, Chrome.dim(color, 0.35_f32))
        end
        points = sample_curve_points(curve, axis)
        Chrome.draw_polyline(canvas, points, 1.75_f32, color)
        paint_keys(canvas, id, curve, color)
      end
    end

    private def sample_curve_points(curve : Animation::Curve, value_axis : ValueAxis) : Array(Tuple(Float32, Float32))
      keys = curve.keys
      return [] of Tuple(Float32, Float32) if keys.empty?
      points = [] of Tuple(Float32, Float32)
      first_x = time_axis.x(keys.first.time)
      first_y = value_axis.y(keys.first.value).to_f32
      if first_x > 0.0
        points << {0_f32, first_y}
      end
      points << {first_x.clamp(0.0, @width).to_f32, value_axis.y(curve.sample(time_axis.time(first_x.clamp(0.0, @width)))).to_f32}

      (0...(keys.size - 1)).each do |idx|
        k0, k1 = keys[idx], keys[idx + 1]
        x0, x1 = time_axis.x(k0.time), time_axis.x(k1.time)
        next if x1 < 0.0 || x0 > @width
        append_segment_points(points, curve, k0, k1, x0, x1, value_axis)
      end

      last_x = time_axis.x(keys.last.time)
      last_y = value_axis.y(keys.last.value).to_f32
      if last_x < @width
        points << {last_x.clamp(0.0, @width).to_f32, last_y}
        points << {@width.to_f32, last_y}
      end
      points
    end

    private def append_segment_points(
      points : Array(Tuple(Float32, Float32)),
      curve : Animation::Curve,
      k0 : Animation::CurveKey,
      k1 : Animation::CurveKey,
      x0 : Float64,
      x1 : Float64,
      value_axis : ValueAxis,
    ) : Nil
      case k0.interpolation
      when .constant?
        y0 = value_axis.y(k0.value).to_f32
        y1 = value_axis.y(k1.value).to_f32
        cx1 = x1.clamp(0.0, @width).to_f32
        points << {cx1, y0}
        points << {cx1, y1}
      when .linear?
        cx1 = x1.clamp(0.0, @width)
        points << {cx1.to_f32, value_axis.y(curve.sample(time_axis.time(cx1))).to_f32}
      else
        lo = {x0, 0.0}.max
        hi = {x1, @width}.min
        span = hi - lo
        steps = {(span / 4.0).ceil.to_i, 1}.max.clamp(1, 64)
        (1..steps).each do |step|
          px = lo + span * (step.to_f64 / steps)
          points << {px.to_f32, value_axis.y(curve.sample(time_axis.time(px))).to_f32}
        end
      end
    end

    private def paint_keys(canvas : Graphics::Recorder, track : String, curve : Animation::Curve, color : Garnet::Color) : Nil
      value_axis = axis_for(track)
      normal_keys = [] of Tuple(Float32, Float32, Float32, Float32)
      selected_keys = [] of Tuple(Float32, Float32, Float32, Float32)
      handles = [] of Tuple(Float32, Float32, Float32, Float32)
      document.items_on(track).select(&.kind.key?).each do |original|
        item = display(original)
        x, y = time_axis.x(item.time), value_axis.y(item.value)
        selected = selection.includes?(item.id)
        if selected && (index = curve.keys.index { |key| key.time == item.time })
          {curve.in_handle(index), curve.out_handle(index)}.each_with_index do |handle, side|
            next unless handle
            next if side == 0 && !(index > 0 && curve.keys[index - 1].interpolation.bezier?)
            next if side == 1 && !item.interpolation.bezier?
            hx, hy = time_axis.x(handle[0]), value_axis.y(handle[1])
            Chrome.draw_polyline(canvas, [{x.to_f32, y.to_f32}, {hx.to_f32, hy.to_f32}], 1_f32, palette.dim_text)
            handles << {(hx - 3.5).to_f32, (hy - 3.5).to_f32, 7_f32, 7_f32}
          end
        end
        box = {(x - 4.0).to_f32, (y - 4.0).to_f32, 8_f32, 8_f32}
        (selected ? selected_keys : normal_keys) << box
      end
      Chrome.draw_quads(canvas, normal_keys, color)
      Chrome.draw_quads(canvas, selected_keys, palette.selected)
      Chrome.draw_quads(canvas, handles, palette.text)
    end

    private def draw_label(canvas : Graphics::Recorder, text : String, x : Float64, y : Float64) : Nil
      canvas.save do
        canvas.translate(x.to_f32, y.to_f32)
        canvas.draw(@labels[text])
      end
    end

    # A 1-2-5 grid step giving roughly 40-pixel spacing over *span* values.
    private def value_step(span : Float64) : Float64
      target = span / {@height / 40.0, 1.0}.max
      return 1.0 unless target > 0 && target.finite?
      magnitude = 10.0 ** ::Math.log10(target).floor
      {1.0, 2.0, 5.0, 10.0}.map { |factor| factor * magnitude }.find { |candidate| candidate >= target } || magnitude * 10
    end
  end
end
