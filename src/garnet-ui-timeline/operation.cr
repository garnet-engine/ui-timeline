require "./track"

module Garnet::UI::Timeline
  # One typed, JSON-serializable edit of a `Document`. Applying an operation
  # returns the operations that undo it.
  #
  # | `op` | Fields |
  # | --- | --- |
  # | `set_ruler` | `ruler` (an object; fields left out keep their value) |
  # | `add_track` | `track`, optional `index` in the track list |
  # | `remove_track` | `id` (a track with no child tracks; its items go too) |
  # | `set_track` | `id`, `changes` (track fields other than `id`) |
  # | `move_track` | `id`, `index`, optional `parent` |
  # | `add_item` | `item` |
  # | `remove_item` | `id` |
  # | `set_item` | `id`, `changes` (item fields other than `id`) |
  abstract struct Operation
    # The operation's `op` name.
    abstract def name : String

    # The operation's JSON, including `op`.
    abstract def to_json_any : JSON::Any

    # Parses one operation, raising `Error` (`invalid_operation`) for an
    # unknown `op` or missing fields.
    def self.parse(node : JSON::Any) : Operation
      obj = node.as_h? || raise Error.new("invalid_operation", "Operation must be an object")
      name = obj["op"]?.try(&.as_s?) || raise Error.new("invalid_operation", "Operation requires op")
      id = -> { Fields.string(obj, "id", name) }
      changes = -> do
        obj["changes"]?.try(&.as_h?) || raise Error.new("invalid_operation", "#{name} requires changes object", "#{name}/changes")
      end
      index = ->(default : Int32?) do
        raw = obj["index"]?
        raw ? (raw.as_i? || raise Error.new("invalid_operation", "#{name} index must be an integer", "#{name}/index")) : default
      end
      case name
      when "set_ruler" then SetRuler.new(obj["ruler"]? || raise Error.new("invalid_operation", "set_ruler requires ruler"))
      when "add_track"
        AddTrack.new(Track.from_json_any(obj["track"]? || raise Error.new("invalid_operation", "add_track requires track")), index.call(nil))
      when "remove_track" then RemoveTrack.new(id.call)
      when "set_track"    then SetTrack.new(id.call, changes.call)
      when "move_track"
        MoveTrack.new(id.call, index.call(nil) || raise(Error.new("invalid_operation", "move_track requires index")),
          Fields.optional_string(obj, "parent", name))
      when "add_item"    then AddItem.new(Item.from_json_any(obj["item"]? || raise Error.new("invalid_operation", "add_item requires item")))
      when "remove_item" then RemoveItem.new(id.call)
      when "set_item"    then SetItem.new(id.call, changes.call)
      else
        raise Error.new("invalid_operation", "Unknown timeline operation #{name.inspect}", "op")
      end
    end

    # JSON Schema of one operation (a `oneOf` over every `op`).
    def self.schema : JSON::Any
      object = ->(name : String, required : Array(String), properties : Hash(String, JSON::Any)) do
        props = {"op" => JSON::Any.new({"const" => JSON::Any.new(name)})}
        props.merge!(properties)
        JSON::Any.new({
          "type"       => JSON::Any.new("object"),
          "required"   => JSON::Any.new((["op"] + required).map { |field| JSON::Any.new(field) }),
          "properties" => JSON::Any.new(props),
        })
      end
      typed = ->(type : String) { JSON::Any.new({"type" => JSON::Any.new(type)}) }
      nullable_string = JSON::Any.new({"type" => JSON::Any.new([JSON::Any.new("string"), JSON::Any.new("null")])})
      JSON::Any.new({
        "oneOf" => JSON::Any.new([
          object.call("set_ruler", ["ruler"], {"ruler" => typed.call("object")}),
          object.call("add_track", ["track"], {"track" => typed.call("object"), "index" => typed.call("integer")}),
          object.call("remove_track", ["id"], {"id" => typed.call("string")}),
          object.call("set_track", ["id", "changes"], {"id" => typed.call("string"), "changes" => typed.call("object")}),
          object.call("move_track", ["id", "index"], {"id" => typed.call("string"), "index" => typed.call("integer"), "parent" => nullable_string}),
          object.call("add_item", ["item"], {"item" => typed.call("object")}),
          object.call("remove_item", ["id"], {"id" => typed.call("string")}),
          object.call("set_item", ["id", "changes"], {"id" => typed.call("string"), "changes" => typed.call("object")}),
        ]),
      })
    end

    # :nodoc:
    def self.json(name : String, fields : Hash(String, JSON::Any)) : JSON::Any
      JSON::Any.new({"op" => JSON::Any.new(name)}.merge(fields))
    end

    # Changes the ruler. `changes` holds only the fields to change.
    struct SetRuler < Operation
      getter changes : JSON::Any

      def initialize(@changes : JSON::Any)
        raise Error.new("invalid_operation", "set_ruler ruler must be an object", "set_ruler/ruler") unless @changes.as_h?
      end

      def name : String
        "set_ruler"
      end

      def to_json_any : JSON::Any
        Operation.json(name, {"ruler" => changes})
      end
    end

    # Inserts a track at *index* (appended when `nil`).
    struct AddTrack < Operation
      getter track : Track
      getter index : Int32?

      def initialize(@track : Track, @index : Int32? = nil)
      end

      def name : String
        "add_track"
      end

      def to_json_any : JSON::Any
        fields = {"track" => track.to_json_any}
        index.try { |value| fields["index"] = JSON::Any.new(value.to_i64) }
        Operation.json(name, fields)
      end
    end

    # Removes a track that has no child tracks, with its items.
    struct RemoveTrack < Operation
      getter id : String

      def initialize(@id : String)
      end

      def name : String
        "remove_track"
      end

      def to_json_any : JSON::Any
        Operation.json(name, {"id" => JSON::Any.new(id)})
      end
    end

    # Changes some fields of a track.
    struct SetTrack < Operation
      getter id : String
      getter changes : Hash(String, JSON::Any)

      def initialize(@id : String, @changes : Hash(String, JSON::Any))
        raise Error.new("invalid_operation", "set_track cannot change id", "set_track/changes/id") if @changes.has_key?("id")
      end

      def name : String
        "set_track"
      end

      def to_json_any : JSON::Any
        Operation.json(name, {"id" => JSON::Any.new(id), "changes" => JSON::Any.new(changes)})
      end
    end

    # Moves a track to *index* in the track list and under *parent*.
    struct MoveTrack < Operation
      getter id : String
      getter index : Int32
      getter parent : String?

      def initialize(@id : String, @index : Int32, @parent : String? = nil)
      end

      def name : String
        "move_track"
      end

      def to_json_any : JSON::Any
        Operation.json(name, {"id" => JSON::Any.new(id), "index" => JSON::Any.new(index.to_i64), "parent" => JSON::Any.new(parent)})
      end
    end

    # Adds an item.
    struct AddItem < Operation
      getter item : Item

      def initialize(@item : Item)
      end

      def name : String
        "add_item"
      end

      def to_json_any : JSON::Any
        Operation.json(name, {"item" => item.to_json_any})
      end
    end

    # Removes an item.
    struct RemoveItem < Operation
      getter id : String

      def initialize(@id : String)
      end

      def name : String
        "remove_item"
      end

      def to_json_any : JSON::Any
        Operation.json(name, {"id" => JSON::Any.new(id)})
      end
    end

    # Changes some fields of an item, including `track` to move it to
    # another track.
    struct SetItem < Operation
      getter id : String
      getter changes : Hash(String, JSON::Any)

      def initialize(@id : String, @changes : Hash(String, JSON::Any))
        raise Error.new("invalid_operation", "set_item cannot change id", "set_item/changes/id") if @changes.has_key?("id")
      end

      def name : String
        "set_item"
      end

      def to_json_any : JSON::Any
        Operation.json(name, {"id" => JSON::Any.new(id), "changes" => JSON::Any.new(changes)})
      end
    end
  end
end
