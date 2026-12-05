import Foundation
import LukouKit
import XCTest

final class LukouKitTests: XCTestCase {

  // MARK: - Rule Parsing & Matching

  func testRuleParsingAndPrecedence() {
    let lines = [
      "DOMAIN,api.example.com,GroupA",
      "DOMAIN-SUFFIX,example.com,通用代理",
      "DOMAIN-KEYWORD,staging,GroupB",
      "IP-CIDR,198.51.100.0/24,DIRECT,no-resolve",
      "FINAL,DIRECT",
    ]
    let compiled = CompiledRuleSet(lines: lines)

    XCTAssertEqual(compiled.match(host: "api.example.com")?.target, "GroupA")
    XCTAssertEqual(compiled.match(host: "www.example.com")?.target, "通用代理")
    XCTAssertEqual(compiled.match(host: "my-staging.example.org")?.target, "GroupB")
    XCTAssertEqual(compiled.match(host: "198.51.100.42")?.target, "DIRECT")
    XCTAssertEqual(compiled.match(host: "unmatched.example.net")?.target, "DIRECT")
    XCTAssertEqual(compiled.match(host: "unmatched.example.net")?.isFallback, true)
  }

  func testCanonicalRuleOrderingAndDeduplication() {
    let raw = """
    # Header comment
    FINAL,DIRECT
    IP-CIDR,10.0.0.0/8,DIRECT,no-resolve
    DOMAIN-SUFFIX,example.org,通用代理
    DOMAIN-SUFFIX,example.org,通用代理
    DOMAIN,exact.example.org,GroupA
    """
    let canonical = EditableConfigurationStore.canonicalRuleText(from: raw)
    let lines = canonical.components(separatedBy: .newlines).filter { !$0.isEmpty && !$0.hasPrefix("#") }
    XCTAssertEqual(lines, [
      "DOMAIN,exact.example.org,GroupA",
      "DOMAIN-SUFFIX,example.org,通用代理",
      "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
      "FINAL,DIRECT",
    ])
  }

  // MARK: - Direct Probe Eligibility (Generic Label Guard)

  func testDirectProbeSkipsAuthAndLocalHosts() {
    XCTAssertFalse(DirectRouteProbe.isEligible(host: "localhost"))
    XCTAssertFalse(DirectRouteProbe.isEligible(host: "printer.local"))
    XCTAssertFalse(DirectRouteProbe.isEligible(host: "198.51.100.1"))
    XCTAssertFalse(DirectRouteProbe.isEligible(host: "sso.example.com"))
    XCTAssertFalse(DirectRouteProbe.isEligible(host: "auth.example.org"))
    XCTAssertTrue(DirectRouteProbe.isEligible(host: "cdn.example.com"))
  }

  // MARK: - Rule Audit

  func testRuleAuditDetectsDuplicateShadowAndBrokenTarget() {
    let lines = [
      "DOMAIN-SUFFIX,example.com,通用代理",
      "DOMAIN-SUFFIX,sub.example.com,GroupA",
      "DOMAIN-SUFFIX,same.example.com,通用代理",
      "DOMAIN-SUFFIX,example.com,通用代理",
      "DOMAIN-SUFFIX,orphan.example,NonExistentGroup",
      "FINAL,DIRECT",
    ]
    let parsed = lines.enumerated().compactMap { RoutingRule.parse($0.element, id: $0.offset) }
    let validTargets: Set<String> = ["通用代理", "GroupA", "GroupB"]
    let findings = RuleAudit.findings(in: parsed, knownGroupNames: validTargets)
    let kinds = Set(findings.map(\.kind))
    XCTAssertTrue(kinds.contains(.duplicate))
    XCTAssertTrue(kinds.contains(.conflicting))
    XCTAssertTrue(kinds.contains(.shadowedBySuffix))
    XCTAssertTrue(kinds.contains(.brokenTarget))
    // Composite IDs must be unique across findings
    XCTAssertEqual(Set(findings.map(\.id)).count, findings.count)
  }

  // MARK: - Multi-Protocol Proxy URI & Surge Import

