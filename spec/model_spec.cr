require "./spec_helper"

private def sample_document : TL::Document
  TL::Document.new(TL::Ruler.new(frame_rate: 10.0), [
    TL::Track.new("hero", "Hero", group: true),
    TL::Track.new("x", "X", parent: "hero", curve: true),
    TL::Track.new("anim", "Animation", parent: "hero"),
    TL::Track.new("audio", "Audio"),
  ], [
    TL::Item.new("k1", :key, "x", 0.0, value: 0.0),
    TL::Item.new("k2", :key, "x", 1.0, value: 10.0),
    TL::Item.new("c1", :clip, "anim", 0.0, 2.0, source_length: 3.0),
    TL::Item.new("c2", :clip, "anim", 2.0, 1.0, source_length: 1.0),
    TL::Item.new("m1", :marker, nil, 4.0, label: "done"),
  ])
end

describe TL::Document do
  it "applies operations atomically, returns their inverse, and undoes and redoes them" do
    doc = sample_document
    original = doc.tree
    inverse = doc.apply_json([
      JSON.parse(%({"op": "set_item", "id": "k2", "changes": {"value": 4, "tangent_mode": "flat"}})),
      JSON.parse(%({"op": "add_track", "track": {"id": "fx", "name": "FX"}, "index": 0})),
      JSON.parse(%({"op": "add_item", "item": {"id": "r1", "kind": "region", "track": null, "time": 1, "length": 2, "label": "loop"}})),
      JSON.parse(%({"op": "set_ruler", "ruler": {"tempo": 90, "display": "bars"}})),
      JSON.parse(%({"op": "move_track", "id": "audio", "index": 1, "parent": "hero"})),
    ], expected_revision: 0_u64)
    doc.revision.should eq(1)
    doc.item("k2").value.should eq(4.0)
    doc.tracks.first.id.should eq("fx")
    doc.ruler.display.bars?.should be_true
    doc.track("audio").parent.should eq("hero")
    inverse.size.should eq(5)
    inverse.first["op"].should eq("move_track")

    doc.undo.should be_true
    doc.tree.should eq(original)
    doc.revision.should eq(2)
    doc.redo.should be_true
    doc.item("k2").tangent_mode.flat?.should be_true
    doc.track("audio").parent.should eq("hero")

    # Applying the returned inverse is the same as undoing.
    doc.apply_json(inverse)
    doc.tree.should eq(original)
  end

  it "rolls back a batch that fails part way and reports error codes and paths" do
    doc = sample_document
    before = doc.tree
    error = expect_raises(TL::Error) do
      doc.apply_json([
        JSON.parse(%({"op": "set_item", "id": "k1", "changes": {"value": 3}})),
        JSON.parse(%({"op": "set_item", "id": "c2", "changes": {"length": 5}})),
      ])
    end
    error.code.should eq("invalid_value")
    error.path.should eq("items/c2/length")
    doc.tree.should eq(before)
    doc.revision.should eq(0)
    doc.can_undo?.should be_false

    expect_raises(TL::Error, /share time/) { doc.apply([TL::Operation::SetItem.new("k2", {"time" => JSON::Any.new(0.0)})]) }
    conflict = expect_raises(TL::Error) { doc.apply([] of TL::Operation, expected_revision: 9_u64) }
    conflict.code.should eq("revision_conflict")
    expect_raises(TL::Error, /Unknown timeline operation/) { TL::Operation.parse(JSON.parse(%({"op": "explode"}))) }
    expect_raises(TL::Error, /Unknown field/) { doc.apply_json([JSON.parse(%({"op": "set_item", "id": "k1", "changes": {"colour": 1}}))]) }
    expect_raises(TL::Error, /child tracks/) { doc.apply([TL::Operation::RemoveTrack.new("hero")]) }
    expect_raises(TL::Error, /cannot change id/) { TL::Operation::SetTrack.new("x", {"id" => JSON::Any.new("y")}) }
  end

  it "removes a track tree with its items and restores everything on undo" do
    doc = sample_document
    before = doc.tree
    doc.apply(TL::Edits.remove_track(doc, "hero"))
    doc.tracks.map(&.id).should eq(["audio"])
    doc.items.map(&.id).should eq(["m1"])
    doc.undo
    doc.tree.should eq(before)
  end

  it "round-trips through JSON and serializes operations" do
    doc = sample_document
    copy = TL::Document.from_json(doc.to_json)
    copy.tree.should eq(doc.tree)
    op = TL::Operation::MoveTrack.new("x", 2, "hero")
    TL::Operation.parse(op.to_json_any).should eq(op)
    schema = TL::Operation.schema
    schema["oneOf"].as_a.size.should eq(8)
  end

  it "derives rows, curves and effective mute, solo and lock flags" do
    doc = sample_document
    doc.rows.map { |row| {row.track.id, row.depth} }.should eq([{"hero", 0}, {"x", 1}, {"anim", 1}, {"audio", 0}])
    doc.curve("x").sample(0.5).should be > 0.0
    doc.active?("audio").should be_true

    doc.apply([TL::Operation::SetTrack.new("hero", {"collapsed" => JSON::Any.new(true), "solo" => JSON::Any.new(true), "locked" => JSON::Any.new(true)})])
    doc.rows.map(&.track.id).should eq(["hero", "audio"])
    doc.active?("x").should be_true
    doc.active?("audio").should be_false
    doc.locked?("anim").should be_true
    doc.locked?(nil).should be_false
    doc.apply([TL::Operation::SetTrack.new("x", {"muted" => JSON::Any.new(true)})])
    doc.muted?("x").should be_true
    doc.active?("x").should be_false
  end
