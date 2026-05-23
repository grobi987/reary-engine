/*
 * JSON-RPC 2.0 framing over stdio for reary-daemon.
 *
 * Wire format: one JSON object per line on stdin and stdout.
 */

namespace Reary {

public errordomain RpcError {
    INVALID_PARAMS,
    NOT_FOUND,
    INTERNAL,
}

public delegate Json.Node? RpcMethod(Json.Object? params) throws GLib.Error;

public class RpcServer : GLib.Object {

    private GLib.HashTable<string, RpcMethodWrapper> methods =
        new GLib.HashTable<string, RpcMethodWrapper>(str_hash, str_equal);

    public void register(string name, owned RpcMethod fn) {
        var wrapper = new RpcMethodWrapper((owned) fn);
        methods.insert(name, wrapper);
    }

    public void dispatch(string line) {
        var parser = new Json.Parser();
        Json.Node? req_node = null;
        try {
            parser.load_from_data(line);
            req_node = parser.get_root();
        } catch (GLib.Error e) {
            write_error(null, -32700, "Parse error: " + e.message);
            return;
        }

        if (req_node == null || req_node.get_node_type() != Json.NodeType.OBJECT) {
            write_error(null, -32600, "Invalid request: not an object");
            return;
        }

        var req = req_node.get_object();
        Json.Node? rpc_id = req.has_member("id") ? req.get_member("id") : null;
        string? method = req.has_member("method") ? req.get_string_member("method") : null;
        Json.Object? params = null;
        if (req.has_member("params") && req.get_member("params").get_node_type() == Json.NodeType.OBJECT) {
            params = req.get_object_member("params");
        }

        if (method == null) {
            write_error(rpc_id, -32600, "Invalid request: missing method");
            return;
        }

        var wrapper = methods.lookup(method);
        if (wrapper == null) {
            write_error(rpc_id, -32601, "Method not found: " + method);
            return;
        }

        Json.Node? result;
        try {
            result = wrapper.fn(params);
        } catch (GLib.Error e) {
            write_error(rpc_id, -32000, e.message);
            return;
        }
        if (rpc_id != null) {
            write_response(rpc_id, result);
        }
    }

    public static void write_response(Json.Node rpc_id, Json.Node? result) {
        var obj = new Json.Object();
        obj.set_string_member("jsonrpc", "2.0");
        obj.set_member("id", rpc_id);
        obj.set_member("result", result ?? new Json.Node(Json.NodeType.NULL));
        var root = new Json.Node(Json.NodeType.OBJECT);
        root.set_object(obj);
        write_node(root);
    }

    public static void write_error(Json.Node? rpc_id, int code, string message) {
        var err = new Json.Object();
        err.set_int_member("code", code);
        err.set_string_member("message", message);

        var obj = new Json.Object();
        obj.set_string_member("jsonrpc", "2.0");
        if (rpc_id != null) {
            obj.set_member("id", rpc_id);
        } else {
            obj.set_null_member("id");
        }
        obj.set_object_member("error", err);

        var root = new Json.Node(Json.NodeType.OBJECT);
        root.set_object(obj);
        write_node(root);
    }

    public static void notify(string method, Json.Object params) {
        var obj = new Json.Object();
        obj.set_string_member("jsonrpc", "2.0");
        obj.set_string_member("method", method);
        obj.set_object_member("params", params);
        var root = new Json.Node(Json.NodeType.OBJECT);
        root.set_object(obj);
        write_node(root);
    }

    private static void write_node(Json.Node node) {
        var gen = new Json.Generator();
        gen.set_root(node);
        gen.pretty = false;
        stdout.printf("%s\n", gen.to_data(null));
        stdout.flush();
    }
}

// Vala does not support storing 'owned' delegates directly in a HashTable;
// wrap in a GObject so we keep an owned reference.
internal class RpcMethodWrapper : GLib.Object {
    public unowned RpcMethod fn;
    private RpcMethod fn_owned;

    public RpcMethodWrapper(owned RpcMethod fn) {
        this.fn_owned = (owned) fn;
        this.fn = this.fn_owned;
    }
}

}