  func testProxyURIParserAllProtocols() throws {
    let uris = [
      "trojan://pass123@198.51.100.10:443?sni=edge.example.com#Edge-Trojan",
      "ss://YWVzLTI1Ni1nY206c2VjcmV0@198.51.100.11:8388#Edge-SS",
      "vless://11111111-2222-3333-4444-555555555555@198.51.100.12:443?security=reality&sni=example.com&pbk=PUBKEY&sid=01ab#Edge-VLESS",
      "hysteria2://hy2pass@198.51.100.13:443?sni=hy2.example.com&obfs=salamander&obfs-password=obfspw#Edge-Hy2",
      "tuic://11111111-2222-3333-4444-555555555555:tuicpass@198.51.100.14:443?sni=tuic.example.com#Edge-TUICv5",
      "tuic://legacytoken@198.51.100.15:443?sni=tuic4.example.com#Edge-TUICv4",
      "anytls://anypass@198.51.100.16:443?sni=any.example.com#Edge-AnyTLS",
      "socks5://user:pass@198.51.100.17:1080#Edge-SOCKS5",
    ]
    let nodes = try uris.map { try ProxyURIParser.parse($0) }
    XCTAssertEqual(nodes.count, uris.count)
    XCTAssertEqual(nodes[0].kind, .trojan)
    XCTAssertEqual(nodes[1].kind, .shadowsocks)
    XCTAssertEqual(nodes[2].kind, .vless)
    XCTAssertEqual(nodes[2].reality?.publicKey, "PUBKEY")
    XCTAssertEqual(nodes[3].kind, .hysteria2)
    XCTAssertEqual(nodes[3].obfuscation, "salamander")
    XCTAssertEqual(nodes[4].kind, .tuic)
    XCTAssertEqual(nodes[4].username, "11111111-2222-3333-4444-555555555555")
    XCTAssertEqual(nodes[5].kind, .tuic)
    XCTAssertEqual(nodes[5].token, "legacytoken")
    XCTAssertEqual(nodes[6].kind, .anyTLS)
    XCTAssertEqual(nodes[7].kind, .socks5)
  }

  func testSurgeProxySectionImport() throws {
    let surge = """
    [Proxy]
    Node-A = trojan, 198.51.100.20, 443, password=secret, sni=a.example.com
    Node-B = ss, 198.51.100.21, 8388, encrypt-method=aes-256-gcm, password=secret
    """
    let imported = try ProxyImportService.parseContent(surge)
    XCTAssertEqual(imported.nodes.count, 2)
    XCTAssertEqual(imported.nodes[0].name, "Node-A")
    XCTAssertEqual(imported.nodes[1].kind, .shadowsocks)
  }

  // MARK: - Neutral Default Grouping & Mihomo Export

  func testDefaultGroupingIsNeutralSingleGroup() throws {
    var n1 = try ProxyURIParser.parse("trojan://pw1@198.51.100.30:443?sni=a.example.com#Node-A")
    n1.id = EditableConfigurationStore.stableID(for: n1)
    let inferred = ProxyGrouping.inferredGroups(from: [n1])
    XCTAssertEqual(inferred.count, 1)
    XCTAssertEqual(inferred.first?.isDefault, true)
    XCTAssertEqual(inferred.first?.preferredNodeID, n1.id)
  }

