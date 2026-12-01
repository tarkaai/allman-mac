// How "Add Account" invokes `allman login`.
//
// allman-cli ≥ 0.8.0 must know which proxy a login runs under before its first
// request. A bare `login` in a store that already has a proxied account is
// either refused (several accounts) or borrows that account's proxy (one
// account). The app knows the answer — the person either typed a proxy for the
// new account or did not — so it always says so explicitly.

import Foundation

enum AddAccountLogin {
    /// Slugs of the accounts whose `config.json` carries a proxy.
    static func proxiedSlugs(in accounts: [Account]) -> [String] {
        accounts.filter { account in
            guard let data = try? Data(contentsOf: account.dir.appendingPathComponent("config.json")),
                  let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return config["proxy"] is [String: Any]
        }.map(\.slug)
    }

    /// Arguments for the login. `--no-proxy` is sent only when the store has a
    /// proxied account, so stores without one keep working with older CLIs
    /// (the flag is new in 0.8.0).
    static func arguments(proxy: String?, captureSalesNav: Bool, storeHasProxiedAccount: Bool) -> [String] {
        var args = ["login"]
        let spec = proxy?.trimmingCharacters(in: .whitespaces) ?? ""
        if !spec.isEmpty {
            args += ["--proxy", spec]
        } else if storeHasProxiedAccount {
            args.append("--no-proxy")
        }
        if !captureSalesNav { args.append("--no-salesnav") }
        return args
    }
}
