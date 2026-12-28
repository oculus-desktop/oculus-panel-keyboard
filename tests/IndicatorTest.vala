/*
 * SPDX-License-Identifier: LGPL-2.1-or-later
 * SPDX-FileCopyrightText: 2026 Oculus Desktop
 */

// The real indicator and popover, with a stand-in for Gala's lock-key service, a cut-down XKB registry and a fake
// keyboard layout viewer on the PATH. No input method daemon runs, except in the cases that bring their own.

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
// How long Gala takes to answer for its properties
int gala_delay_ms = 0;

DBusMessage? slow_gala (DBusConnection connection, owned DBusMessage message, bool incoming) {
    if (!incoming || message.get_message_type () != DBusMessageType.METHOD_CALL) {
        return message;
    }
    if (message.get_member () == "GetAll" && message.get_path () == "/com/oculusdesktop/gala/DesktopIntegration") {
        Thread.usleep (AtomicInt.get (ref gala_delay_ms) * 1000);
    }
    // AccountsService too: with no settings portal, Granite asks it for the person's preferences
    Variant? answer = null;
    if (message.get_destination () == "org.freedesktop.Accounts" || message.get_path ().has_prefix ("/org/freedesktop/Accounts")) {
        if (message.get_member () == "FindUserById" || message.get_member () == "FindUserByName") {
            answer = new Variant ("(o)", "/org/freedesktop/Accounts/User1000");
        } else if (message.get_member () == "GetAll") {
            answer = new Variant ("(@a{sv})", new VariantBuilder (new VariantType ("a{sv}")).end ());
        }
    }
    if (answer == null) {
        return message;
    }
    var reply = new DBusMessage.method_reply (message);
    reply.set_body (answer);
    try {
        connection.send_message (reply, DBusSendMessageFlags.NONE, null);
    } catch (Error e) {
        warning ("%s", e.message);
    }
    return null;
}

// On its own connection and thread: the indicator makes its proxy synchronously
void* serve_gala () {
    gala_context = new MainContext ();
    gala_context.push_thread_default ();
    try {
        var connection = new DBusConnection.for_address_sync (
            Environment.get_variable ("DBUS_SESSION_BUS_ADDRESS"),
            DBusConnectionFlags.AUTHENTICATION_CLIENT | DBusConnectionFlags.MESSAGE_BUS_CONNECTION);
        connection.register_object ("/com/oculusdesktop/gala/DesktopIntegration", gala);
        connection.add_filter (slow_gala);
        connection.call_sync ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
            new Variant ("(su)", "com.oculusdesktop.gala.DesktopIntegration", 0), null, DBusCallFlags.NONE, -1);
        connection.call_sync ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "RequestName",
            new Variant ("(su)", "org.freedesktop.Accounts", 0), null, DBusCallFlags.NONE, -1);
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

/* The vapi takes the floating result as owned, which would free it twice once a container has it */
[CCode (cname = "ibus_serializable_serialize_object")]
extern unowned Variant serialize_floating (IBus.Serializable serializable);

/* An IBus daemon standing on the private bus, which libibus reaches through IBUS_ADDRESS. Every call is answered on
 * GDBus's own thread, after delay_ms for the two the popover makes. */
class FakeIBus {
    private DBusConnection connection;
    private Mutex mutex;
    private string[] engines = {};
    private uint delay_ms = 0;

    public FakeIBus (uint delay_ms) {
        this.delay_ms = delay_ms;
        IBus.init ();
        var address = Environment.get_variable ("DBUS_SESSION_BUS_ADDRESS");
        try {
            connection = new DBusConnection.for_address_sync (address,
                DBusConnectionFlags.AUTHENTICATION_CLIENT | DBusConnectionFlags.MESSAGE_BUS_CONNECTION);
            connection.add_filter (answer);
            connection.call_sync ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                "RequestName", new Variant ("(su)", "org.freedesktop.IBus", 0), null, DBusCallFlags.NONE, -1);
        } catch (Error e) {
            error ("%s", e.message);
        }
        Environment.set_variable ("IBUS_ADDRESS", address, true);
    }

    /* The engines asked to be made current, oldest first */
    public string[] chosen () {
        mutex.lock ();
        var copy = engines;
        mutex.unlock ();
        return copy;
    }

    public string last_chosen () {
        var all = chosen ();
        return all.length > 0 ? all[all.length - 1] : "";
    }

    private DBusMessage? answer (DBusConnection conn, owned DBusMessage message, bool incoming) {
        if (!incoming || message.get_message_type () != DBusMessageType.METHOD_CALL) {
            return message;
        }

        var reply = new DBusMessage.method_reply (message);
        switch (message.get_member ()) {
            // The engines are a property of the daemon
            case "Get":
                if (message.get_body ().get_child_value (1).get_string () == "Engines") {
                    Thread.usleep (delay_ms * 1000);
                    var list = new VariantBuilder (new VariantType ("av"));
                    var mozc = new IBus.EngineDesc ("mozc-jp", "Mozc", "", "ja", "", "", "", "default");
                    list.add ("v", serialize_floating (mozc));
                    reply.set_body (new Variant.tuple ({ new Variant.variant (list.end ()) }));
                }
                break;
            case "SetGlobalEngine":
                Thread.usleep (delay_ms * 1000);
                mutex.lock ();
                engines += message.get_body ().get_child_value (0).get_string ();
                mutex.unlock ();
                break;
        }

        try {
            conn.send_message (reply, DBusSendMessageFlags.NONE, null);
        } catch (Error e) {
            warning ("%s", e.message);
        }
        return null;
    }
}

