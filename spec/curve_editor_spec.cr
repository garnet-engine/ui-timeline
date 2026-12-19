require "./spec_helper"

private def curve_document : TL::Document
  TL::Document.new(TL::Ruler.new(frame_rate: 10.0), [
    TL::Track.new("size", "Size", curve: true),
    TL::Track.new("alpha", "Alpha", curve: true, color: "#ff8800"),
    TL::Track.new("clips", "Clips"),
  ], [
    TL::Item.new("a", :key, "size", 0.0, value: 0.0),
    TL::Item.new("b", :key, "size", 1.0, value: 1.0),
    TL::Item.new("c", :key, "size", 2.0, value: 0.0),
    TL::Item.new("d", :key, "alpha", 0.5, value: 0.5, interpolation: :linear),
    TL::Item.new("e", :key, "clips", 0.0),
  ])
end

private class CurveHarness
  getter editor : TL::CurveEditor
  getter driver : Garnet::UI::TestDriver

  def initialize
    @editor = TL::CurveEditor.new(curve_document, timeline_font)
    @driver = Garnet::UI::TestDriver.new(@editor.entity, 900_f32, 400_f32)
    @driver.refresh
    @editor.frame_all
    @driver.refresh
  end

  def document : TL::Document
    editor.document
  end

  def at(x : Number, y : Number) : Tuple(Float32, Float32)
    node = driver.frame.accessibility.find { |entry| entry.test_id == "curve-editor-plot" } || raise "No plot"
    {node.bounds.x + x.to_f32, node.bounds.y + y.to_f32}
  end

  def key(id : String) : Tuple(Float32, Float32)
    x, y = editor.key_position(id) || raise "#{id} is not shown"
    at(x, y)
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

  # Presses *key* with *modifiers* as a host routes it; the widget must claim it.
  def press(key : Garnet::Input::Key, modifiers : Garnet::Input::Modifiers = Garnet::Input::Modifiers::None) : Nil
    driver.press(key, modifiers).should be_true
  end

  def close : Nil
    driver.close
  end
end

