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
        assert_cmpfloat (timer.elapsed (), CompareOperator.LT, 10);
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
Gtk.Window window;
string scratch;
string original_path;

// The three revealers of the panel icon: num lock, caps lock, layout
Gtk.Revealer revealer (int i) {
    var found = all (display, typeof (Gtk.Revealer));
    assert_cmpint (found.length, CompareOperator.EQ, 3);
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
    assert_cmpint (i, CompareOperator.LT, found.length);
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
    assert_cmpstr (button (0).label, CompareOperator.EQ, "English (US)");
    assert_true (button (0).active);
    // Nothing to say with one layout and no lock keys: the whole indicator is hidden
    wait_until (() => !indicator.visible);
    assert_cmpstr (popover.get_current_description (), CompareOperator.EQ, "Keyboard Layout: English (US)");

    // Unless the person wants the layout always shown
    own.set_boolean ("always-show-layout", true);
    wait_until (() => indicator.visible && revealer (2).reveal_child);
    assert_cmpstr (layout_code (), CompareOperator.EQ, "us");
    own.set_boolean ("always-show-layout", false);
    wait_until (() => !indicator.visible);
}

void test_layout_names () {
    // Variants are looked up under their layout; unknown ones fall back to the code; underscores are not mnemonics
    set_sources ("[('xkb', 'us+dvorak'), ('xkb', 'de'), ('xkb', 'zz+no_such'), ('ibus', 'mozc-jp')]");
    wait_until (() => buttons ().length == 3);
    assert_cmpstr (button (0).label, CompareOperator.EQ, "English (Dvorak)");
    assert_cmpstr (button (1).label, CompareOperator.EQ, "German");
    assert_cmpstr (button (2).label, CompareOperator.EQ, "zz (no__such)");
    wait_until (() => indicator.visible && revealer (2).reveal_child);
    assert_cmpstr (popover.get_name_for_xkb_layout ("de", null), CompareOperator.EQ, "German");
    assert_null (popover.get_name_for_xkb_layout ("zz", null));
}

void test_switching () {
    set_sources ("[('xkb', 'us+dvorak'), ('xkb', 'de')]");
    sources.set_uint ("current", 0);
    wait_until (() => buttons ().length == 2 && button (0).active);
    assert_cmpstr (popover.get_current_with_variant (), CompareOperator.EQ, "us\tdvorak");
    wait_until (() => layout_code () == "us");

    // Choosing a layout in the popover is saved, and only that one stays ticked
    popover.activate_action_variant ("manager.change-layout", new Variant.uint32 (1));
    assert_cmpuint (sources.get_uint ("current"), CompareOperator.EQ, 1);
    wait_until (() => button (1).active && !button (0).active);
    assert_cmpstr (popover.get_current_with_variant (), CompareOperator.EQ, "de");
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
    assert_nonnull (click);
    click.pressed (1, 0, 0);
    assert_cmpuint (sources.get_uint ("current"), CompareOperator.EQ, 1);
    click.pressed (1, 0, 0);
    assert_cmpuint (sources.get_uint ("current"), CompareOperator.EQ, 0);
}

void test_unavailable_input_method () {
    // Without IBus its source has no button, but "current" still counts it
    set_sources ("[('ibus', 'mozc-jp'), ('xkb', 'us'), ('xkb', 'de')]");
    sources.set_uint ("current", 1);
    wait_until (() => buttons ().length == 2);
    assert_true (button (0).active);
    assert_false (button (1).active);
    assert_cmpstr (popover.get_current_with_variant (), CompareOperator.EQ, "us");

    popover.activate_action_variant ("manager.change-layout", new Variant.uint32 (button (1).index));
    assert_cmpuint (sources.get_uint ("current"), CompareOperator.EQ, 2);
    wait_until (() => button (1).active && !button (0).active);
    assert_cmpstr (popover.get_current_with_variant (), CompareOperator.EQ, "de");
}

void test_lock_keys () {
    var numlock = revealer (0);
    var capslock = revealer (1);
    assert_false (numlock.reveal_child);
    assert_false (capslock.reveal_child);
    // With a layout shown beside them, so that both lock icons keep their distance from what follows
    set_sources ("[('xkb', 'us+dvorak'), ('xkb', 'de')]");
    wait_until (() => revealer (2).reveal_child);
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
    assert_nonnull (show);
    assert_nonnull (menu_item (popover, "Keyboard Settings…"));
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
    assert_cmpstr (ran, CompareOperator.EQ, "--layout=us\tdvorak\n");

    // The greeter offers no way into Settings
    var greeter = new Keyboard.Widgets.PopoverWidget (GREETER);
    assert_nonnull (menu_item (greeter, "Show Keyboard Layout"));
    assert_null (menu_item (greeter, "Keyboard Settings…"));
}

