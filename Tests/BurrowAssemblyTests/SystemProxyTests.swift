@testable import BurrowAssembly
import BurrowCore
import Foundation
#if canImport(CFNetwork)
import Network
#endif
import Testing

struct SystemProxyTests {
    @Test func aProxyNamedByAnIPv6AddressIsUsed() {
        let settings: [String: Any] = ["HTTPSEnable": 1, "HTTPSProxy": "fd00::7", "HTTPSPort": 8080]
        #expect(SystemProxy.fixed(in: settings)?.absoluteString == "http://[fd00::7]:8080")
        #expect(SystemProxy.address("socks5", host: "[fd00::7]", port: nil)?.absoluteString == "socks5://[fd00::7]")
        #expect(SystemProxy.fixed(in: ["SOCKSEnable": 1, "SOCKSProxy": "proxy.example", "SOCKSPort": 1080])?.absoluteString == "socks5://proxy.example:1080")
        #expect(SystemProxy.fixed(in: ["HTTPSEnable": 0, "HTTPSProxy": "proxy.example"]) == nil)
    }

    @Test func aProxyScriptIsFoundInTheSystemsSettings() {
        #expect(SystemProxy.script(in: ["ProxyAutoConfigEnable": 1, "ProxyAutoConfigURLString": "http://proxy.example/a.pac"])?.absoluteString == "http://proxy.example/a.pac")
        #expect(SystemProxy.script(in: ["ProxyAutoConfigEnable": 0, "ProxyAutoConfigURLString": "http://proxy.example/a.pac"]) == nil)
        #expect(SystemProxy.script(in: ["ProxyAutoDiscoveryEnable": 1])?.host() == "wpad")
    }

    #if canImport(CFNetwork)
    @Test func aProxyScriptSaysWhichProxyToUse() async throws {
        let server = try ScriptServer(serving: "function FindProxyForURL(url, host) { return host == 'relay.example' ? 'SOCKS 127.0.0.1:1080' : 'DIRECT'; }")
        defer { server.stop() }
        try await until { server.port != nil }
        let port = try #require(server.port)
        let script = try #require(URL(string: "http://127.0.0.1:\(port)/proxy.pac"))
        let relay = try #require(URL(string: "https://relay.example/"))
        let entry = try #require(await ProxyScript.entries(from: script, for: relay, within: .seconds(20))?.first)
        #expect(entry.scheme == "socks5" && entry.host == "127.0.0.1" && entry.port == 1080)
        let other = try #require(URL(string: "https://other.example/"))
        let direct = try #require(await ProxyScript.entries(from: script, for: other, within: .seconds(20)))
        #expect(direct.first?.scheme == nil)
        let missing = try #require(URL(string: "http://127.0.0.1:9/proxy.pac"))
        #expect(await ProxyScript.entries(from: missing, for: relay, within: .seconds(20)) == nil)
    }
    #endif
}

#if canImport(CFNetwork)
private final class ScriptServer: Sendable {
    private let listener: NWListener

    init(serving script: String) throws {
        let response = Data("HTTP/1.1 200 OK\r\nContent-Type: application/x-ns-proxy-autoconfig\r\nContent-Length: \(script.utf8.count)\r\nConnection: close\r\n\r\n\(script)".utf8)
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { _, _, _, _ in
                connection.send(content: response, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .global())
    }

    var port: UInt16? { listener.state == .ready ? listener.port?.rawValue : nil }

    func stop() { listener.cancel() }
}
#endif
