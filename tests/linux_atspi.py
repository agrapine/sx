"""Checks the app of tests/linux_atspi.sh as an assistive technology has it.

`client` drives it through the client library of AT-SPI. `orca <log>` has Orca go
through it, and reads what Orca says in the log. Each prints `at-spi: ok` when all
holds."""
import re
import subprocess
import sys
import time

import gi

gi.require_version("Atspi", "2.0")
from gi.repository import Atspi, Gio, GLib

TAB, A, SHIFT = 15, 30, 42
SCREEN = [
    ("heading", "Settings"), ("button", "Add one"), ("label", "Count 0"), ("toggle button", "Alerts"),
    ("entry", "Name"), ("password text", "Password"), ("slider", "Volume"), ("heading", "Rows"),
    ("label", "Row 0"), ("label", "Row 1"), ("label", "Row 2"), ("label", "Row 3"), ("label", "Row 4"),
]
SPOKEN = [
    "Settings heading 1", "Add one button.", "Count 0 label", "Alerts off switch.", "Name entry Ada.",
    "Password password text.", "Volume slider 40% 40 percent.", "Rows heading 2",
    "Row 0 label", "Row 1 label", "Row 2 label", "Row 3 label", "Row 4 label",
]
failures = []
events = []


def check(what, holds):
    print(("ok: " if holds else "FAILED: ") + what, flush=True)
    if not holds:
        failures.append(what)


def turn(seconds):
    loop = GLib.MainLoop()
    GLib.timeout_add(int(seconds * 1000), loop.quit)
    loop.run()


def until(holds, seconds=5.0):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if holds():
            return True
        turn(0.02)
    return False


def keyboard():
    """The keys of a keyboard that the compositor gets, which gives the window its focus."""
    bus = Gio.bus_get_sync(Gio.BusType.SESSION)
    name, root = "org.gnome.Mutter.RemoteDesktop", "/org/gnome/Mutter/RemoteDesktop"
    session = bus.call_sync(name, root, name, "CreateSession", None, None, 0, 5000, None).unpack()[0]

    def call(method, values=None):
        bus.call_sync(name, session, name + ".Session", method, values, None, 0, 5000, None)

    call("Start")

    def press(key):
        for down in (True, False):
            call("NotifyKeyboardKeycode", GLib.Variant("(ub)", (key, down)))
            turn(0.03)

    # The seat has a keyboard, and the window its focus, from the first key on.
    press(SHIFT)
    return press


def window():
    desktop = Atspi.get_desktop(0)
    for i in range(desktop.get_child_count()):
        app = desktop.get_child_at_index(i)
        if app and app.get_name() == "SX probe" and app.get_toolkit_name() == "SX":
            return app.get_child_at_index(0)
    return None


def children(frame):
    return [frame.get_child_at_index(i) for i in range(frame.get_child_count())]


def named(frame, name):
    return next((e for e in children(frame) if e.get_name() == name), None)


def has(element, state):
    element.clear_cache_single()
    return element.get_state_set().contains(state)


def focused(frame):
    return [e.get_name() for e in children(frame) if has(e, Atspi.StateType.FOCUSED)]


