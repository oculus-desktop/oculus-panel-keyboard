/*
 * Copyright 2026 Oculus Desktop
 * SPDX-License-Identifier: LGPL-2.1-or-later
 */

/* The layout names in XKB's rules registry. The file is large, so it is read once, on a thread, and kept. */
public class Keyboard.XkbRegistry : Object {
    private static HashTable<string, XkbRegistry>? cache = null;

    // Untranslated descriptions, by "layout" or "layout\tvariant"
    private HashTable<string, string>? names = null;
    private signal void ready ();

    public static async XkbRegistry load (string path) {
        if (cache == null) {
            cache = new HashTable<string, XkbRegistry> (str_hash, str_equal);
        }

        var registry = cache[path];
        if (registry == null) {
            registry = new XkbRegistry ();
            cache[path] = registry;
            registry.read.begin (path);
        }

        if (registry.names == null) {
            SourceFunc resume = load.callback;
            var handler = registry.ready.connect (() => resume ());
            yield;
            registry.disconnect (handler);
        }

        return registry;
    }

    public string? name_for (string layout, string? variant) {
        unowned string? name = names[variant == null ? layout : layout + "\t" + variant];
        return name == null ? null : dgettext ("xkeyboard-config", name);
    }

    private async void read (string path) {
        HashTable<string, string>? found = null;
        SourceFunc resume = read.callback;
        Xml.Parser.init ();
        new Thread<void> ("xkb-registry", () => {
            found = parse (path);
            /* IBus reads its table of language names on first use, which is large too: have that done here, before
             * any input method is named. */
            IBus.get_language_name ("en");
            Idle.add ((owned) resume);
        });
        yield;

        names = found;
        ready ();
    }

    private static HashTable<string, string> parse (string path) {
        var found = new HashTable<string, string> (str_hash, str_equal);
        Xml.Doc* doc = Xml.Parser.parse_file (path);
        if (doc == null) {
            critical ("'%s' not found or permissions incorrect\n", path);
            return found;
        }

        Xml.Node* list = child (doc->get_root_element (), "layoutList");
        for (Xml.Node* layout = list == null ? null : list->children; layout != null; layout = layout->next) {
            var code = add (found, layout, "");
            Xml.Node* variants = child (layout, "variantList");
            if (code == null || variants == null) {
                continue;
            }

            for (Xml.Node* variant = variants->children; variant != null; variant = variant->next) {
                add (found, variant, code + "\t");
            }
        }

        delete doc;
        return found;
    }

    /* Takes the name and description of a layout or variant, and returns the name. The first of a name counts. */
    private static string? add (HashTable<string, string> found, Xml.Node* entry, string prefix) {
        Xml.Node* item = child (entry, "configItem");
        Xml.Node* name = child (item, "name");
        if (name == null) {
            return null;
        }

        var code = name->get_content ();
        Xml.Node* description = child (item, "description");
        if (description != null && !found.contains (prefix + code)) {
            found[prefix + code] = description->get_content ();
        }

        return code;
    }

    private static Xml.Node* child (Xml.Node* parent, string name) {
        for (Xml.Node* node = parent == null ? null : parent->children; node != null; node = node->next) {
            if (node->type == Xml.ElementType.ELEMENT_NODE && node->name == name) {
                return node;
            }
        }

        return null;
    }
}
