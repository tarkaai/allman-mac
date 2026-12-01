// How "Add Account" invokes `allman login`.
//
// allman-cli ≥ 0.8.0 must know which proxy a login runs under before its first
// request. A bare `login` in a store that already has a proxied account is
// either refused (several accounts) or borrows that account's proxy (one
// account). The app knows the answer — the person either typed a proxy for the
// new account or did not — so it always says so explicitly.

import Foundation

enum AddAccountLogin {
    /// The proxy saved for each profile directory in the store, keyed by
    /// profile id. Scans the directories themselves, as the CLI does, so an
    /// account the app cannot otherwise read still counts.
    static func savedProxies(in storeURL: URL) -> [String: String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: storeURL, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles]) else { return [:] }
        var proxies: [String: String] = [:]
        for url in entries where (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true {
            guard let data = try? Data(contentsOf: url.appendingPathComponent("config.json")),
                  let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let proxy = config["proxy"] as? [String: Any], let host = proxy["host"] as? String else { continue }
            proxies[url.lastPathComponent] = (proxy["port"] as? Int).map { "\(host):\($0)" } ?? host
        }
        return proxies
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