def client():
    press = keyboard()
    until(lambda: window() is not None)
    frame = window()
    start = time.monotonic()
    listener = Atspi.EventListener.new(lambda e: events.append((e.type, e.source.get_name() if e.source else "", e.detail1, e.any_data)))
    for kind in ("object:state-changed:focused", "object:text-changed", "object:children-changed", "object:announcement", "window:activate"):
        listener.register(kind)
    said = [(e.get_role_name(), e.get_name()) for e in children(frame)]
    check("the tree has the screen in its order", said == SCREEN)
    check("the tree comes within 2 seconds", time.monotonic() - start < 2.0)
    check("a text and a heading give their text", [Atspi.Text.get_text(named(frame, n), 0, -1) for n in ("Rows", "Row 0")] == ["Rows", "Row 0"])
    check("a heading tells its level", named(frame, "Rows").get_attributes().get("level") == "2")

    check("the window is active", until(lambda: has(frame, Atspi.StateType.ACTIVE)))
    check("nothing has the focus", focused(frame) == [])
    press(TAB)
    check("Tab moves the focus of AT-SPI", until(lambda: focused(frame) == ["Add one"]))
    named(frame, "Name").grab_focus()
    check("AT-SPI moves the focus of the app", until(lambda: focused(frame) == ["Name"]))
    press(A)
    field = named(frame, "Name")
    check("a key types where the focus is", until(lambda: Atspi.Text.get_text(field, 0, -1) == "Adaa"))
    check("a key tells the text it makes", until(lambda: any(t.startswith("object:text-changed:insert") and d == 3 and a == "a" for t, _, d, a in events)))

    check("the press action is there", named(frame, "Add one").get_n_actions() == 1)
    named(frame, "Add one").do_action(0)
    check("a press runs the button", until(lambda: named(frame, "Count 1") is not None))
    check("the app announces", until(lambda: any(t.startswith("object:announcement") and a == "Added" for t, _, _, a in events)))
    named(frame, "Alerts").do_action(0)
    check("a press turns the switch", until(lambda: has(named(frame, "Alerts"), Atspi.StateType.CHECKED)))
    volume = named(frame, "Volume")
    check("the slider tells its value", Atspi.Value.get_current_value(volume) == 40.0)
    Atspi.Value.set_current_value(volume, 41.0)
    check("a step moves the slider", until(lambda: Atspi.Value.get_current_value(volume) > 40.0))

    check("the field takes a text", field.set_text_contents("Grace Höpper"))
    check("and gives it back", Atspi.Text.get_text(field, 0, -1) == "Grace Höpper")
    field.insert_text(5, " M", 2)
    field.delete_text(0, 1)
    check("the field takes an insertion and a deletion", Atspi.Text.get_text(field, 0, -1) == "race M Höpper")
    word = Atspi.Text.get_string_at_offset(field, 8, Atspi.TextGranularity.WORD)
    check("a word has its place", (word.content, word.start_offset, word.end_offset) == ("Höpper", 7, 13))
    secret = named(frame, "Password")
    check("a secure field takes a text", secret.set_text_contents("hunter2"))
    check("and tells none of it", Atspi.Text.get_text(secret, 0, -1) == "" and "hunter2" not in str(events))

    def box(name):
        element = named(frame, name)
        return element and element.get_extents(Atspi.CoordType.WINDOW)

    whole = box("Row 0").height
    check("the last row shows in part", 0 < box("Row 4").height < whole)
    check("the row scrolls into sight", named(frame, "Row 4").scroll_to(Atspi.ScrollType.ANYWHERE) and until(lambda: box("Row 4").height == whole))
    check("the rows scroll on from the last one", named(frame, "Row 4").scroll_to(Atspi.ScrollType.TOP_EDGE) and until(lambda: named(frame, "Row 8") is not None))
    check("the rows that went are told", until(lambda: any(t.startswith("object:children-changed:remove") for t, *_ in events)))
    point = box("Row 5")
    check("the element under a point is found", frame.get_accessible_at_point(point.x + 2, point.y + 2, Atspi.CoordType.WINDOW).get_name() == "Row 5")


def orca(log):
    press = keyboard()
    until(lambda: window() is not None)
    reader = subprocess.Popen(["orca", "--debug-file", log])
    name, path = "org.gnome.Orca.Service", "/org/gnome/Orca/Service"
    bus = Gio.bus_get_sync(Gio.BusType.SESSION)

    def serves():
        try:
            return "ObjectNavigator" in bus.call_sync(name, path, name, "ListModules", None, None, 0, 5000, None).unpack()[0]
        except GLib.GError:
            return False

    def go(command):
        """Has Orca go to another element and read it."""
        bus.call_sync(name, path + "/ObjectNavigator", "org.gnome.Orca.Module", "ExecuteCommand", GLib.Variant("(sb)", (command, True)), None, 0, 5000, None)

    check("Orca starts", until(serves, 15.0))
    turn(2.0)
    press(TAB)
    turn(1.0)
    go("MoveToPreviousSibling")
    for _ in SCREEN[1:]:
        go("MoveToNextSibling")
    named(window(), "Add one").do_action(0)
    turn(1.0)
    # Orca holds a part of its log back until it ends.
    reader.terminate()
    reader.wait()
    with open(log, encoding="utf-8") as lines:
        said = re.findall(r"SPEECH OUTPUT: '(.*?)' \{", lines.read())
    print("Orca says:", said)
    check("Orca reads the window, and what the focus of the app goes to", said[1:4] == ["SX probe", "tab", SPOKEN[1]])
    check("Orca reads each element in the order of the screen", said[4:4 + len(SPOKEN)] == SPOKEN)
    check("Orca reads what the app announces", "Added" in said[4 + len(SPOKEN):])


Atspi.init()
if sys.argv[1] == "client":
    client()
else:
    orca(sys.argv[2])
print("at-spi: ok" if not failures else f"at-spi: {len(failures)} failed")
sys.exit(1 if failures else 0)
