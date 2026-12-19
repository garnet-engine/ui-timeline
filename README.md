# Garnet UI Timeline

`garnet-ui-timeline` provides the timeline, dopesheet and curve-editor
widgets that editor modes share (Animation, Cinematics, Music, Sound Lab,
VFX, Controls & Feel), on top of `garnet-ui`, with a headless model you can
drive and test without any widgets. Curve math comes from
`garnet-animation` (`Animation::Curve`).

```crystal
require "garnet-ui-timeline"

alias TL = Garnet::UI::Timeline

doc = TL::Document.new(TL::Ruler.new(frame_rate: 30.0, tempo: 120.0), [
  TL::Track.new("hero", "Hero", group: true),
  TL::Track.new("x", "Position X", parent: "hero", curve: true),
  TL::Track.new("clips", "Clips", parent: "hero"),
], [
  TL::Item.new("k1", :key, "x", 0.0, value: 0.0),
  TL::Item.new("k2", :key, "x", 1.0, value: 4.0, tangent_mode: :flat),
  TL::Item.new("walk", :clip, "clips", 0.0, 2.0, source_length: 1.0, loop: true, label: "walk"),
])

timeline = TL::TimelineView.new(doc, font)
curves = TL::CurveEditor.new(doc, font, selection: timeline.selection, playhead: timeline.playhead)
panel << timeline.entity

# Each frame, read the playhead (the widgets update themselves before layout):
sample = doc.curve("x").sample(timeline.playhead.time)
```

## The model

- **`Ruler`:** frame rate, tempo and meter, the time display (seconds,
  frames, or bars and beats), the duration, frame and beat snapping, labels
  and zoom-dependent `ticks`.
- **`Track`:** an id, name and host-defined `kind`, an optional `parent`
  group (`group: true` tracks can collapse), `muted`, `solo` and `locked`
  flags, a `color` and free `data`. On a `curve: true` track the keys form
  one curve.
- **`Item`:** a `Key` (value, interpolation, tangent mode, weighted
  slopes), a `Clip` (start, length, source `offset` as the trim in,
  `source_length` for the trim out, `loop`), a `Marker` or a `Region`.
  Markers and regions with no track sit on the ruler.
- **`Document`:** tracks and items, with `#apply` / `#apply_json` taking a
  batch of `Operation`s atomically (validated, rolled back on error,
  guarded by an optional expected revision), returning the inverse batch,
  and recording undo and redo. `#revision` advances on every change, so
  widgets and hosts poll it instead of subscribing. `#rows` (visible rows,
  honoring collapsed groups), `#curve(track)` (cached per revision),
  `#active?` (mute and solo), `#locked?` and `#tree` / `.from_json` round
  out the read side. The method names match `SceneData::AssetDocument`, so
  an editor document kind can wrap a `Document` directly.
- **`Operation`:** `set_ruler`, `add_track`, `remove_track`, `set_track`,
  `move_track`, `add_item`, `remove_item` and `set_item` (partial field
  changes). `Operation.schema` is their JSON Schema. Errors are
  `Timeline::Error` with a stable `code` and a `path`.
- **`Edits`:** builds batches for common edits: `move` (with row changes
  and ripple), `trim_start` and `trim_end` (respecting the source and
  loops), `duplicate`, `remove` (with ripple), `key`, `interpolation`,
  `tangent_mode` (baking slopes when switching to aligned or free),
  `tangent` (from a handle drag) and `remove_track` (a whole group).
  Locked tracks are skipped.
- **`Selection`, `Playhead`, `TimeAxis`, `ValueAxis`:** view state with
  their own revisions. The host reads `Playhead#time` each frame;
  `#scrubbing?` is true during a scrub.
- **`SnapSettings`:** item edges, markers and the playhead attract within
  a pixel threshold; otherwise times quantize to frames or beats. A
  `value_step` snaps curve values.

`require "garnet-ui-timeline/model"` loads only the model.

## The widgets

`TimelineView` has a toolbar (snap, ripple, zoom, fit), track headers with
collapse, mute, solo and lock buttons, a ruler that scrubs the playhead and
drags ruler markers, and lanes where you click, box select, drag (between
rows too), trim clip and region edges, and duplicate. `CurveEditor` plots
the curve tracks with tangent handles, drags keys in time and value, drags
handles, box selects, frames everything or the selection, and sets
interpolation (constant, linear, Bezier) and tangent modes (auto, flat,
linear, aligned, free). Pass the same `Selection` and `Playhead` to both to
switch between them.

Each drag previews without touching the document and commits one undoable
`apply` on release. Modifiers come with the UI pointer events: Shift or
⌘/Ctrl toggles items and adds box selections, Alt-drag duplicates in the
timeline, and ⌘/Ctrl-wheel zooms. Both widgets take keys as a
`UI::KeyInputHandler` when focused (arrows nudge, Tab steps through items,
Delete, ⌘/Ctrl-A, -D, -Z, -Shift-Z, Escape; their docs list the keys); keys
they don't use reach the application's shortcuts. `TimelineView` rebuilds
its header rows from a `UI::BeforeLayout` hook, so hosts don't call `sync`
each frame (it stays public for an immediate rebuild).

