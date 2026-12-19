require "./document"

module Garnet::UI::Timeline
  # How a timeline widget hands its edits to its host. By default a widget
  # applies each gesture's batch to its `Document` and undoes on it. A host
  # that keeps the authoritative data elsewhere (an editor asset document
  # that the widget's `Document` only mirrors) sets `on_edit` to receive
  # each batch instead, and `on_undo` / `on_redo` to take ⌘/Ctrl-Z and
  # -Shift-Z; it then updates the mirrored `Document` (see
  # `Document#replace`) when its own data changes.
  module HostEdits
    # Optional host popup. Hit-test with the same geometry used by a
    # normal press, without starting a drag or losing a multi-selection.
    property on_context_menu : Proc(Entity, Float32, Float32, Nil)?

    private def context_actions(event, & : Float64, Float64 -> String?) : Nil
      handler = @on_context_menu || return
      if point = event.local_position
        if id = yield(point[0].to_f64, point[1].to_f64)
          selection.set([id]) unless selection.includes?(id)
        else
          selection.clear
        end
      end
      event.prevent_default
      event.defer { handler.call(event.target, event.x, event.y) }
    end

    # Receives each gesture's operations instead of `Document#apply`.
    property on_edit : Proc(Array(Operation), Nil)?
    # Replaces `Document#undo` for the widget's undo shortcut.
    property on_undo : Proc(Nil)?
    # Replaces `Document#redo` for the widget's redo shortcut.
    property on_redo : Proc(Nil)?

    # Hands *ops* to `on_edit`, or applies them to the document. Returns
    # whether anything was sent.
    protected def send_edit(ops : Array(Operation)) : Bool
      return false if ops.empty?
      if hook = on_edit
        hook.call(ops)
      else
        document.apply(ops)
      end
      true
    rescue Error
      false
    end

    protected def send_undo : Nil
      if hook = on_undo
        hook.call
      else
        document.undo
      end
    end

    protected def send_redo : Nil
      if hook = on_redo
        hook.call
      else
        document.redo
      end
    end

    # Copies the selected items as clipboard text (see `Edits.copy`).
    def copy_selection(&write : String ->) : Bool
      text = Edits.copy(document, selection.ids) || return false
      write.call(text)
      true
    end

    # Copies the selected items, then removes them.
    def cut_selection(&write : String ->) : Bool
      text = Edits.copy(document, selection.ids) || return false
      write.call(text)
      send_edit(Edits.remove(document, selection.ids))
      true
    end

    # Pastes clipboard text from `#copy_selection` at the playhead and
    # selects the pasted items.
    def paste_text(value : String) : Bool
      ops, created = Edits.paste(document, value, playhead.time)
      return false unless send_edit(ops)
      selection.set(created)
      true
    rescue JSON::ParseException
      false
    end
  end
end
