require "./spec_helper"

private def scene_document : TL::Document
  TL::Document.new(TL::Ruler.new(frame_rate: 10.0, duration: 6.0), [
    TL::Track.new("hero", "Hero", group: true),
    TL::Track.new("x", "X", parent: "hero", curve: true),
    TL::Track.new("anim", "Animation", parent: "hero"),
    TL::Track.new("audio", "Audio"),
  ], [
    TL::Item.new("k1", :key, "x", 0.5, value: 0.0),
    TL::Item.new("k2", :key, "x", 1.5, value: 1.0),
    TL::Item.new("c1", :clip, "anim", 1.0, 1.0, source_length: 4.0, label: "walk"),
    TL::Item.new("c2", :clip, "audio", 3.0, 1.0),
    TL::Item.new("m1", :marker, nil, 4.0, label: "cue"),
  ])
end

# A driven timeline: 100 px per second, starting at 0.
private class Harness
  getter view : TL::TimelineView
  getter driver : Garnet::UI::TestDriver

  def initialize(document = scene_document)
    @view = TL::TimelineView.new(document, timeline_font, axis: TL::TimeAxis.new(100.0, 0.0))
    @driver = Garnet::UI::TestDriver.new(@view.entity, 900_f32, 300_f32)
    @driver.refresh # paint once so the view knows its size
    @driver.refresh
  end

  def document : TL::Document
    view.document
  end

  # The window position of a point local to the node with *test_id*.
  def at(test_id : String, x : Number, y : Number) : Tuple(Float32, Float32)
    node = driver.frame.accessibility.find { |entry| entry.test_id == test_id } || raise "No #{test_id}"
    {node.bounds.x + x.to_f32, node.bounds.y + y.to_f32}
  end

  # The window center of item *id* in the lanes.
  def item(id : String, dx : Number = 0) : Tuple(Float32, Float32)
    x, y, w, h = view.item_bounds(id) || raise "#{id} is not shown"
    at("timeline-lanes", x + w / 2 + dx, y + h / 2)
  end

  # Modifiers held during the following pointer gestures.
  property modifiers : Garnet::Input::Modifiers = Garnet::Input::Modifiers::None

  def drag(from : Tuple(Float32, Float32), to : Tuple(Float32, Float32)) : Nil
    driver.router.modifiers = modifiers
    driver.router.move(*from)
    driver.router.down
    driver.router.move((from[0] + to[0]) / 2, (from[1] + to[1]) / 2)
    driver.router.move(*to)
    driver.router.up
    driver.refresh
  end

  def click(point : Tuple(Float32, Float32)) : Nil
    driver.router.modifiers = modifiers
    driver.pointer_click(*point)
  end

  # Presses *key* with *modifiers* as a host routes it; the widget must claim it.
  def press(key : Garnet::Input::Key, modifiers : Garnet::Input::Modifiers = Garnet::Input::Modifiers::None) : Nil
    driver.press(key, modifiers).should be_true
  end

  def close : Nil
    driver.close
  end
end

