import BurrowCore
import Foundation
#if canImport(CFNetwork)
import CFNetwork
#endif

struct ProxyRoute: Hashable, Sendable {
    static let direct = ProxyRoute(url: nil)

    let url: URL?
    var isScriptUnread = false
}

enum SystemProxy {
    static func route(for proxy: Proxy, reaching destination: URL?) async -> ProxyRoute {
        switch proxy {
        case .none: .direct
        case .http(let url), .socks5(let url): ProxyRoute(url: url)
        case .system: await current(reaching: destination)
        }
    }

    static func address(_ scheme: String, host: String, port: Int?) -> URL? {
        guard !host.isEmpty else { return nil }
        let named = host.contains(":") && !host.hasPrefix("[") ? "[\(host.replacing("%", with: "%25"))]" : host
        return URL(string: "\(scheme)://\(named)\(port.map { ":\($0)" } ?? "")")
    }

    static func script(in settings: [String: Any]) -> URL? {
        if (settings["ProxyAutoConfigEnable"] as? Int) == 1, let text = settings["ProxyAutoConfigURLString"] as? String, let url = URL(string: text) { return url }
        return (settings["ProxyAutoDiscoveryEnable"] as? Int) == 1 ? URL(string: "http://wpad/wpad.dat") : nil
    }

    static func fixed(in settings: [String: Any]) -> URL? {
        for (prefix, scheme) in [("HTTPS", "http"), ("HTTP", "http"), ("SOCKS", "socks5")] {
            guard (settings["\(prefix)Enable"] as? Int) == 1, let host = settings["\(prefix)Proxy"] as? String else { continue }
            if let url = address(scheme, host: host, port: settings["\(prefix)Port"] as? Int) { return url }
        }
        return nil
    }

    #if canImport(CFNetwork)
    private static let scriptLimit: Duration = .seconds(5)

    private static func current(reaching destination: URL?) async -> ProxyRoute {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return .direct }
        if let script = script(in: settings) {
            guard let entries = await ProxyScript.entries(from: script, for: destination ?? script, within: scriptLimit) else {
                Trace(.relays).problem("the system's proxy script couldn't be read, going without a proxy")
                return ProxyRoute(url: nil, isScriptUnread: true)
            }
            return ProxyRoute(url: entries.first.flatMap { entry in entry.scheme.flatMap { address($0, host: entry.host, port: entry.port) } })
        }
        return ProxyRoute(url: fixed(in: settings))
    }
    #else
    private static func current(reaching destination: URL?) async -> ProxyRoute {
        let environment = ProcessInfo.processInfo.environment
        return ProxyRoute(url: ["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"].lazy.compactMap { environment[$0].flatMap(URL.init(string:)) }.first)
    }
    #endif
}
