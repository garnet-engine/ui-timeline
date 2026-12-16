require "json"
require "garnet-animation"
require "./ruler"

module Garnet::UI::Timeline
  # A row of the timeline. Group tracks hold other tracks (through their
  # `parent`) and can collapse. `kind` is free for the host (`"animation"`,
  # `"audio"`, `"camera"`…) and `data` carries its own payload. On a `curve`
  # track the keys form one `Animation::Curve` the curve editor shows.
  record Track,
    id : String,
    name : String,
    kind : String = "",
    parent : String? = nil,
    group : Bool = false,
    curve : Bool = false,
    collapsed : Bool = false,
    muted : Bool = false,
    solo : Bool = false,
    locked : Bool = false,
    color : String? = nil,
    data : JSON::Any = JSON::Any.new(nil) do
    def to_json_any : JSON::Any
      fields = {
        "id"        => JSON::Any.new(id),
        "name"      => JSON::Any.new(name),
        "kind"      => JSON::Any.new(kind),
        "parent"    => JSON::Any.new(parent),
        "group"     => JSON::Any.new(group),
        "curve"     => JSON::Any.new(curve),
        "collapsed" => JSON::Any.new(collapsed),
        "muted"     => JSON::Any.new(muted),
        "solo"      => JSON::Any.new(solo),
        "locked"    => JSON::Any.new(locked),
        "color"     => JSON::Any.new(color),
        "data"      => data,
      }
      JSON::Any.new(fields)
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h? || raise Error.new("invalid_value", "Track must be an object", "tracks")
      id = Fields.string(obj, "id", "tracks")
      raise Error.new("invalid_value", "Track id cannot be empty", "tracks/id") if id.strip.empty?
      path = "tracks/#{id}"
      new(id, Fields.string(obj, "name", path, id), Fields.string(obj, "kind", path, ""),
        Fields.optional_string(obj, "parent", path), Fields.bool(obj, "group", path), Fields.bool(obj, "curve", path),
        Fields.bool(obj, "collapsed", path), Fields.bool(obj, "muted", path), Fields.bool(obj, "solo", path),
        Fields.bool(obj, "locked", path), Fields.optional_string(obj, "color", path), obj["data"]? || JSON::Any.new(nil))
    end
  end

  # What an `Item` is.
  enum ItemKind
    # A point in time with a value; keys on a curve track form its curve.
    Key
    # A span that plays a source (an animation, a sound, a pattern) from
    # `offset`, optionally looping it.
    Clip
    # A named point in time.
    Marker
    # A named span, such as a loop range or a section.
    Region

    def span? : Bool
      clip? || region?
    end
  end

  # Something placed on a track: a key, clip, marker or region. Markers and
  # regions may have no track (`nil`), which puts them on the ruler.
  #
  # Clips play their source from `offset` (the trim in) for `length`
  # seconds. With a known `source_length`, the trim out is
  # `source_length - offset - length`; a looping clip repeats its source
  # instead.
  record Item,
    id : String,
    kind : ItemKind,
    track : String?,
    time : Float64,
    length : Float64 = 0.0,
    value : Float64 = 0.0,
    interpolation : Animation::CurveInterpolation = Animation::CurveInterpolation::Bezier,
    tangent_mode : Animation::TangentMode = Animation::TangentMode::Auto,
    in_slope : Float64 = 0.0,
    out_slope : Float64 = 0.0,
    in_weight : Float64 = 1.0 / 3.0,
    out_weight : Float64 = 1.0 / 3.0,
    offset : Float64 = 0.0,
    source_length : Float64 = 0.0,
    loop : Bool = false,
    label : String = "",
    data : JSON::Any = JSON::Any.new(nil) do
    # Where the item ends (its time for keys and point markers).
    def end_time : Float64
      time + length
    end

    # The trim out of a clip with a known, non-looping source; otherwise 0.
    def trim_out : Float64
      return 0.0 if !kind.clip? || loop || source_length <= 0
      {source_length - offset - length, 0.0}.max
    end

    # This key as an `Animation::CurveKey`.
    def curve_key : Animation::CurveKey
      Animation::CurveKey.new(time, value, interpolation, tangent_mode, in_slope, out_slope, in_weight, out_weight)
    end

    # The item's JSON. Fields that don't apply to its kind are left out
    # unless *full* is set.
    def to_json_any(full : Bool = false) : JSON::Any
      fields = {
        "id"    => JSON::Any.new(id),
        "kind"  => JSON::Any.new(kind.to_s.underscore),
        "track" => JSON::Any.new(track),
        "time"  => JSON::Any.new(time),
      }
      fields["length"] = JSON::Any.new(length) if full || kind.span? || length > 0
      if full || kind.key?
        fields["value"] = JSON::Any.new(value)
        fields["interpolation"] = JSON::Any.new(interpolation.to_s.underscore)
        fields["tangent_mode"] = JSON::Any.new(tangent_mode.to_s.underscore)
        fields["in_slope"] = JSON::Any.new(in_slope)
        fields["out_slope"] = JSON::Any.new(out_slope)
        fields["in_weight"] = JSON::Any.new(in_weight)
        fields["out_weight"] = JSON::Any.new(out_weight)
      end
      if full || kind.clip?
        fields["offset"] = JSON::Any.new(offset)
        fields["source_length"] = JSON::Any.new(source_length)
        fields["loop"] = JSON::Any.new(loop)
      end
      fields["label"] = JSON::Any.new(label) if full || !label.empty?
      fields["data"] = data if full || !data.raw.nil?
      JSON::Any.new(fields)
    end

    def self.from_json_any(node : JSON::Any) : self
      obj = node.as_h? || raise Error.new("invalid_value", "Item must be an object", "items")
      id = Fields.string(obj, "id", "items")
      raise Error.new("invalid_value", "Item id cannot be empty", "items/id") if id.strip.empty?
      path = "items/#{id}"
      kind = Fields.enum(ItemKind, obj, "kind", path, ItemKind::Key)
      item = new(id, kind, Fields.optional_string(obj, "track", path), Fields.number(obj, "time", path),
        Fields.number(obj, "length", path, 0.0), Fields.number(obj, "value", path, 0.0),
        Fields.enum(Animation::CurveInterpolation, obj, "interpolation", path, Animation::CurveInterpolation::Bezier),
        Fields.enum(Animation::TangentMode, obj, "tangent_mode", path, Animation::TangentMode::Auto),
        Fields.number(obj, "in_slope", path, 0.0), Fields.number(obj, "out_slope", path, 0.0),
        Fields.number(obj, "in_weight", path, 1.0 / 3.0), Fields.number(obj, "out_weight", path, 1.0 / 3.0),
        Fields.number(obj, "offset", path, 0.0), Fields.number(obj, "source_length", path, 0.0),
        Fields.bool(obj, "loop", path), Fields.string(obj, "label", path, ""), obj["data"]? || JSON::Any.new(nil))
      item.check
      item
    end

    # Raises `Error` unless the item's fields are consistent for its kind.
    def check : Nil
      path = "items/#{id}"
      fail = ->(field : String, message : String) { raise Error.new("invalid_value", message, "#{path}/#{field}") }
      fail.call("time", "Item time must be nonnegative") unless time >= 0
      fail.call("length", "Item length must be nonnegative") unless length >= 0
      fail.call("length", "#{kind} items have no length") if kind.key? && length != 0
      fail.call("length", "#{kind} items need a positive length") if kind.span? && length <= 0
      fail.call("track", "#{kind} items need a track") if track.nil? && (kind.key? || kind.clip?)
      fail.call("offset", "Clip offset must be nonnegative") unless offset >= 0
      fail.call("source_length", "Source length must be nonnegative") unless source_length >= 0
      if kind.clip? && !loop && source_length > 0 && offset + length > source_length + 1e-9
        fail.call("length", "Clip extends past the end of its source")
      end
      fail.call("in_weight", "Tangent weight must be within 0..1") unless 0 <= in_weight <= 1
      fail.call("out_weight", "Tangent weight must be within 0..1") unless 0 <= out_weight <= 1
    end
  end
end
