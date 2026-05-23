/*
 * Additional RPC methods — threading, attachments, folder ops, drafts,
 * account CRUD, settings. Registered from Methods.register_all().
 *
 * Kept in a separate file from daemon-methods.vala just to keep file
 * sizes manageable.
 */

namespace Reary.Methods {

// =====================================================================
//  Threading + attachments
// =====================================================================

public Json.Node? get_thread(Json.Object? params) throws GLib.Error {
    string? cid = str_param(params, "conversation_id");
    if (cid == null) throw new Reary.RpcError.INVALID_PARAMS("conversation_id required");

    var convo = find_conv(cid);
    if (convo == null) throw new Reary.RpcError.NOT_FOUND("Unknown conversation");

    var st = find_account_state_for(convo);
    if (st == null) throw new Reary.RpcError.INTERNAL("No account state for convo");

    // Fetch each email with the BODY field so .get_message() actually
    // returns content (the conversation monitor only has ENVELOPE+FLAGS).
    var arr = new Json.Array();
    var loop = new GLib.MainLoop();
    fetch_thread_async.begin(st.account, convo, arr, (obj, res) => {
        try { fetch_thread_async.end(res); }
        catch (GLib.Error e) { warning("fetch_thread: %s", e.message); }
        loop.quit();
    });
    GLib.Timeout.add(15000, () => { loop.quit(); return GLib.Source.REMOVE; });
    loop.run();
    return arr_node(arr);
}

private async void fetch_thread_async(Geary.Account account,
                                      Geary.App.Conversation convo,
                                      Json.Array arr) throws GLib.Error {
    var folder = convo.base_folder;
    foreach (var partial in convo.get_emails(
            Geary.App.Conversation.Ordering.RECV_DATE_ASCENDING)) {
        Geary.Email full = partial;
        // First try local DB (fast). If not complete, go to the folder
        // which will fetch from the IMAP server if needed.
        try {
            full = yield account.local_fetch_email_async(
                partial.id, Geary.Email.Field.ALL, null
            );
        } catch (GLib.Error _e) { /* fall through to folder fetch */ }
        if ((full.fields & Geary.Email.Field.BODY) == 0) {
            try {
                full = yield folder.fetch_email_async(
                    partial.id, Geary.Email.Field.ALL,
                    Geary.Folder.ListFlags.NONE, null
                );
            } catch (GLib.Error e) {
                warning("fetch full email: %s", e.message);
            }
        }
        arr.add_object_element(email_summary(full, folder));
    }
}

internal Json.Object email_summary(Geary.Email e, Geary.Folder base_folder) {
    var o = new Json.Object();
    o.set_string_member("id", e.id.to_variant().print(false));
    o.set_string_member("subject", e.subject != null ? e.subject.to_string() : "");
    o.set_string_member("from", e.from != null ? e.from.to_string() : "");
    o.set_string_member("to", e.to != null ? e.to.to_string() : "");
    o.set_string_member("cc", e.cc != null ? e.cc.to_string() : "");
    o.set_string_member("date",
        (e.date != null) ? e.date.value.format("%Y-%m-%dT%H:%M:%S") : "");
    o.set_boolean_member("unread",
        e.email_flags != null && e.email_flags.contains(Geary.EmailFlags.UNREAD));
    o.set_boolean_member("starred",
        e.email_flags != null && e.email_flags.contains(Geary.EmailFlags.FLAGGED));

    // Load body if we have it locally
    string html = "";
    try {
        var msg = e.get_message();
        if (msg != null) {
            try {
                html = msg.get_html_body(null);
            } catch (GLib.Error _e) {
                try {
                    var text = msg.get_plain_body(false, null);
                    html = "<pre style=\"white-space:pre-wrap\">" +
                           GLib.Markup.escape_text(text) + "</pre>";
                } catch (GLib.Error _e2) { /* leave empty */ }
            }
        }
    } catch (GLib.Error _err) { /* no full message yet */ }
    o.set_string_member("html", html);

    // Attachments
    var atts = new Json.Array();
    if (e.attachments != null) {
        int idx = 0;
        foreach (var att in e.attachments) {
            var ao = new Json.Object();
            ao.set_string_member("id", att.content_id ?? (att.content_filename ?? ""));
            ao.set_int_member("index", idx++);
            ao.set_string_member("filename",
                att.content_filename ?? ("attachment-" + (idx - 1).to_string()));
            ao.set_string_member("mime_type",
                att.content_type.get_mime_type());
            int64 size = 0;
            if (att.file != null) {
                try {
                    var fi = att.file.query_info("standard::size",
                        GLib.FileQueryInfoFlags.NONE);
                    size = fi.get_size();
                } catch (GLib.Error _err) { }
            }
            ao.set_int_member("size", size);
            atts.add_object_element(ao);
        }
    }
    o.set_array_member("attachments", atts);

    return o;
}

public Json.Node? get_attachment(Json.Object? params) throws GLib.Error {
    string? cid = str_param(params, "conversation_id");
    string? eid = str_param(params, "email_id");
    string? att_id = str_param(params, "attachment_id");
    if (cid == null || att_id == null)
        throw new Reary.RpcError.INVALID_PARAMS("conversation_id and attachment_id required");

    var convo = find_conv(cid);
    if (convo == null) throw new Reary.RpcError.NOT_FOUND("Unknown conversation");

    foreach (var e in convo.get_emails(Geary.App.Conversation.Ordering.NONE)) {
        if (eid != null && e.id.to_variant().print(false) != eid) continue;
        if (e.attachments == null) continue;
        foreach (var att in e.attachments) {
            string this_id = att.content_id ?? (att.content_filename ?? "");
            if (this_id != att_id) continue;
            if (att.file == null)
                throw new Reary.RpcError.NOT_FOUND("Attachment file missing");
            uint8[] bytes;
            att.file.load_contents(null, out bytes, null);
            var o = new Json.Object();
            o.set_string_member("filename",
                att.content_filename ?? "attachment");
            o.set_string_member("mime_type", att.content_type.get_mime_type());
            o.set_string_member("data_base64", GLib.Base64.encode(bytes));
            return obj_node(o);
        }
    }
    throw new Reary.RpcError.NOT_FOUND("Attachment not found");
}

// =====================================================================
//  Move / Archive / Delete
// =====================================================================

public Json.Node? move_conversation(Json.Object? params) throws GLib.Error {
    string? cid = str_param(params, "conversation_id");
    string? dest = str_param(params, "destination_folder_id");
    if (cid == null || dest == null)
        throw new Reary.RpcError.INVALID_PARAMS("conversation_id and destination_folder_id required");

    var convo = find_conv(cid);
    if (convo == null) throw new Reary.RpcError.NOT_FOUND("Unknown conversation");
    var src = convo.base_folder;

    var st = find_account_state_for(convo);
    if (st == null) throw new Reary.RpcError.INTERNAL("No account state for convo");
    var dest_folder = Reary.State.instance.folder_for(st.info.id, dest);
    if (dest_folder == null) throw new Reary.RpcError.NOT_FOUND("Unknown destination folder");

    var ids = email_ids(convo);
    var movable = src as Geary.FolderSupport.Move;
    if (movable == null) throw new Reary.RpcError.INTERNAL("Source folder not movable");

    var loop = new GLib.MainLoop();
    GLib.Error? err = null;
    movable.move_email_async.begin(ids, dest_folder.path, null, (obj, res) => {
        try { movable.move_email_async.end(res); }
        catch (GLib.Error e) { err = e; }
        loop.quit();
    });
    loop.run();
    if (err != null) throw err;

    var o = new Json.Object(); o.set_boolean_member("ok", true);
    return obj_node(o);
}

public Json.Node? archive_conversation(Json.Object? params) throws GLib.Error {
    string? cid = str_param(params, "conversation_id");
    if (cid == null) throw new Reary.RpcError.INVALID_PARAMS("conversation_id required");
    var convo = find_conv(cid);
    if (convo == null) throw new Reary.RpcError.NOT_FOUND("Unknown conversation");

    var src = convo.base_folder;
    var archivable = src as Geary.FolderSupport.Archive;
    if (archivable != null) {
        var ids = email_ids(convo);
        var loop = new GLib.MainLoop();
        GLib.Error? err = null;
        archivable.archive_email_async.begin(ids, null, (obj, res) => {
            try { archivable.archive_email_async.end(res); }
            catch (GLib.Error e) { err = e; }
            loop.quit();
        });
        loop.run();
        if (err != null) throw err;
    } else {
        // Fallback: find Archive folder and move there.
        var st = find_account_state_for(convo);
        Geary.Folder? archive = null;
        foreach (var f in st.account.list_folders()) {
            if (f.used_as == Geary.Folder.SpecialUse.ARCHIVE) { archive = f; break; }
        }
        if (archive == null) throw new Reary.RpcError.NOT_FOUND("No archive folder");
        var movable = src as Geary.FolderSupport.Move;
        if (movable == null) throw new Reary.RpcError.INTERNAL("Source not movable");
        var ids = email_ids(convo);
        var loop = new GLib.MainLoop();
        GLib.Error? err = null;
        movable.move_email_async.begin(ids, archive.path, null, (obj, res) => {
            try { movable.move_email_async.end(res); }
            catch (GLib.Error e) { err = e; }
            loop.quit();
        });
        loop.run();
        if (err != null) throw err;
    }

    var o = new Json.Object(); o.set_boolean_member("ok", true);
    return obj_node(o);
}

public Json.Node? delete_conversation(Json.Object? params) throws GLib.Error {
    string? cid = str_param(params, "conversation_id");
    if (cid == null) throw new Reary.RpcError.INVALID_PARAMS("conversation_id required");
    var convo = find_conv(cid);
    if (convo == null) throw new Reary.RpcError.NOT_FOUND("Unknown conversation");

    var src = convo.base_folder;
    var st = find_account_state_for(convo);
    if (st == null) throw new Reary.RpcError.INTERNAL("No account state");

    // If we're already in Trash, hard-delete via Remove. Otherwise move to Trash.
    if (src.used_as == Geary.Folder.SpecialUse.TRASH) {
        var removable = src as Geary.FolderSupport.Remove;
        if (removable == null) throw new Reary.RpcError.INTERNAL("Trash not removable");
        var ids = email_ids(convo);
        var loop = new GLib.MainLoop();
        GLib.Error? err = null;
        removable.remove_email_async.begin(ids, null, (obj, res) => {
            try { removable.remove_email_async.end(res); }
            catch (GLib.Error e) { err = e; }
            loop.quit();
        });
        loop.run();
        if (err != null) throw err;
    } else {
        Geary.Folder? trash = null;
        foreach (var f in st.account.list_folders()) {
            if (f.used_as == Geary.Folder.SpecialUse.TRASH) { trash = f; break; }
        }
        if (trash == null) throw new Reary.RpcError.NOT_FOUND("No trash folder");
        var movable = src as Geary.FolderSupport.Move;
        if (movable == null) throw new Reary.RpcError.INTERNAL("Source not movable");
        var ids = email_ids(convo);
        var loop = new GLib.MainLoop();
        GLib.Error? err = null;
        movable.move_email_async.begin(ids, trash.path, null, (obj, res) => {
            try { movable.move_email_async.end(res); }
            catch (GLib.Error e) { err = e; }
            loop.quit();
        });
        loop.run();
        if (err != null) throw err;
    }

    var o = new Json.Object(); o.set_boolean_member("ok", true);
    return obj_node(o);
}

// =====================================================================
//  Drafts
// =====================================================================

public Json.Node? save_draft(Json.Object? params) throws GLib.Error {
    string? account_id = str_param(params, "account_id");
    if (account_id == null) throw new Reary.RpcError.INVALID_PARAMS("account_id required");
    var st = Reary.State.instance.get(account_id);
    if (st == null) throw new Reary.RpcError.NOT_FOUND("Unknown account");

    var drafts = find_special(st.account, Geary.Folder.SpecialUse.DRAFTS);
    if (drafts == null) throw new Reary.RpcError.NOT_FOUND("No drafts folder");
    var create = drafts as Geary.FolderSupport.Create;
    if (create == null) throw new Reary.RpcError.INTERNAL("Drafts not create-supporting");

    var composed = build_composed(st, params);

    var loop = new GLib.MainLoop();
    GLib.Error? err = null;
    Geary.EmailIdentifier? new_id = null;
    save_draft_async.begin(create, composed, (obj, res) => {
        try { new_id = save_draft_async.end(res); }
        catch (GLib.Error e) { err = e; }
        loop.quit();
    });
    loop.run();
    if (err != null) throw err;

    string? prev = str_param(params, "previous_draft_id");
    if (prev != null) {
        delete_draft_by_id.begin(st.account, drafts, prev);
    }

    var o = new Json.Object();
    o.set_boolean_member("ok", true);
    if (new_id != null) o.set_string_member("draft_id", new_id.to_variant().print(false));
    return obj_node(o);
}

private async Geary.EmailIdentifier? save_draft_async(
        Geary.FolderSupport.Create drafts,
        Geary.ComposedEmail composed) throws GLib.Error {
    var rfc822 = yield new Geary.RFC822.Message.from_composed_email(
        composed, null, GMime.EncodingConstraint.7BIT, null
    );
    var flags = new Geary.EmailFlags();
    flags.add(Geary.EmailFlags.DRAFT);
    return yield drafts.create_email_async(rfc822, flags, null, null);
}

public Json.Node? list_drafts(Json.Object? params) throws GLib.Error {
    string? account_id = str_param(params, "account_id");
    if (account_id == null) throw new Reary.RpcError.INVALID_PARAMS("account_id required");
    var st = Reary.State.instance.get(account_id);
    if (st == null) throw new Reary.RpcError.NOT_FOUND("Unknown account");

    var drafts = find_special(st.account, Geary.Folder.SpecialUse.DRAFTS);
    if (drafts == null) return arr_node(new Json.Array());

    var mon = ensure_monitor(st, drafts);
    if (mon.size == 0) wait_briefly_for_scan(mon, 1500);

    var arr = new Json.Array();
    foreach (var c in mon.read_only_view) {
        arr.add_object_element(conversation_summary(c));
    }
    return arr_node(arr);
}

public Json.Node? delete_draft(Json.Object? params) throws GLib.Error {
    string? account_id = str_param(params, "account_id");
    string? draft_id = str_param(params, "draft_id");
    if (account_id == null || draft_id == null)
        throw new Reary.RpcError.INVALID_PARAMS("account_id and draft_id required");
    var st = Reary.State.instance.get(account_id);
    if (st == null) throw new Reary.RpcError.NOT_FOUND("Unknown account");

    var drafts = find_special(st.account, Geary.Folder.SpecialUse.DRAFTS);
    if (drafts == null) throw new Reary.RpcError.NOT_FOUND("No drafts folder");

    delete_draft_by_id.begin(st.account, drafts, draft_id);

    var o = new Json.Object(); o.set_boolean_member("ok", true);
    return obj_node(o);
}

private async void delete_draft_by_id(Geary.Account acc,
                                      Geary.Folder drafts,
                                      string draft_id_variant_str) {
    // Match by variant string round-trip
    foreach (var mon in Reary.State.instance.get(acc.information.id).monitors.get_values()) {
        foreach (var c in mon.read_only_view) {
            foreach (var e in c.get_emails(Geary.App.Conversation.Ordering.NONE)) {
                if (e.id.to_variant().print(false) == draft_id_variant_str) {
                    var rm = drafts as Geary.FolderSupport.Remove;
                    if (rm == null) return;
                    var ids = new Gee.ArrayList<Geary.EmailIdentifier>();
                    ids.add(e.id);
                    try { yield rm.remove_email_async(ids, null); }
                    catch (GLib.Error err) { warning("draft delete: %s", err.message); }
                    return;
                }
            }
        }
    }
}

// =====================================================================
//  List-Unsubscribe
// =====================================================================

public Json.Node? list_unsubscribe(Json.Object? params) throws GLib.Error {
    string? cid = str_param(params, "conversation_id");
    if (cid == null) throw new Reary.RpcError.INVALID_PARAMS("conversation_id required");
    var convo = find_conv(cid);
    if (convo == null) throw new Reary.RpcError.NOT_FOUND("Unknown conversation");

    var latest = convo.get_latest_recv_email(
        Geary.App.Conversation.Location.ANYWHERE);
    string? raw = null;
    string? post = null;
    if (latest != null) {
        try {
            var msg = latest.get_message();
            if (msg != null) {
                raw = msg.get_raw_header("List-Unsubscribe");
                post = msg.get_raw_header("List-Unsubscribe-Post");
            }
        } catch (GLib.Error _e) { }
    }

    var o = new Json.Object();
    o.set_string_member("raw", raw ?? "");
    o.set_string_member("post", post ?? "");
    // Extract a useful URL/mailto:
    string? best = null;
    if (raw != null) {
        foreach (string part in raw.split(",")) {
            var p = part.strip();
            if (p.has_prefix("<") && p.has_suffix(">")) p = p.substring(1, p.length - 2);
            if (p.has_prefix("https://") || p.has_prefix("mailto:")) {
                best = p;
                if (p.has_prefix("https://")) break;  // prefer https
            }
        }
    }
    o.set_string_member("url", best ?? "");
    return obj_node(o);
}

// =====================================================================
//  Folder management
// =====================================================================

public Json.Node? create_folder(Json.Object? params) throws GLib.Error {
    string? account_id = str_param(params, "account_id");
    string? name = str_param(params, "name");
    if (account_id == null || name == null)
        throw new Reary.RpcError.INVALID_PARAMS("account_id and name required");
    var st = Reary.State.instance.get(account_id);
    if (st == null) throw new Reary.RpcError.NOT_FOUND("Unknown account");

    var loop = new GLib.MainLoop();
    GLib.Error? err = null;
    st.account.create_personal_folder.begin(name, Geary.Folder.SpecialUse.NONE, null, (obj, res) => {
        try { st.account.create_personal_folder.end(res); }
        catch (GLib.Error e) { err = e; }
        loop.quit();
    });
    loop.run();
    if (err != null) throw err;

    var o = new Json.Object(); o.set_boolean_member("ok", true);
    return obj_node(o);
}

public Json.Node? rename_folder(Json.Object? params) throws GLib.Error {
    // Geary's engine doesn't expose a rename API for folders cleanly.
    // We stub-implement: create new, copy all, delete old — TODO if it
    // becomes necessary. For now, return a clear error.
    throw new Reary.RpcError.INTERNAL("Rename not supported by engine yet");
}

public Json.Node? delete_folder(Json.Object? params) throws GLib.Error {
    // Likewise, no native delete-personal-folder. Skip for now.
    throw new Reary.RpcError.INTERNAL("Folder delete not supported by engine yet");
}

// =====================================================================
//  Account CRUD beyond add
// =====================================================================

public Json.Node? update_account(Json.Object? params) throws GLib.Error {
    string? account_id = str_param(params, "id");
    if (account_id == null) throw new Reary.RpcError.INVALID_PARAMS("id required");
    AccountConfig? found = null;
    foreach (var a in Reary.State.instance.config.accounts) {
        if (a.id == account_id) { found = a; break; }
    }
    if (found == null) throw new Reary.RpcError.NOT_FOUND("Unknown account");

    if (params.has_member("name"))      found.name = params.get_string_member("name");
    if (params.has_member("signature")) found.signature = params.get_string_member("signature");
    if (params.has_member("password"))  found.password = params.get_string_member("password");
    if (params.has_member("imap_host")) found.imap_host = params.get_string_member("imap_host");
    if (params.has_member("imap_port")) found.imap_port = (uint16) params.get_int_member("imap_port");
    if (params.has_member("smtp_host")) found.smtp_host = params.get_string_member("smtp_host");
    if (params.has_member("smtp_port")) found.smtp_port = (uint16) params.get_int_member("smtp_port");
    if (params.has_member("imap_tls"))  found.imap_tls = params.get_boolean_member("imap_tls");
    if (params.has_member("smtp_tls"))  found.smtp_tls = params.get_boolean_member("smtp_tls");
    if (params.has_member("aliases")) {
        found.aliases.clear();
        var aa = params.get_array_member("aliases");
        for (uint i = 0; i < aa.get_length(); i++) {
            found.aliases.add(aa.get_string_element(i));
        }
    }

    Reary.Config.save(Reary.State.instance.config);

    var o = new Json.Object();
    o.set_boolean_member("ok", true);
    o.set_string_member("_note", "Verbindungs-Felder erfordern Neustart");
    return obj_node(o);
}

public Json.Node? remove_account(Json.Object? params) throws GLib.Error {
    string? account_id = str_param(params, "id");
    if (account_id == null) throw new Reary.RpcError.INVALID_PARAMS("id required");

    // Remove from in-memory list
    AccountConfig? removed = null;
    var iter = Reary.State.instance.config.accounts.list_iterator();
    while (iter.has_next()) {
        iter.next();
        if (iter.get().id == account_id) {
            removed = iter.get();
            iter.remove();
            break;
        }
    }
    if (removed == null) throw new Reary.RpcError.NOT_FOUND("Unknown account");

    // Persist
    Reary.Config.save(Reary.State.instance.config);

    // Close + drop engine state if account is open
    var st = Reary.State.instance.accounts.lookup(account_id);
    if (st != null) {
        // close monitors
        foreach (var mon in st.monitors.get_values()) {
            mon.stop_monitoring.begin(null);
        }
        st.monitors.remove_all();
        try {
            st.account.close_async.begin(null);
            Reary.State.instance.engine.remove_account(st.info);
        } catch (GLib.Error _e) { /* may already be closing */ }
        Reary.State.instance.accounts.remove(account_id);
    }

    Reary.RpcServer.notify("account-removed",
        json_obj("id", account_id));

    var o = new Json.Object(); o.set_boolean_member("ok", true);
    return obj_node(o);
}

private Json.Object json_obj(string k, string v) {
    var o = new Json.Object();
    o.set_string_member(k, v);
    return o;
}

// =====================================================================
//  Settings
// =====================================================================

public Json.Node? get_settings(Json.Object? params) throws GLib.Error {
    var s = Reary.State.instance.config.settings;
    var o = new Json.Object();
    o.set_boolean_member("show_notifications", s.show_notifications);
    o.set_int_member("sync_interval_seconds", s.sync_interval_seconds);
    o.set_string_member("theme", s.theme);

    // Include per-account signatures + aliases
    var accs = new Json.Array();
    foreach (var a in Reary.State.instance.config.accounts) {
        var ao = new Json.Object();
        ao.set_string_member("id", a.id);
        ao.set_string_member("name", a.name);
        ao.set_string_member("email", a.email);
        ao.set_string_member("signature", a.signature ?? "");
        var aa = new Json.Array();
        foreach (var al in a.aliases) aa.add_string_element(al);
        ao.set_array_member("aliases", aa);
        accs.add_object_element(ao);
    }
    o.set_array_member("accounts", accs);
    return obj_node(o);
}

public Json.Node? set_settings(Json.Object? params) throws GLib.Error {
    if (params == null) throw new Reary.RpcError.INVALID_PARAMS("params required");
    var s = Reary.State.instance.config.settings;
    if (params.has_member("show_notifications"))
        s.show_notifications = params.get_boolean_member("show_notifications");
    if (params.has_member("sync_interval_seconds"))
        s.sync_interval_seconds = (int) params.get_int_member("sync_interval_seconds");
    if (params.has_member("theme"))
        s.theme = params.get_string_member("theme");
    Reary.Config.save(Reary.State.instance.config);
    var o = new Json.Object(); o.set_boolean_member("ok", true);
    return obj_node(o);
}

// =====================================================================
//  Helpers shared between methods files
// =====================================================================

internal AccountState? find_account_state_for(Geary.App.Conversation convo) {
    foreach (var st in Reary.State.instance.accounts.get_values()) {
        if (st.account == convo.base_folder.account) return st;
    }
    return null;
}

internal Geary.Folder? find_special(Geary.Account acc,
                                    Geary.Folder.SpecialUse use) {
    foreach (var f in acc.list_folders()) {
        if (f.used_as == use) return f;
    }
    return null;
}

internal Gee.ArrayList<Geary.EmailIdentifier> email_ids(
    Geary.App.Conversation convo) {
    var ids = new Gee.ArrayList<Geary.EmailIdentifier>();
    foreach (var e in convo.get_emails(Geary.App.Conversation.Ordering.NONE)) {
        ids.add(e.id);
    }
    return ids;
}

internal Geary.ComposedEmail build_composed(AccountState st, Json.Object? params)
    throws GLib.Error {
    string? from_alias = str_param(params, "from_alias");
    var from_mb = (from_alias != null && from_alias != "")
        ? new Geary.RFC822.MailboxAddress(st.info.display_name, from_alias)
        : st.info.primary_mailbox;
    var from_addrs = new Geary.RFC822.MailboxAddresses.single(from_mb);
    var composed = new Geary.ComposedEmail(new GLib.DateTime.now_local(), from_addrs);

    string? to = str_param(params, "to");
    if (to != null && to != "") {
        composed.set_to(parse_addr_list(to));
    }
    string? cc = str_param(params, "cc");
    if (cc != null && cc != "") composed.set_cc(parse_addr_list(cc));
    string? bcc = str_param(params, "bcc");
    if (bcc != null && bcc != "") composed.set_bcc(parse_addr_list(bcc));

    string? subject = str_param(params, "subject");
    composed.set_subject(subject ?? "");

    string? body_html = str_param(params, "body_html");
    if (body_html != null) {
        composed.body_html = body_html;
        composed.img_src_prefix = "";
    }

    string? in_reply_to = str_param(params, "in_reply_to_message_id");
    if (in_reply_to != null && in_reply_to != "") {
        composed.set_in_reply_to(new Geary.RFC822.MessageIDList.single(
            new Geary.RFC822.MessageID(in_reply_to)));
    }
    string? refs = str_param(params, "references");
    if (refs != null && refs != "") {
        composed.set_references(new Geary.RFC822.MessageIDList.from_rfc822_string(refs));
    }

    // Attachments — file paths from the renderer
    if (params != null && params.has_member("attachment_paths")) {
        var aa = params.get_array_member("attachment_paths");
        for (uint i = 0; i < aa.get_length(); i++) {
            composed.attached_files.add(GLib.File.new_for_path(aa.get_string_element(i)));
        }
    }

    return composed;
}

private Geary.RFC822.MailboxAddresses parse_addr_list(string s) {
    // Very permissive: split on comma, build addresses from "Name <email>"
    var addrs = new Gee.ArrayList<Geary.RFC822.MailboxAddress>();
    foreach (string part in s.split(",")) {
        var trimmed = part.strip();
        if (trimmed == "") continue;
        try {
            addrs.add(new Geary.RFC822.MailboxAddress.from_rfc822_string(trimmed));
        } catch (GLib.Error _e) {
            // fallback: bare email
            addrs.add(new Geary.RFC822.MailboxAddress(null, trimmed));
        }
    }
    return new Geary.RFC822.MailboxAddresses(addrs);
}

}