end

describe TL::Edits do
  it "moves items, clamps at zero and ripples later items" do
    doc = sample_document
    doc.apply(TL::Edits.move(doc, ["c1"], 0.5, ripple: true))
    doc.item("c1").time.should eq(0.5)
    doc.item("c2").time.should eq(2.5)
    doc.apply(TL::Edits.move(doc, ["c1", "c2"], -10.0))
    doc.item("c1").time.should eq(0.0)
    doc.item("c2").time.should eq(2.0)
  end

  it "moves clips between rows only when every target row accepts them" do
    doc = sample_document
    doc.apply(TL::Edits.move(doc, ["c1"], 0.0, row_offset: 1))
    doc.item("c1").track.should eq("audio")
    TL::Edits.move(doc, ["c1"], 0.0, row_offset: -3).should be_empty # would land on the group row
    TL::Edits.move(doc, ["c1"], 0.0, row_offset: 5).should be_empty
  end

  it "trims clips within their source and ripples the trim end" do
    doc = sample_document
    doc.apply(TL::Edits.trim_start(doc, "c1", 0.5))
    clip = doc.item("c1")
    {clip.time, clip.length, clip.offset}.should eq({0.5, 1.5, 0.5})
    doc.apply(TL::Edits.trim_start(doc, "c1", -4.0))
    doc.item("c1").time.should eq(0.0) # can't start before the source
    doc.apply(TL::Edits.trim_end(doc, "c1", 9.0, ripple: true))
    doc.item("c1").length.should eq(3.0) # source is 3s long
    doc.item("c1").trim_out.should eq(0.0)
    doc.item("c2").time.should eq(3.0)

    doc.apply([TL::Operation::SetItem.new("c2", {"loop" => JSON::Any.new(true)})])
    doc.apply(TL::Edits.trim_end(doc, "c2", 7.5))
    doc.item("c2").length.should eq(4.5)
    doc.apply(TL::Edits.trim_start(doc, "c2", 2.75))
    doc.item("c2").offset.should be_close(0.75, 1e-9) # looped source wraps
  end

  it "duplicates items after the selection and removes with ripple" do
    doc = sample_document
    ops, ids = TL::Edits.duplicate(doc, ["c1", "c2"])
    doc.apply(ops)
    ids.size.should eq(2)
    doc.item(ids[0]).time.should eq(3.0)
    doc.item(ids[1]).time.should eq(5.0)
    doc.apply(TL::Edits.remove(doc, ["c1"], ripple: true))
    doc.item("c2").time.should eq(0.0)
    doc.item(ids[0]).time.should eq(1.0)
  end

  it "adds keys, sets interpolation and bakes tangents" do
    doc = sample_document
    ops, id = TL::Edits.key(doc, "x", 2.0, 5.0)
    doc.apply(ops)
    doc.item(id).value.should eq(5.0)
    ops, same = TL::Edits.key(doc, "x", 2.0, 6.0)
    doc.apply(ops)
    same.should eq(id)
    doc.item(id).value.should eq(6.0)

    doc.apply(TL::Edits.interpolation(doc, ["k1"], :linear))
    doc.curve("x").sample(0.5).should be_close(5.0, 1e-9)
    before = doc.curve("x").sample(1.5)
    doc.apply(TL::Edits.tangent_mode(doc, ["k2"], :free))
    doc.item("k2").tangent_mode.free?.should be_true
    doc.curve("x").sample(1.5).should be_close(before, 1e-9)

    doc.apply(TL::Edits.tangent(doc, "k2", :out, 0.5, 1.0))
    key = doc.item("k2")
    key.out_slope.should eq(2.0)
    key.out_weight.should eq(0.5)
    key.tangent_mode.free?.should be_true
    doc.apply(TL::Edits.tangent_mode(doc, ["k2"], :auto))
    doc.apply(TL::Edits.tangent(doc, "k2", :in, -0.25, -1.0))
    key = doc.item("k2")
    key.tangent_mode.aligned?.should be_true
    {key.in_slope, key.out_slope, key.in_weight}.should eq({4.0, 4.0, 0.25})
  end

  it "leaves locked tracks alone" do
    doc = sample_document
    doc.apply([TL::Operation::SetTrack.new("anim", {"locked" => JSON::Any.new(true)})])
    TL::Edits.move(doc, ["c1"], 1.0).should be_empty
    TL::Edits.remove(doc, ["c1"]).should be_empty
    expect_raises(TL::Error, /locked/) { TL::Edits.key(doc, "anim", 1.0) }
  end