/* A case that needs a process of its own: libibus keeps one connection for as long as anything holds it */
bool alone () {
    if (GLib.Test.subprocess ()) {
        return true;
    }
    GLib.Test.trap_subprocess (null, 0, 0);
    GLib.Test.trap_assert_passed ();
    return false;
}

void settle (uint ms = 250) {
    var until = get_monotonic_time () + ms * TimeSpan.MILLISECOND;
    wait_until (() => get_monotonic_time () > until);
}

/* The first widgets of a process take GTK tens of milliseconds by themselves: not what is measured here */
void warm_up () {
    var box = new Gtk.Box (VERTICAL, 0);
    box.append (new Granite.HeaderLabel ("Warm up"));
    box.append (new Granite.SwitchModelButton ("Warm up"));
    box.append (new Wingpanel.PopoverMenuItem () { text = "Warm up" });
    box.append (new Gtk.ListBox ());
    var warm = new Gtk.Window () { child = box };
    warm.present ();
    settle ();
    warm.destroy ();
}

/* A registry with the two usual layouts among thousands of others, or with other names for them */
string registry (int fillers, string us = "English (US)") {
    var xml = new StringBuilder ("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<xkbConfigRegistry><layoutList>");
    for (int i = 0; i < fillers; i++) {
        xml.append_printf ("<layout><configItem><name>x%d</name><description>Filler %d</description></configItem></layout>", i, i);
    }
    xml.append_printf ("<layout><configItem><name>us</name><description>%s</description></configItem></layout>", us);
    xml.append ("<layout><configItem><name>de</name><description>German</description></configItem></layout>");
    xml.append ("</layoutList></xkbConfigRegistry>");
    return xml.str;
}

/* Make a registry of this process's own the one in use, and return its file */
string use_registry (string contents) {
    try {
        var root = DirUtils.make_tmp ("keyboard-xkb-XXXXXX");
        DirUtils.create (Path.build_filename (root, "rules"), 0700);
        var file = Path.build_filename (root, "rules", "evdev.xml");
        FileUtils.set_contents (file, contents);
        Environment.set_variable ("XKB_CONFIG_ROOT", root, true);
        return file;
    } catch (Error e) {
        error ("%s", e.message);
    }
}

Keyboard.Indicator build_indicator () {
    var built = new Keyboard.Indicator (SESSION);
    built.get_display_widget ();
    indicator = built;
    display = built.get_display_widget ();
    popover = (Keyboard.Widgets.PopoverWidget) built.get_widget ();
    return built;
}

void test_registry_does_not_block () {
    if (!alone ()) {
        return;
    }
    warm_up ();
    use_registry (registry (60000));
    set_sources ("[('xkb', 'us'), ('xkb', 'de')]");

    var stall = new Test.Stall ();
    build_indicator ();
    assert_cmpint ((int) stall.finish (600), CompareOperator.LT, (int) Test.Stall.LIMIT_MS);
    wait_until (() => buttons ().length == 2 && button (0).label == "English (US)");
    assert_cmpstr (button (1).label, CompareOperator.EQ, "German");
}

void test_registry_read_once () {
    if (!alone ()) {
        return;
    }
    var file = use_registry (registry (0));
    set_sources ("[('xkb', 'us')]");
    build_indicator ();
    wait_until (() => buttons ().length == 1 && button (0).label == "English (US)");

    try {
        FileUtils.set_contents (file, registry (0, "Read again"));
    } catch (FileError e) {
        error ("%s", e.message);
    }
    set_sources ("[('xkb', 'us'), ('xkb', 'de')]");
    wait_until (() => buttons ().length == 2);
    assert_cmpstr (button (0).label, CompareOperator.EQ, "English (US)");
}

void test_slow_gala_does_not_block () {
    if (!alone ()) {
        return;
    }
    warm_up ();
    AtomicInt.set (ref gala_delay_ms, 400);
    AtomicInt.set (ref gala.caps, 1);
    own.set_boolean ("capslock", true);

    var stall = new Test.Stall ();
    build_indicator ();
    assert_cmpint ((int) stall.finish (900), CompareOperator.LT, (int) Test.Stall.LIMIT_MS);
    // Its state shows once it has answered, without anything changing
    wait_until (() => revealer (1).reveal_child);
    own.reset ("capslock");
}

