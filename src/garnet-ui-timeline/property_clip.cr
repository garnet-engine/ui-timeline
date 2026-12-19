require "garnet-animation"
require "./document"

module Garnet::UI::Timeline
  # Shows an `Animation::PropertyClip` (`.anim.json`) as a timeline
  # `Document` and reads edits made to that document back into a clip, so a
  # `TimelineView` dopesheet and a `CurveEditor` edit property clips.
  #
  # * Each clip track becomes a curve track (`track:<path>`), or a group
  #   with one curve track per value component (`track:<path>/<n>`, named
  #   `x`, `y`, `z`, `w`) when it has several.
  # * Each keyframe becomes one key per component
  #   (`key:<path>/<n>@<time>`), carrying its value, interpolation and
  #   tangent (named eases show as the matching Bezier tangents, see
  #   `PropertyTrack#channel`).
  # * Events (`event:<index>`) and named markers (`marker:<name>`) become
  #   ruler markers labelled with their names.
  #
  # Reading back (`.clip`) keeps every keyframe together: moving one
  # component's key in time moves the keyframe, removing one removes the
  # keyframe, and a key added on one component adds a keyframe whose other
  # components take the track's values at that time. Keys whose value,
  # interpolation and tangents are untouched keep their original easing.
  #
  # ```
  # mirror = Timeline::ClipProjection.document(clip)
  # view = Timeline::TimelineView.new(mirror, font)
  # view.on_edit = ->(ops : Array(Timeline::Operation)) do
  #   mirror.apply(ops)
  #   store(Timeline::ClipProjection.clip(mirror, clip)) # into the asset document
  #   nil
  # end
  # ```
  module ClipProjection
    COMPONENT_NAMES = {"x", "y", "z", "w"}
    # Keys, events and markers closer than this (seconds) share a time.
    EPSILON = Animation::PropertyClip::TIME_EPSILON

    # A new document showing *clip*.
    def self.document(clip : Animation::PropertyClip, *, frame_rate : Float64 = 30.0) : Document
      ruler, tracks, items = contents(clip, frame_rate: frame_rate)
      Document.new(ruler, tracks, items)
    end

    # Replaces *document*'s contents with *clip* (see `Document#replace`),
    # keeping the ruler's frame rate and display.
    def self.load(document : Document, clip : Animation::PropertyClip) : Nil
      _, tracks, items = contents(clip)
      ruler = Ruler.new(document.ruler.frame_rate, document.ruler.tempo, document.ruler.beats_per_bar,
        document.ruler.display, clip.duration)
      document.replace(ruler, tracks, items)
    end

    # The ruler, tracks and items that show *clip*.
    def self.contents(clip : Animation::PropertyClip, *, frame_rate : Float64 = 30.0) : Tuple(Ruler, Array(Track), Array(Item))
      tracks = [] of Track
      items = [] of Item
      if sprite = clip.sprite
        tracks << Track.new("sprite", "Sprite frames", "sprite")
        time = 0.0
        sprite.frames.each_with_index do |frame, index|
          items << Item.new("cell:#{index}", :clip, "sprite", time, length: frame.duration,
            label: "##{frame.column + 1}", data: JSON.parse(frame.to_json))
          time += frame.duration
        end
      end
      clip.tracks.each do |track|
        if track.arity == 1
          tracks << Track.new(track_id(track.path), track.path, "property", curve: true, data: track_data(track.path, 0))
        else
          tracks << Track.new(track_id(track.path), track.path, "property", group: true, data: track_data(track.path, nil))
          track.arity.times do |component|
            tracks << Track.new(track_id(track.path, component, track.arity), component_name(component, track.arity), "property",
              parent: track_id(track.path), curve: true, data: track_data(track.path, component))
          end
        end
        track.arity.times do |component|
          curve = track.channel(component)
          track.keyframes.each_with_index do |frame, index|
            key = curve.keys[index]
            items << Item.new(key_id(track.path, component, frame.time), :key, track_id(track.path, component, track.arity),
              frame.time, value: key.value, interpolation: key.interpolation, tangent_mode: key.tangent_mode,
              in_slope: key.in_slope, out_slope: key.out_slope, in_weight: key.in_weight, out_weight: key.out_weight,
              data: key_data(track.path, component, frame.time, frame.literal))
          end
        end
      end
      clip.events.each_with_index do |event, index|
        data = event.to_json_any.as_h
        data["type"] = JSON::Any.new("event")
        items << Item.new("event:#{index}", :marker, nil, event.time, length: event.duration, label: event.name, data: JSON::Any.new(data))
      end
      clip.markers.each do |marker|
        items << Item.new("marker:#{marker.name}", :marker, nil, marker.time, label: marker.name,
          data: JSON::Any.new({"type" => JSON::Any.new("marker")}))
      end
      {Ruler.new(frame_rate: frame_rate, duration: clip.duration), tracks, items}
    end

    # The id of the timeline track of *path* (its group when *arity* > 1
    # and no *component* is given).
    def self.track_id(path : String, component : Int32? = nil, arity : Int32 = 1) : String
      component && arity > 1 ? "track:#{path}/#{component}" : "track:#{path}"
    end

    # The id of the key of component *component* of the keyframe at *time*.
    def self.key_id(path : String, component : Int32, time : Float64) : String
      "key:#{path}/#{component}@#{time.round(6)}"
    end

    # The keyframe a key item shows, as a `KeyRef` at the item's time.
    def self.key_ref(item : Item) : Animation::KeyRef?
      return unless item.kind.key?
      path = field(item.data, "path").try(&.as_s?) || return
      Animation::KeyRef.new(path, item.time)
    end

    # The track path and component a timeline track shows (component nil
    # for a group).
    def self.channel(track : Track) : Tuple(String, Int32?)?
      path = field(track.data, "path").try(&.as_s?) || return
      {path, field(track.data, "component").try(&.as_i?)}
    end

    # Ids in *fresh* (a document `.load`ed after an edit) of the items that
    # *ids* named in *edited* (the document the edit was applied to): the
    # same kind on the same track (or ruler marker label) at the same time.
    def self.follow(ids : Enumerable(String), edited : Document, fresh : Document) : Array(String)
      ids.compact_map do |id|
        item = edited.item?(id) || next
        fresh.items_on(item.track).find do |candidate|
          candidate.kind == item.kind && (candidate.time - item.time).abs < EPSILON &&
            (item.track || candidate.label == item.label)
        end.try(&.id)
      end.uniq!
    end

    # The clip *document* shows now, from *base*, the clip it was built
    # from (which keeps the name, duration, looping and anything the
    # document doesn't show). Raises `ArgumentError` when the edit makes an
    # invalid clip (an event past the end).
    def self.clip(document : Document, base : Animation::PropertyClip) : Animation::PropertyClip
      _, _, projected_items = contents(base)
      projected = projected_items.to_h { |item| {item.id, item} }
      tracks = base.tracks.compact_map { |track| read_track(document, track, projected) }
      events = [] of Animation::ClipEvent
      markers = [] of Animation::ClipMarker
      document.items_on(nil).each do |item|
        next unless item.kind.marker?
        case field(item.data, "type").try(&.as_s?)
        when "event"
          events << Animation::ClipEvent.new(item.time, item.label, field(item.data, "payload").try(&.as_s?),
            field(item.data, "data"), item.length, field(item.data, "receiver").try(&.as_s?))
        when "marker"
          markers << Animation::ClipMarker.new(item.time, item.label)
        end
      end
      result = base.with(tracks: tracks, events: events, markers: markers)
      base.sprite.try { |sprite| read_sprite(document, result, sprite) } || result
    end

    # A sheet has one contiguous sequence. Trim changes the cell's hold time,
    # moving changes its order and duplicating carries its shapes and pivot.
    private def self.read_sprite(document, clip, sprite)
      frames = document.items_on("sprite").map do |item|
        raise ArgumentError.new("Expected a sprite cell") unless item.kind.clip?
        Animation::SpriteFrame.from_json(item.data.to_json).copy_with(duration: item.length)
      end
      return clip if frames == sprite.frames
      return clip.with(sprite: nil) if frames.empty?
      edited = Animation::SpriteSequence.new(sprite.texture, sprite.columns, sprite.rows, frames, sprite.directions.dup, sprite.attachments.dup)
      fitted = (clip.duration - sprite.duration).abs < Animation::PropertyClip::TIME_EPSILON
      duration = fitted ? edited.duration : {edited.duration, clip.duration}.max
      clip.with(sprite: edited, duration: duration)
    rescue JSON::ParseException
      raise ArgumentError.new("Only sprite frames can be placed on the sprite track")
    end

    private def self.read_held_track(document : Document, track : Animation::PropertyTrack) : Animation::PropertyTrack?
      frames = document.items_on(track_id(track.path)).select(&.kind.key?).map do |item|
        literal = field(item.data, "literal") || track.held_value(item.time)
        Animation::PropertyKeyframe.held(item.time, literal)
      end
      Animation::PropertyTrack.new(track.path, frames) unless frames.empty?
    end

    private def self.read_track(document : Document, track : Animation::PropertyTrack,
                                projected : Hash(String, Item)) : Animation::PropertyTrack?
      return read_held_track(document, track) if track.held?
      arity = track.arity
      keyed = Array(Array(Item)).new(arity) do |component|
        id = track_id(track.path, component, arity)
        document.track?(id) ? document.items_on(id).select(&.kind.key?) : [] of Item
      end
      # Keep unrelated tracks by identity. The editor can then skip
      # serializing both copies of every unchanged key to produce a diff.
      return track if keyed.all? { |items| items.size == track.keyframes.size && items.all? { |item| projected[item.id]? == item } }
      # A pasted key can share its origin with the original. Preserve
      # document order within each bucket and prefer a key that stayed put.
      origins = keyed.map { |items| items.group_by { |item| origin(item) } }
      claimed = Set(String).new
      # Keyframes that stayed put go in first, so a moved or added one that
      # lands on the same time replaces them.
      stayed = {} of Int64 => Animation::PropertyKeyframe
      changed = {} of Int64 => Animation::PropertyKeyframe
      track.keyframes.each do |frame|
        parts = Array(Item).new(arity)
        origins.each do |index|
          candidates = index[frame.time]? || break
          part = candidates.find { |item| (item.time - frame.time).abs < EPSILON } || candidates.first?
          break unless part
          parts << part
        end
        next unless parts.size == arity
        parts.each { |item| claimed << item.id }
        time = parts.find { |item| (item.time - frame.time).abs >= EPSILON }.try(&.time) || frame.time
        rebuilt = rebuild(frame, parts, projected).copy_with(time: time)
        (time == frame.time ? stayed : changed)[slot(time)] = rebuilt
      end
      added = [] of Tuple(Int32, Item)
      keyed.each_with_index do |items, component|
        # Keys left of a keyframe that lost a component go with it; keys
        # the projection didn't make (added or pasted) make new keyframes.
        items.each { |item| added << {component, item} unless claimed.includes?(item.id) || projected.has_key?(item.id) }
      end
      added.group_by { |(_, item)| slot(item.time) }.each do |key, entries|
        time = entries.first[1].time
        values = track.sample(time)
        tangents = Array(Animation::KeyTangent).new(arity) { Animation::KeyTangent.new }
        entries.each do |(component, item)|
          values[component] = item.value
          tangents[component] = tangent(item)
        end
        changed[key] = Animation::PropertyKeyframe.new(time, values, easing(entries.first[1].interpolation), nil, tangents)
      end
      frames = stayed.merge(changed)
      return if frames.empty?
      Animation::PropertyTrack.new(track.path, frames.values)
    end

    # The keyframe with the values, interpolation and tangents its keys
    # hold: the original one when none of them changed.
    private def self.rebuild(frame : Animation::PropertyKeyframe, parts : Array(Item),
                             projected : Hash(String, Item)) : Animation::PropertyKeyframe
      edited = parts.select do |item|
        before = projected[item.id]? || next true
        before.value != item.value || before.interpolation != item.interpolation || tangent_changed?(item, projected)
      end
      return frame if edited.empty?
      interpolation = (edited.find { |item| item.interpolation != frame.interpolation } || parts.first).interpolation
      values = parts.map(&.value)
      retangent = edited.any? { |item| tangent_changed?(item, projected) }
      tangents = retangent ? parts.map { |item| tangent(item) } : frame.tangents
      if interpolation.bezier? && (frame.curve? || retangent || frame.interpolation != interpolation)
        Animation::PropertyKeyframe.new(frame.time, values, Animation::PropertyKeyframe::CURVE, nil, parts.map { |item| tangent(item) })
      elsif interpolation == frame.interpolation
        frame.copy_with(values: values, tangents: tangents)
      else
        Animation::PropertyKeyframe.new(frame.time, values, easing(interpolation), nil, tangents)
      end
    end

    private def self.tangent_changed?(item : Item, projected : Hash(String, Item)) : Bool
      before = projected[item.id]? || return true
      before.tangent_mode != item.tangent_mode || before.in_slope != item.in_slope || before.out_slope != item.out_slope ||
        before.in_weight != item.in_weight || before.out_weight != item.out_weight
    end

    private def self.tangent(item : Item) : Animation::KeyTangent
      Animation::KeyTangent.new(item.tangent_mode, item.in_slope, item.out_slope, item.in_weight, item.out_weight)
    end

    private def self.easing(interpolation : Animation::CurveInterpolation) : String
      case interpolation
      in .constant? then "hold"
      in .linear?   then "linear"
      in .bezier?   then Animation::PropertyKeyframe::CURVE
      end
    end

    private def self.origin(item : Item) : Float64?
      field(item.data, "origin").try { |raw| raw.as_f? || raw.as_i64?.try(&.to_f64) }
    end

    private def self.field(data : JSON::Any, key : String) : JSON::Any?
      data.as_h?.try(&.[key]?)
    end

    private def self.slot(time : Float64) : Int64
      (time / EPSILON).round.to_i64
    end

    private def self.component_name(component : Int32, arity : Int32) : String
      arity <= COMPONENT_NAMES.size ? COMPONENT_NAMES[component] : "[#{component}]"
    end

    private def self.track_data(path : String, component : Int32?) : JSON::Any
      JSON::Any.new({"path" => JSON::Any.new(path), "component" => JSON::Any.new(component.try(&.to_i64))})
    end

    private def self.key_data(path : String, component : Int32, time : Float64, literal : JSON::Any?) : JSON::Any
      data = {"path" => JSON::Any.new(path), "component" => JSON::Any.new(component.to_i64), "origin" => JSON::Any.new(time)}
      data["literal"] = literal if literal
      JSON::Any.new(data)
    end
  end
end
