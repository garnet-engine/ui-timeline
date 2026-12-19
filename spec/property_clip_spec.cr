require "./spec_helper"

private alias A = Garnet::Animation

private def door_clip : A::PropertyClip
  A::PropertyClip.new("door", 2.0, tracks: [
    A::PropertyTrack.new("door.position", [
      A::PropertyKeyframe.new(0.0, [0.0, 0.0], "curve"),
      A::PropertyKeyframe.new(1.0, [1.0, 2.0], "ease_out"),
      A::PropertyKeyframe.new(2.0, [3.0, 0.0], "linear"),
    ]),
    A::PropertyTrack.new("door.alpha", [A::PropertyKeyframe.new(0.0, [1.0]), A::PropertyKeyframe.new(1.5, [0.0])]),
  ], events: [A::ClipEvent.new(0.5, "creak", "hinge")], markers: [A::ClipMarker.new(1.0, "open")])
end

private def track_of(clip : A::PropertyClip, path : String) : A::PropertyTrack
  clip.track?(path) || fail "No track #{path}"
end

describe TL::ClipProjection do
  it "packs trimmed cells contiguously, retaining per-frame metadata and extending the fitted clip" do
    sheet = A::SpriteSequence.grid("hero", 32, 16, 16, 16, 2.0)
    sheet.frames[0] = A::SpriteFrame.new(0, 0.5, {0.25, 0.75})
    sheet.frames.first.anchors["hand"] = {0.25, 0.25}
    sheet.attachments["rope"] = "hand"
    clip = A::PropertyClip.new("walk", 1.0, sprite: sheet)
    document = TL::ClipProjection.document(clip)
    TL::ClipProjection.clip(document, clip).to_json.should eq(clip.to_json)
    document.apply(TL::Edits.trim_end(document, "cell:0", 0.75))
    result = TL::ClipProjection.clip(document, clip)
    result.duration.should eq(1.25)
    result.sprite_pose(0.7).try(&.attachment("rope", 2.0, 2.0)).should eq({0.0, 1.0})
    result.sprite_pose(0.7).try(&.pivot).should eq({0.25, 0.75})
    result.sprite_pose(0.75).try(&.index).should eq(1)
    clip.duration.should eq(1.0)
  end

  it "retimes the full event window without losing its typed data or receiver" do
    cue = A::ClipEvent.new(0.25, "step", data: JSON.parse(%({"floor":"stone"})), duration: 0.5, receiver: "boots")
    clip = door_clip.with(events: [cue])
    document = TL::ClipProjection.document(clip)
    document.item("event:0").end_time.should eq(0.75)
    document.apply(TL::Edits.move(document, ["event:0"], 0.25))
    TL::ClipProjection.clip(document, clip).events.should eq([cue.copy_with(time: 0.5)])
  end

  it "shows tracks, components, keys, events and markers and reads an unchanged document back unchanged" do
    clip = door_clip
    document = TL::ClipProjection.document(clip)
    document.ruler.duration.should eq(2.0)
    document.rows.map(&.track.name).should eq(["door.position", "x", "y", "door.alpha"])
    document.track("track:door.position/1").curve.should be_true
    key = document.item(TL::ClipProjection.key_id("door.position", 1, 1.0))
    key.value.should eq(2.0)
    # The ease_out segment shows as a Bezier with free tangents.
    key.tangent_mode.should eq(A::TangentMode::Free)
    document.curve("track:door.position/0").sample(0.5).should be_close(track_of(clip, "door.position").sample(0.5)[0], 1e-9)
    document.items_on(nil).map(&.label).should eq(["creak", "open"])
    TL::ClipProjection.clip(document, clip).to_json.should eq(clip.to_json)
  end

  it "moves whole keyframes, removes them, adds keys and keeps untouched easings" do
    clip = door_clip
    document = TL::ClipProjection.document(clip)
    moved = TL::Edits.move(document, [TL::ClipProjection.key_id("door.position", 0, 1.0)], 0.25)
    document.apply(moved)
    result = TL::ClipProjection.clip(document, clip)
    track_of(result, "door.alpha").same?(track_of(clip, "door.alpha")).should be_true
    frames = track_of(result, "door.position").keyframes
    frames.map(&.time).should eq([0.0, 1.25, 2.0])
    frames[1].values.should eq([1.0, 2.0])
    frames[1].easing.should eq("ease_out")

    document.apply([TL::Operation::SetItem.new(TL::ClipProjection.key_id("door.position", 1, 1.0),
      {"value" => JSON::Any.new(5.0)})] of TL::Operation)
    edited = track_of(TL::ClipProjection.clip(document, clip), "door.position").keyframes[1]
    edited.values.should eq([1.0, 5.0])
    edited.easing.should eq("ease_out")

    ops, _ = TL::Edits.key(document, "track:door.alpha", 0.5, 7.0)
    document.apply(ops)
    document.apply(TL::Edits.remove(document, [TL::ClipProjection.key_id("door.position", 1, 2.0)]))
    document.apply(TL::Edits.tangent_mode(document, [TL::ClipProjection.key_id("door.position", 0, 0.0)], :flat))
    events = document.items_on(nil)
    document.apply([TL::Operation::SetItem.new(events.first.id, {"time" => JSON::Any.new(0.75)})] of TL::Operation)
    result = TL::ClipProjection.clip(document, clip)
    track_of(result, "door.alpha").keyframes.map { |frame| {frame.time, frame.values} }.should eq([{0.0, [1.0]}, {0.5, [7.0]}, {1.5, [0.0]}])
    track_of(result, "door.position").keyframes.map(&.time).should eq([0.0, 1.25])
    track_of(result, "door.position").keyframes[0].tangent(0).mode.should eq(A::TangentMode::Flat)
    result.events.map { |event| {event.time, event.name, event.payload} }.should eq([{0.75, "creak", "hinge"}])
    result.markers.map(&.name).should eq(["open"])
  end

  it "adds a keyframe from one component, sampling the others, and follows a selection across a reload" do
    clip = door_clip
    document = TL::ClipProjection.document(clip)
    ops, id = TL::Edits.key(document, "track:door.position/1", 0.5, 9.0)
    document.apply(ops)
    result = TL::ClipProjection.clip(document, clip)
    added = track_of(result, "door.position").keyframes[1]
    added.time.should eq(0.5)
    added.values[0].should be_close(track_of(clip, "door.position").sample(0.5)[0], 1e-9)
    added.values[1].should eq(9.0)

    fresh = TL::ClipProjection.document(clip)
    TL::ClipProjection.load(fresh, result)
    TL::ClipProjection.follow([id], document, fresh).should eq([TL::ClipProjection.key_id("door.position", 1, 0.5)])
    TL::ClipProjection.key_ref(fresh.item(TL::ClipProjection.key_id("door.position", 1, 0.5))).should eq(A::KeyRef.new("door.position", 0.5))
  end
