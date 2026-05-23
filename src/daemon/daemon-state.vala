/*
 * Singleton holder of the engine and per-account state.
 *
 * Lives for the lifetime of the daemon. Methods.vala reaches into this
 * to perform engine operations.
 */

namespace Reary {

public class AccountState : GLib.Object {
    public Geary.AccountInformation info;
    public Geary.Account account;
    // Map folder string-id (path-as-string) -> open Folder + monitor.
    public GLib.HashTable<string, Geary.Folder> folders =
        new GLib.HashTable<string, Geary.Folder>(str_hash, str_equal);
    public GLib.HashTable<string, Geary.App.ConversationMonitor> monitors =
        new GLib.HashTable<string, Geary.App.ConversationMonitor>(str_hash, str_equal);

    public AccountState(Geary.AccountInformation info, Geary.Account account) {
        this.info = info;
        this.account = account;
    }
}

public class State : GLib.Object {

    public static State instance { get; private set; }

    public Reary.Config config;
    public Geary.Engine engine;
    public Geary.CredentialsMediator mediator;
    public GLib.HashTable<string, AccountState> accounts =
        new GLib.HashTable<string, AccountState>(str_hash, str_equal);
    public Reary.RpcServer? rpc;

    private static GLib.File resource_dir;

    public static void install(Reary.Config config,
                               Geary.Engine engine,
                               Geary.CredentialsMediator mediator,
                               GLib.File res_dir) {
        var s = new State();
        s.config = config;
        s.engine = engine;
        s.mediator = mediator;
        resource_dir = res_dir;
        instance = s;
    }

    /**
     * Register and open an account against the engine.
     *
     * Used both during startup (per config entry) and at runtime when
     * the user adds a new account via the UI. Pushes account-ready or
     * account-error notifications either way.
     */
    public static async void register_account(Reary.AccountConfig ac) {
        var inst = instance;
        if (inst == null) return;

        info(@"opening account: $(ac.email)");

        var primary_mailbox = new Geary.RFC822.MailboxAddress(ac.name, ac.email);
        var info_obj = new Geary.AccountInformation(
            ac.id,
            Geary.ServiceProvider.OTHER,
            inst.mediator,
            primary_mailbox
        );

        var data_root = GLib.File.new_for_path(
            GLib.Environment.get_user_data_dir() + "/reary/" + ac.id
        );
        try { data_root.make_directory_with_parents(); } catch (GLib.Error _e) {}
        info_obj.set_account_directories(data_root, data_root);

        info_obj.incoming.host = ac.imap_host;
        info_obj.incoming.port = ac.imap_port;
        info_obj.incoming.transport_security = ac.imap_tls
            ? Geary.TlsNegotiationMethod.TRANSPORT
            : Geary.TlsNegotiationMethod.NONE;
        info_obj.incoming.credentials =
            new Geary.Credentials(Geary.Credentials.Method.PASSWORD, ac.username);
        info_obj.incoming.credentials_requirement =
            Geary.Credentials.Requirement.CUSTOM;

        info_obj.outgoing.host = ac.smtp_host;
        info_obj.outgoing.port = ac.smtp_port;
        info_obj.outgoing.transport_security = ac.smtp_tls
            ? Geary.TlsNegotiationMethod.TRANSPORT
            : Geary.TlsNegotiationMethod.START_TLS;
        info_obj.outgoing.credentials_requirement =
            Geary.Credentials.Requirement.USE_INCOMING;

        try {
            inst.engine.add_account(info_obj);
            var account = inst.engine.get_account(info_obj);
            var st = new Reary.AccountState(info_obj, account);
            inst.accounts.insert(ac.id, st);

            // Surface engine problems (auth failures, TLS issues, IMAP errors)
            // as RPC notifications so the frontend can show them.
            account.report_problem.connect((report) => {
                var p = new Json.Object();
                p.set_string_member("account_id", ac.id);
                string msg = "Unknown account problem";
                if (report.error != null) {
                    string? full = report.error.format_full_error();
                    if (full != null) msg = full;
                }
                p.set_string_member("error", msg);
                Reary.RpcServer.notify("account-error", p);
            });
            account.information.authentication_failure.connect((service) => {
                var p = new Json.Object();
                p.set_string_member("account_id", ac.id);
                p.set_string_member("error", "Authentifizierung fehlgeschlagen ("
                    + (service.protocol == Geary.Protocol.IMAP ? "IMAP" : "SMTP")
                    + "). Passwort prüfen.");
                Reary.RpcServer.notify("account-error", p);
            });
            account.information.untrusted_host.connect((service, cx) => {
                var p = new Json.Object();
                p.set_string_member("account_id", ac.id);
                p.set_string_member("error", "TLS-Zertifikat von "
                    + service.host + " wird nicht vertraut.");
                Reary.RpcServer.notify("account-error", p);
            });
            account.folders_available_unavailable.connect((available, _u) => {
                if (available != null && available.size > 0) {
                    var p = new Json.Object();
                    p.set_string_member("account_id", ac.id);
                    Reary.RpcServer.notify("folders-changed", p);
                    stderr.printf("[reary-daemon] folders-available: %d\n",
                        available.size);
                }
            });

            account.incoming.notify["current-status"].connect(() => {
                stderr.printf("[reary-daemon] IMAP status: %s\n",
                    account.incoming.current_status.to_value());
            });
            account.outgoing.notify["current-status"].connect(() => {
                stderr.printf("[reary-daemon] SMTP status: %s\n",
                    account.outgoing.current_status.to_value());
            });
            account.incoming.connection_error.connect((err) => {
                stderr.printf("[reary-daemon] IMAP connection_error: %s\n",
                    err.format_full_error() ?? "?");
            });
            account.incoming.unrecoverable_error.connect((err) => {
                stderr.printf("[reary-daemon] IMAP unrecoverable: %s\n",
                    err.format_full_error() ?? "?");
            });

            yield account.open_async(null);

            var p = new Json.Object();
            p.set_string_member("account_id", ac.id);
            Reary.RpcServer.notify("account-ready", p);
        } catch (GLib.Error e) {
            warning("failed to open %s: %s", ac.email, e.message);
            var p = new Json.Object();
            p.set_string_member("account_id", ac.id);
            p.set_string_member("error", e.message);
            Reary.RpcServer.notify("account-error", p);
        }
    }

    private static void info(string s) {
        stderr.printf("[reary-daemon] %s\n", s);
    }

    public AccountState? get(string id) {
        return accounts.lookup(id);
    }

    public Geary.Folder? folder_for(string account_id, string folder_id) {
        var acc = get(account_id);
        if (acc == null) return null;
        var existing = acc.folders.lookup(folder_id);
        if (existing != null) return existing;
        foreach (var f in acc.account.list_folders()) {
            if (folder_key(f) == folder_id) {
                acc.folders.insert(folder_id, f);
                return f;
            }
        }
        return null;
    }

    /** Stable string ID for a folder, suitable for round-trips via RPC. */
    public static string folder_key(Geary.Folder f) {
        return f.path.to_string();
    }
}

}
