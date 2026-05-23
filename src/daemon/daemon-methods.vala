/*
 * RPC methods backed by libgeary-engine.
 *
 * NOTE: these methods are *synchronous from the RPC perspective* — i.e.
 * they kick off engine work and return either an immediate snapshot or
 * wait for the work via GLib.MainLoop blocking. Long-running streams
 * (new conversations appearing) are pushed as JSON-RPC notifications.
 */

namespace Reary.Methods {

public void register_all(Reary.RpcServer server) {
    server.register("ping",                ping);
    server.register("listAccounts",        list_accounts);
    server.register("listFolders",         list_folders);
    server.register("listConversations",   list_conversations);
    server.register("getConversationBody", get_conversation_body);
    server.register("getThread",           get_thread);
    server.register("getAttachment",       get_attachment);
    server.register("markRead",            mark_read);
    server.register("toggleStar",          toggle_star);
    server.register("search",              search);
    server.register("sendEmail",           send_email);
    server.register("saveDraft",           save_draft);
    server.register("listDrafts",          list_drafts);
    server.register("deleteDraft",         delete_draft);
    server.register("moveConversation",    move_conversation);
    server.register("archiveConversation", archive_conversation);
    server.register("deleteConversation",  delete_conversation);
    server.register("listUnsubscribe",     list_unsubscribe);
    server.register("createFolder",        create_folder);
    server.register("renameFolder",        rename_folder);
    server.register("deleteFolder",        delete_folder);
    server.register("updateAccount",       update_account);
    server.register("removeAccount",       remove_account);
    server.register("addAccount",          add_account);
    server.register("testConnection",      test_connection);
    server.register("triggerSync",         trigger_sync);
    server.register("getSettings",         get_settings);
    server.register("setSettings",         set_settings);
}

public Json.Node? test_connection(Json.Object? params) throws GLib.Error {
    if (params == null) throw new Reary.RpcError.INVALID_PARAMS("params required");

    string? host = str_param(params, "imap_host");
    int port = params.has_member("imap_port") ? (int) params.get_int_member("imap_port") : 993;
    bool tls = bool_param(params, "imap_tls", true);
    string? user = str_param(params, "username");
    string? pass = str_param(params, "password");
    if (host == null || user == null || pass == null)
        throw new Reary.RpcError.INVALID_PARAMS("imap_host, username, password required");

    var loop = new GLib.MainLoop();
    var result = new Json.Object();
    result.set_boolean_member("ok", false);
    result.set_string_member("error", "");

    try_imap_login.begin(host, (uint16) port, tls, user, pass, (obj, res) => {
        try {
            var err = try_imap_login.end(res);
            if (err == null) {
                result.remove_member("ok");
                result.set_boolean_member("ok", true);
            } else {
                result.set_string_member("error", err);
            }
        } catch (GLib.Error e) {
            result.set_string_member("error", e.message);
        }
        loop.quit();
    });
    GLib.Timeout.add(15000, () => {
        result.set_string_member("error", "Timeout (15s)");
        loop.quit();
        return GLib.Source.REMOVE;
    });
    loop.run();
    return obj_node(result);
}

private async string? try_imap_login(string host, uint16 port, bool tls,
                                     string user, string pass) {
    try {
        var addr_enum = new GLib.NetworkAddress(host, port);
        var client = new GLib.SocketClient();
        client.tls = tls;
        client.tls_validation_flags = 0;
        var cx = yield client.connect_async(addr_enum, null);
        var input = new GLib.DataInputStream(cx.input_stream);
        input.newline_type = GLib.DataStreamNewlineType.CR_LF;
        var output = cx.output_stream;

        // Read greeting
        string? line = yield input.read_line_async(GLib.Priority.DEFAULT, null);
        if (line == null || !line.contains("OK")) {
            return "IMAP-Greeting fehlt: " + (line ?? "(nichts)");
        }

        // Try AUTHENTICATE PLAIN first (works with more strict servers).
        string? auth_err = yield try_authenticate_plain(input, output, user, pass);
        if (auth_err == null) return null;

        // Fall back to LOGIN (RFC 3501).
        string? login_err = yield try_login(input, output, user, pass);
        if (login_err == null) return null;

        return "AUTHENTICATE PLAIN: " + auth_err + " | LOGIN: " + login_err;
    } catch (GLib.Error e) {
        return e.message;
    }
}

private async string? try_authenticate_plain(GLib.DataInputStream input,
                                             GLib.OutputStream output,
                                             string user, string pass)
    throws GLib.Error {
    // AUTHENTICATE PLAIN: send "\0user\0pass" base64 after the +-continuation.
    string cmd = "a100 AUTHENTICATE PLAIN\r\n";
    size_t written;
    yield output.write_all_async(cmd.data, GLib.Priority.DEFAULT, null, out written);

    string? cont = yield input.read_line_async(GLib.Priority.DEFAULT, null);
    if (cont == null) return "Server brach die Verbindung ab";
    if (!cont.has_prefix("+")) {
        // Server may have sent a tagged NO immediately (mechanism unsupported)
        if (cont.has_prefix("a100 ")) return strip_status(cont);
        return "Unerwartete Antwort: " + cont;
    }

    var sb = new GLib.StringBuilder();
    sb.append_c('\0');
    sb.append(user);
    sb.append_c('\0');
    sb.append(pass);
    string token = GLib.Base64.encode(sb.str.data) + "\r\n";
    yield output.write_all_async(token.data, GLib.Priority.DEFAULT, null, out written);

    for (int i = 0; i < 10; i++) {
        string? rline = yield input.read_line_async(GLib.Priority.DEFAULT, null);
        if (rline == null) return "Verbindung geschlossen";
        if (rline.has_prefix("a100 ")) {
            if (rline.contains(" OK ")) return null;
            return strip_status(rline);
        }
    }
    return "Keine AUTHENTICATE-Antwort";
}

private async string? try_login(GLib.DataInputStream input,
                                GLib.OutputStream output,
                                string user, string pass) throws GLib.Error {
    string cmd = "a200 LOGIN \"%s\" \"%s\"\r\n".printf(
        user.replace("\\", "\\\\").replace("\"", "\\\""),
        pass.replace("\\", "\\\\").replace("\"", "\\\"")
    );
    size_t written;
    yield output.write_all_async(cmd.data, GLib.Priority.DEFAULT, null, out written);

    for (int i = 0; i < 10; i++) {
        string? rline = yield input.read_line_async(GLib.Priority.DEFAULT, null);
        if (rline == null) return "Verbindung geschlossen";
        if (rline.has_prefix("a200 ")) {
            if (rline.contains(" OK ")) return null;
            return strip_status(rline);
        }
    }
    return "Keine LOGIN-Antwort";
}

private string strip_status(string line) {
    // "a200 NO [reason] message" → "[reason] message"
    int sp = line.index_of(" ", 5);
    if (sp < 0) return line;
    return line.substring(sp + 1).strip();
}

// ---------------------------------------------------------------------
//  JSON helpers
// ---------------------------------------------------------------------

internal Json.Node string_node(string s) {
    var n = new Json.Node(Json.NodeType.VALUE); n.set_string(s); return n;
}
private Json.Node bool_node(bool b) {
    var n = new Json.Node(Json.NodeType.VALUE); n.set_boolean(b); return n;
}
internal Json.Node obj_node(Json.Object o) {
    var n = new Json.Node(Json.NodeType.OBJECT); n.set_object(o); return n;
}
internal Json.Node arr_node(Json.Array a) {
    var n = new Json.Node(Json.NodeType.ARRAY); n.set_array(a); return n;
}

internal string? str_param(Json.Object? p, string key) {
    if (p == null || !p.has_member(key)) return null;
    var node = p.get_member(key);
    if (node.get_node_type() != Json.NodeType.VALUE) return null;
    return node.get_string();
}
internal bool bool_param(Json.Object? p, string key, bool fallback = false) {
    if (p == null || !p.has_member(key)) return fallback;
    var node = p.get_member(key);
    if (node.get_node_type() != Json.NodeType.VALUE) return fallback;
    return node.get_boolean();
}

// Sync wrapper for an async block, so RPC handlers can call engine code
// without changing their (sync) signature.
private void run_sync(owned GLib.SourceFunc fn) {
    fn();
}

// ---------------------------------------------------------------------
//  Methods
// ---------------------------------------------------------------------

public Json.Node? ping(Json.Object? params) throws GLib.Error {
    return string_node("pong");
}

public Json.Node? list_accounts(Json.Object? params) throws GLib.Error {
    var arr = new Json.Array();
    foreach (var ac in Reary.State.instance.config.accounts) {
        var o = new Json.Object();
        o.set_string_member("id", ac.id);
        o.set_string_member("email", ac.email);
        o.set_string_member("name", ac.name);
        arr.add_object_element(o);
    }
    return arr_node(arr);
}

public Json.Node? list_folders(Json.Object? params) throws GLib.Error {
    string? account_id = str_param(params, "account_id");
    if (account_id == null) throw new Reary.RpcError.INVALID_PARAMS("account_id required");

    var st = Reary.State.instance.get(account_id);
    if (st == null) throw new Reary.RpcError.NOT_FOUND("Unknown account: " + account_id);

    var arr = new Json.Array();
    foreach (var f in st.account.list_folders()) {
        // Hide Geary's internal local outbox + any $-prefixed special folders.
        if (f.used_as == Geary.Folder.SpecialUse.OUTBOX) continue;
        if (f.path.name.has_prefix("$")) continue;

        var props = f.properties;
        var o = new Json.Object();
        o.set_string_member("id", Reary.State.folder_key(f));
        o.set_string_member("name", display_name_for(f));
        o.set_int_member("unread", props != null ? (int64) props.email_unread : 0);
        o.set_int_member("total",  props != null ? (int64) props.email_total : 0);
        o.set_string_member("special", special_kind(f.used_as));

        // Path components — frontend uses these for hierarchy + indentation
        var parts = new Json.Array();
        foreach (string el in f.path.as_array()) parts.add_string_element(el);
        o.set_array_member("path", parts);

        arr.add_object_element(o);
    }
    return arr_node(arr);
}

private string special_kind(Geary.Folder.SpecialUse use) {
    switch (use) {
        case Geary.Folder.SpecialUse.INBOX:    return "inbox";
        case Geary.Folder.SpecialUse.SENT:     return "sent";
        case Geary.Folder.SpecialUse.DRAFTS:   return "drafts";
        case Geary.Folder.SpecialUse.TRASH:    return "trash";
        case Geary.Folder.SpecialUse.JUNK:     return "junk";
        case Geary.Folder.SpecialUse.ARCHIVE:  return "archive";
        case Geary.Folder.SpecialUse.ALL_MAIL: return "all";
        default: return "";
    }
}

private string display_name_for(Geary.Folder f) {
    // Use the well-known label when it's a special folder, otherwise
    // fall back to the last path element.
    var use = f.used_as;
    switch (use) {
        case Geary.Folder.SpecialUse.INBOX:   return "Posteingang";
        case Geary.Folder.SpecialUse.SENT:    return "Gesendet";
        case Geary.Folder.SpecialUse.DRAFTS:  return "Entwürfe";
        case Geary.Folder.SpecialUse.TRASH:   return "Papierkorb";
        case Geary.Folder.SpecialUse.JUNK:    return "Spam";
        case Geary.Folder.SpecialUse.ARCHIVE: return "Archiv";
        case Geary.Folder.SpecialUse.ALL_MAIL: return "Alle Nachrichten";
        default: return f.path.name;
    }
}

public Json.Node? list_conversations(Json.Object? params) throws GLib.Error {
    string? account_id = str_param(params, "account_id");
    string? folder_id  = str_param(params, "folder_id");
    bool fu = bool_param(params, "filter_unread");
    bool fs = bool_param(params, "filter_starred");
    if (account_id == null || folder_id == null)
        throw new Reary.RpcError.INVALID_PARAMS("account_id and folder_id required");

    var st = Reary.State.instance.get(account_id);
    if (st == null) throw new Reary.RpcError.NOT_FOUND("Unknown account");
    var folder = Reary.State.instance.folder_for(account_id, folder_id);
    if (folder == null) throw new Reary.RpcError.NOT_FOUND("Unknown folder");

    var monitor = ensure_monitor(st, folder);

    // Wait briefly for the first scan to populate (initial open is async).
    if (monitor.size == 0) {
        wait_briefly_for_scan(monitor, 1500);
    }

    var arr = new Json.Array();
    foreach (var convo in monitor.read_only_view) {
        if (fu && !convo.is_unread()) continue;
        if (fs && !convo.is_flagged()) continue;
        arr.add_object_element(conversation_summary(convo));
    }
    return arr_node(arr);
}

internal Geary.App.ConversationMonitor ensure_monitor(AccountState st,
                                                     Geary.Folder folder) {
    string key = Reary.State.folder_key(folder);
    var existing = st.monitors.lookup(key);
    if (existing != null) return existing;

    var mon = new Geary.App.ConversationMonitor(
        folder,
        Geary.Email.Field.ENVELOPE
        | Geary.Email.Field.FLAGS
        | Geary.Email.Field.PROPERTIES
        | Geary.Email.Field.PREVIEW,
        25
    );

    mon.conversations_added.connect((convos) => {
        push_conv_event("conversations-added", st.info.id, key, convos);
    });
    mon.conversations_removed.connect((convos) => {
        push_conv_event("conversations-removed", st.info.id, key, convos);
    });
    mon.email_flags_changed.connect((convo, email) => {
        var arr = new Json.Array();
        arr.add_object_element(conversation_summary(convo));
        push_event("conversation-updated", st.info.id, key, arr);
    });

    mon.start_monitoring.begin(Geary.Folder.OpenFlags.NO_DELAY, null,
        (obj, res) => {
            try { mon.start_monitoring.end(res); }
            catch (GLib.Error e) { warning("monitor failed: %s", e.message); }
        });

    st.monitors.insert(key, mon);
    return mon;
}

private void push_conv_event(string method, string account_id, string folder_id,
                             Gee.Collection<Geary.App.Conversation> convos) {
    var arr = new Json.Array();
    foreach (var c in convos) arr.add_object_element(conversation_summary(c));
    push_event(method, account_id, folder_id, arr);
}

private void push_event(string method, string account_id, string folder_id,
                        Json.Array convos) {
    var p = new Json.Object();
    p.set_string_member("account_id", account_id);
    p.set_string_member("folder_id", folder_id);
    p.set_array_member("conversations", convos);
    Reary.RpcServer.notify(method, p);
}

internal void wait_briefly_for_scan(Geary.App.ConversationMonitor mon,
                                   int max_ms) {
    var loop = new GLib.MainLoop();
    var done = false;
    ulong handler = mon.scan_completed.connect(() => {
        done = true; loop.quit();
    });
    GLib.Timeout.add(max_ms, () => {
        if (!done) loop.quit();
        return GLib.Source.REMOVE;
    });
    loop.run();
    mon.disconnect(handler);
}

internal Json.Object conversation_summary(Geary.App.Conversation convo) {
    var latest = convo.get_latest_recv_email(Geary.App.Conversation.Location.ANYWHERE);
    var o = new Json.Object();
    o.set_string_member("id", convo_id(convo));
    o.set_string_member("subject", latest != null && latest.subject != null
        ? latest.subject.to_string() : "(kein Betreff)");
    o.set_string_member("preview", latest != null
        ? latest.get_preview_as_string() : "");
    o.set_string_member("from", latest != null && latest.from != null
        ? latest.from.to_string() : "(unbekannt)");
    var d = (latest != null && latest.date != null)
        ? latest.date.value.format("%Y-%m-%dT%H:%M:%S") : "";
    o.set_string_member("date", d);
    o.set_boolean_member("unread", convo.is_unread());
    o.set_boolean_member("starred", convo.is_flagged());
    o.set_int_member("count", convo.get_count());
    return o;
}

internal string convo_id(Geary.App.Conversation convo) {
    var latest = convo.get_latest_recv_email(Geary.App.Conversation.Location.ANYWHERE);
    if (latest == null) return "";
    return latest.id.to_variant().print(false);
}

public Json.Node? get_conversation_body(Json.Object? params) throws GLib.Error {
    string? cid = str_param(params, "conversation_id");
    string? account_id = str_param(params, "account_id");
    string? folder_id = str_param(params, "folder_id");
    if (cid == null) throw new Reary.RpcError.INVALID_PARAMS("conversation_id required");

    // Find the convo in any open monitor that matches.
    Geary.App.Conversation? target = null;
    foreach (var st in Reary.State.instance.accounts.get_values()) {
        if (account_id != null && st.info.id != account_id) continue;
        foreach (var mon in st.monitors.get_values()) {
            foreach (var c in mon.read_only_view) {
                if (convo_id(c) == cid) { target = c; break; }
            }
            if (target != null) break;
        }
        if (target != null) break;
    }
    if (target == null) throw new Reary.RpcError.NOT_FOUND("Unknown conversation");

    var latest = target.get_latest_recv_email(Geary.App.Conversation.Location.ANYWHERE);
    string html = "(no body)";
    if (latest != null) {
        try {
            var msg = latest.get_message();
            if (msg != null) {
                bool found_html = false;
                try {
                    html = msg.get_html_body(null);
                    found_html = true;
                } catch (GLib.Error _e) { /* no html */ }
                if (!found_html) {
                    try {
                        var text = msg.get_plain_body(false, null);
                        html = "<pre style=\"white-space:pre-wrap\">" +
                               GLib.Markup.escape_text(text) + "</pre>";
                    } catch (GLib.Error _e) { /* no text */ }
                }
            }
        } catch (GLib.Error e) {
            html = "<i>Fehler beim Laden: " +
                   GLib.Markup.escape_text(e.message) + "</i>";
        }
    }

    var o = new Json.Object();
    o.set_string_member("id", cid);
    o.set_string_member("html", html);
    return obj_node(o);
}

public Json.Node? mark_read(Json.Object? params) throws GLib.Error {
    string? cid = str_param(params, "conversation_id");
    bool read = bool_param(params, "read", true);
    if (cid == null) throw new Reary.RpcError.INVALID_PARAMS("conversation_id required");

    apply_flag_change(cid, Geary.EmailFlags.UNREAD, !read);
    var o = new Json.Object(); o.set_boolean_member("ok", true);
    return obj_node(o);
}

public Json.Node? toggle_star(Json.Object? params) throws GLib.Error {
    string? cid = str_param(params, "conversation_id");
    if (cid == null) throw new Reary.RpcError.INVALID_PARAMS("conversation_id required");

    var convo = find_conv(cid);
    if (convo == null) throw new Reary.RpcError.NOT_FOUND("Unknown conversation");
    bool new_starred = !convo.is_flagged();
    apply_flag_change(cid, Geary.EmailFlags.FLAGGED, new_starred);

    var o = new Json.Object();
    o.set_boolean_member("ok", true);
    o.set_boolean_member("starred", new_starred);
    return obj_node(o);
}

internal Geary.App.Conversation? find_conv(string cid) {
    foreach (var st in Reary.State.instance.accounts.get_values()) {
        foreach (var mon in st.monitors.get_values()) {
            foreach (var c in mon.read_only_view) {
                if (convo_id(c) == cid) return c;
            }
        }
    }
    return null;
}

private void apply_flag_change(string cid, Geary.NamedFlag flag, bool set) {
    var convo = find_conv(cid);
    if (convo == null) return;

    var ids = new Gee.ArrayList<Geary.EmailIdentifier>();
    foreach (var e in convo.get_emails(
            Geary.App.Conversation.Ordering.NONE)) {
        ids.add(e.id);
    }

    var folder = convo.base_folder;
    var supports_mark = folder as Geary.FolderSupport.Mark;
    if (supports_mark == null) return;

    var to_add = new Geary.EmailFlags();
    var to_remove = new Geary.EmailFlags();
    if (set) to_add.add(flag); else to_remove.add(flag);

    supports_mark.mark_email_async.begin(ids, to_add, to_remove, null, (obj, res) => {
        try { supports_mark.mark_email_async.end(res); }
        catch (GLib.Error e) { warning("mark failed: %s", e.message); }
    });
}

public Json.Node? search(Json.Object? params) throws GLib.Error {
    string? account_id = str_param(params, "account_id");
    string? query = str_param(params, "query");
    if (account_id == null || query == null || query.strip() == "")
        return arr_node(new Json.Array());

    var st = Reary.State.instance.get(account_id);
    if (st == null) throw new Reary.RpcError.NOT_FOUND("Unknown account");

    var arr = new Json.Array();
    var loop = new GLib.MainLoop();

    var terms = new Gee.ArrayList<Geary.SearchQuery.Term>();
    terms.add(new Geary.SearchQuery.EmailTextTerm(
        Geary.SearchQuery.EmailTextTerm.Property.ALL,
        Geary.SearchQuery.Strategy.CONSERVATIVE,
        query
    ));
    var sq = st.account.new_search_query(terms, query);

    st.account.local_search_async.begin(sq, 25, 0, null, null, null,
        (obj, res) => {
            try {
                var ids = st.account.local_search_async.end(res);
                if (ids != null) {
                    foreach (var mon in st.monitors.get_values()) {
                        foreach (var c in mon.read_only_view) {
                            foreach (var e in c.get_emails(
                                    Geary.App.Conversation.Ordering.NONE)) {
                                if (ids.contains(e.id)) {
                                    arr.add_object_element(
                                        conversation_summary(c));
                                    break;
                                }
                            }
                        }
                    }
                }
            } catch (GLib.Error e) {
                warning("search failed: %s", e.message);
            }
            loop.quit();
        });
    GLib.Timeout.add(3000, () => { loop.quit(); return GLib.Source.REMOVE; });
    loop.run();
    return arr_node(arr);
}

public Json.Node? send_email(Json.Object? params) throws GLib.Error {
    string? account_id = str_param(params, "account_id");
    if (account_id == null)
        throw new Reary.RpcError.INVALID_PARAMS("account_id required");
    var st = Reary.State.instance.get(account_id);
    if (st == null) throw new Reary.RpcError.NOT_FOUND("Unknown account");

    var composed = build_composed(st, params);
    var smtp = st.account.outgoing as Geary.Smtp.ClientService;
    if (smtp == null) throw new Reary.RpcError.INTERNAL("No SMTP service");

    var loop = new GLib.MainLoop();
    GLib.Error? err = null;
    smtp.send_email.begin(composed, null, (obj, res) => {
        try { smtp.send_email.end(res); }
        catch (GLib.Error e) { err = e; }
        loop.quit();
    });
    loop.run();
    if (err != null) throw err;

    var o = new Json.Object();
    o.set_boolean_member("ok", true);
    o.set_string_member("id", "");

    var notify_params = new Json.Object();
    notify_params.set_string_member("account_id", account_id);
    Reary.RpcServer.notify("sent", notify_params);
    return obj_node(o);
}

public Json.Node? add_account(Json.Object? params) throws GLib.Error {
    if (params == null) throw new Reary.RpcError.INVALID_PARAMS("params required");

    var ac = new Reary.AccountConfig();
    ac.id        = "acc-" + ((int64) GLib.get_monotonic_time()).to_string();
    ac.email     = str_param(params, "email") ?? "";
    ac.name      = str_param(params, "name") ?? ac.email;
    ac.username  = str_param(params, "username") ?? ac.email;
    ac.password  = str_param(params, "password") ?? "";
    ac.imap_host = str_param(params, "imap_host") ?? "";
    ac.smtp_host = str_param(params, "smtp_host") ?? "";
    if (params.has_member("imap_port"))
        ac.imap_port = (uint16) params.get_int_member("imap_port");
    if (params.has_member("smtp_port"))
        ac.smtp_port = (uint16) params.get_int_member("smtp_port");
    ac.imap_tls = bool_param(params, "use_tls", true);
    ac.smtp_tls = bool_param(params, "use_tls", true);

    // Persist to config file
    Reary.Config.append(ac);

    // Also add to the in-memory config so the credentials mediator finds it.
    Reary.State.instance.config.accounts.add(ac);

    // Notify the frontend that the account exists (so it appears in the
    // account list immediately while the IMAP open is still running).
    var added = new Json.Object();
    added.set_string_member("id", ac.id);
    added.set_string_member("email", ac.email);
    Reary.RpcServer.notify("account-added", added);

    // Register and open live. account-ready/account-error notifications
    // will reach the frontend asynchronously.
    Reary.State.register_account.begin(ac);

    var o = new Json.Object();
    o.set_boolean_member("ok", true);
    o.set_string_member("id", ac.id);
    return obj_node(o);
}

public Json.Node? trigger_sync(Json.Object? params) throws GLib.Error {
    string? account_id = str_param(params, "account_id");
    if (account_id == null) throw new Reary.RpcError.INVALID_PARAMS("account_id required");
    var st = Reary.State.instance.get(account_id);
    if (st == null) throw new Reary.RpcError.NOT_FOUND("Unknown account");

    // Trigger a remote folder refresh — this hits IMAP LIST to discover
    // the actual folder hierarchy (Posteingang, Gesendet, …).
    st.account.cancel_remote_update();

    // Drop and recreate conversation monitors — forces a fresh scan via
    // start_monitoring for whatever folder is next opened.
    foreach (var key in st.monitors.get_keys()) {
        var mon = st.monitors.lookup(key);
        if (mon != null) {
            mon.stop_monitoring.begin(null);
        }
        st.monitors.remove(key);
    }

    var o = new Json.Object(); o.set_boolean_member("ok", true);
    return obj_node(o);
}

}
