import BurrowCore
import Foundation
#if canImport(CFNetwork)
import CFNetwork
#endif

enum SystemProxy {
    static func url(for proxy: Proxy) -> URL? {
        switch proxy {
        case .none: nil
        case .http(let url), .socks5(let url): url
        case .system: current()
        }
    }

    static func current() -> URL? {
        #if canImport(CFNetwork)
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return nil }
        for (prefix, scheme) in [("HTTPS", "http"), ("HTTP", "http"), ("SOCKS", "socks5")] {
            guard (settings["\(prefix)Enable"] as? Int) == 1, let host = settings["\(prefix)Proxy"] as? String, !host.isEmpty else { continue }
            let port = (settings["\(prefix)Port"] as? Int).map { ":\($0)" } ?? ""
            if let url = URL(string: "\(scheme)://\(host)\(port)") { return url }
        }
        return nil
        #else
        let environment = ProcessInfo.processInfo.environment
        return ["HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"].lazy.compactMap { environment[$0].flatMap(URL.init(string:)) }.first
        #endif
    }
}