describe TL::TimelineView do
  it "targets the pressed key for context actions and keeps selected groups intact" do
    harness = Harness.new
    widget = harness.view
    router = harness.driver.router
    router.move(*harness.item("k2"))
    router.context_menu.should be_false
    selections = [] of Array(String)
    widget.on_context_menu = ->(_node : Garnet::Entity, _x : Float32, _y : Float32) { selections << widget.selection.ids.to_a; nil }
    router.context_menu.should be_true
    widget.selection.set(["k1", "k2"])
    router.context_menu.should be_true
    selections.should eq([["k2"], ["k1", "k2"]])
  ensure
    harness.try &.close
  end

  it "shows track headers whose buttons toggle mute, solo, lock and collapse as undoable edits" do
    harness = Harness.new
    harness.driver.frame.find(test_id: "timeline-track-anim").size.should eq(1)
    harness.driver.click(test_id: "timeline-track-audio-mute")
    harness.document.track("audio").muted.should be_true
    harness.driver.click(test_id: "timeline-track-anim-solo")
    harness.document.active?("audio").should be_false
    harness.driver.click(test_id: "timeline-track-anim-lock")
    harness.document.locked?("anim").should be_true

    harness.driver.click(test_id: "timeline-track-hero-collapse")
    harness.driver.frame.find(test_id: "timeline-track-anim").should be_empty
    harness.view.item_bounds("c1").should be_nil
    harness.document.undo
    harness.driver.refresh
    harness.driver.frame.find(test_id: "timeline-track-anim").size.should eq(1)
  ensure
    harness.try &.close
  end

  it "scrubs the playhead from the ruler, snapped to frames, for the host to read" do
    harness = Harness.new
    playhead = harness.view.playhead
    revision = playhead.revision
    harness.driver.router.move(*harness.at("timeline-ruler", 10, 5))
    harness.driver.router.down
    playhead.scrubbing?.should be_true
    harness.driver.router.move(*harness.at("timeline-ruler", 233, 5))
    harness.driver.router.up
    harness.driver.refresh
    playhead.time.should be_close(2.3, 1e-9)
    playhead.scrubbing?.should be_false
    playhead.revision.should be > revision
  ensure
    harness.try &.close
  end

  it "drags a clip, snapping its edge to another item, as one undo step" do
    harness = Harness.new
    harness.drag(harness.item("c1"), harness.item("c1", 103))
    harness.view.selection.ids.should eq(["c1"])
    harness.document.item("c1").time.should eq(2.0) # its end snapped to c2's start at 3.0
    harness.document.undo
    harness.document.item("c1").time.should eq(1.0)
  ensure
    harness.try &.close
  end

  it "moves a clip to another row and trims its end against the source" do
    harness = Harness.new
    from = harness.item("c1")
    harness.drag(from, {from[0], from[1] + 24})
    harness.document.item("c1").track.should eq("audio")
    harness.document.undo

    x, y, w, h = harness.view.item_bounds("c1") || fail("c1 hidden")
    harness.drag(harness.at("timeline-lanes", x + w - 1, y + h / 2), harness.at("timeline-lanes", x + w + 51, y + h / 2))
    harness.document.item("c1").length.should be_close(1.5, 1e-9)
    harness.document.item("c1").time.should eq(1.0)
  ensure
    harness.try &.close
  end

  it "duplicates while the duplicate modifier is held and selects the copies" do
    harness = Harness.new
    harness.modifiers = Garnet::Input::Modifiers::Alt
    harness.drag(harness.item("c2"), harness.item("c2", 150))
    copies = harness.view.selection.ids
    copies.size.should eq(1)
    copies.first.should_not eq("c2")
    harness.document.item(copies.first).time.should eq(4.5)
    harness.document.item("c2").time.should eq(3.0)
  ensure
    harness.try &.close
  end

  it "box selects across rows and adds to the selection with the extend modifier" do
    harness = Harness.new
    harness.drag(harness.at("timeline-lanes", 40, 26), harness.at("timeline-lanes", 160, 30))
    harness.view.selection.ids.should eq(["k1", "k2"])
    harness.modifiers = Garnet::Input::Modifiers::Shift
    harness.click(harness.item("c2"))
    harness.view.selection.ids.should eq(["c2", "k1", "k2"])
    harness.modifiers = Garnet::Input::Modifiers::None
    harness.click(harness.at("timeline-lanes", 700, 90))
    harness.view.selection.empty?.should be_true
  ensure
    harness.try &.close
  end

  it "drags a ruler marker" do
    harness = Harness.new
    harness.drag(harness.at("timeline-ruler", 400, 19), harness.at("timeline-ruler", 452, 19))
    harness.document.item("m1").time.should be_close(4.5, 1e-9)
  ensure
    harness.try &.close
  end

  it "navigates and edits from the keyboard" do
    harness = Harness.new
    harness.click(harness.item("k1"))
    harness.press(:right)
    harness.document.item("k1").time.should be_close(0.6, 1e-9)
    harness.press(:right, Garnet::Input::Modifiers::Shift)
    harness.document.item("k1").time.should be_close(1.6, 1e-9)
    harness.press(:z, Garnet::UI.primary_modifier)
    harness.press(:tab)
    harness.view.selection.ids.should eq(["k2"])
    harness.view.playhead.time.should eq(1.5)
    harness.driver.press(:escape).should be_true
    harness.view.selection.empty?.should be_true
    harness.press(:right)
    harness.view.playhead.time.should be_close(1.6, 1e-9)
    harness.press(:down)
    harness.view.active_row.should eq(2)
    harness.press(:tab)
    harness.view.selection.ids.should eq(["c1"])
    harness.press(:d, Garnet::UI.primary_modifier)
    harness.view.selection.ids.first.should_not eq("c1")
    harness.press(:delete)
    harness.document.items.size.should eq(5)
    harness.press(:a, Garnet::UI.primary_modifier)
    harness.view.selection.size.should eq(5)
    harness.press(:end)
    harness.view.playhead.time.should eq(6.0)
    harness.view.value_text.should eq("5 selected at 6.0s")
    # Keys the timeline doesn't use are left to the application.
    harness.driver.press(:s, Garnet::UI.primary_modifier).should be_false
    harness.driver.press(:q).should be_false
    harness.driver.router.editing_text?.should be_false
  ensure
    harness.try &.close
  end

  it "ripples later items when ripple is on" do
    harness = Harness.new(TL::Document.new(TL::Ruler.new(frame_rate: 10.0), [TL::Track.new("a", "A")], [
      TL::Item.new("c1", :clip, "a", 0.0, 1.0),
      TL::Item.new("c2", :clip, "a", 1.0, 1.0),
    ]))
    harness.driver.click(test_id: "timeline-ripple")
    harness.view.ripple?.should be_true
    harness.click(harness.item("c1"))
    harness.press(:delete)
    harness.document.item("c2").time.should eq(0.0)
  ensure
    harness.try &.close
  end

  it "zooms, fits and scrolls from the toolbar and the wheel" do
    harness = Harness.new
    harness.driver.click(test_id: "timeline-zoom-in")
    harness.view.axis.pixels_per_second.should eq(200.0)
    harness.driver.click(test_id: "timeline-frame-all")
    harness.view.axis.x(6.0).should be < 720.0
    harness.driver.click(test_id: "timeline-snap")
    harness.view.snap.enabled?.should be_false

    tall = TL::Document.new(tracks: (1..30).map { |index| TL::Track.new("t#{index}", "Track #{index}") })
    scrolled = Harness.new(tall)
    point = scrolled.at("timeline-lanes", 100, 100)
    scrolled.driver.router.wheel(point[0], point[1], 48_f32)
    scrolled.driver.refresh
    scrolled.view.scroll_y.should eq(48.0)
    scrolled.driver.frame.find(test_id: "timeline-track-t1").should be_empty
    scrolled.driver.frame.find(test_id: "timeline-track-t3").size.should eq(1)
    scrolled.driver.router.modifiers = Garnet::UI.primary_modifier
    scrolled.driver.router.move(*point)
    scrolled.driver.router.wheel(point[0], point[1], -100_f32)
    scrolled.view.axis.pixels_per_second.should be > 100.0
  ensure
    harness.try &.close
    scrolled.try &.close
  end
