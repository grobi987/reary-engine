/*
 * libsecret-backed credentials store.
 *
 * Reads/writes to the user's keyring (Secret Service / GNOME Keyring).
 * Falls back to the Config password if no secret is found, so existing
 * plaintext configs keep working until migrated.
 */

namespace Reary {

public class SecretCredentialsMediator : GLib.Object, Geary.CredentialsMediator {

    private Reary.ConfigCredentialsMediator fallback;
    private Secret.Schema schema;

    public SecretCredentialsMediator(Reary.Config config) {
        this.fallback = new Reary.ConfigCredentialsMediator(config);
        this.schema = new Secret.Schema(
            "org.gnome.Reary.Password", Secret.SchemaFlags.NONE,
            "account_id", Secret.SchemaAttributeType.STRING,
            "protocol", Secret.SchemaAttributeType.STRING
        );
    }

    public async bool load_token(Geary.AccountInformation account,
                                 Geary.ServiceInformation service,
                                 GLib.Cancellable? cancellable)
        throws GLib.Error {
        if (service.credentials == null) return false;

        string? secret = null;
        try {
            secret = yield Secret.password_lookup(
                this.schema, cancellable,
                "account_id", account.id,
                "protocol", service.protocol == Geary.Protocol.IMAP ? "imap" : "smtp",
                null
            );
        } catch (GLib.Error e) {
            warning("secret lookup failed: %s", e.message);
        }

        if (secret != null) {
            service.credentials = service.credentials.copy_with_token(secret);
            return true;
        }

        // Fall back to the plaintext config password — preserves backward
        // compat while users migrate.
        return yield this.fallback.load_token(account, service, cancellable);
    }

    public static async void store(string account_id, string protocol,
                                   string password) throws GLib.Error {
        var schema = new Secret.Schema(
            "org.gnome.Reary.Password", Secret.SchemaFlags.NONE,
            "account_id", Secret.SchemaAttributeType.STRING,
            "protocol", Secret.SchemaAttributeType.STRING
        );
        yield Secret.password_store(
            schema, Secret.COLLECTION_DEFAULT,
            "Reary " + account_id + " (" + protocol + ")",
            password, null,
            "account_id", account_id,
            "protocol", protocol,
            null
        );
    }

    public static async void clear(string account_id) throws GLib.Error {
        var schema = new Secret.Schema(
            "org.gnome.Reary.Password", Secret.SchemaFlags.NONE,
            "account_id", Secret.SchemaAttributeType.STRING,
            "protocol", Secret.SchemaAttributeType.STRING
        );
        yield Secret.password_clear(
            schema, null,
            "account_id", account_id, null);
    }
}

}