  func testMihomoConfigExportCleanJSONWithoutEscapedSlashes() throws {
    var n1 = try ProxyURIParser.parse("trojan://pw1@198.51.100.30:443?sni=a.example.com#Node-Alpha")
    n1.id = EditableConfigurationStore.stableID(for: n1)
    var n2 = try ProxyURIParser.parse("trojan://pw2@198.51.100.31:443?sni=b.example.com#Node-Beta")
    n2.id = EditableConfigurationStore.stableID(for: n2)

    let groups = [
      ProxyGroupDefinition(id: "general", name: "通用代理", nodeIDs: [n1.id, n2.id], isDefault: true, preferredNodeID: n1.id),
      ProxyGroupDefinition(id: "alpha", name: "GroupA", nodeIDs: [], preferredNodeID: n1.id, filter: NodeNameFilter(include: "Alpha", exclude: "")),
      ProxyGroupDefinition(id: "empty", name: "EmptyGroup", nodeIDs: [], filter: NodeNameFilter(include: "NONEXISTENT", exclude: "")),
    ]
    let opts = MihomoRuntimeOptions(
      mixedPort: 17891,
      controllerPort: 19090,
      apiSecret: "test-secret",
      mode: .rule,
      rules: [
        "DOMAIN-SUFFIX,example.com,GroupA",
        "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
        "FINAL,DIRECT",
      ],
      sendAnyTLSClientMetadata: false
    )

    let yamlData = try MihomoConfigExporter.export(nodes: [n1, n2], groups: groups, options: opts)
    let yaml = String(decoding: yamlData, as: UTF8.self)
    // Must not contain JSON-escaped slashes like \/ which break yaml.v3
    XCTAssertFalse(yaml.contains("\\/"))
    XCTAssertTrue(yaml.contains("192.168.0.0/16"))
    XCTAssertTrue(yaml.contains("MATCH,DIRECT"))
    XCTAssertTrue(yaml.contains("\"unified-delay\""))

    let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: yamlData) as? [String: Any])
    let proxyGroups = try XCTUnwrap(obj["proxy-groups"] as? [[String: Any]])
    let alphaGroup = try XCTUnwrap(proxyGroups.first(where: { ($0["name"] as? String) == "LUKOU_GROUP_ALPHA" }))
    XCTAssertEqual(alphaGroup["proxies"] as? [String], [MihomoConfigExporter.runtimeNodeName(for: n1)])
    // Empty group must fall back to default group rather than crashing Mihomo
    let emptyGroup = try XCTUnwrap(proxyGroups.first(where: { ($0["name"] as? String) == "LUKOU_GROUP_EMPTY" }))
    XCTAssertEqual(emptyGroup["proxies"] as? [String], ["LUKOU_GROUP_GENERAL"])
  }

  // MARK: - Relay Parsers & Route Path Enrichment

  func testConnectHeaderParser() {
    var observer = RelayProtocolObserver()
    let raw = Data("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n".utf8)
    let parsed = observer.observeClient(raw)
    XCTAssertEqual(parsed?.host, "example.com")
    XCTAssertEqual(parsed?.port, 443)
    XCTAssertEqual(parsed?.isTunnel, true)
  }

  func testSOCKS5FragmentedHandshake() {
    var observer = RelayProtocolObserver()
    XCTAssertNil(observer.observeClient(Data([0x05, 0x01, 0x00])))
    let host = Array("example.com".utf8)
    let req = Data([0x05, 0x01, 0x00, 0x03, UInt8(host.count)] + host + [0x01, 0xBB])
    XCTAssertNil(observer.observeClient(req.prefix(6)))
    let parsed = observer.observeClient(req.dropFirst(6))
    XCTAssertEqual(parsed?.host, "example.com")
    XCTAssertEqual(parsed?.port, 443)
    XCTAssertEqual(parsed?.inbound, .socks5)
  }

  func testBrowserRoutePathEnrichPreservesMultiHopPath() {
    let input = [
      BrowserRouteDecision(
        host: "api.example.com",
        suffix: "example.com",
        kind: "proxy",
        label: "GroupA",
        rule: "DOMAIN-SUFFIX,example.com,GroupA",
        targetId: "group:alpha",
        path: ["GroupA", "Node-Alpha"],
        isFallback: false
      )
    ]
    let enriched = BrowserRoutePathPolicy.enrich(input, selections: ["LUKOU_GROUP_ALPHA": "Node-Alpha"], displayNames: [:])
    XCTAssertEqual(enriched.first?.path, ["GroupA", "Node-Alpha"])
  }

  // MARK: - SecureFile Permissions

  func testSecureFileAtomic0600() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lukou-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try SecureFile.ensureDirectory(dir)
    let file = dir.appendingPathComponent("secret.conf")
    try SecureFile.write(Data("hello".utf8), to: file)

    let dirPerms = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int
    let filePerms = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    XCTAssertEqual(dirPerms, 0o700)
    XCTAssertEqual(filePerms, 0o600)
  }
}
