#!/usr/bin/env python3
"""A GTK 3 text view for the browser test (test-only, not in the image): what is typed into it is
written to FILE (UTF-8) on every change, and Ctrl+C touches FILE.ctrlc instead of typing.

Usage: gtk_typed.py FILE
"""

import os
import sys

import gi

gi.require_version("Gdk", "3.0")
gi.require_version("Gtk", "3.0")
from gi.repository import Gdk, Gtk  # noqa: E402

out = sys.argv[1]


def changed(buffer):
    with open(out + ".tmp", "w", encoding="utf-8") as handle:
        handle.write(buffer.get_text(buffer.get_start_iter(), buffer.get_end_iter(), True))
    os.replace(out + ".tmp", out)


def key(_view, event):
    if event.state & Gdk.ModifierType.CONTROL_MASK and Gdk.keyval_to_lower(event.keyval) == Gdk.KEY_c:
        open(out + ".ctrlc", "w").close()
        return True
    return False


window = Gtk.Window(title="typed")
view = Gtk.TextView()
view.get_buffer().connect("changed", changed)
view.connect("key-press-event", key)
window.add(view)
window.set_default_size(800, 400)
window.connect("destroy", Gtk.main_quit)
window.show_all()
view.grab_focus()
window.present()
open(out, "w").close()
Gtk.main()