end

describe TL::TimelineView do
  it "selects coincident events and markers on separate rows without blocking ruler scrubbing" do
    document = TL::Document.new(TL::Ruler.new(duration: 2.0), [] of TL::Track, [
      TL::Item.new("e", :marker, nil, 1.0, label: "splash", data: JSON.parse(%({"type":"event"}))),
      TL::Item.new("m", :marker, nil, 1.0, label: "crest", data: JSON.parse(%({"type":"marker"}))),
    ])
    view = TL::TimelineView.new(document, timeline_font, axis: TL::TimeAxis.new(100.0, 0.0), cue_lanes: true)
    view.cue_at(100.0, 28.0).try(&.id).should eq("e")
    view.cue_at(100.0, 45.0).try(&.id).should eq("m")
    view.cue_at(100.0, 8.0).should be_nil
  end
end

describe TL::TimelineView do
  it "seeks to a sprite exposure on the expanded frame strip" do
    sprite = Garnet::Animation::SpriteSequence.grid("hero", 32, 16, 16, 16, 2.0)
    clip = Garnet::Animation::PropertyClip.new("run", 1.0, sprite: sprite)
    harness = Harness.new(TL::ClipProjection.document(clip))
    harness.view.row_height = 72.0
    harness.driver.refresh
    harness.click(harness.item("cell:1"))
    harness.view.playhead.time.should eq(0.5)
    harness.view.selection.includes?("cell:1").should be_true
  ensure
    harness.try &.close
  end
