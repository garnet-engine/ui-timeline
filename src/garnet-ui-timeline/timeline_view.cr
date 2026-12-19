module Garnet::UI::Timeline
  # A timeline and dopesheet widget over a `Document`: a toolbar, track
  # headers (collapse, mute, solo, lock), a ruler you scrub, and lanes where
  # keys, clips, markers and regions are selected, dragged, trimmed,
  # duplicated (Alt-drag) and box selected. Shift- or ⌘/Ctrl-click toggles
  # an item and adds a box selection; ⌘/Ctrl-wheel zooms time. Modifiers
  # come with the pointer events.
  #
  # The widget is pull-based. It reads the document, `selection`,
  # `playhead` and `axis` each frame and rebuilds its header rows in `#sync`
  # only when their revisions change; a `UI::BeforeLayout` hook calls it
  # before each layout, so hosts don't. The host reads `playhead.time` the
  # same way. Each drag commits one undoable `Document#apply` on release.
  #
  # Keyboard (when the lanes have focus, as a `UI::KeyInputHandler`; other
  # keys reach the application): ←/→ nudge the selection by a frame (Shift:
  # 10 frames) or step the playhead when nothing is selected; ↑/↓ change the
  # active row; Tab/Shift-Tab select the next or previous item on it;
  # Home/End jump to the start or end; Delete and Backspace remove;
  # ⌘/Ctrl-A selects all, -D duplicates, -Z undoes and -Shift-Z or -Y
  # redoes on the document; Page Up/Down zoom; Escape clears the selection.
  #
  # Test ids: `timeline`, `timeline-ruler`, `timeline-lanes`,
  # `timeline-snap`, `timeline-ripple`, `timeline-zoom-in`,
  # `timeline-zoom-out`, `timeline-frame-all`, and per track
  # `timeline-track-<id>` with `-collapse`, `-mute`, `-solo` and `-lock`.
  class TimelineView
    include KeyInputHandler
    include HostEdits
    alias L = Garnet::Layout

    private enum DragKind
      Move
      TrimStart
      TrimEnd
      Box
      Scrub
      Marker
    end

    private class Drag
      getter kind : DragKind
      getter anchor : String?
      getter origin : Tuple(Float64, Float64)
      property current : Tuple(Float64, Float64)
      property? moved = false
      property ops = [] of Operation
      property created = [] of String
      property changed = {} of String => Item
      property added = [] of Item

      def initialize(@kind, @anchor, @origin)
        @current = @origin
      end
    end

    # Pixels the pointer must travel before a press becomes a drag.
    DRAG_THRESHOLD = 3.0
    # Half the width, in pixels, of the zone that grabs a key, marker or span edge.
    GRAB = 5.0

    getter entity : Entity
    getter document : Document
    getter selection : Selection
    getter playhead : Playhead
    getter axis : TimeAxis
    getter snap : SnapSettings
    getter palette : Palette
    getter scroll_y : Float64 = 0.0
    getter active_row : Int32 = 0
    getter row_height : Float64

    def row_height=(height : Float64)
      raise ArgumentError.new("Invalid row height") unless height.finite? && height >= 16
      return if @row_height == height
      @row_height = height
      @synced = nil
    end

    getter header_width : Float64
    # Hosts can supply thumbnails from their existing texture cache.
    property thumbnail : Proc(Item, Graphics::TextureRegion?)?
    # Moving, trimming and removing push later items on the same track.
    property? ripple : Bool = false

    @lanes : Entity
    @ruler : Entity
    @rows_panel : Entity
    @toolbar_buttons = {} of String => Entity
    @drag : Drag? = nil
    @lanes_width = 600.0
    @lanes_height = 300.0
    @pointer_x = 0.0
    # Modifiers of the latest lanes pointer event.
    @modifiers = Garnet::Input::Modifiers::None
    @synced : Tuple(UInt64, Float64, Int32, Int32, Bool, Bool)? = nil
    @labels : Chrome::TextCache
    @dim_labels : Chrome::TextCache
    @ruler_height : Float64
    @family : Text::FontFamily

    def initialize(@document : Document, @family : Text::FontFamily, *,
                   @selection : Selection = Selection.new, @playhead : Playhead = Playhead.new,
                   @axis : TimeAxis = TimeAxis.new, @snap : SnapSettings = SnapSettings.new,
                   @palette : Palette = Palette.dark, @row_height : Float64 = 24.0,
                   @header_width : Float64 = 180.0, @ruler_height : Float64 = 24.0,
                   show_toolbar : Bool = true, @cue_lanes : Bool = false)
      @ruler_height = 54.0 if @cue_lanes
      @labels = Chrome::TextCache.new(family, 11_f32, @palette.text)
      @dim_labels = Chrome::TextCache.new(family, 10_f32, @palette.dim_text)
      @entity = Widgets.panel(Style.new(layout: L::Style.new(direction: :column, grow: 1, min_width: 0, min_height: 0),
        background: @palette.background, clip: true))
      @entity << Semantics.new(:navigation, "Timeline", test_id: "timeline")

      if show_toolbar
        toolbar = Chrome.toolbar(@palette)
        {
          {"timeline-snap", "Snap", Role::Checkbox, -> { @snap.enabled = !@snap.enabled?; nil }},
          {"timeline-ripple", "Ripple", Role::Checkbox, -> { @ripple = !@ripple; nil }},
          {"timeline-zoom-out", "-", Role::Button, -> { @axis.zoom(0.5, @lanes_width / 2); nil }},
          {"timeline-zoom-in", "+", Role::Button, -> { @axis.zoom(2.0, @lanes_width / 2); nil }},
          {"timeline-frame-all", "Fit", Role::Button, -> { frame_all; nil }},
        }.each do |(id, text, role, action)|
          button = Chrome.button(text, family, @palette, id, role) do
            action.call
            sync
          end
          @toolbar_buttons[id] = button
          toolbar << button
        end
        @entity << toolbar
      end

      body = Widgets.panel(Style.new(layout: L::Style.new(direction: :row, grow: 1, min_height: 0, basis: 0)))
      headers = Widgets.panel(Style.new(layout: L::Style.new(direction: :column, width: L::Length.points(@header_width), shrink: 0),
        background: @palette.row))
      header = Widgets.panel(Style.new(layout: L::Style.new(height: L::Length.points(@ruler_height), shrink: 0)))
      if @cue_lanes
        header << ContentPaint.new do |canvas, _, _|
          {"Time", "Events", "Markers"}.each_with_index do |name, i|
            canvas.save do
              canvas.translate(9_f32, 2_f32 + i * 18_f32)
              canvas.draw(@dim_labels[name])
            end
          end
        end
      end
      headers << header
      @rows_panel = Widgets.panel(Style.new(layout: L::Style.new(grow: 1, min_height: 0, basis: 0), clip: true))
      headers << @rows_panel
      body << headers

      column = Widgets.panel(Style.new(layout: L::Style.new(direction: :column, grow: 1, min_width: 0, basis: 0)))
      @ruler = Widgets.panel(Style.new(layout: L::Style.new(height: L::Length.points(@ruler_height), shrink: 0), clip: true))
      @ruler << Interactive.new
      @ruler << CursorHint.new(:resize_horizontal)
      @ruler << Semantics.new(:slider, "Playhead", test_id: "timeline-ruler")
      @ruler << ContentPaint.new { |canvas, width, height| paint_ruler(canvas, width, height) }
      column << @ruler
      @lanes = Widgets.panel(Style.new(layout: L::Style.new(grow: 1, min_height: 0, basis: 0), clip: true))
      @lanes << Interactive.new
      @lanes << KeyInputHost.new(self)
      @lanes << Semantics.new(:table, "Timeline lanes", test_id: "timeline-lanes")
      @lanes << WheelHandler.event { |wheel| wheel(wheel) }
      @lanes << ContentPaint.new { |canvas, width, height| paint_lanes(canvas, width, height) }
      column << @lanes
      body << column
      @entity << body
      @entity << BeforeLayout.new { sync; nil }

      wire_ruler
      wire_lanes
      sync
    end

    # Rebuilds the track headers and toolbar state if the document, scroll,
    # active row or toggles changed since the last call. The widget calls it
    # before each layout and after its own input. Returns whether anything
    # was rebuilt.
    getter filter = ""
    @pinned = Set(String).new
    @focus : Set(String)?
    @shown : Array(Row)?
    @row_numbers = {} of String => Int32
    @layout_revision = UInt64::MAX

    def organize(*, query : String = @filter, focus : Set(String)? = @focus, pinned : Set(String) = @pinned) : Nil
      @filter = query.strip.downcase
      @focus = focus.try(&.dup)
      @pinned = pinned.dup
      @scroll_y = 0.0
      @shown = nil
      @synced = nil
      @drag = nil
      sync
      selection.set(selection.ids.select { |id| document.item?(id).try { |item| visible_item?(item) } })
    end

    def focus_selection : Nil
      organize(focus: selection.ids.compact_map { |id| document.item?(id).try(&.track) }.to_set)
    end

    def shown_rows : Array(Row)
      cached = @shown
      return cached if cached && @layout_revision == document.revision
      all = document.rows
      visible = Set(String).new
      ancestors = [] of Track
      all.each do |row|
        while ancestors.size > row.depth
          ancestors.pop
        end
        ancestors << row.track
        next unless ancestors.any? { |track| matches?(track) }
        ancestors.each { |track| visible << track.id }
      end
      rows = all.select { |row| visible.includes?(row.track.id) }
      first, rest = rows.partition { |row| @pinned.includes?(row.track.id) }
      result = first + rest
      @row_numbers = result.each_with_index.to_h { |row, i| {row.track.id, i} }
      @layout_revision = document.revision
      @shown = result
    end

    private def visible_item?(item)
      track = item.track
      track ? @row_numbers.has_key?(track) : true
    end

    private def matches?(track)
      return true if @pinned.includes?(track.id)
      return false if (focus = @focus) && !focus.includes?(track.id)
      @filter.empty? || track.name.downcase.includes?(@filter) || track.id.downcase.includes?(@filter)
    end

    def sync : Bool
      key = {document.revision, scroll_y, @lanes_height.round.to_i, active_row, snap.enabled?, ripple?}
      return false if key == @synced
      selection.prune(document) if @synced.try(&.[0]) != document.revision
      @active_row = active_row.clamp(0, {shown_rows.size - 1, 0}.max)
      @toolbar_buttons["timeline-snap"]?.try { |btn| Chrome.toggle(btn, snap.enabled?, palette) }
      @toolbar_buttons["timeline-ripple"]?.try { |btn| Chrome.toggle(btn, ripple?, palette) }
      rebuild_headers
      @synced = {document.revision, scroll_y, @lanes_height.round.to_i, active_row, snap.enabled?, ripple?}
      true
    end

    # Fits the whole document (its duration or last item) into view.
    def frame_all : Nil
      axis.fit(0.0, {document.ruler.duration, document.end_time}.max, @lanes_width)
    end

    # The lanes-local rectangle `{x, y, width, height}` where *id* is drawn,
    # or `nil` when its row isn't shown. Keys and markers are a small square
    # around their time.
    def item_bounds(id : String) : Tuple(Float64, Float64, Float64, Float64)?
      item = display(document.item?(id) || return)
      shown_rows
      track = item.track || return
      row = @row_numbers[track]? || return
      y = row * row_height - scroll_y
      if item.kind.span?
        {axis.x(item.time), y, item.length * axis.pixels_per_second, row_height}
      else
        {axis.x(item.time) - GRAB, y, GRAB * 2, row_height}
      end
    end

    # Selects the items whose drawn rectangles meet the lanes-local box.
    def select_box(x0 : Float64, y0 : Float64, x1 : Float64, y1 : Float64, *, add : Bool = false) : Nil
      left, right = {x0, x1}.minmax
      top, bottom = {y0, y1}.minmax
      # Bound work by the marquee, including keys whose grab area touches
      # the edge. Mixed lanes can contain long spans starting offscreen.
      hits = [] of Item
      rows = shown_rows
      first = (((top + scroll_y) / row_height).ceil.to_i - 1).clamp(0, rows.size)
      last = (((bottom + scroll_y) / row_height).floor.to_i + 1).clamp(0, rows.size)
      (first...last).each do |index|
        id = rows[index].track.id
        next if document.locked?(id)
        if document.keys_only?(id)
          document.each_key_between(id, axis.time(left - GRAB), axis.time(right + GRAB)) { |item| hits << item }
        else
          document.each_on(id) do |item|
            x, _, w, _ = item_bounds(item.id) || next
            hits << item if x <= right && x + w >= left
          end
        end
      end
      found = hits.sort_by! { |item| {item.time, item.id} }.map(&.id)
      add ? selection.add(found) : selection.set(found)
    end

    def value_text : String?
      "#{selection.size} selected at #{document.ruler.label(playhead.time)}"
    end

    def handle_escape : Bool
      return false if selection.empty?
      selection.clear
      true
    end

    def handle_tab(reverse : Bool) : Bool
      track = shown_rows[active_row]?.try(&.track) || return false
      items = document.items_on(track.id)
      return false if items.empty?
      current = selection.ids.compact_map { |id| items.index { |item| item.id == id } }
      index = if current.empty?
                reverse ? items.size - 1 : 0
              else
                (reverse ? current.min - 1 : current.max + 1) % items.size
              end
      selection.set([items[index].id])
      playhead.time = items[index].time
      true
    end

    def handle_key(stroke : KeyStroke) : Bool
      return false if stroke.release?
      handled = stroke.primary? ? command_key(stroke) : plain_key(stroke)
      sync if handled
      handled
    end

    # ⌘/Ctrl shortcuts.
    private def command_key(stroke : KeyStroke) : Bool
      case stroke.key
      when .a?
        shown_rows
        selection.set(document.items.select { |item| visible_item?(item) && !document.locked?(item.track) }.map(&.id))
      when .d?
        ops, created = Edits.duplicate(document, selection.ids)
        selection.set(created) if commit(ops)
      when .z? then stroke.shift? ? send_redo : send_undo
      when .y? then send_redo
      else          return false
      end
      true
    end

    private def plain_key(stroke : KeyStroke) : Bool
      case stroke.key
      when .left?, .right? then step_key(stroke)
      when .up?, .down?
        @active_row = (active_row + (stroke.key.up? ? -1 : 1)).clamp(0, {shown_rows.size - 1, 0}.max)
      when .home?                then playhead.time = 0.0
      when .end?                 then playhead.time = {document.end_time, document.ruler.duration}.max
      when .backspace?, .delete? then commit(Edits.remove(document, selection.ids, ripple: ripple?))
      when .tab?                 then return handle_tab(stroke.shift?)
      when .page_up?             then axis.zoom(2.0, @pointer_x)
      when .page_down?           then axis.zoom(0.5, @pointer_x)
      when .escape?              then return handle_escape
      else                            return false
      end
      true
    end

    # ←/→: nudge the selection, or step the playhead when nothing is selected.
    private def step_key(stroke : KeyStroke) : Nil
      step = document.ruler.frame_length * (stroke.shift? ? 10 : 1)
      delta = stroke.key.left? ? -step : step
      if selection.empty?
        playhead.time = document.ruler.snap_frame(playhead.time + delta)
      else
        commit(Edits.move(document, selection.ids, delta, ripple: ripple?))
      end
    end

    private def commit(ops : Array(Operation)) : Bool
      send_edit(ops)
    end

    private def display(item : Item) : Item
      @drag.try(&.changed[item.id]?) || item
    end

    private def visible_rows : Range(Int32, Int32)
      first = (scroll_y / row_height).floor.to_i.clamp(0, shown_rows.size)
      last = ((scroll_y + @lanes_height) / row_height).ceil.to_i.clamp(0, shown_rows.size)
      first...last
    end

    private def rebuild_headers : Nil
      @rows_panel.children.to_a.each do |child|
        child.kill!
        @rows_panel.delete(child)
      end
      rows = shown_rows
      visible_rows.each do |index|
        row = rows[index]
        track = row.track
        background = index == active_row ? palette.active_row : (track.group ? palette.group_row : palette.row)
        node = Widgets.button(nil, Style.new(layout: L::Style.new(absolute: true, x: 0, y: index * row_height - scroll_y,
          width: L::Length.points(@header_width), height: L::Length.points(row_height), direction: :row,
          align: :center, gap: 2, padding: 2), background: background, clip: true))
        node << Semantics.new(:row, track.name, test_id: "timeline-track-#{track.id}")
        node[Interactive].state.on(:click) { |event| event.defer { @active_row = index; sync; nil } }
        node << Widgets.panel(Style.new(layout: L::Style.new(width: L::Length.points(row.depth * 12 + 2), shrink: 0)))
        if track.group
          node << toggle_button(track, track.collapsed ? "+" : "-", "collapse", track.collapsed, "collapsed")
        end
        name = Widgets.label(Label.new(track.name, @family, 11, palette.text),
          Style.new(layout: L::Style.new(grow: 1, min_width: 0), clip: true))
        node << name
        node << toggle_button(track, "M", "mute", track.muted, "muted")
        node << toggle_button(track, "S", "solo", track.solo, "solo")
        node << toggle_button(track, "L", "lock", track.locked, "locked")
        @rows_panel << node
      end
    end

    private def toggle_button(track : Track, text : String, suffix : String, on : Bool, field : String) : Entity
      button = Chrome.button(text, @family, palette, "timeline-track-#{track.id}-#{suffix}", Role::Checkbox, 20) do
        commit([Operation::SetTrack.new(track.id, {field => JSON::Any.new(!on)})] of Operation)
        sync
      end
      Chrome.toggle(button, on, palette)
      button
    end

    private def wheel(wheel : Wheel) : Tuple(Float32, Float32)
      dx, dy = wheel.delta_x, wheel.delta_y
      if wheel.primary?
        axis.zoom(::Math.exp(-dy * 0.01), @pointer_x)
        return {dx, dy}
      end
      axis.scroll(dx.to_f64)
      limit = {shown_rows.size * row_height - @lanes_height, 0.0}.max
      before = scroll_y
      @scroll_y = (scroll_y + dy).clamp(0.0, limit)
      sync
      {dx, (scroll_y - before).to_f32}
    end

    private def cue_y(item : Item) : Float64
      return @ruler_height - 5 unless @cue_lanes
      item.data.as_h?.try(&.["type"]?).try(&.as_s?) == "event" ? 27.0 : 45.0
    end

    def cue_at(x : Float64, y : Float64) : Item?
      document.items_on(nil).reverse.find do |item|
        (!@cue_lanes || (cue_y(item) - y).abs < 9) && (axis.x(item.time) - x).abs <= GRAB && !document.locked?(item.track)
      end
    end

    private def wire_ruler : Nil
      state = @ruler[Interactive].state
      state.on(:pointer_down) do |event|
        point = event.local_position || next
        x = point[0].to_f64
        marker = cue_at(x, point[1].to_f64)
        if marker
          selection.set([marker.id]) unless selection.includes?(marker.id)
          @drag = Drag.new(DragKind::Marker, marker.id, {x, point[1].to_f64})
        else
          @drag = Drag.new(DragKind::Scrub, nil, {x, point[1].to_f64})
          playhead.scrubbing = true
          scrub(x)
        end
      end
      state.on(:pointer_move) do |event|
        drag = @drag || next
        point = event.local_position || next
        x = point[0].to_f64
        drag.current = {x, point[1].to_f64}
        if drag.kind.scrub?
          scrub(x)
        elsif drag.kind.marker?
          drag.moved = true if (x - drag.origin[0]).abs >= DRAG_THRESHOLD
          update_move(drag) if drag.moved?
        end
      end
      state.on(:pointer_up) { |event| event.defer { finish_drag; nil } }
      state.on(:pointer_cancel) { |_event| cancel_drag }
    end

    private def scrub(x : Float64) : Nil
      time = {axis.time(x), 0.0}.max
      time = document.ruler.snap_frame(time) if snap.enabled? && snap.frames?
      playhead.time = time
    end

    private def wire_lanes : Nil
      state = @lanes[Interactive].state
      state.on(:context_menu) do |event|
        context_actions(event) { |x, y| hit(x, y)[1].try(&.id) }
      end
      state.on(:pointer_down) do |event|
        @modifiers = event.modifiers
        point = event.local_position || next
        x, y = point[0].to_f64, point[1].to_f64
        @pointer_x = x
        kind, item = hit(x, y)
        if item
          @active_row = shown_rows.index { |row| row.track.id == item.track } || active_row
          playhead.time = item.time if item.track && document.track?(item.track.to_s).try(&.kind.==("sprite"))
          if extend_selection?
            selection.toggle(item.id)
          elsif !selection.includes?(item.id)
            selection.set([item.id])
          end
          @drag = Drag.new(kind, item.id, {x, y}) if selection.includes?(item.id)
        else
          @active_row = ((y + scroll_y) / row_height).floor.to_i.clamp(0, {shown_rows.size - 1, 0}.max)
          @drag = Drag.new(DragKind::Box, nil, {x, y})
        end
      end
      state.on(:pointer_move) do |event|
        @modifiers = event.modifiers
        point = event.local_position || next
        x, y = point[0].to_f64, point[1].to_f64
        @pointer_x = x
        drag = @drag || next
        drag.current = {x, y}
        drag.moved = true if (x - drag.origin[0]).abs >= DRAG_THRESHOLD || (y - drag.origin[1]).abs >= DRAG_THRESHOLD
        next unless drag.moved?
        case drag.kind
        when .move?       then update_move(drag)
        when .trim_start? then drag.anchor.try { |id| preview(drag, Edits.trim_start(document, id, snapped(drag, axis.time(x)))) }
        when .trim_end?
          drag.anchor.try { |id| preview(drag, Edits.trim_end(document, id, snapped(drag, axis.time(x)), ripple: ripple?)) }
        end
      end
      state.on(:pointer_up) do |event|
        @modifiers = event.modifiers
        event.defer { finish_drag; nil }
      end
      state.on(:pointer_cancel) { |_event| cancel_drag }
      state.on(:blur) { |_event| cancel_drag }
    end

    # The item and grab under a lanes-local point, topmost first.
    private def hit(x : Float64, y : Float64) : Tuple(DragKind, Item?)
      row = shown_rows[((y + scroll_y) / row_height).floor.to_i]? if y + scroll_y >= 0
      return {DragKind::Box, nil} if row.nil? || document.locked?(row.track.id)
      document.items_on(row.track.id).reverse_each do |item|
        left = axis.x(item.time)
        if item.kind.span?
          right = axis.x(item.end_time)
          next unless left - GRAB <= x <= right + GRAB
          return {DragKind::TrimStart, item} if (x - left).abs <= GRAB && right - left > GRAB * 3
          return {DragKind::TrimEnd, item} if (x - right).abs <= GRAB
          return {DragKind::Move, item} if left <= x <= right
        elsif (x - left).abs <= GRAB
          return {DragKind::Move, item}
        end
      end
      {DragKind::Box, nil}
    end

    private def snapped(drag : Drag, time : Float64) : Float64
      snap.snap(time, document, axis.pixels_per_second, playhead: playhead.time, exclude: [drag.anchor || ""]).time
    end

    private def update_move(drag : Drag) : Nil
      anchor = drag.anchor.try { |id| document.item?(id) } || return
      raw = (drag.current[0] - drag.origin[0]) / axis.pixels_per_second
      moving = selection.ids
      start = snap.snap(anchor.time + raw, document, axis.pixels_per_second, playhead: playhead.time, exclude: moving)
      delta = start.time - anchor.time
      if anchor.length > 0
        finish = snap.snap(anchor.end_time + raw, document, axis.pixels_per_second, playhead: playhead.time, exclude: moving)
        grid = {SnapTarget::None, SnapTarget::Frame, SnapTarget::Beat}
        if !grid.includes?(finish.target) && (grid.includes?(start.target) || (finish.time - anchor.end_time - raw).abs < (start.time - anchor.time - raw).abs)
          delta = finish.time - anchor.end_time
        end
      end
      rows = drag.kind.marker? ? 0 : ((drag.current[1] - drag.origin[1]) / row_height).round.to_i
      if @modifiers.alt?
        ops, created = Edits.duplicate(document, moving, delta)
        drag.created = created
        preview(drag, ops)
      else
        preview(drag, Edits.move(document, moving, delta, row_offset: rows, ripple: ripple?))
      end
    end

    private def preview(drag : Drag, ops : Array(Operation)) : Nil
      drag.ops = ops
      drag.changed, drag.added = Chrome.preview(document, ops)
    end

    private def finish_drag : Nil
      drag = @drag || return
      @drag = nil
      playhead.scrubbing = false
      case drag.kind
      when .box?
        if drag.moved?
          select_box(drag.origin[0], drag.origin[1], drag.current[0], drag.current[1], add: extend_selection?)
        elsif !extend_selection?
          selection.clear
        end
      when .scrub?
      else
        if drag.moved?
          selection.set(drag.created) if commit(drag.ops) && !drag.created.empty?
        elsif (anchor = drag.anchor) && !extend_selection?
          selection.set([anchor])
        end
      end
      sync
    end

    # Shift or the command modifier toggles items and adds box selections.
    private def extend_selection? : Bool
      @modifiers.shift? || @modifiers.includes?(UI.primary_modifier)
    end

    private def cancel_drag : Nil
      @drag = nil
      playhead.scrubbing = false
    end

    private def paint_ruler(canvas : Graphics::Recorder, width : Float32, height : Float32) : Nil
      @lanes_width = width.to_f64
      Chrome.fill_rect(canvas, 0, 0, width, height, palette.row)
      from, to = axis.time(0.0), axis.time(width.to_f64)
      document.items_on(nil).select(&.kind.region?).each do |region|
        item = display(region)
        Chrome.fill_rect(canvas, axis.x(item.time), 0, item.length * axis.pixels_per_second, height, palette.region)
      end
      tick_height = @cue_lanes ? 18_f32 : height
      if @cue_lanes
        Chrome.fill_rect(canvas, 0, 18, width, 18, palette.row_alternate)
      end
      major_ticks = [] of Tuple(Float32, Float32, Float32, Float32)
      minor_ticks = [] of Tuple(Float32, Float32, Float32, Float32)
      tick_labels = [] of Tuple(String, Float32)
      document.ruler.ticks(from, to, axis.pixels_per_second).each do |tick|
        x = axis.x(tick.time).to_f32
        if tick.major
          major_ticks << {x - 0.5_f32, 0_f32, 1_f32, tick_height}
        else
          y0 = (tick_height * 0.6_f32)
          minor_ticks << {x - 0.5_f32, y0, 1_f32, tick_height - y0}
        end
        tick.label.try { |label| tick_labels << {label, x + 3_f32} }
      end
      Chrome.draw_quads(canvas, minor_ticks, palette.dim_text)
      Chrome.draw_quads(canvas, major_ticks, palette.grid_major)
      tick_labels.each do |(label, lx)|
        canvas.save do
          canvas.translate(lx, 2_f32)
          canvas.draw(@dim_labels[label])
        end
      end
      document.items_on(nil).each do |marker|
        item = display(marker)
        x = axis.x(item.time)
        color = selection.includes?(item.id) ? palette.selected : palette.marker
        cy = cue_y(item).to_f32
        if item.length > 0
          finish = axis.x(item.end_time)
          Chrome.fill_rect(canvas, x, cy - 5, finish - x, 10, Chrome.dim(color, 0.22_f32))
          Chrome.fill_rect(canvas, finish - 1, cy - 5, 2, 10, color)
        end
        canvas.fill(Chrome.diamond(x, cy, 5), color)
        unless item.label.empty?
          canvas.save do
            canvas.translate(x.to_f32 + 6_f32, cy - 7_f32)
            canvas.draw(@labels[item.label])
          end
        end
      end
      x = axis.x(playhead.time)
      Chrome.fill_rect(canvas, x - 4, 0, 8, height * 0.5, palette.playhead)
      Chrome.fill_rect(canvas, x - 0.75, 0, 1.5, height, palette.playhead)
    end

    private def paint_lanes(canvas : Graphics::Recorder, width : Float32, height : Float32) : Nil
      @lanes_width = width.to_f64
      @lanes_height = height.to_f64
      Chrome.fill_rect(canvas, 0, 0, width, height, palette.background)
      rows = shown_rows
      visible_rows.each do |index|
        track = rows[index].track
        y = index * row_height - scroll_y
        color = if index == active_row
                  palette.active_row
                elsif track.group
                  palette.group_row
                else
                  index.even? ? palette.row : palette.row_alternate
                end
        Chrome.fill_rect(canvas, 0, y, width, row_height - 1, color)
      end
      from, to = axis.time(0.0), axis.time(width.to_f64)
      major_lines = [] of Tuple(Float32, Float32, Float32, Float32)
      minor_lines = [] of Tuple(Float32, Float32, Float32, Float32)
      document.ruler.ticks(from, to, axis.pixels_per_second).each do |tick|
        x = axis.x(tick.time).to_f32
        (tick.major ? major_lines : minor_lines) << {x - 0.5_f32, 0_f32, 1_f32, height}
      end
      Chrome.draw_quads(canvas, minor_lines, palette.grid_minor)
      Chrome.draw_quads(canvas, major_lines, palette.grid_major)
      marker_lines = [] of Tuple(Float32, Float32, Float32, Float32)
      document.items_on(nil).each do |item|
        item = display(item)
        if item.kind.region?
          Chrome.fill_rect(canvas, axis.x(item.time), 0, item.length * axis.pixels_per_second, height, Chrome.dim(palette.region, 0.5_f32))
        else
          if item.length > 0
            Chrome.fill_rect(canvas, axis.x(item.time), 0, item.length * axis.pixels_per_second, height, Chrome.dim(palette.marker, 0.08_f32))
          end
          marker_lines << {(axis.x(item.time) - 0.5).to_f32, 0_f32, 1_f32, height}
        end
      end
      Chrome.draw_quads(canvas, marker_lines, Chrome.dim(palette.marker))
      paint_visible_items(canvas, width, rows)
      if (drag = @drag) && drag.kind.box? && drag.moved?
        x0, y0 = drag.origin
        x1, y1 = drag.current
        Chrome.fill_rect(canvas, {x0, x1}.min, {y0, y1}.min, (x1 - x0).abs, (y1 - y0).abs, palette.box)
      end
      x = axis.x(playhead.time)
      Chrome.fill_rect(canvas, x - 0.75, 0, 1.5, height, palette.playhead)
    end

    private def paint_visible_items(canvas, width, rows)
      drag = @drag
      batches = {} of Garnet::Color => Array(Tuple(Float32, Float32, Float32, Float32))
      visible_rows.each do |index|
        track = rows[index].track
        y = index * row_height - scroll_y
        active = document.active?(track.id)
        if track.curve && document.keys_only?(track.id)
          document.each_key_between(track.id, axis.time(-GRAB), axis.time(width.to_f64 + GRAB)) do |item|
            next if drag.try(&.changed.has_key?(item.id))
            color = Chrome.dim(selection.includes?(item.id) ? palette.selected : palette.item, active ? 1_f32 : 0.45_f32)
            quads = batches[color] ||= [] of Tuple(Float32, Float32, Float32, Float32)
            quads << {(axis.x(item.time) - 5).to_f32, (y + row_height / 2 - 5).to_f32, 10_f32, 10_f32}
          end
        else
          document.each_on(track.id) do |item|
            paint_item(canvas, item, y, active) unless drag.try(&.changed.has_key?(item.id))
          end
        end
      end
      batches.each { |color, quads| Chrome.draw_quads(canvas, quads, color, diamonds: true) }
      return unless drag
      drag.changed.each_value { |item| paint_drag_item(canvas, item) }
      drag.added.each { |item| paint_drag_item(canvas, item) }
    end

    private def paint_drag_item(canvas, item)
      track = item.track || return
      index = @row_numbers[track]? || return
      return unless visible_rows.includes?(index)
      paint_item(canvas, item, index * row_height - scroll_y, document.active?(track))
    end

    private def thumbnail_for(item, width)
      @thumbnail.try(&.call(item)) if item.kind.clip? && width > 42
    end

    private def paint_thumbnail(canvas, region, x, y, width, alpha)
      canvas.fill(Chrome.rect(x + 1, y + 3, width - 2, row_height - 7), Chrome.dim(palette.clip, alpha * 0.22_f32))
      scale = {(width - 23) / region.width, (row_height - 10) / region.height}.min
      w, h = region.width * scale, region.height * scale
      canvas.save do
        canvas.translate(x + (width - w + 16) / 2, y + (row_height - h) / 2)
        canvas.draw_image(region, w, h)
      end
    end

    private def paint_item(canvas : Graphics::Recorder, item : Item, y : Float64, active : Bool) : Nil
      selected = selection.includes?(item.id)
      alpha = active ? 1_f32 : 0.45_f32
      x = axis.x(item.time)
      middle = y + row_height / 2
      case item.kind
      in .key?
        canvas.fill(Chrome.diamond(x, middle, 5), Chrome.dim(selected ? palette.selected : palette.item, alpha))
      in .marker?
        canvas.stroke(Chrome.line(x, y + 2, x, y + row_height - 2), Chrome.dim(selected ? palette.selected : palette.marker, alpha),
          Vector::Stroke.new(width: 2.0))
      in .clip?, .region?
        w = item.length * axis.pixels_per_second
        fill = item.kind.clip? ? palette.clip : palette.region
        if region = thumbnail_for(item, w)
          paint_thumbnail(canvas, region, x, y, w, alpha)
        else
          canvas.fill(Chrome.rect(x, y + 3, w, row_height - 7), Chrome.dim(fill, alpha))
        end
        if item.kind.clip? && item.loop && item.source_length > 0
          boundary = item.time - item.offset + item.source_length
          while boundary < item.end_time
            bx = axis.x(boundary)
            canvas.stroke(Chrome.line(bx, y + 5, bx, y + row_height - 6), Chrome.dim(palette.text, 0.5_f32), Vector::Stroke.new(width: 1.0))
            boundary += item.source_length
          end
        end
        if selected
          canvas.stroke(Vector::Path.build { |path| path.rect(x.to_f32, (y + 3).to_f32, w.to_f32, (row_height - 7).to_f32) },
            palette.selected, Vector::Stroke.new(width: 1.5))
        end
        if !item.label.empty? && w > 24
          canvas.save do
            canvas.translate(x.to_f32 + 4_f32, y.to_f32 + 5_f32)
            canvas.draw(@labels[item.label])
          end
        end
      end
    end
  end
end