void remove_tree (string path) {
    if (FileUtils.test (path, FileTest.IS_DIR) && !FileUtils.test (path, FileTest.IS_SYMLINK)) {
        try {
            var dir = Dir.open (path);
            unowned string? name;
            while ((name = dir.read_name ()) != null) {
                remove_tree (Path.build_filename (path, name));
            }
        } catch (FileError e) {
            error ("%s", e.message);
        }
    }
    FileUtils.remove (path);
}

/* The fixture of every case: default settings, no lock keys, a fake keyboard layout viewer first on PATH, and a new
 * indicator with its popover, shown in a window */
void indicator_up () {
    try {
        scratch = DirUtils.make_tmp ("keyboard-test-XXXXXX");
        viewer_log = Path.build_filename (scratch, "viewer.log");
        var viewer = Path.build_filename (scratch, "gkbd-keyboard-display");
        FileUtils.set_contents (viewer, "#!/bin/sh\nprintf '%%s\\n' \"$@\" > '%s'\n".printf (viewer_log));
        FileUtils.chmod (viewer, 0755);
    } catch (Error e) {
        error ("%s", e.message);
    }
    Environment.set_variable ("PATH", scratch + ":" + original_path, true);
    AtomicInt.set (ref gala.caps, 0);
    AtomicInt.set (ref gala.num, 0);
    reset_settings ();

    // Starts with no layout at all, the schema's default
    indicator = new Keyboard.Indicator (SESSION);
    display = indicator.get_display_widget ();
    assert_true (indicator.get_display_widget () == display);
    popover = (Keyboard.Widgets.PopoverWidget) indicator.get_widget ();

    window = new Gtk.Window ();
    var box = new Gtk.Box (VERTICAL, 0);
    box.append (display);
    box.append (popover);
    window.child = box;
    window.present ();
}

void reset_settings () {
    foreach (unowned var settings in new GLib.Settings[] { sources, own }) {
        string[] keys = settings.settings_schema.list_keys ();
        foreach (unowned var key in keys) {
            settings.reset (key);
        }
    }
}

void indicator_down () {
    window.destroy ();
    window = null;
    display = null;
    popover = null;
    indicator = null;
    reset_settings ();
    Environment.set_variable ("PATH", original_path, true);
    remove_tree (scratch);
}

void add_case (TestSuite suite, string name, owned TestFixtureFunc test) {
    suite.add (new TestCase (name, indicator_up, (owned) test, indicator_down));
}

int main (string[] args) {
    // A session bus of our own, up before any thread is started. up () takes the display and the runtime folder away
    // along with the session bus, so they are put back.
    string[] names = { "DISPLAY", "WAYLAND_DISPLAY", "XDG_RUNTIME_DIR" };
    string?[] before = {};
    foreach (unowned var name in names) {
        before += Environment.get_variable (name);
    }
    var bus = new TestDBus (TestDBusFlags.NONE);
    bus.up ();
    for (var i = 0; i < names.length; i++) {
        if (before[i] != null) {
            Environment.set_variable (names[i], before[i], true);
        }
    }
    // Nothing on the real system bus is reached either
    Environment.set_variable ("DBUS_SYSTEM_BUS_ADDRESS", bus.get_bus_address (), true);
    if (!Gtk.init_check ()) {
        bus.stop ();
        return 77;
    }
    Granite.init ();
    Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);

    gala = new FakeGala ();
    new Thread<void*> ("gala", serve_gala);
    while (AtomicInt.get (ref gala_ready) == 0) {
        Thread.usleep (1000);
    }

    sources = new GLib.Settings ("org.gnome.desktop.input-sources");
    own = new GLib.Settings ("io.elementary.wingpanel.keyboard");
    original_path = Environment.get_variable ("PATH");

    var suite = new TestSuite ("keyboard");
    add_case (suite, "one-layout", test_one_layout);
    add_case (suite, "names", test_layout_names);
    add_case (suite, "switching", test_switching);
    add_case (suite, "unavailable-input-method", test_unavailable_input_method);
    add_case (suite, "lock-keys", test_lock_keys);
    add_case (suite, "layout-viewer", test_layout_viewer);
    TestSuite.get_root ().add_suite ((owned) suite);

    var result = Test.run ();
    // Stop the private bus without ending this process over its connections to it
    try {
        Bus.get_sync (BusType.SESSION).exit_on_close = false;
        Bus.get_sync (BusType.SYSTEM).exit_on_close = false;
    } catch (IOError e) {
        error ("%s", e.message);
    }
    bus.stop ();
    return result;
}