end

describe TL::Ruler do
  it "converts frames and beats and labels time in each display" do
    ruler = TL::Ruler.new(frame_rate: 24.0, tempo: 120.0, beats_per_bar: 4)
    ruler.frame(1.0).should eq(24)
    ruler.snap_frame(0.51).should be_close(12.0 / 24.0, 1e-12)
    ruler.snap_beat(0.8).should eq(1.0)
    ruler.snap_beat(0.8, 4).should eq(0.75)
    ruler.label(1.5).should eq("1.5s")
    TL::Ruler.new(display: :frames, frame_rate: 24.0).label(1.0).should eq("24")
    TL::Ruler.new(display: :bars).label(2.5).should eq("2.2")
    expect_raises(TL::Error, /Frame rate/) { TL::Ruler.new(frame_rate: 0.0) }
  end

  it "picks tick steps from the zoom and labels major ticks" do
    ruler = TL::Ruler.new
    ticks = ruler.ticks(0.0, 2.0, 100.0)
    majors = ticks.select(&.major)
    majors.map(&.time).should eq([0.0, 1.0, 2.0])
    majors.first.label.should eq("0.0s")
    ticks.size.should eq(21)
    frames = TL::Ruler.new(display: :frames, frame_rate: 10.0).ticks(0.0, 1.0, 400.0)
    frames.select(&.major).map(&.label).should eq(["0", "2", "4", "6", "8", "10"])
    bars = TL::Ruler.new(display: :bars).ticks(0.0, 4.0, 40.0)
    bars.select(&.major).map(&.label).should eq(["1.1", "2.1", "3.1"])
  end
