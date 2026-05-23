/*
 * Plain-text credentials mediator backed by the loaded Config.
 *
 * WARNING: passwords live in ~/.config/reary/accounts.json in cleartext.
 * Adequate for a personal fork; a hardened version would call libsecret.
 */

namespace Reary {

public class ConfigCredentialsMediator : GLib.Object, Geary.CredentialsMediator {

    private Config config;

    public ConfigCredentialsMediator(Config config) {
        this.config = config;
    }

    public async bool load_token(Geary.AccountInformation account,
                                 Geary.ServiceInformation service,
                                 GLib.Cancellable? cancellable)
        throws GLib.Error {

        AccountConfig? ac = find(account.id);
        if (ac == null || service.credentials == null) return false;

        service.credentials = service.credentials.copy_with_token(ac.password);
        return true;
    }

    private AccountConfig? find(string id) {
        foreach (var a in config.accounts) {
            if (a.id == id) return a;
        }
        return null;
    }
}

}