/* A daemon that accepts and then says nothing for a while */
void test_ibus_connect_does_not_block () {
    if (!alone ()) {
        return;
    }
    warm_up ();
    Socket server;
    string path = "";
    try {
        path = Path.build_filename (DirUtils.make_tmp ("keyboard-ibus-XXXXXX"), "socket");
        server = new Socket (SocketFamily.UNIX, SocketType.STREAM, SocketProtocol.DEFAULT);
        server.bind (new UnixSocketAddress (path), true);
        server.listen ();
    } catch (Error e) {
        error ("%s", e.message);
    }
    new Thread<void*> ("silent-ibus", () => {
        try {
            var client = server.accept ();
            Thread.usleep (500 * 1000);
            client.close ();
        } catch (Error e) {
            error ("%s", e.message);
        }
        return null;
    });
    Environment.set_variable ("IBUS_ADDRESS", "unix:path=" + path, true);
    set_sources ("[('xkb', 'us')]");

    var stall = new Test.Stall ();
    build_indicator ();
    assert_cmpint ((int) stall.finish (900), CompareOperator.LT, (int) Test.Stall.LIMIT_MS);
    assert_cmpint (buttons ().length, CompareOperator.EQ, 1);
    FileUtils.remove (path);
}

void test_ibus_calls_do_not_block () {
    if (!alone ()) {
        return;
    }
    warm_up ();
    var ibus = new FakeIBus (300);
    set_sources ("[('xkb', 'us'), ('ibus', 'mozc-jp')]");
    sources.set_uint ("current", 1);

    var stall = new Test.Stall ();
    build_indicator ();
    assert_cmpint ((int) stall.finish (1500), CompareOperator.LT, (int) Test.Stall.LIMIT_MS);
    wait_until (() => buttons ().length == 2 && button (1).active);
    assert_cmpstr (button (1).label, CompareOperator.EQ, "Japanese (Mozc)");
    wait_until (() => ibus.last_chosen () == "mozc-jp");

    stall = new Test.Stall ();
    sources.set_uint ("current", 0);
    assert_cmpint ((int) stall.finish (900), CompareOperator.LT, (int) Test.Stall.LIMIT_MS);
    wait_until (() => button (0).active && ibus.last_chosen () == "xkb:us::eng");
}

/* Sources changed again while the engines were still being listed: only the newest are shown */
void test_superseded_sources () {
    if (!alone ()) {
        return;
    }
    new FakeIBus (200);
    set_sources ("[('xkb', 'us'), ('ibus', 'mozc-jp')]");
    build_indicator ();
    settle (100);
    set_sources ("[('ibus', 'mozc-jp'), ('xkb', 'de')]");
    settle (50);
    set_sources ("[('xkb', 'de')]");
    wait_until (() => buttons ().length == 1 && button (0).label == "German");
    settle (900);
    assert_cmpint (buttons ().length, CompareOperator.EQ, 1);
    assert_cmpstr (button (0).label, CompareOperator.EQ, "German");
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
    // Also called for a case that a filtered run leaves out, which was never set up
    if (window == null) {
        return;
    }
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

/* A case that builds its own indicator, after arranging what it talks to */
void add_plain_case (TestSuite suite, string name, owned TestFixtureFunc test) {
    suite.add (new TestCase (name, () => {}, (owned) test, () => {}));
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
    Environment.set_variable ("GDK_DEBUG", "no-portals", true);
    // Nor the person's input method daemon
    Environment.set_variable ("IBUS_ADDRESS", "unix:path=/nonexistent/ibus", true);
    // Nothing on the real system bus is reached either
    Environment.set_variable ("DBUS_SYSTEM_BUS_ADDRESS", bus.get_bus_address (), true);
    // Serving before GTK starts: Granite asks for the AccountsService part of it
    gala = new FakeGala ();
    new Thread<void*> ("gala", serve_gala);
    while (AtomicInt.get (ref gala_ready) == 0) {
        Thread.usleep (1000);
    }

    if (!Gtk.init_check ()) {
        bus.stop ();
        return 77;
    }
    Granite.init ();
    GLib.Test.init (ref args);
    Log.set_always_fatal (LogLevelFlags.LEVEL_ERROR | LogLevelFlags.LEVEL_CRITICAL);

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
    add_plain_case (suite, "registry-does-not-block", test_registry_does_not_block);
    add_plain_case (suite, "registry-read-once", test_registry_read_once);
    add_plain_case (suite, "slow-gala", test_slow_gala_does_not_block);
    add_plain_case (suite, "ibus-connect", test_ibus_connect_does_not_block);
    add_plain_case (suite, "ibus-calls", test_ibus_calls_do_not_block);
    add_plain_case (suite, "ibus-superseded", test_superseded_sources);
    TestSuite.get_root ().add_suite ((owned) suite);

    var result = GLib.Test.run ();
    // Stop the private bus without ending this process over its connections to it
    try {
        Bus.get_sync (BusType.SESSION).exit_on_close = false;
        Bus.get_sync (BusType.SYSTEM).exit_on_close = false;
    } catch (IOError e) {
        error ("%s", e.message);
    }
    bus.stop ();
    // Disposing of the bus would wait half a minute for the connections still held
    Process.exit (result);
}
