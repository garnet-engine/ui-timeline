require "./document"

module Garnet::UI::Timeline
  # Builds operation batches for common edits from a document's current
  # state. Pass the result to `Document#apply`; nothing here changes the
  # document. Items on locked tracks are left alone.
  module Edits
    # Moves items by *delta* seconds (never before 0) and, with
    # *row_offset*, down (positive) or up that many visible rows. A row move
    # happens only if every item lands on an unlocked, non-group track. With
    # *ripple*, later items on the same tracks move by the same delta.
    def self.move(document : Document, ids : Enumerable(String), delta : Float64, *,
                  row_offset : Int32 = 0, ripple : Bool = false) : Array(Operation)
      items = editable(document, ids)
      ops = [] of Operation
      return ops if items.empty?
      delta = {delta, -items.min_of(&.time)}.max
      rows = document.rows.map(&.track)
      targets = {} of String => String
      if row_offset != 0
        items.each do |item|
          track = item.track
          index = track.try { |id| rows.index { |row| row.id == id } }
          target = index.try { |position| position + row_offset >= 0 ? rows[position + row_offset]? : nil }
          if track.nil? || target.nil? || target.group || document.locked?(target.id)
            targets.clear
            break
          end
          targets[item.id] = target.id
        end
      end
      moving = items.map(&.id).to_set
      items.each do |item|
        changes = {} of String => JSON::Any
        changes["time"] = JSON::Any.new(item.time + delta) unless delta == 0
        targets[item.id]?.try { |target| changes["track"] = JSON::Any.new(target) }
        ops << Operation::SetItem.new(item.id, changes) unless changes.empty?
      end
      if ripple && delta != 0
        items.group_by(&.track).each do |track, group|
          next unless track
          edge = group.max_of(&.end_time)
          document.items_on(track).each do |other|
            next if moving.includes?(other.id) || other.time < edge - 1e-9
            ops << Operation::SetItem.new(other.id, {"time" => JSON::Any.new(other.time + delta)})
          end
        end
      end
      ops
    end

    # Moves the start of a clip or region to *time*, keeping its end. A
    # clip's source offset follows, so its content stays put; a non-looping
    # clip can't start before its source does.
    def self.trim_start(document : Document, id : String, time : Float64) : Array(Operation)
      item = document.item(id)
      return [] of Operation if !item.kind.span? || document.locked?(item.track)
      minimum = document.ruler.frame_length
      low = 0.0
      low = {low, item.time - item.offset}.max if item.kind.clip? && !item.loop
      start = time.clamp(low, item.end_time - minimum)
      shift = start - item.time
      changes = {"time" => JSON::Any.new(start), "length" => JSON::Any.new(item.end_time - start)}
      if item.kind.clip?
        offset = item.offset + shift
        offset %= item.source_length if item.loop && item.source_length > 0
        changes["offset"] = JSON::Any.new({offset, 0.0}.max)
      end
      [Operation::SetItem.new(id, changes)] of Operation
    end

    # Moves the end of a clip or region to *time*. A non-looping clip can't
    # end after its source does. With *ripple*, items starting at or after
    # the old end on the same track move with it.
    def self.trim_end(document : Document, id : String, time : Float64, *, ripple : Bool = false) : Array(Operation)
      item = document.item(id)
      return [] of Operation if !item.kind.span? || document.locked?(item.track)
      high = Float64::INFINITY
      high = item.time + item.source_length - item.offset if item.kind.clip? && !item.loop && item.source_length > 0
      finish = time.clamp(item.time + document.ruler.frame_length, high)
      ops = [Operation::SetItem.new(id, {"length" => JSON::Any.new(finish - item.time)})] of Operation
      shift = finish - item.end_time
      if ripple && shift != 0 && (track = item.track)
        document.items_on(track).each do |other|
          next if other.id == id || other.time < item.end_time - 1e-9
          ops << Operation::SetItem.new(other.id, {"time" => JSON::Any.new(other.time + shift)})
        end
      end
      ops
    end

    # Copies items *offset* seconds later (by default, just after the
    # selection's span). Returns the operations and the copies' ids.
    def self.duplicate(document : Document, ids : Enumerable(String), offset : Float64? = nil) : Tuple(Array(Operation), Array(String))
      items = editable(document, ids)
      ops = [] of Operation
      created = [] of String
      return {ops, created} if items.empty?
      span = items.max_of(&.end_time) - items.min_of(&.time)
      shift = offset || (span > 0 ? span : document.ruler.frame_length)
      items.each do |item|
        copy = item.copy_with(id: document.next_id(prefix(item.kind)), time: {item.time + shift, 0.0}.max)
        created << copy.id
        ops << Operation::AddItem.new(copy)
      end
      {ops, created}
    end

    # The items *ids* name (skipping locked tracks) as clipboard text: their
    # JSON with times relative to the earliest, or nil when none is left.
    def self.copy(document : Document, ids : Enumerable(String)) : String?
      items = editable(document, ids)
      return if items.empty?
      start = items.min_of(&.time)
      JSON::Any.new({"garnet_timeline_items" => JSON::Any.new(items.map do |item|
        item.copy_with(time: item.time - start).to_json_any(full: true)
      end)}).to_json
    end

    # Adds the items in clipboard *text* from `.copy` with the earliest at
    # *time*, on their own tracks, with fresh ids. Items whose track is
    # gone or locked are skipped; a pasted key replaces a key at the same
    # time on a curve track. Returns the operations and the new ids.
    # Raises `JSON::ParseException` for text that isn't JSON and `Error`
    # for JSON that isn't timeline items.
    def self.paste(document : Document, text : String, time : Float64) : Tuple(Array(Operation), Array(String))
      raw = JSON.parse(text)["garnet_timeline_items"]?.try(&.as_a?) ||
            raise Error.new("invalid_value", "Clipboard text holds no timeline items")
      ops = [] of Operation
      created = [] of String
      raw.each do |node|
        item = Item.from_json_any(node)
        track = item.track
        next if track && (!document.track?(track) || document.locked?(track))
        copy = item.copy_with(id: document.next_id(prefix(item.kind)), time: {time + item.time, 0.0}.max)
        if copy.kind.key? && track && document.track(track).curve
          document.items_on(track).each do |other|
            ops << Operation::RemoveItem.new(other.id) if other.kind.key? && (other.time - copy.time).abs < 1e-9
          end
        end
        ops << Operation::AddItem.new(copy)
        created << copy.id
      end
      {ops, created}
    end

    # Removes items. With *ripple*, later items on each track close the gaps
    # left by removed clips and regions.
    def self.remove(document : Document, ids : Enumerable(String), *, ripple : Bool = false) : Array(Operation)
      items = editable(document, ids)
      ops = items.map { |item| Operation::RemoveItem.new(item.id).as(Operation) }
      return ops unless ripple
      removed = items.map(&.id).to_set
      items.select(&.kind.span?).group_by(&.track).each do |track, spans|
        next unless track
        document.items_on(track).each do |other|
          next if removed.includes?(other.id)
          shift = spans.sum { |span| span.end_time <= other.time + 1e-9 ? span.length : 0.0 }
          ops << Operation::SetItem.new(other.id, {"time" => JSON::Any.new(other.time - shift)}) if shift > 0
        end
      end
      ops
    end

    # Adds a key on *track* at *time*, or sets the value of the key already
    # there on a curve track. Returns the operations and the key's id.
    def self.key(document : Document, track : String, time : Float64, value : Float64 = 0.0) : Tuple(Array(Operation), String)
      document.track(track)
      raise Error.new("invalid_operation", "Track #{track} is locked", "tracks/#{track}") if document.locked?(track)
      if existing = document.items_on(track).find { |item| item.kind.key? && (item.time - time).abs < 1e-9 }
        return {[Operation::SetItem.new(existing.id, {"value" => JSON::Any.new(value)})] of Operation, existing.id}
      end
      id = document.next_id("k")
      {[Operation::AddItem.new(Item.new(id, :key, track, {time, 0.0}.max, value: value))] of Operation, id}
    end

    # Sets the interpolation of keys toward their next key.
    def self.interpolation(document : Document, ids : Enumerable(String), mode : Animation::CurveInterpolation) : Array(Operation)
      keys(document, ids).map do |item|
        Operation::SetItem.new(item.id, {"interpolation" => JSON::Any.new(mode.to_s.underscore)}).as(Operation)
      end
    end

    # Sets the tangent mode of keys. Switching to `Aligned` or `Free` stores
    # the slopes the curve uses now, so the shape doesn't jump.
    def self.tangent_mode(document : Document, ids : Enumerable(String), mode : Animation::TangentMode) : Array(Operation)
      keys(document, ids).map do |item|
        changes = {"tangent_mode" => JSON::Any.new(mode.to_s.underscore)}
        if mode.stored? && (track = item.track)
          curve = document.curve(track)
          if index = curve.keys.index { |key| key.time == item.time }
            slope_in, slope_out = curve.in_slope(index), curve.out_slope(index)
            slope_in = slope_out = (slope_in + slope_out) / 2 if mode.aligned?
            changes["in_slope"] = JSON::Any.new(slope_in)
            changes["out_slope"] = JSON::Any.new(slope_out)
          end
        end
        Operation::SetItem.new(item.id, changes).as(Operation)
      end
    end

    # Points a key's tangent handle at a position *dt* seconds and *dv*
    # units from the key (*side* is `:in` or `:out`), setting its slope and
    # weight. Automatic tangents become `Aligned`; aligned tangents turn both
    # sides; `Free` tangents turn only this side.
    def self.tangent(document : Document, id : String, side : Symbol, dt : Float64, dv : Float64) : Array(Operation)
      item = document.item(id)
      track = item.track
      return [] of Operation if !item.kind.key? || track.nil? || document.locked?(track)
      keys = document.items_on(track).select(&.kind.key?)
      index = keys.index! { |key| key.id == id }
      neighbour = side == :in ? keys[index - 1]? : keys[index + 1]?
      return [] of Operation unless neighbour
      segment = (neighbour.time - item.time).abs
      reach = side == :in ? {-dt, 1e-9}.max : {dt, 1e-9}.max
      slope = dv / (side == :in ? -reach : reach)
      weight = (reach / segment).clamp(0.0, 1.0)
      mode = item.tangent_mode.free? ? item.tangent_mode : Animation::TangentMode::Aligned
      changes = {"tangent_mode" => JSON::Any.new(mode.to_s.underscore)}
      changes[side == :in ? "in_weight" : "out_weight"] = JSON::Any.new(weight)
      if mode.free?
        changes[side == :in ? "in_slope" : "out_slope"] = JSON::Any.new(slope)
      else
        changes["in_slope"] = changes["out_slope"] = JSON::Any.new(slope)
      end
      [Operation::SetItem.new(id, changes)] of Operation
    end

    # Removes a track and everything under it, children first.
    def self.remove_track(document : Document, id : String) : Array(Operation)
      document.track(id)
      ops = [] of Operation
      document.children(id).each { |child| ops.concat(remove_track(document, child.id)) }
      ops << Operation::RemoveTrack.new(id)
      ops
    end

    private def self.keys(document : Document, ids : Enumerable(String)) : Array(Item)
      editable(document, ids).select(&.kind.key?)
    end

    private def self.editable(document : Document, ids : Enumerable(String)) : Array(Item)
      ids.to_a.uniq.compact_map { |id| document.item?(id) }.reject { |item| document.locked?(item.track) }
    end

    private def self.prefix(kind : ItemKind) : String
      case kind
      in .key?    then "k"
      in .clip?   then "c"
      in .marker? then "m"
      in .region? then "r"
      end
    end
  end
end