end

describe TL::SnapSettings do
  it "prefers nearby edges, then quantizes to frames or beats" do
    doc = sample_document
    snap = TL::SnapSettings.new
    snap.snap(1.97, doc, 100.0).should eq(TL::SnapResult.new(2.0, :item))
    snap.snap(3.96, doc, 100.0).target.marker?.should be_true
    snap.snap(1.97, doc, 100.0, exclude: ["c1", "c2"]).should eq(TL::SnapResult.new(2.0, :frame))
    snap.snap(5.43, doc, 100.0).should eq(TL::SnapResult.new(5.4, :frame))
    snap.snap(5.43, doc, 100.0, playhead: 5.45).target.playhead?.should be_true
    snap.frames = false
    snap.beats = true
    snap.snap(5.6, doc, 100.0).should eq(TL::SnapResult.new(5.5, :beat))
    snap.enabled = false
    snap.snap(5.43, doc, 100.0).snapped?.should be_false
    snap.enabled = true
    snap.value_step = 0.25
    snap.snap_value(0.3).should eq(0.25)
  end
end

describe TL::Selection do
  it "tracks a revision and prunes removed items" do
    doc = sample_document
    selection = TL::Selection.new
    selection.set(["k1", "c1"])
    selection.toggle("k1")
    selection.add(["gone"])
    selection.ids.should eq(["c1", "gone"])
    revision = selection.revision
    selection.prune(doc)
    selection.ids.should eq(["c1"])
    selection.revision.should eq(revision + 1)
    selection.set(["c1"])
    selection.revision.should eq(revision + 1)
  end
end

describe TL::TimeAxis do
  it "zooms around an anchor and fits a range" do
    axis = TL::TimeAxis.new(100.0, 0.0)
    axis.zoom(2.0, 100.0)
    axis.pixels_per_second.should eq(200.0)
    axis.time(100.0).should be_close(1.0, 1e-12)
    axis.fit(2.0, 4.0, 232.0)
    axis.x(2.0).should be_close(16.0, 1e-9)
    axis.x(4.0).should be_close(216.0, 1e-9)
    values = TL::ValueAxis.new
    values.fit(0.0, 10.0, 132.0)
    values.y(10.0).should be_close(16.0, 1e-9)
    values.y(0.0).should be_close(116.0, 1e-9)
  end
end

describe TL::Document do
  it "updates a projected key lane atomically while preserving order, lookup, snapping and subsequent edits" do
    doc = sample_document
    was = doc.tree
    a, b = doc.items_on("x")
    expect_raises(TL::Error) { doc.replace_key_lanes([a, b.copy_with(id: "m1")]) }
    expect_raises(TL::Error) { doc.replace_key_lanes([a, b.copy_with(time: a.time)]) }
    doc.tree.should eq(was)
    doc.replace_key_lanes([a.copy_with(time: 3.5, id: "moved"), b])
    doc.item?("k1").should be_nil
    doc.item("moved").time.should eq(3.5)
    doc.items_on("x").map(&.time).should eq([1.0, 3.5])
    expected = TL::Document.new(doc.ruler, doc.tracks, [b, a.copy_with(time: 3.5, id: "moved"), doc.item("c1"), doc.item("c2"), doc.item("m1")])
    candidates = [doc, expected].map do |model|
      seen = [] of String
      model.each_snap_candidate(1.0, 4.0) { |item| seen << item.id }
      seen
    end
    candidates.first.should eq(candidates.last)
    doc.replace_key_lanes([a, b])
    doc.tree.should eq(was)
    doc.apply(TL::Edits.move(doc, ["k1"], 0.25))
    doc.undo.should be_true
    doc.tree.should eq(was)
  end
end
