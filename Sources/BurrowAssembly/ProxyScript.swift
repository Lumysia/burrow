#if canImport(CFNetwork)
import CFNetwork
import Foundation

struct ProxyEntry: Hashable, Sendable {
    let scheme: String?
    let host: String
    let port: Int?

    init(_ entry: [String: Any]) {
        let schemes = [kCFProxyTypeHTTP as String: "http", kCFProxyTypeHTTPS as String: "http", kCFProxyTypeSOCKS as String: "socks5"]
        scheme = (entry[kCFProxyTypeKey as String] as? String).flatMap { schemes[$0] }
        host = entry[kCFProxyHostNameKey as String] as? String ?? ""
        port = entry[kCFProxyPortNumberKey as String] as? Int
    }
}

enum ProxyScript {
    private final class Answer {
        var entries: [ProxyEntry]?
        var isDone = false
    }

    static func entries(from script: URL, for destination: URL, within limit: Duration) async -> [ProxyEntry]? {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: run(script, for: destination, within: limit)) }
        }
    }

    private static func run(_ script: URL, for destination: URL, within limit: Duration) -> [ProxyEntry]? {
        let answer = Answer()
        var context = CFStreamClientContext(version: 0, info: Unmanaged.passUnretained(answer).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let source = CFNetworkExecuteProxyAutoConfigurationURL(script as CFURL, destination as CFURL, { info, proxies, error in
            let answer = Unmanaged<Answer>.fromOpaque(info).takeUnretainedValue()
            if error == nil { answer.entries = (proxies as? [[String: Any]])?.map(ProxyEntry.init) }
            answer.isDone = true
            CFRunLoopStop(CFRunLoopGetCurrent())
        }, &context)
        let mode = CFRunLoopMode("burrow.proxy-script" as CFString)
        CFRunLoopAddSource(CFRunLoopGetCurrent(), source, mode)
        let end = ContinuousClock.now + limit
        while !answer.isDone, .now < end { _ = CFRunLoopRunInMode(mode, 0.5, true) }
        CFRunLoopSourceInvalidate(source)
        return withExtendedLifetime(answer) { answer.entries }
    }
}
#endif
