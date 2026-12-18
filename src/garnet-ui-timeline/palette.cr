module Garnet::UI::Timeline
  # Colors the timeline and curve editor paint with.
  struct Palette
    getter background : Garnet::Color
    getter row : Garnet::Color
    getter row_alternate : Garnet::Color
    getter group_row : Garnet::Color
    getter active_row : Garnet::Color
    getter grid_minor : Garnet::Color
    getter grid_major : Garnet::Color
    getter text : Garnet::Color
    getter dim_text : Garnet::Color
    getter item : Garnet::Color
    getter clip : Garnet::Color
    getter region : Garnet::Color
    getter marker : Garnet::Color
    getter selected : Garnet::Color
    getter playhead : Garnet::Color
    getter box : Garnet::Color
    getter toggle_on : Garnet::Color
    getter toggle_off : Garnet::Color
    getter curves : Array(Garnet::Color)

    def initialize(@background = rgb(0x1d2024), @row = rgb(0x24282d), @row_alternate = rgb(0x212429),
                   @group_row = rgb(0x2c3138), @active_row = rgb(0x2f3a46), @grid_minor = rgb(0x2b3036),
                   @grid_major = rgb(0x3b424a), @text = rgb(0xd6dbe0), @dim_text = rgb(0x8a939c),
                   @item = rgb(0xc9cfd6), @clip = rgb(0x3f6e8c), @region = Garnet::Color.new(0.55_f32, 0.45_f32, 0.85_f32, 0.25_f32),
                   @marker = rgb(0xe0b04a), @selected = rgb(0xf2a33a), @playhead = rgb(0xe5484d),
                   @box = Garnet::Color.new(0.4_f32, 0.65_f32, 0.95_f32, 0.25_f32), @toggle_on = rgb(0x3d7fb0),
                   @toggle_off = rgb(0x30353b),
                   @curves = [rgb(0xe5484d), rgb(0x46a758), rgb(0x3e8ed0), rgb(0xf5d90a), rgb(0xab4aba), rgb(0x12a594)])
    end

    def self.dark : self
      new
    end

    # The color for *track*: its `color` (`"#rrggbb"`) or one of `curves` by *index*.
    def track_color(track : Track, index : Int32) : Garnet::Color
      if (text = track.color) && text.size == 7 && text.starts_with?('#') && (value = text[1..].to_i?(16))
        return Palette.rgb(value)
      end
      curves[index % curves.size]
    end

    # A color from a `0xRRGGBB` integer.
    def self.rgb(value : Int) : Garnet::Color
      Garnet::Color.new(((value >> 16) & 0xff) / 255_f32, ((value >> 8) & 0xff) / 255_f32, (value & 0xff) / 255_f32, 1_f32)
    end

    private def rgb(value : Int) : Garnet::Color
      Palette.rgb(value)
    end
  end

  # :nodoc:
  # Shared pieces of the timeline and curve-editor widgets.
  module Chrome
    alias L = Garnet::Layout

    # Text drawings by string, cleared when it grows large.
    class TextCache
      @drawings = {} of String => Graphics::Drawing

      def initialize(@family : Text::FontFamily, @size : Float32, @color : Garnet::Color)
      end

      def [](text : String) : Graphics::Drawing
        @drawings.clear if @drawings.size > 512
        @drawings[text] ||= Label.new(text, @family, @size, @color).drawing(400_f32)
      end
    end

    # A small toolbar button that runs *action* when clicked.
    def self.button(text : String, family : Text::FontFamily, palette : Palette, test_id : String,
                    role : Role = Role::Button, width : Number = 44, &action : ->) : Entity
      style = Style.new(layout: L::Style.new(width: L::Length.points(width), height: L::Length.points(20), padding: 2,
        shrink: 0), background: palette.toggle_off)
      node = Widgets.button(Label.new(text, family, 11, palette.text), style)
      node << Semantics.new(role, text, test_id: test_id)
      node[Interactive].state.on(:click) { |event| event.defer { action.call } }
      node
    end

    # Shows *on* through a toggle button's background.
    def self.toggle(node : Entity, on : Bool, palette : Palette) : Nil
      style = node[Style]
      color = on ? palette.toggle_on : palette.toggle_off
      node << Style.new(style.layout, color, style.clip?, style.visible?, style.enabled?) unless style.background == color
    end

    def self.toolbar(palette : Palette) : Entity
      bar = Widgets.panel(Style.new(layout: L::Style.new(direction: :row, height: L::Length.points(26), padding: 3, gap: 3,
        shrink: 0, align: :center), background: palette.row))
      bar << Semantics.new(:toolbar)
      bar
    end

    def self.rect(x : Number, y : Number, width : Number, height : Number) : Vector::Path
      Vector::Path.build { |path| path.rect(x.to_f32, y.to_f32, {width.to_f32, 0_f32}.max, {height.to_f32, 0_f32}.max) }
    end

    def self.line(x0 : Number, y0 : Number, x1 : Number, y1 : Number) : Vector::Path
      Vector::Path.build do |path|
        path.move_to(x0.to_f32, y0.to_f32)
        path.line_to(x1.to_f32, y1.to_f32)
      end
    end

    def self.diamond(x : Number, y : Number, radius : Number) : Vector::Path
      x, y, r = x.to_f32, y.to_f32, radius.to_f32
      Vector::Path.build do |path|
        path.move_to(x, y - r)
        path.line_to(x + r, y)
        path.line_to(x, y + r)
        path.line_to(x - r, y)
        path.close
      end
    end

    def self.dim(color : Garnet::Color, amount : Float32 = 0.4_f32) : Garnet::Color
      color.with_alpha(color.alpha * amount)
    end

    # A solid-color material using the shared white texture (no path tessellation).
    def self.solid_material(color : Garnet::Color) : Graphics::Material
      Graphics::Material.new(Graphics::TextureRegion.new(Graphics::Drawing.white), tint: color)
    end

    # Draws a single axis-aligned filled rectangle directly as a two-triangle mesh.
    def self.fill_rect(canvas : Graphics::Recorder, x : Number, y : Number, width : Number, height : Number,
                       color : Garnet::Color) : Nil
      w, h = width.to_f32, height.to_f32
      return if w <= 0_f32 || h <= 0_f32
      x0, y0 = x.to_f32, y.to_f32
      x1, y1 = x0 + w, y0 + h
      positions = [x0, y0, x1, y0, x1, y1, x0, y1]
      uvs = [0_f32, 0_f32, 0_f32, 0_f32, 0_f32, 0_f32, 0_f32, 0_f32]
      indices = [0_u32, 1_u32, 2_u32, 0_u32, 2_u32, 3_u32]
      mesh = Graphics::Mesh.new(
        Graphics::Stream(Float32).new(positions),
        Graphics::Stream(Float32).new(uvs),
        Graphics::Stream(UInt32).new(indices),
      )
      canvas.draw_mesh(mesh, solid_material(color))
    end

    # Batches many axis-aligned `{x, y, width, height}` rectangles of one color into a single mesh draw call.
    def self.draw_quads(canvas : Graphics::Recorder, quads : Array(Tuple(Float32, Float32, Float32, Float32)),
                        color : Garnet::Color, *, diamonds : Bool = false) : Nil
      return if quads.empty?
      positions = Array(Float32).new(quads.size * 8)
      indices = Array(UInt32).new(quads.size * 6)
      base = 0_u32
      quads.each do |(x, y, w, h)|
        next if w <= 0_f32 || h <= 0_f32
        x1, y1 = x + w, y + h
        if diamonds
          center_x, center_y = x + w / 2, y + h / 2
          positions.push(center_x, y, x1, center_y, center_x, y1, x, center_y)
        else
          positions.push(x, y, x1, y, x1, y1, x, y1)
        end
        indices.push(base, base + 1, base + 2, base, base + 2, base + 3)
        base += 4
      end
      return if indices.empty?
      uvs = Array(Float32).new(positions.size, 0_f32)
      mesh = Graphics::Mesh.new(
        Graphics::Stream(Float32).new(positions),
        Graphics::Stream(Float32).new(uvs),
        Graphics::Stream(UInt32).new(indices),
      )
      canvas.draw_mesh(mesh, solid_material(color))
    end

    # Draws a polyline of `(x, y)` points as a single direct triangle mesh in O(n) time,
    # avoiding O(n^2) scanbeam stroke triangulation for dense animation curves.
    def self.draw_polyline(canvas : Graphics::Recorder, points : Array(Tuple(Float32, Float32)),
                           thickness : Float32, color : Garnet::Color) : Nil
      return if points.size < 2 || thickness <= 0_f32
      half = thickness * 0.5_f32
      seg_count = points.size - 1
      positions = Array(Float32).new(seg_count * 8)
      indices = Array(UInt32).new(seg_count * 6)
      base = 0_u32
      prev_x1 = prev_y1 = prev_x2 = prev_y2 = 0_f32
      has_prev = false

      seg_count.times do |i|
        ax, ay = points[i]
        bx, by = points[i + 1]
        dx = bx - ax
        dy = by - ay
        len_sq = dx * dx + dy * dy
        next if len_sq < 1e-8_f32
        inv = half / ::Math.sqrt(len_sq).to_f32
        nx = -dy * inv
        ny = dx * inv

        lx0, ly0 = ax + nx, ay + ny
        rx0, ry0 = ax - nx, ay - ny
        lx1, ly1 = bx + nx, by + ny
        rx1, ry1 = bx - nx, by - ny

        if has_prev
          # Fill tiny bevel wedge between adjacent segments so sharp bends stay watertight.
          positions.push(prev_x1, prev_y1, prev_x2, prev_y2, lx0, ly0, rx0, ry0)
          indices.push(base, base + 2, base + 1, base + 1, base + 2, base + 3)
          base += 4
        end

        positions.push(lx0, ly0, rx0, ry0, rx1, ry1, lx1, ly1)
        indices.push(base, base + 1, base + 2, base, base + 2, base + 3)
        base += 4

        prev_x1, prev_y1, prev_x2, prev_y2 = lx1, ly1, rx1, ry1
        has_prev = true
      end
      return if indices.empty?

      uvs = Array(Float32).new(positions.size, 0_f32)
      mesh = Graphics::Mesh.new(
        Graphics::Stream(Float32).new(positions),
        Graphics::Stream(Float32).new(uvs),
        Graphics::Stream(UInt32).new(indices),
      )
      canvas.draw_mesh(mesh, solid_material(color))
    end

    # The item as patched by a pending `SetItem`.
    def self.patch(item : Item, changes : Hash(String, JSON::Any)) : Item
      Item.from_json_any(JSON::Any.new(item.to_json_any(full: true).as_h.merge(changes)))
    end

    # Items as a batch of operations would leave them, without applying it.
    # Returns the changed items by id and the added ones.
    def self.preview(document : Document, ops : Array(Operation)) : Tuple(Hash(String, Item), Array(Item))
      changed = {} of String => Item
      added = [] of Item
      ops.each do |op|
        case op
        when Operation::SetItem
          base = changed[op.id]? || document.item?(op.id)
          changed[op.id] = patch(base, op.changes) if base
        when Operation::AddItem
          added << op.item
        end
      end
      {changed, added}
    rescue Error
      { {} of String => Item, [] of Item }
    end
  end
end
