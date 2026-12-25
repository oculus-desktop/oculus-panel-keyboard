/*
 * SPDX-License-Identifier: LGPL-2.1-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

// The real indicator and popover, with a stand-in for Gala's lock-key service, a cut-down XKB registry and a fake
// keyboard layout viewer on the PATH. No input method daemon runs.

[DBus (name = "com.oculusdesktop.gala.DesktopIntegration")]
public class FakeGala : Object {
    public signal void caps_lock_state_changed ();
    public signal void num_lock_state_changed ();

    // Read and written from the service's thread and the test's
    internal int caps = 0;
    internal int num = 0;

    public bool get_caps_lock_state () throws GLib.Error {
        return AtomicInt.get (ref caps) != 0;
    }

    public bool get_num_lock_state () throws GLib.Error {
        return AtomicInt.get (ref num) != 0;
    }
}

FakeGala gala;
int gala_ready = 0;
MainContext gala_context;

// On its own connection and thread: the indicator makes its proxy synchronously
void* serve_gala () {
    gala_context = new MainContext ();
    gala_context.push_thread_default ();
    try {
        var connection = new DBusConnection.for_address_sync (
            Environment.get_variable ("DBUS_SESSION_BUS_ADDRESS"),
            DBusConnectionFlags.AUTHENTICATION_CLIENT | DBusConnectionFlags.MESSAGE_BUS_CONNECTION);
        connection.register_object ("/com/oculusdesktop/gala/DesktopIntegration", gala);
        connection.call_sync ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
            new Variant ("(su)", "com.oculusdesktop.gala.DesktopIntegration", 0), null, DBusCallFlags.NONE, -1);
        AtomicInt.set (ref gala_ready, 1);
        new MainLoop (gala_context).run ();
    } catch (Error e) {
        error ("%s", e.message);
    }
    return null;
}

delegate bool Condition ();

void wait_until (Condition condition) {
    var timer = new Timer ();
    while (!condition ()) {
        assert (timer.elapsed () < 10);
        if (!MainContext.default ().iteration (false)) {
            Thread.usleep (2000);
        }
    }
}

void collect (Gtk.Widget root, Type type, GenericArray<Gtk.Widget> into) {
    if (root.get_type ().is_a (type)) {
        into.add (root);
    }
    for (var child = root.get_first_child (); child != null; child = child.get_next_sibling ()) {
        collect (child, type, into);
    }
}

GenericArray<Gtk.Widget> all (Gtk.Widget root, Type type) {
    var found = new GenericArray<Gtk.Widget> ();
    collect (root, type, found);
    return found;
}

Keyboard.Indicator indicator;
Gtk.Widget display;
Keyboard.Widgets.PopoverWidget popover;
GLib.Settings sources;
GLib.Settings own;
string viewer_log;

// The three revealers of the panel icon: num lock, caps lock, layout
Gtk.Revealer revealer (int i) {
    var found = all (display, typeof (Gtk.Revealer));
    assert (found.length == 3);
    return (Gtk.Revealer) found[i];
}

string layout_code () {
    var labels = all (revealer (2), typeof (Gtk.Label));
    return ((Gtk.Label) labels[0]).label;
}

GenericArray<Gtk.Widget> buttons () {
    return all (popover, typeof (Keyboard.Widgets.LayoutButton));
}

Keyboard.Widgets.LayoutButton button (int i) {
    var found = buttons ();
    assert (i < found.length);
    return (Keyboard.Widgets.LayoutButton) found[i];
}

void set_sources (string variant) {
    try {
        sources.set_value ("sources", Variant.parse (new VariantType ("a(ss)"), variant));
    } catch (VariantParseError e) {
        error ("%s", e.message);
    }
}

// The menu item showing the given words
Wingpanel.PopoverMenuItem? menu_item (Gtk.Widget root, string text) {
    var items = all (root, typeof (Wingpanel.PopoverMenuItem));
    foreach (unowned var item in items.data) {
        var labels = all (item, typeof (Gtk.Label));
        foreach (unowned var label in labels.data) {
            if (((Gtk.Label) label).label == text) {
                return (Wingpanel.PopoverMenuItem) item;
            }
        }
    }
    return null;
}

void test_one_layout () {
    set_sources ("[('xkb', 'us')]");
    wait_until (() => buttons ().length == 1);
    assert (button (0).label == "English (US)");
    assert (button (0).active);
    // Nothing to say with one layout and no lock keys: the whole indicator is hidden
    wait_until (() => !indicator.visible);
    assert (popover.get_current_description () == "Keyboard Layout: English (US)");

    // Unless the person wants the layout always shown
    own.set_boolean ("always-show-layout", true);
    wait_until (() => indicator.visible && revealer (2).reveal_child);
    assert (layout_code () == "us");
    own.set_boolean ("always-show-layout", false);
    wait_until (() => !indicator.visible);
}

void test_layout_names () {
    // Variants are looked up under their layout; unknown ones fall back to the code; underscores are not mnemonics
    set_sources ("[('xkb', 'us+dvorak'), ('xkb', 'de'), ('xkb', 'zz+no_such'), ('ibus', 'mozc-jp')]");
    wait_until (() => buttons ().length == 3);
    assert (button (0).label == "English (Dvorak)");
    assert (button (1).label == "German");
    assert (button (2).label == "zz (no__such)");
    wait_until (() => indicator.visible && revealer (2).reveal_child);
    assert (popover.get_name_for_xkb_layout ("de", null) == "German");
    assert (popover.get_name_for_xkb_layout ("zz", null) == null);
}

void test_switching () {
    set_sources ("[('xkb', 'us+dvorak'), ('xkb', 'de')]");
    sources.set_uint ("current", 0);
    wait_until (() => buttons ().length == 2 && button (0).active);
    assert (popover.get_current_with_variant () == "us\tdvorak");
    wait_until (() => layout_code () == "us");

    // Choosing a layout in the popover is saved, and only that one stays ticked
    popover.activate_action_variant ("manager.change-layout", new Variant.uint32 (1));
    assert (sources.get_uint ("current") == 1);
    wait_until (() => button (1).active && !button (0).active);
    assert (popover.get_current_with_variant () == "de");
    wait_until (() => layout_code () == "de");
    wait_until (() => "German" in (revealer (2).tooltip_markup ?? ""));

    // A change made elsewhere is followed
    sources.set_uint ("current", 0);
    wait_until (() => button (0).active && !button (1).active);

    // Middle click steps through them and wraps round
    var controllers = display.observe_controllers ();
    Gtk.GestureClick? click = null;
    for (uint i = 0; i < controllers.get_n_items (); i++) {
        var candidate = controllers.get_item (i) as Gtk.GestureClick;
        if (candidate != null && candidate.button == Gdk.BUTTON_MIDDLE) {
            click = candidate;
        }
    }
    assert (click != null);
    click.pressed (1, 0, 0);
    assert (sources.get_uint ("current") == 1);
    click.pressed (1, 0, 0);
    assert (sources.get_uint ("current") == 0);
}

void test_lock_keys () {
    var numlock = revealer (0);
    var capslock = revealer (1);
    assert (!numlock.reveal_child && !capslock.reveal_child);
    own.set_boolean ("capslock", true);
    own.set_boolean ("numlock", true);

    AtomicInt.set (ref gala.caps, 1);
    AtomicInt.set (ref gala.num, 1);
    gala.caps_lock_state_changed ();
    // Updates are asynchronous and overlap: wait for the settled state of both
    wait_until (() => numlock.reveal_child && capslock.reveal_child
        && capslock.margin_end == 6 && numlock.margin_end == 6);

    // The person can ask not to be told about either
    own.set_boolean ("capslock", false);
    wait_until (() => !capslock.reveal_child);
    own.set_boolean ("numlock", false);
    wait_until (() => !numlock.reveal_child && numlock.margin_end == 0);
    own.set_boolean ("capslock", true);
    own.set_boolean ("numlock", true);
    wait_until (() => numlock.reveal_child && capslock.reveal_child);

    AtomicInt.set (ref gala.caps, 0);
    AtomicInt.set (ref gala.num, 0);
    gala.num_lock_state_changed ();
    wait_until (() => !numlock.reveal_child && !capslock.reveal_child);
}

void test_layout_viewer () {
    set_sources ("[('xkb', 'us+dvorak')]");
    sources.set_uint ("current", 0);
    wait_until (() => buttons ().length == 1);

    var show = menu_item (popover, "Show Keyboard Layout");
    assert (show != null && menu_item (popover, "Keyboard Settings…") != null);
    show.clicked ();
    wait_until (() => FileUtils.test (viewer_log, FileTest.EXISTS));
    string ran = "";
    wait_until (() => {
        try {
            FileUtils.get_contents (viewer_log, out ran);
        } catch (FileError e) {
            return false;
        }
        return ran.has_suffix ("\n");
    });
    assert (ran == "--layout=us\tdvorak\n");

    // The greeter offers no way into Settings
    var greeter = new Keyboard.Widgets.PopoverWidget (GREETER);
    assert (menu_item (greeter, "Show Keyboard Layout") != null);
    assert (menu_item (greeter, "Keyboard Settings…") == null);
}

int main (string[] args) {
    try {
        var dir = DirUtils.make_tmp ("keyboard-test-XXXXXX");
        viewer_log = Path.build_filename (dir, "viewer.log");
        var viewer = Path.build_filename (dir, "gkbd-keyboard-display");
        FileUtils.set_contents (viewer, "#!/bin/sh\nprintf '%%s\\n' \"$@\" > '%s'\n".printf (viewer_log));
        FileUtils.chmod (viewer, 0755);
        Environment.set_variable ("PATH", dir + ":" + Environment.get_variable ("PATH"), true);
    } catch (Error e) {
        error ("%s", e.message);
    }

    if (!Gtk.init_check ()) {
        return 77;
    }
    Granite.init ();
    Test.init (ref args);
    // Every critical fails the test but one, a known fault of the program: LayoutButton binds its "active" to
    // Wingpanel.PopoverMenuItem, which has no such property.
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR);
    Log.set_default_handler ((domain, level, message) => {
        Log.default_handler (domain, level, message);
        if (LogLevelFlags.LEVEL_CRITICAL in level && !("no property called 'active'" in message)) {
            Process.abort ();
        }
    });

    gala = new FakeGala ();
    new Thread<void*> ("gala", serve_gala);
    while (AtomicInt.get (ref gala_ready) == 0) {
        Thread.usleep (1000);
    }

    sources = new GLib.Settings ("org.gnome.desktop.input-sources");
    own = new GLib.Settings ("io.elementary.wingpanel.keyboard");
    // With no layout at all (the schema's default) the icon text cannot be cut to two letters
    set_sources ("[('xkb', 'us')]");
    indicator = new Keyboard.Indicator (SESSION);
    display = indicator.get_display_widget ();
    assert (indicator.get_display_widget () == display);
    popover = (Keyboard.Widgets.PopoverWidget) indicator.get_widget ();

    var window = new Gtk.Window ();
    var box = new Gtk.Box (VERTICAL, 0);
    box.append (display);
    box.append (popover);
    window.child = box;
    window.present ();

    Test.add_func ("/keyboard/one-layout", test_one_layout);
    Test.add_func ("/keyboard/names", test_layout_names);
    Test.add_func ("/keyboard/switching", test_switching);
    Test.add_func ("/keyboard/lock-keys", test_lock_keys);
    Test.add_func ("/keyboard/layout-viewer", test_layout_viewer);
    return Test.run ();
}