describe TL::CurveEditor do
  it "targets the pressed key for context actions and keeps selected groups intact" do
    harness = CurveHarness.new
    widget = harness.editor
    router = harness.driver.router
    router.move(*harness.key("b"))
    router.context_menu.should be_false
    selections = [] of Array(String)
    widget.on_context_menu = ->(_node : Garnet::Entity, _x : Float32, _y : Float32) { selections << widget.selection.ids.to_a; nil }
    router.context_menu.should be_true
    widget.selection.set(["a", "b"])
    router.context_menu.should be_true
    selections.should eq([["b"], ["a", "b"]])
  ensure
    harness.try &.close
  end

  it "shows only curve tracks and frames all keys inside the plot" do
    harness = CurveHarness.new
    harness.editor.tracks.should eq(["size", "alpha"])
    harness.editor.key_position("e").should be_nil
    {"a", "b", "c", "d"}.each do |id|
      x, y = harness.editor.key_position(id) || fail("#{id} hidden")
      x.should be >= 0
      y.should be >= 0
      x.should be <= 900
      y.should be <= 374
    end
    harness.editor.tracks = ["alpha"]
    harness.editor.key_position("a").should be_nil
  ensure
    harness.try &.close
  end

  it "drags keys in time and value with frame and value snapping as one undo step" do
    harness = CurveHarness.new
    harness.editor.snap.value_step = 0.25
    axis = harness.editor.value_axis
    from = harness.key("b")
    to = {from[0] + (0.42 * harness.editor.time_axis.pixels_per_second).to_f32, from[1] - (0.3 * axis.pixels_per_unit).to_f32}
    harness.drag(from, to)
    key = harness.document.item("b")
    key.time.should be_close(1.4, 1e-9)
    key.value.should be_close(1.25, 1e-9)
    harness.document.undo
    harness.document.item("b").value.should eq(1.0)
  ensure
    harness.try &.close
  end

  it "applies external interpolation and tangent controls to the selected key" do
    harness = CurveHarness.new
    harness.driver.pointer_click(*harness.key("b"))
    harness.editor.apply_interpolation(:constant).should be_true
    harness.document.item("b").interpolation.constant?.should be_true
    harness.editor.apply_tangent_mode(:flat).should be_true
    harness.document.item("b").tangent_mode.flat?.should be_true
  ensure
    harness.try &.close
  end

  it "sets interpolation and tangent modes on the selection from the toolbar" do
    harness = CurveHarness.new
    harness.driver.pointer_click(*harness.key("b"))
    harness.editor.selection.ids.should eq(["b"])
    harness.driver.click(test_id: "curve-editor-tangent-flat")
    harness.document.item("b").tangent_mode.flat?.should be_true
    harness.driver.click(test_id: "curve-editor-interpolation-constant")
    harness.document.item("b").interpolation.constant?.should be_true
    harness.document.curve("size").sample(1.5).should eq(1.0)
  ensure
    harness.try &.close
  end

  it "drags a tangent handle into an aligned, weighted tangent" do
    harness = CurveHarness.new
    harness.driver.pointer_click(*harness.key("a"))
    hx, hy = harness.editor.handle_position("a", :out) || fail("no handle")
    target_time = 0.5
    target_value = 1.0
    to = harness.at(harness.editor.time_axis.x(target_time), harness.editor.value_axis.y(target_value))
    harness.drag(harness.at(hx, hy), to)
    key = harness.document.item("a")
    key.tangent_mode.aligned?.should be_true
    key.out_weight.should be_close(0.5, 0.02)
    key.out_slope.should be_close(2.0, 0.1)
  ensure
    harness.try &.close
  end

  it "box selects, nudges from the keyboard, deletes and frames the selection" do
    harness = CurveHarness.new
    harness.editor.tracks = ["size"]
    harness.editor.frame_all
    harness.driver.refresh
    a = harness.key("a")
    b = harness.key("b")
    harness.drag({a[0] - 10, b[1] - 10}, {b[0] + 10, a[1] + 10})
    harness.editor.selection.ids.should eq(["a", "b"])
    harness.press(:up)
    harness.document.item("a").value.should be > 0.0
    harness.press(:right)
    harness.document.item("b").time.should be_close(1.1, 1e-9)
    harness.press(:end)
    xb, _ = harness.editor.key_position("b") || fail("b hidden")
    xb.should be_close(876.0, 1.0)
    harness.press(:delete)
    harness.document.item?("a").should be_nil
    harness.press(:z, Garnet::UI.primary_modifier)
    harness.document.item?("a").should_not be_nil
    harness.press(:tab)
    harness.editor.selection.ids.should eq(["c"])
    harness.editor.playhead.time.should eq(2.0)
    harness.editor.value_text.should eq("1 keys selected")
    harness.driver.press(:escape).should be_true
    harness.editor.selection.empty?.should be_true
  ensure
    harness.try &.close
  end
end

describe TL::CurveEditor do
  it "normalizes unrelated units on screen and keeps reference curves out of the document" do
    harness = CurveHarness.new
    editor = harness.editor
    document = harness.document
    document.apply([TL::Operation::SetItem.new("b", {"value" => JSON::Any.new(250.0)})] of TL::Operation)
    revision = document.revision
    editor.normalized = true
    editor.capture_ghost(TL::Document.new(TL::Ruler.new, [TL::Track.new("size", "Group")]))
    editor.ghost?.should be_false
    editor.capture_ghost(curve_document)
    editor.ghost?.should be_true
    editor.capture_ghost
    editor.ghost?.should be_true
    harness.driver.refresh
    high = editor.key_position("b") || fail "Missing high key"
    low = editor.key_position("a") || fail "Missing low key"
    middle = editor.key_position("d") || fail "Missing constant key"
    middle[1].should be_close((low[1] + high[1]) / 2, 0.01)
    editor.clear_ghost
    editor.ghost?.should be_false
    editor.normalized = false
    document.item("b").value.should eq(250.0)
    document.revision.should eq(revision)
  end
end