end

describe "timeline host edits" do
  it "hands gestures, undo and paste to the host instead of the document" do
    clip = door_clip
    document = TL::ClipProjection.document(clip)
    view = TL::TimelineView.new(document, timeline_font, axis: TL::TimeAxis.new(100.0, 0.0))
    sent = [] of Array(TL::Operation)
    undos = 0
    view.on_edit = ->(ops : Array(TL::Operation)) { sent << ops; nil }
    view.on_undo = -> { undos += 1; nil }
    driver = Garnet::UI::TestDriver.new(view.entity, 900_f32, 300_f32)
    begin
      driver.refresh
      driver.refresh
      key = TL::ClipProjection.key_id("door.alpha", 0, 1.5)
      view.selection.set([key])
      x, y, w, h = view.item_bounds(key) || fail "key not shown"
      lanes = driver.frame.accessibility.find { |entry| entry.test_id == "timeline-lanes" } || fail "no lanes"
      driver.pointer_click(lanes.bounds.x + (x + w / 2).to_f32, lanes.bounds.y + (y + h / 2).to_f32)
      driver.press(:delete).should be_true
      sent.size.should eq(1)
      sent.first.first.should be_a(TL::Operation::RemoveItem)
      document.item?(key).should_not be_nil
      driver.press(:z, Garnet::UI.primary_modifier).should be_true
      undos.should eq(1)

      copied = ""
      view.copy_selection { |text| copied = text }.should be_true
      view.playhead.time = 0.25
      view.paste_text(copied).should be_true
      pasted = sent.last.compact_map(&.as?(TL::Operation::AddItem))
      pasted.size.should eq(1)
      pasted.first.item.time.should eq(0.25)
      view.selection.ids.should eq([pasted.first.item.id])
      view.paste_text("not json").should be_false
    ensure
      driver.close
    end
  end

  it "replaces a document's contents without recording undo" do
    document = TL::ClipProjection.document(door_clip)
    revision = document.revision
    TL::ClipProjection.load(document, door_clip.with(tracks: [] of A::PropertyTrack))
    document.revision.should eq(revision + 1)
    document.tracks.should be_empty
    document.can_undo?.should be_false
    expect_raises(TL::Error) do
      document.replace(document.ruler, [TL::Track.new("a", "A"), TL::Track.new("a", "B")], [] of TL::Item)
    end
    document.tracks.should be_empty
  end
end

describe TL::ClipProjection do
  it "retimes held sprite keys without losing the underlying asset reference" do
    track = A::PropertyTrack.new("sprite.sheet", [A::PropertyKeyframe.held(0.0, JSON::Any.new("idle")),
                                                  A::PropertyKeyframe.held(1.0, JSON::Any.new("walk"))])
    clip = door_clip.with(tracks: [track])
    document = TL::ClipProjection.document(clip)
    document.apply(TL::Edits.move(document, [TL::ClipProjection.key_id("sprite.sheet", 0, 1.0)], 0.25))
    moved = TL::ClipProjection.clip(document, clip)
    moved.held_values(1.1)["sprite.sheet"].as_s.should eq("idle")
    moved.held_values(1.25)["sprite.sheet"].as_s.should eq("walk")
  end
end
