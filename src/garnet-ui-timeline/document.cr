require "./operation"

module Garnet::UI::Timeline
  # A visible timeline row: a track and its depth under group tracks.
  record Row, track : Track, depth : Int32

  # The headless timeline model: a `Ruler`, ordered `Track`s (grouped by
  # `parent`) and the `Item`s on them.
  #
  # Every edit goes through `#apply` (or `#apply_json`) as one atomic,
  # validated, undoable batch of `Operation`s and advances `#revision`, so
  # widgets and hosts poll the revision each frame instead of subscribing.
  # The method names match `SceneData::AssetDocument`, so an editor document
  # kind can wrap one directly.
  class Document
    VERSION = 1

    private record Step, undo : Array(Operation), redo : Array(Operation)

    getter ruler : Ruler
    getter revision : UInt64 = 0_u64
    @tracks : Array(Track)
    @items : Array(Item)
    @undo = [] of Step
    @redo = [] of Step
    @curves = {} of String => Animation::Curve
    @curves_revision : UInt64 = UInt64::MAX
    @rows : Array(Row)? = nil
    @rows_revision : UInt64 = UInt64::MAX
    @counter = 0
    @index : Hash(String, Int32)? = nil
    @track_index : Hash(String, Track)?
    @lanes : Hash(String?, Array(Item))?
    @spans : Array(Item)?
    @keys_only = {} of String => Bool

    def keys_only?(id : String) : Bool
      @keys_only.fetch(id) { @keys_only[id] = lane(id).all?(&.kind.key?) }
    end

    private def invalidate_indexes
      @index = nil
      @track_index = nil
      @lanes = nil
      @spans = nil
      @keys_only.clear
    end

    def initialize(@ruler : Ruler = Ruler.new, tracks : Enumerable(Track) = [] of Track, items : Enumerable(Item) = [] of Item)
      @tracks = tracks.to_a
      @items = items.to_a
      canonicalize
      validate
    end

    # Reads a document written by `#tree` / `#to_json`.
    def self.from_json(source : String | JSON::Any) : self
      tree = source.is_a?(String) ? JSON.parse(source) : source
      obj = tree.as_h? || raise Error.new("invalid_value", "Timeline document must be an object")
      version = obj["version"]?.try(&.as_i?) || VERSION
      raise Error.new("invalid_value", "Unsupported timeline version #{version}", "version") unless version == VERSION
      ruler = obj["ruler"]?.try { |node| Ruler.from_json_any(node) } || Ruler.new
      tracks = (obj["tracks"]?.try(&.as_a?) || [] of JSON::Any).map { |node| Track.from_json_any(node) }
      items = (obj["items"]?.try(&.as_a?) || [] of JSON::Any).map { |node| Item.from_json_any(node) }
      new(ruler, tracks, items)
    end

    def tracks : Array(Track)
      @tracks.dup
    end

    # Replace complete, fixed-size key lanes from an external document.
    # Keep item slots stable and update just the changed indexes. Global
    # ordering is only needed for an export or a general document edit.
    @unordered = false

    def replace_key_lanes(keys : Array(Item)) : Nil
      return if keys.empty?
      grouped = keys.group_by(&.track)
      ids = Set(String).new
      lanes = @lanes ||= @items.group_by(&.track)
      index = @index ||= @items.each_with_index.to_h { |item, position| {item.id, position} }
      grouped.each do |id, values|
        original = lanes[id]?
        unless id && original && original.size == values.size && keys_only?(id)
          raise Error.new("invalid_value", "Expected complete key lane", id || "ruler")
        end
        check_key_lane(id, values, ids)
      end
      grouped.each do |id, values|
        slots = lanes[id].map { |old| index.delete(old.id) || raise "Inconsistent item index" }
        values.each_with_index do |item, i|
          @items[slots[i]] = item
          index[item.id] = slots[i]
        end
        lanes[id] = values
      end
      @unordered = true
      @undo.clear
      @redo.clear
      @revision += 1
    end

    private def check_key_lane(id, values, ids)
      values.sort_by!(&.time)
      values.each_with_index do |item, i|
        item.check
        prior = item?(item.id)
        if track?(item.id) || (prior && prior.track != id) || !ids.add?(item.id)
          raise Error.new("duplicate_id", "Conflicting key #{item.id}", id)
        end
        unless item.kind.key? && item.length == 0 && (i == 0 || values[i - 1].time < item.time)
          raise Error.new("invalid_value", "Expected distinct point keys", id)
        end
      end
    end

    private def order_items : Nil
      return unless @unordered
      @items.sort_by! { |item| {item.time, item.id} }
      @index = nil
      @unordered = false
    end

    def items : Array(Item)
      order_items
      @items.dup
    end

    def track(id : String) : Track
      track?(id) || raise Error.new("unknown_track", "No track #{id.inspect}", "tracks/#{id}")
    end

    def track?(id : String) : Track?
      (@track_index ||= @tracks.to_h { |track| {track.id, track} })[id]?
    end

    def item(id : String) : Item
      item?(id) || raise Error.new("unknown_item", "No item #{id.inspect}", "items/#{id}")
    end

    def item?(id : String) : Item?
      index = @index ||= @items.each_with_index.to_h { |item, position| {item.id, position} }
      index[id]?.try { |position| @items[position] }
    end

    # The items on *track* (`nil` for the ruler), ordered by time.
    def items_on(track : String?) : Array(Item)
      lane(track).dup
    end

    private def lane(track : String?) : Array(Item)
      (@lanes ||= @items.group_by(&.track))[track]? || [] of Item
    end

    def each_on(track : String?, & : Item ->)
      lane(track).each { |item| yield item }
    end

    # Starts are already ordered. Earlier clips and region tails can reach
    # into the window, so visit them first to preserve snap tie-breaking.
    def each_snap_candidate(from : Float64, to : Float64, & : Item ->)
      spans = @spans ||= @items.select { |item| item.length > 0 }.sort_by! { |item| {item.time, item.id} }
      spans.each do |span|
        break if span.time >= from
        yield span if span.end_time.in?(from..to)
      end
      if @unordered
        matches = [] of Item
        (@lanes ||= @items.group_by(&.track)).each_value do |items|
          i = items.bsearch_index { |item| item.time >= from } || next
          while (item = items[i]?) && item.time <= to
            matches << item
            i += 1
          end
        end
        matches.sort_by! { |item| {item.time, item.id} }.each { |item| yield item }
        return
      end
      index = @items.bsearch_index { |item| item.time >= from } || return
      while (item = @items[index]?) && item.time <= to
        yield item
        index += 1
      end
    end

    def each_key_between(track : String, from : Float64, to : Float64, & : Item ->)
      keys = lane(track)
      index = keys.bsearch_index { |key| key.time >= from } || return
      while (item = keys[index]?) && item.time <= to
        yield item
        index += 1
      end
    end

    # The tracks directly under *parent* (`nil` for top level), in order.
    def children(parent : String?) : Array(Track)
      @tracks.select { |track| track.parent == parent }
    end

    # The rows to show: tracks in tree order, skipping the children of
    # collapsed groups. Cached per revision.
    def rows : Array(Row)
      cached = @rows
      return cached if cached && @rows_revision == revision
      result = [] of Row
      groups = @tracks.group_by(&.parent)
      walk = uninitialized Proc(String?, Int32, Nil)
      walk = ->(parent : String?, depth : Int32) do
        groups[parent]?.try &.each do |track|
          result << Row.new(track, depth)
          walk.call(track.id, depth + 1) if track.group && !track.collapsed
        end
        nil
      end
      walk.call(nil, 0)
      @rows_revision = revision
      @rows = result
    end

    # The curve formed by the keys on *track*. Cached per revision.
    def curve(track : String) : Animation::Curve
      if @curves_revision != revision
        @curves.clear
        @curves_revision = revision
      end
      @curves[track] ||= Animation::Curve.new(items_on(track).select(&.kind.key?).map(&.curve_key))
    end

    # Whether *track* or one of its groups is muted.
    def muted?(track : String) : Bool
      lineage(track).any?(&.muted)
    end

    # Whether *track* or one of its groups is locked. Locked items can't be
    # selected or edited from the widgets.
    def locked?(track : String?) : Bool
      return false unless track
      lineage(track).any?(&.locked)
    end

    # Whether *track* plays: it isn't muted, and when any track is soloed it
    # is soloed itself or sits under a soloed group.
    def active?(track : String) : Bool
      return false if muted?(track)
      return true unless @tracks.any?(&.solo)
      lineage(track).any?(&.solo)
    end

    # The end of the last item, or 0.
    def end_time : Float64
      @items.max_of?(&.end_time) || 0.0
    end

    # A fresh id starting with *prefix* (`"k1"`, `"k2"`…).
    def next_id(prefix : String = "i") : String
      loop do
        @counter += 1
        candidate = "#{prefix}#{@counter}"
        return candidate unless item?(candidate) || track?(candidate)
      end
    end

    # The document's JSON tree.
    def tree : JSON::Any
      order_items
      JSON::Any.new({
        "version" => JSON::Any.new(VERSION.to_i64),
        "ruler"   => ruler.to_json_any,
        "tracks"  => JSON::Any.new(@tracks.map(&.to_json_any)),
        "items"   => JSON::Any.new(@items.map(&.to_json_any)),
      })
    end

    def to_json : String
      tree.to_pretty_json + "\n"
    end

    # Applies *operations* as one undoable edit and returns the operations
    # that undo it. Nothing changes if any operation fails or the result is
    # invalid. With *expected_revision*, raises `Error` (`revision_conflict`)
    # unless it matches `#revision`.
    def apply(operations : Enumerable(Operation), expected_revision : UInt64? = nil) : Array(Operation)
      if expected_revision && expected_revision != revision
        raise Error.new("revision_conflict", "Expected revision #{expected_revision}, document is at #{revision}", "revision")
      end
      ops = operations.map(&.as(Operation)).to_a
      return [] of Operation if ops.empty?
      inverse = perform(ops)
      @undo << Step.new(inverse, ops)
      @redo.clear
      inverse
    end

    # Parses and applies JSON operations; see `#apply`.
    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      apply(operations.map { |node| Operation.parse(node) }, expected_revision).map(&.to_json_any)
    end

    def can_undo? : Bool
      !@undo.empty?
    end

    def can_redo? : Bool
      !@redo.empty?
    end

    def undo : Bool
      step = @undo.pop? || return false
      redo = perform(step.undo)
      @redo << Step.new(step.undo, redo)
      true
    end

    def redo : Bool
      step = @redo.pop? || return false
      undo = perform(step.redo)
      @undo << Step.new(undo, step.redo)
      true
    end

    # Replaces the whole document with *ruler*, *tracks* and *items* as one
    # change that isn't undoable here: for a document that mirrors data
    # kept elsewhere (an editor asset document), whose own history does the
    # undoing. Clears this document's undo and redo and advances
    # `#revision`. Raises `Error`, changing nothing, if the result is invalid.
    def replace(ruler : Ruler, tracks : Enumerable(Track), items : Enumerable(Item)) : Nil
      order_items
      saved = {@ruler, @tracks, @items}
      @ruler, @tracks, @items = ruler, tracks.to_a, items.to_a
      begin
        canonicalize
        validate
      rescue error
        @ruler, @tracks, @items = saved
        invalidate_indexes
        raise error
      end
      @undo.clear
      @redo.clear
      @revision += 1
    end

    # Raises `Error` unless the tracks and items are consistent.
    def validate : Nil
      ids = Set(String).new
      @tracks.each do |track|
        raise Error.new("duplicate_id", "Duplicate track id #{track.id.inspect}", "tracks/#{track.id}") unless ids.add?(track.id)
      end
      @tracks.each do |track|
        if parent = track.parent
          owner = track?(parent) || raise Error.new("unknown_track", "Track #{track.id} has unknown parent #{parent.inspect}", "tracks/#{track.id}/parent")
          raise Error.new("invalid_value", "Track #{track.id}'s parent #{parent} is not a group", "tracks/#{track.id}/parent") unless owner.group
          lineage(track.id)
        end
      end
      @items.each do |item|
        raise Error.new("duplicate_id", "Duplicate id #{item.id.inspect}", "items/#{item.id}") unless ids.add?(item.id)
        item.check
        if (track = item.track) && !track?(track)
          raise Error.new("unknown_track", "Item #{item.id} is on unknown track #{track.inspect}", "items/#{item.id}/track")
        end
      end
      @tracks.each do |track|
        next unless track.curve
        items_on(track.id).select(&.kind.key?).each_cons_pair do |left, right|
          if left.time == right.time
            raise Error.new("invalid_value", "Keys #{left.id} and #{right.id} on curve track #{track.id} share time #{left.time}", "items/#{right.id}/time")
          end
        end
      end
    end

    # Items are kept ordered by time, then id, so a document's JSON doesn't
    # depend on the order edits happened in.
    private def canonicalize : Nil
      @items.sort_by! { |item| {item.time, item.id} }
      invalidate_indexes
    end

    private def lineage(id : String) : Array(Track)
      result = [] of Track
      current = track?(id)
      while node = current
        if result.any? { |seen| seen.id == node.id }
          raise Error.new("invalid_value", "Track #{id} is inside itself", "tracks/#{id}/parent")
        end
        result << node
        current = node.parent.try { |parent| track?(parent) }
      end
      result
    end

    private def perform(ops : Array(Operation)) : Array(Operation)
      order_items
      saved = {@ruler, @tracks.dup, @items.dup}
      inverse = [] of Operation
      begin
        ops.each do |op|
          inverse.concat(run(op).reverse)
          invalidate_indexes
        end
        canonicalize
        validate
      rescue error
        @ruler, @tracks, @items = saved
        invalidate_indexes
        raise error
      end
      @revision += 1
      inverse.reverse
    end

    private def reject_unknown(changes : Hash(String, JSON::Any), known : Hash(String, JSON::Any), path : String) : Nil
      unknown = changes.keys - known.keys
      raise Error.new("invalid_value", "Unknown field #{unknown.first}", "#{path}/#{unknown.first}") unless unknown.empty?
    end

    # Applies one operation and returns its inverse operations, in order.
    private def run(op : Operation) : Array(Operation)
      case op
      when Operation::SetRuler
        previous = ruler.to_json_any
        reject_unknown(op.changes.as_h, previous.as_h, "ruler")
        merged = previous.as_h.merge(op.changes.as_h)
        @ruler = Ruler.from_json_any(JSON::Any.new(merged))
        old = op.changes.as_h.keys.to_h { |key| {key, previous.as_h[key]? || JSON::Any.new(nil)} }
        [Operation::SetRuler.new(JSON::Any.new(old))] of Operation
      when Operation::AddTrack
        raise Error.new("duplicate_id", "Duplicate track id #{op.track.id.inspect}", "tracks/#{op.track.id}") if track?(op.track.id)
        index = (op.index || @tracks.size).clamp(0, @tracks.size)
        @tracks.insert(index, op.track)
        [Operation::RemoveTrack.new(op.track.id)] of Operation
      when Operation::RemoveTrack
        track = track(op.id)
        unless children(op.id).empty?
          raise Error.new("invalid_operation", "Track #{op.id} still has child tracks", "tracks/#{op.id}")
        end
        index = @tracks.index! { |entry| entry.id == op.id }
        removed = @items.select { |item| item.track == op.id }
        @items.reject! { |item| item.track == op.id }
        @tracks.delete_at(index)
        [Operation::AddTrack.new(track, index)] + removed.map { |item| Operation::AddItem.new(item).as(Operation) }
      when Operation::SetTrack
        track = track(op.id)
        before = track.to_json_any.as_h
        reject_unknown(op.changes, before, "tracks/#{op.id}")
        updated = Track.from_json_any(JSON::Any.new(before.merge(op.changes)))
        @tracks[@tracks.index! { |entry| entry.id == op.id }] = updated
        [Operation::SetTrack.new(op.id, op.changes.keys.to_h { |key| {key, before[key]? || JSON::Any.new(nil)} })] of Operation
      when Operation::MoveTrack
        track = track(op.id)
        index = @tracks.index! { |entry| entry.id == op.id }
        @tracks.delete_at(index)
        @tracks.insert(op.index.clamp(0, @tracks.size), track.copy_with(parent: op.parent))
        [Operation::MoveTrack.new(op.id, index, track.parent)] of Operation
      when Operation::AddItem
        raise Error.new("duplicate_id", "Duplicate id #{op.item.id.inspect}", "items/#{op.item.id}") if item?(op.item.id)
        @items << op.item
        [Operation::RemoveItem.new(op.item.id)] of Operation
      when Operation::RemoveItem
        item = item(op.id)
        @items.reject! { |entry| entry.id == op.id }
        [Operation::AddItem.new(item)] of Operation
      when Operation::SetItem
        item = item(op.id)
        before = item.to_json_any(full: true).as_h
        reject_unknown(op.changes, before, "items/#{op.id}")
        updated = Item.from_json_any(JSON::Any.new(before.merge(op.changes)))
        @items[@items.index! { |entry| entry.id == op.id }] = updated
        [Operation::SetItem.new(op.id, op.changes.keys.to_h { |key| {key, before[key]} })] of Operation
      else
        raise Error.new("invalid_operation", "Unsupported operation #{op.name}")
      end
    end
  end
end