Nodes carry semantic test ids (`timeline-lanes`, `timeline-ruler`,
`timeline-track-<id>-mute`, `curve-editor-plot`,
`curve-editor-tangent-flat`, …) for `UI::TestDriver` and the editor's
accessibility tree. `TimelineView#item_bounds` and
`CurveEditor#key_position` / `#handle_position` give the drawn positions
of painted items.

## Hosts that keep the data elsewhere

By default each widget applies its gestures to its `Document` and undoes
there. An editor mode whose real data lives in an asset document sets
`on_edit` (each gesture's batch of operations), `on_undo` and `on_redo`
(⌘/Ctrl-Z, -Shift-Z) on `TimelineView` and `CurveEditor`, writes the edit
to its own document, and refreshes the mirrored timeline `Document` with
`Document#replace`, which swaps the contents as one revision without
recording undo. Both widgets copy, cut and paste their selection
(`Edits.copy` / `Edits.paste`, clipboard JSON with relative times, pasted
at the playhead with fresh ids).

### Property clips

`ClipProjection` (in `garnet-ui-timeline/property_clip`) shows an
`Animation::PropertyClip` (`.anim.json`) as a document and reads it back:

- a curve track per clip track, or a group with an `x`/`y`/`z`/`w` curve
  track per value component;
- a key per keyframe and component (`key:<path>/<n>@<time>`) with its value,
  interpolation and tangent (named eases show as the matching Bezier);
- events and named markers as ruler markers.

`ClipProjection.clip(document, base)` keeps keyframes whole: moving or
removing one component's key moves or removes the keyframe, a key added on
one component samples the others, and keys left untouched keep their
easing. Unchanged numeric tracks retain their identity. Trimming or reordering
sprite cells preserves the sheet’s direction and attachment mappings.
`ClipProjection.load` refreshes a mirror after the clip changes,
`follow` carries a selection across that reload, and `key_ref` names the
keyframe a key shows.

## Development

```sh
shards install
crystal spec
```

The specs cover the operations and their inverses, edits, snapping and
ruler ticks, and drive both widgets with `UI::TestDriver`.

Pass `cue_lanes: true` to TimelineView to show separate time, event and
marker rows. Cues at the same time remain independently selectable and the
time row stays available for scrubbing. ClipProjection preserves held JSON
values when retiming keys and pasting them on a held track.

### Comparing curves and timing events

Set `CurveEditor#normalized = true` to fit each channel into a common 0–1
display range. Key and tangent drags convert back to authored units. Use
`capture_ghost` to freeze the visible curves for comparison, and
`clear_ghost` to discard the overlay when changing documents. Neither action
edits the document. Frame all to recalculate the ranges after a large edit.

Event markers can have a nonnegative length. Clip projection displays this
window on the ruler and lanes, preserving typed data, receiver and duration
when the marker moves.

Sprite clips project to a contiguous frame lane. Select a cell to seek,
trim to change its duration, drag across a neighbour to reorder, or duplicate
it with its pivot and shapes. A clip fitted to the sequence follows its new
duration. The host can assign `TimelineView#thumbnail` to return the cached
texture region to show beside each cell number.

### Large timelines

Use `TimelineView#organize(query: ..., focus: ..., pinned: ...)` to narrow
the view without editing the document. Use track IDs for focus and pins.
Pass an empty search string and nil focus to clear the filters. The visible
rows drive painting and hit testing. Key traversal uses an indexed time
interval. A 500-track, 50,000-key regression checks that a narrow interval
only visits the expected keys. This checks work bounds, not frame rate.

For cross-clip comparison, pass a second timeline document to
`CurveEditor#capture_ghost(source)`. Only matching curve tracks are copied.
The snapshot stays independent of subsequent edits to either document.
Call `clear_ghost` to hide it.

Run the specs with `GARNET_ANIMATION_BENCH=1` to measure 100 playhead
updates on a 500-track, 50,000-key timeline. The report covers UI layout and
drawing command recording, excluding GPU submission. Compare builds under
similar machine load. Drag previews visit visible lanes and changed items,
and snapping considers nearby starts plus the tails of earlier spans.

Marquee selection queries the intersecting rows and time ranges. Mixed
lanes also test earlier spans. For a release benchmark use
`GARNET_ANIMATION_BENCH=1 crystal spec --release spec/timeline_view_spec.cr`.
It reports 100 playhead refreshes and 100 routed key drag updates with
500 tracks and 50,000 keys, then verifies that the drag actually committed.
These timings exclude the native renderer and display.

For host-owned animation documents, `Document#replace_key_lanes` refreshes complete fixed-size key lanes, preserving snap order and clearing widget history like `replace`. The host owns undo.

Set `on_context_menu` on either timeline widget to receive the anchor entity and pointer coordinates after hit testing. Context-clicking a selected key preserves its group. An empty-space click clears the selection. Without a callback the host handles the event normally.
