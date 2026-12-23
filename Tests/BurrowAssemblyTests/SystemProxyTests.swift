@testable import BurrowAssembly
import BurrowCore
import Foundation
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
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).pac")
        defer { try? FileManager.default.removeItem(at: file) }
        let text = "function FindProxyForURL(url, host) { return host == 'relay.example' ? 'SOCKS 127.0.0.1:1080' : 'DIRECT'; }"
        try Data(text.utf8).write(to: file)
        let relay = try #require(URL(string: "https://relay.example/"))
        let entry = try #require(await ProxyScript.entries(from: file, for: relay, within: .seconds(20))?.first)
        #expect(entry.scheme == "socks5" && entry.host == "127.0.0.1" && entry.port == 1080)
        let other = try #require(URL(string: "https://other.example/"))
        #expect(try #require(await ProxyScript.entries(from: file, for: other, within: .seconds(20))).first?.scheme == nil)
        #expect(await ProxyScript.entries(from: file.appendingPathExtension("missing"), for: relay, within: .seconds(20)) == nil)
    }
    #endif
}