end

describe TL::TimelineView do
  it "filters and pins without changing authored tracks and keeps hit testing aligned" do
    view = Harness.new.view
    view.organize(query: "animation", pinned: Set{"audio"})
    view.shown_rows.map(&.track.id).should eq(%w[audio hero anim])
    view.item_bounds("k1").should be_nil
    view.item_bounds("c2").try(&.[1]).should eq(0.0)
    view.selection.set(["k1"])
    view.organize(query: "", pinned: Set(String).new)
    view.focus_selection
    view.shown_rows.map(&.track.id).should eq(%w[hero x])
    view.document.revision.should eq(0)
  end

  it "includes earlier spans ending in the snap window and drops stale ends on undo" do
    doc = scene_document
    hits = [] of String
    doc.each_snap_candidate(1.99, 2.01) { |item| hits << item.id }
    hits.should eq(["c1"])
    doc.apply([TL::Operation::SetItem.new("c1", {"time" => JSON::Any.new(8.0)})] of TL::Operation)
    hits.clear
    doc.each_snap_candidate(8.99, 9.01) { |item| hits << item.id }
    hits.should eq(["c1"])
    doc.undo.should be_true
    hits.clear
    doc.each_snap_candidate(8.99, 9.01) { |item| hits << item.id }
    hits.should be_empty
  end

  it "indexes a large clip and restricts key traversal to the visible interval" do
    tracks = Array.new(500) { |i| TL::Track.new(i.to_s, "Track #{i}", curve: true) }
    items = tracks.flat_map { |track| Array.new(100) { |num| TL::Item.new("#{track.id}:#{num}", :key, track.id, num.to_f64, value: 0.0) } }
    doc = TL::Document.new(TL::Ruler.new(duration: 100.0), tracks, items)
    ids = [] of String
    doc.each_key_between("499", 10.5, 12.0) { |key| ids << key.id }
    ids.should eq(%w[499:11 499:12])
    doc.items_on("499").clear
    doc.items_on("499").size.should eq(100)
    harness = Harness.new(doc)
    harness.view.select_box(101.0, 2.0, 99.0, 1.0)
    harness.view.selection.ids.should eq(["0:1"])
    harness.view.select_box(-80.0, -10.0, 500.0, -1.0)
    harness.view.selection.empty?.should be_true
    if ENV["GARNET_ANIMATION_BENCH"]?
      times = Array.new(100) do |i|
        start = Time.instant
        harness.view.playhead.time = i / 15
        harness.driver.refresh
        (Time.instant - start).total_milliseconds
      end.sort!
      puts({tracks: tracks.size, keys: items.size, refresh_p50_ms: times[49], refresh_p95_ms: times[94]}.to_json)
      harness.view.playhead.time.should eq(99 / 15)
      start = harness.item("0:1")
      harness.driver.router.move(*start)
      harness.driver.router.down
      drag = Array.new(100) do |i|
        now = Time.instant
        harness.driver.router.move(start[0] + i / 2_f32 + 4, start[1])
        harness.driver.refresh
        (Time.instant - now).total_milliseconds
      end.sort!
      harness.driver.router.up
      harness.driver.refresh
      puts({drag_p50_ms: drag[49], drag_p95_ms: drag[94]}.to_json)
      doc.item("0:1").time.should be > 1.0
    end
  ensure
    harness.try &.close
  end
end
