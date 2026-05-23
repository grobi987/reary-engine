/*
 * reary-daemon — entry point.
 */

private static int main(string[] args) {
    var loop = new GLib.MainLoop();

    // Load accounts config
    Reary.Config config;
    try {
        config = Reary.Config.load();
    } catch (GLib.Error e) {
        critical("Failed to load config: %s", e.message);
        return 1;
    }

    // The engine wants a resource_dir containing a sql/ subdir.
    // SOURCE_ROOT_DIR is baked into config_dep at build time.
    var resource_dir = GLib.File.new_for_path(Config.SOURCE_ROOT_DIR);

    // Init engine (already "open" after construction in this engine version)
    var engine = new Geary.Engine(resource_dir);
    on_engine_open(engine, config, loop);

    info("reary-daemon ready");
    loop.run();
    return 0;
}

private static void on_engine_open(Geary.Engine engine,
                                   Reary.Config config,
                                   GLib.MainLoop loop) {
    // Use libsecret (keyring) for new passwords; fall back to the
    // plaintext config password if no keyring entry exists yet.
    var mediator = new Reary.SecretCredentialsMediator(config);
    Reary.State.install(
        config, engine, mediator,
        GLib.File.new_for_path(Config.SOURCE_ROOT_DIR)
    );

    var server = new Reary.RpcServer();
    Reary.Methods.register_all(server);
    Reary.State.instance.rpc = server;

    // Add and open each configured account.
    foreach (var ac in config.accounts) {
        Reary.State.register_account.begin(ac);
    }

    // Start stdin reader
    var stdin_stream = new GLib.DataInputStream(
        new GLib.UnixInputStream(0, false)
    );
    stdin_stream.newline_type = GLib.DataStreamNewlineType.LF;
    read_stdin.begin(stdin_stream, server, () => loop.quit());
}

private static async void read_stdin(GLib.DataInputStream stdin_stream,
                                     Reary.RpcServer server) {
    while (true) {
        try {
            size_t len;
            string? line = yield stdin_stream.read_line_async(
                GLib.Priority.DEFAULT, null, out len
            );
            if (line == null) return;
            line = line.strip();
            if (line == "") continue;
            server.dispatch(line);
        } catch (GLib.Error e) {
            warning("stdin read error: %s", e.message);
            return;
        }
    }
}

private static void info(string s) {
    stderr.printf("[reary-daemon] %s\n", s);
}
