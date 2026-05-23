/*
 * Plain-JSON config loader for reary-daemon.
 *
 * Schema (~/.config/reary/accounts.json):
 *   {
 *     "accounts": [
 *       {
 *         "id": "primary",
 *         "email": "you@example.com",
 *         "name": "Privat",
 *         "username": "you",
 *         "password": "secret",
 *         "imap_host": "imap.example.com", "imap_port": 993, "imap_tls": true,
 *         "smtp_host": "smtp.example.com", "smtp_port": 465, "smtp_tls": true
 *       }
 *     ]
 *   }
 */

namespace Reary {

public class AccountConfig {
    public string id;
    public string email;
    public string name;
    public string username;
    public string password;
    public string imap_host;
    public uint16 imap_port;
    public bool imap_tls;
    public string smtp_host;
    public uint16 smtp_port;
    public bool smtp_tls;
    public string signature;
    // Additional From addresses ("you+work@example.com", "old@host.de")
    public Gee.List<string> aliases = new Gee.ArrayList<string>();
}

public class GlobalSettings {
    public bool show_notifications = true;
    public int sync_interval_seconds = 60;
    public string theme = "auto";  // "auto" | "light" | "dark"
}

public class Config {

    public Gee.List<AccountConfig> accounts =
        new Gee.ArrayList<AccountConfig>();
    public GlobalSettings settings = new GlobalSettings();

    public static GLib.File config_path() {
        return GLib.File.new_for_path(
            GLib.Environment.get_user_config_dir() + "/reary/accounts.json"
        );
    }

    public static Config load() throws GLib.Error {
        var cfg = new Config();
        var path = config_path();
        if (!path.query_exists()) {
            warning("No config at %s — using empty config", path.get_path());
            return cfg;
        }

        var parser = new Json.Parser();
        parser.load_from_file(path.get_path());
        var root = parser.get_root().get_object();
        if (root.has_member("settings")) {
            var so = root.get_object_member("settings");
            cfg.settings.show_notifications =
                so.get_boolean_member_with_default("show_notifications", true);
            cfg.settings.sync_interval_seconds =
                (int) so.get_int_member_with_default("sync_interval_seconds", 60);
            cfg.settings.theme =
                so.get_string_member_with_default("theme", "auto");
        }
        if (!root.has_member("accounts")) return cfg;
        var arr = root.get_array_member("accounts");
        for (uint i = 0; i < arr.get_length(); i++) {
            var o = arr.get_object_element(i);
            var ac = new AccountConfig();
            ac.id         = o.get_string_member_with_default("id", "primary");
            ac.email      = o.get_string_member_with_default("email", "");
            ac.name       = o.get_string_member_with_default("name", ac.email);
            ac.username   = o.get_string_member_with_default("username", ac.email);
            ac.password   = o.get_string_member_with_default("password", "");
            ac.imap_host  = o.get_string_member_with_default("imap_host", "");
            ac.imap_port  = (uint16) o.get_int_member_with_default("imap_port", 993);
            ac.imap_tls   = o.get_boolean_member_with_default("imap_tls", true);
            ac.smtp_host  = o.get_string_member_with_default("smtp_host", "");
            ac.smtp_port  = (uint16) o.get_int_member_with_default("smtp_port", 465);
            ac.smtp_tls   = o.get_boolean_member_with_default("smtp_tls", true);
            ac.signature  = o.get_string_member_with_default("signature", "");
            if (o.has_member("aliases")) {
                var aa = o.get_array_member("aliases");
                for (uint j = 0; j < aa.get_length(); j++) {
                    ac.aliases.add(aa.get_string_element(j));
                }
            }
            cfg.accounts.add(ac);
        }
        return cfg;
    }

    /** Re-serialise the entire config to disk. */
    public static void save(Reary.Config cfg) throws GLib.Error {
        var arr = new Json.Array();
        foreach (var a in cfg.accounts) {
            arr.add_object_element(serialize_account(a));
        }
        var settings_obj = new Json.Object();
        settings_obj.set_boolean_member("show_notifications", cfg.settings.show_notifications);
        settings_obj.set_int_member("sync_interval_seconds", cfg.settings.sync_interval_seconds);
        settings_obj.set_string_member("theme", cfg.settings.theme);

        var root_obj = new Json.Object();
        root_obj.set_array_member("accounts", arr);
        root_obj.set_object_member("settings", settings_obj);
        var root = new Json.Node(Json.NodeType.OBJECT);
        root.set_object(root_obj);

        var gen = new Json.Generator();
        gen.set_root(root);
        gen.pretty = true;

        var path = config_path();
        try { path.get_parent().make_directory_with_parents(); }
        catch (GLib.IOError.EXISTS _e) { }
        gen.to_file(path.get_path());
    }

    private static Json.Object serialize_account(AccountConfig a) {
        var o = new Json.Object();
        o.set_string_member("id", a.id);
        o.set_string_member("email", a.email);
        o.set_string_member("name", a.name);
        o.set_string_member("username", a.username);
        o.set_string_member("password", a.password);
        o.set_string_member("imap_host", a.imap_host);
        o.set_int_member("imap_port", a.imap_port);
        o.set_boolean_member("imap_tls", a.imap_tls);
        o.set_string_member("smtp_host", a.smtp_host);
        o.set_int_member("smtp_port", a.smtp_port);
        o.set_boolean_member("smtp_tls", a.smtp_tls);
        o.set_string_member("signature", a.signature ?? "");
        var aa = new Json.Array();
        foreach (var alias in a.aliases) aa.add_string_element(alias);
        o.set_array_member("aliases", aa);
        return o;
    }

    /** Append an account to the config file (creating it if missing). */
    public static void append(AccountConfig ac) throws GLib.Error {
        var existing = load();
        existing.accounts.add(ac);
        save(existing);
    }
}

}
