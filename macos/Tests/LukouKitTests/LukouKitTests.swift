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

    // Domestic CDN CNAME detection (prevents false positives on overseas/SNI-blocked domains)
    XCTAssertEqual(DirectRouteProbe.domesticCDNProvider(forCNAME: "img.example.com.w.kunluncan.com"), "阿里云 CDN")
    XCTAssertEqual(DirectRouteProbe.domesticCDNProvider(forCNAME: "pic.example.cn.cdn.dnsv1.com.cn"), "腾讯云 CDN")
    XCTAssertNil(DirectRouteProbe.domesticCDNProvider(forCNAME: "youtube-ui.l.google.com"))
    XCTAssertNil(DirectRouteProbe.domesticCDNProvider(forCNAME: "www.gstatic.com"))
    XCTAssertNil(DirectRouteProbe.domesticCDNProvider(forCNAME: "phishing-detection.api.cx.metamask.io"))
  }

  func testUpstreamErrorFormatterProducesCleanShortLabels() {
    let timeoutLog = "[TCP] dial DIRECT (match Match/) 127.0.0.1:54593 --> blocked.example.com:443 error: dial tcp 104.16.0.1:443: i/o timeout"
    XCTAssertEqual(UpstreamErrorFormatter.shortTitle(timeoutLog), "连接超时")
    XCTAssertEqual(UpstreamErrorFormatter.shortTitle("dial tcp 1.2.3.4:443: connect: connection refused"), "连接被拒绝")
    XCTAssertEqual(UpstreamErrorFormatter.shortTitle("read tcp: connection reset by peer"), "连接被重置")
    XCTAssertEqual(UpstreamErrorFormatter.shortTitle("dns resolve failed: couldn't find ip"), "DNS 解析失败")
    XCTAssertEqual(UpstreamErrorFormatter.shortTitle("dial tcp: unexpected EOF"), "远端中断")

    let conn = RelayConnection(
      host: "blocked.example.com", port: 443, closedAt: Date(), closeReason: .upstreamClosed,
      bytesDown: 0, rule: "Match", chains: ["DIRECT"], upstreamError: timeoutLog)
    XCTAssertEqual(RelayRowStatus.classify(conn), .failed("连接超时"))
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

  // MARK: - Debug Logging

  func testRelayCloseDebugLoggingCoalescesAndEmitsDiagnoseSchema() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("lukou-debug-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let writer = DebugLogWriter(directoryURL: dir, stem: "relay", flushInterval: 60, isEnabled: { true })
    let table = RelayConnectionTable(onClosed: { conn in
      writer.appendAsync([RelayCloseDebugRecord(connection: conn)])
    })

    let id = UUID()
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    table.open(id: id, clientPort: 50000, at: t0)
    table.noteUpstreamConnected(id: id, sourcePort: 50001, at: t0.addingTimeInterval(0.012))
    table.noteClientBytes(id: id, data: Data("CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com:443\r\n\r\n".utf8), at: t0.addingTimeInterval(0.015))
    table.noteUpstreamBytes(id: id, data: Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), at: t0.addingTimeInterval(0.020))
    // Local proxy CONNECT 200 reply must NOT count as remote target bytes or firstByteMs
    XCTAssertEqual(table.snapshot().first?.bytesDown, 0)
    XCTAssertNil(table.snapshot().first?.firstByteDuration)
    // Real target server response arrives at +45ms
    table.noteUpstreamBytes(id: id, data: Data([0x16, 0x03, 0x03, 0x00, 0x05, 0x02, 0x00, 0x00, 0x01, 0x00]), at: t0.addingTimeInterval(0.045))
    table.annotate(id: id, process: ProcessIdentity(pid: 42, name: "Browser"), rule: "Match", chains: ["DIRECT"])
    table.close(id: id, reason: .upstreamClosed, at: t0.addingTimeInterval(0.150))

    writer.flushSync()

    let fileURL = dir.appendingPathComponent("relay.jsonl")
    let raw = try String(contentsOf: fileURL, encoding: .utf8)
    let lines = raw.split(separator: "\n")
    XCTAssertEqual(lines.count, 1)
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
    XCTAssertEqual(json["kind"] as? String, "relay.close")
    XCTAssertEqual(json["host"] as? String, "api.example.com")
    XCTAssertEqual(json["port"] as? Int, 443)
    XCTAssertEqual(json["closeReason"] as? String, "serverClosed")
    XCTAssertEqual(json["handshakeMs"] as? Int, 12)
    XCTAssertEqual(json["firstByteMs"] as? Int, 45)
    XCTAssertEqual(json["ageMs"] as? Int, 150)
    XCTAssertEqual(json["process"] as? String, "Browser")
    XCTAssertEqual(json["rule"] as? String, "Match")
    XCTAssertEqual(json["chain"] as? [String], ["DIRECT"])
  }

  func testBrowserDebugRecordBuilderEmitsLifecycleAndPageHost() throws {
    let pageID = UUID()
    let reqStartID = UUID()
    let reqEndID = UUID()
    let sessionID = UUID()

    let payload = """
    {
      "protocolVersion": \(BrowserObservationContract.protocolVersion),
      "browserSessionId": "\(sessionID.uuidString)",
      "sequence": 1,
      "sentAt": 1700000002000,
      "pages": [{
        "pageId": "\(pageID.uuidString)",
        "tabId": 7,
        "host": "www.example.com",
        "title": "Example",
        "startedAt": 1700000000000,
        "lastSeenAt": 1700000002000,
        "closed": false
      }],
      "events": [{
        "id": "\(reqStartID.uuidString)",
        "revision": 1,
        "pageId": "\(pageID.uuidString)",
        "tabId": 7,
        "host": "cdn.example.com",
        "port": 443,
        "scheme": "https",
        "method": "GET",
        "path": "/app.js",
        "resourceType": "script",
        "initiatorHost": "www.example.com",
        "phase": "pending",
        "startedAt": 1700000000500,
        "fromCache": false
      }, {
        "id": "\(reqEndID.uuidString)",
        "revision": 3,
        "pageId": "\(pageID.uuidString)",
        "tabId": 7,
        "host": "api.example.com",
        "port": 443,
        "scheme": "https",
        "method": "GET",
        "path": "/v1/comments",
        "queryKeys": ["id"],
        "resourceType": "xmlhttprequest",
        "mimeType": "application/json",
        "initiatorHost": "www.example.com",
        "phase": "blocked",
        "startedAt": 1700000000100,
        "endedAt": 1700000000120,
        "errorCode": "net::ERR_BLOCKED_BY_CLIENT",
        "fromCache": false
      }],
      "hosts": ["www.example.com", "cdn.example.com", "api.example.com"]
    }
    """
    let batch = try JSONDecoder().decode(BrowserObservationBatch.self, from: Data(payload.utf8)).validated()

    let records = BrowserDebugRecordBuilder.records(from: batch)
    XCTAssertEqual(records.count, 2)
    XCTAssertEqual(records[0].kind, "req.start")
    XCTAssertEqual(records[0].pageHost, "www.example.com")
    XCTAssertNil(records[0].durationMs)
    XCTAssertEqual(records[1].kind, "req.end")
    XCTAssertEqual(records[1].phase, "blocked")
    XCTAssertEqual(records[1].error, "net::ERR_BLOCKED_BY_CLIENT")
    XCTAssertEqual(records[1].path, "/v1/comments")
    XCTAssertEqual(records[1].durationMs, 20)
  }

  func testObservationBatchValidationDropsInvalidHostWithoutPoisoningBatch() throws {
    let payload = """
    {
      "protocolVersion": \(BrowserObservationContract.protocolVersion),
      "browserSessionId": "\(UUID().uuidString)",
      "sequence": 2,
      "sentAt": 1700000002000,
      "pages": [
        { "pageId": "\(UUID().uuidString)", "tabId": 1, "host": "-bad-.example.com", "startedAt": 1700000000000, "lastSeenAt": 1700000002000 },
        { "pageId": "\(UUID().uuidString)", "tabId": 2, "host": "good.example.com", "startedAt": 1700000000000, "lastSeenAt": 1700000002000 }
      ],
      "events": [
        { "id": "\(UUID().uuidString)", "revision": 1, "tabId": 1, "host": "-bad-.example.com", "phase": "completed", "startedAt": 1700000000100, "endedAt": 1700000000200 },
        { "id": "\(UUID().uuidString)", "revision": 1, "tabId": 2, "host": "api.example.com", "phase": "completed", "startedAt": 1700000000100, "endedAt": 1700000000200, "statusCode": 200 }
      ],
      "hosts": ["-bad-.example.com", "good.example.com", "api.example.com"]
    }
    """
    let batch = try JSONDecoder().decode(BrowserObservationBatch.self, from: Data(payload.utf8)).validated()
    XCTAssertEqual(batch.pages.map(\.host), ["good.example.com"])
    XCTAssertEqual(batch.events.map(\.host), ["api.example.com"])
  }

  // MARK: - SOCKS5 Handshake Isolation, Mihomo Log Parser & Smart Proxy

  func testRelayTableExcludesSOCKS5HandshakeBytesFromTargetMetrics() {
    let table = RelayConnectionTable()
    let id = UUID()
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    table.open(id: id, clientPort: 51000, at: t0)
    table.noteUpstreamConnected(id: id, sourcePort: 51001, at: t0.addingTimeInterval(0.002))

    // 1. Client SOCKS5 greeting, Mihomo immediately replies 05 00 (2 bytes)
    table.noteClientBytes(id: id, data: Data([0x05, 0x01, 0x00]), at: t0.addingTimeInterval(0.003))
    table.noteUpstreamBytes(id: id, data: Data([0x05, 0x00]), at: t0.addingTimeInterval(0.004))

    // 2. Client SOCKS5 connect request to blocked.example.tv:443
    let hostBytes = Array("blocked.example.tv".utf8)
    let req = Data([0x05, 0x01, 0x00, 0x03, UInt8(hostBytes.count)] + hostBytes + [0x01, 0xBB])
    table.noteClientBytes(id: id, data: req, at: t0.addingTimeInterval(0.005))

    // 3. Mihomo sends early SOCKS5 connect reply (fragmented across two chunks!)
    table.noteUpstreamBytes(id: id, data: Data([0x05, 0x00]), at: t0.addingTimeInterval(0.006))
    table.noteUpstreamBytes(id: id, data: Data([0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]), at: t0.addingTimeInterval(0.007))

    // Target has NOT responded yet -> bytesDown MUST be 0 and firstByteDuration MUST be nil!
    let mid = table.snapshot().first
    XCTAssertEqual(mid?.displayHost, "blocked.example.tv")
    XCTAssertEqual(mid?.bytesDown, 0)
    XCTAssertNil(mid?.firstByteDuration)

    // Annotate Mihomo dial timeout warning -> must be classified as failure + fallback direct
    table.annotate(id: id, rule: "Match", chains: ["DIRECT"], upstreamError: "dial tcp 198.51.100.1:443: i/o timeout")
    table.close(id: id, reason: .upstreamClosed, at: t0.addingTimeInterval(5.007))

    let final = table.snapshot().first
    XCTAssertEqual(final?.bytesDown, 0)
    XCTAssertEqual(final?.hasUnansweredUpstreamError, true)
    XCTAssertEqual(final?.isFailure, true)
    XCTAssertEqual(final?.isFallbackDirect, true)
  }

  func testMihomoLogParserParsesWarningDialAndInfoGroupChains() {
    let warnLine = #"time="2026-12-13T15:39:52.189122000+08:00" level=warning msg="[TCP] dial DIRECT (match Match/) 127.0.0.1:52453 --> blocked.example.com:443 error: dial tcp 104.16.0.1:443: i/o timeout""#
    let warn = MihomoLogParser.parse(warnLine)
    XCTAssertEqual(warn?.rule, "Match")
    XCTAssertEqual(warn?.chains, ["DIRECT"])
    XCTAssertTrue(warn?.upstreamError?.contains("i/o timeout") == true)

    let groupWarnLine = #"time="2026-12-13T15:39:52.189122000+08:00" level=warning msg="[TCP] dial LUKOU_GROUP_GENERAL (match DomainSuffix/example.com) 127.0.0.1:52454 --> a.example.com:443 error: EOF""#
    let groupWarn = MihomoLogParser.parse(groupWarnLine)
    XCTAssertEqual(groupWarn?.rule, "DomainSuffix(example.com)")
    XCTAssertEqual(groupWarn?.chains, ["LUKOU_GROUP_GENERAL"])

    let infoGroupLine = #"time="2026-12-13T15:39:50.327128000+08:00" level=info msg="[TCP] 127.0.0.1:52456 --> new2.hfdqcn.cn:443 match DomainSuffix(hfdqcn.cn) using LUKOU_GROUP_GENERAL[LUKOU_NODE_AD3A2E09D1CDAA714BCC07E9ADD496D0]""#
    let infoGroup = MihomoLogParser.parse(infoGroupLine)
    XCTAssertEqual(infoGroup?.rule, "DomainSuffix(hfdqcn.cn)")
    XCTAssertEqual(infoGroup?.chains, ["LUKOU_GROUP_GENERAL", "LUKOU_NODE_AD3A2E09D1CDAA714BCC07E9ADD496D0"])

    let infoDirectLine = #"time="2026-12-13T15:39:37.219837000+08:00" level=info msg="[TCP] 127.0.0.1:52394 --> dgss0.bdstatic.com:443 match Match using DIRECT""#
    let infoDirect = MihomoLogParser.parse(infoDirectLine)
    XCTAssertEqual(infoDirect?.rule, "Match")
    XCTAssertEqual(infoDirect?.chains, ["DIRECT"])
  }

  func testSmartProxyDetectorSuffixExactDialSilenceAndOutcome() {
    let now = Date(timeIntervalSince1970: 1_700_000_100)

    // 1. Hard direct failure on www.blocked.tv -> promotes to root domain suffix `blocked.tv`
    let failedConn = RelayConnection(
      host: "www.blocked.tv", port: 443,
      startedAt: now.addingTimeInterval(-6), lastActivityAt: now.addingTimeInterval(-1),
      closedAt: now.addingTimeInterval(-1), closeReason: .upstreamClosed,
      bytesUp: 1940, bytesDown: 0, rule: "Match", chains: ["DIRECT"],
      upstreamError: "dial tcp 198.51.100.1:443: i/o timeout")
    let c1 = SmartProxyDetector.detect(
      connections: [failedConn], existingSmartRules: [], abandonedHosts: [], now: now)
    XCTAssertEqual(c1.count, 1)
    XCTAssertEqual(c1.first?.host, "blocked.tv")
    XCTAssertEqual(c1.first?.matchSuffix, true)
    XCTAssertEqual(c1.first?.reason, "连接超时")

    let smartRule = SmartRule(host: "blocked.tv", targetGroup: "通用代理", reason: "timeout", matchSuffix: true, createdAt: now)
    XCTAssertEqual(smartRule.ruleLine, "DOMAIN-SUFFIX,blocked.tv,通用代理")
    XCTAssertTrue(smartRule.matches(host: "cdn.blocked.tv"))

    // 2. Sibling subdomain `ok.mixed.com` answered directly while `bad.mixed.com` failed -> stays exact DOMAIN
    let siblingOK = RelayConnection(
      host: "ok.mixed.com", port: 443,
      startedAt: now.addingTimeInterval(-5), lastActivityAt: now.addingTimeInterval(-2),
      closedAt: now.addingTimeInterval(-2), closeReason: .clientClosed,
      bytesUp: 500, bytesDown: 2048, rule: "Match", chains: ["DIRECT"])
    let siblingBad = RelayConnection(
      host: "bad.mixed.com", port: 443,
      startedAt: now.addingTimeInterval(-5), lastActivityAt: now.addingTimeInterval(-1),
      closedAt: now.addingTimeInterval(-1), closeReason: .resetByUpstream,
      bytesUp: 500, bytesDown: 0, rule: "Match", chains: ["DIRECT"])
    let c2 = SmartProxyDetector.detect(
      connections: [siblingOK, siblingBad], existingSmartRules: [], abandonedHosts: [], now: now)
    XCTAssertEqual(c2.count, 1)
    XCTAssertEqual(c2.first?.host, "bad.mixed.com")
    XCTAssertEqual(c2.first?.matchSuffix, false)

    // 3. Prolonged silence during TCP dial (rule == nil, chains == []) caught via fallbackMatcher
    let dialHang1 = RelayConnection(host: "hang.example.org", port: 443, startedAt: now.addingTimeInterval(-4.5), lastActivityAt: now.addingTimeInterval(-4.5), bytesDown: 0)
    let dialHang2 = RelayConnection(host: "hang.example.org", port: 443, startedAt: now.addingTimeInterval(-4.2), lastActivityAt: now.addingTimeInterval(-4.2), bytesDown: 0)
    let c3 = SmartProxyDetector.detect(
      connections: [dialHang1, dialHang2], existingSmartRules: [], abandonedHosts: [],
      fallbackMatcher: { $0 == "hang.example.org" }, now: now)
    XCTAssertEqual(c3.count, 1)
    XCTAssertEqual(c3.first?.host, "example.org")

    // 4. Outcome summary counts distinct connections through runtime group
    let proxiedOK = RelayConnection(
      host: "cdn.blocked.tv", port: 443,
      startedAt: now.addingTimeInterval(2), lastActivityAt: now.addingTimeInterval(3),
      bytesUp: 400, bytesDown: 4096, rule: "DomainSuffix(blocked.tv)", chains: ["LUKOU_GROUP_GENERAL", "LUKOU_NODE_1"])
    let summary = SmartProxyDetector.outcomeSummary(for: smartRule, runtimeGroup: "LUKOU_GROUP_GENERAL", connections: [proxiedOK])
    XCTAssertEqual(summary, .init(succeeded: 1, failed: 0))
  }

  func testManagedRoutingRulePolicyExplicitSuffixAndExactScope() {
    let suffixPlan = ManagedRoutingRulePolicy.plan(
      destination: "pic.example.cn", target: "DIRECT", scope: .suffix, observedHosts: ["pic.example.cn"], existingRules: [])
    XCTAssertEqual(suffixPlan.newRule, "DOMAIN-SUFFIX,example.cn,DIRECT")

    let exactPlan = ManagedRoutingRulePolicy.plan(
      destination: "pic.example.cn", target: "DIRECT", scope: .exact, observedHosts: ["pic.example.cn", "www.example.cn"], existingRules: [])
    XCTAssertEqual(exactPlan.newRule, "DOMAIN,pic.example.cn,DIRECT")
  }

  func testDecodeBase64URLWithEmbeddedNewlines() {
    let raw = "dGVz\ndA" // "test" without padding and with embedded newline
    let decoded = ProxyURIParser.decodeBase64URL(raw).flatMap { String(data: $0, encoding: .utf8) }
    XCTAssertEqual(decoded, "test")
  }

  func testSmartProxyBrowserFailureAndStallDetection() {
    let now = Date(timeIntervalSince1970: 1_700_000_200)
    let nowMs = Int64(now.timeIntervalSince1970 * 1_000)
    let fallbackAll: (String) -> Bool = { _ in true }

    // 1. Browser transport errors on overseas host (with real TCP connection, even if HTML had 1 completed response!) -> instant trigger
    let appConn = RelayConnection(host: "www.example.com", port: 443, startedAt: now.addingTimeInterval(-4), lastActivityAt: now.addingTimeInterval(-1), bytesDown: 512, rule: "Match", chains: ["DIRECT"])
    let appEvents: [BrowserRequestEvent] = [
      BrowserRequestEvent(id: UUID(), revision: 2, pageId: nil, tabId: 1, host: "www.example.com", resourceType: "main_frame", phase: .completed, startedAt: nowMs - 4000, endedAt: nowMs - 3500, statusCode: 200),
      BrowserRequestEvent(id: UUID(), revision: 2, pageId: nil, tabId: 1, host: "www.example.com", resourceType: "script", phase: .failed, startedAt: nowMs - 3000, endedAt: nowMs - 1000, errorCode: "net::ERR_CONNECTION_TIMED_OUT"),
      BrowserRequestEvent(id: UUID(), revision: 2, pageId: nil, tabId: 1, host: "www.example.com", resourceType: "image", phase: .failed, startedAt: nowMs - 3000, endedAt: nowMs - 900, errorCode: "net::ERR_HTTP2_PROTOCOL_ERROR"),
    ]
    let c1 = SmartProxyDetector.detectBrowserFailures(
      events: appEvents, connections: [appConn], existingSmartRules: [], abandonedHosts: [], fallbackMatcher: fallbackAll,
      geoByHost: ["www.example.com": .overseas(ip: "104.16.0.1")], now: now)
    XCTAssertEqual(c1.count, 1)
    XCTAssertEqual(c1.first?.host, "example.com")
    XCTAssertEqual(c1.first?.matchSuffix, true)
    XCTAssertEqual(c1.first?.reason, "海外 IP · 连接超时 ×2")

    // 2. Non-transport errors, ad-blocked hosts with 0 TCP connections, and long-polling XHR must NOT trigger
    let benignConns = [
      RelayConnection(host: "cdn.example.cn", port: 443, startedAt: now.addingTimeInterval(-2), lastActivityAt: now.addingTimeInterval(-1), bytesDown: 200),
      RelayConnection(host: "push.example.cn", port: 443, startedAt: now.addingTimeInterval(-10), lastActivityAt: now.addingTimeInterval(-1), bytesDown: 100),
    ]
    let benignEvents: [BrowserRequestEvent] = [
      BrowserRequestEvent(id: UUID(), revision: 2, pageId: nil, tabId: 1, host: "cdn.example.cn", resourceType: "font", phase: .failed, startedAt: nowMs - 1000, endedAt: nowMs - 900, errorCode: "net::ERR_CACHE_MISS"),
      BrowserRequestEvent(id: UUID(), revision: 1, pageId: nil, tabId: 1, host: "ads.example.cn", resourceType: "image", phase: .pending, startedAt: nowMs - 5000),
      BrowserRequestEvent(id: UUID(), revision: 1, pageId: nil, tabId: 1, host: "ads.example.cn", resourceType: "image", phase: .pending, startedAt: nowMs - 4800),
      BrowserRequestEvent(id: UUID(), revision: 2, pageId: nil, tabId: 1, host: "ads.example.cn", resourceType: "image", phase: .blocked, startedAt: nowMs - 4900, endedAt: nowMs - 4890, errorCode: "net::ERR_BLOCKED_BY_CLIENT"),
      BrowserRequestEvent(id: UUID(), revision: 1, pageId: nil, tabId: 1, host: "push.example.cn", resourceType: "xmlhttprequest", phase: .pending, startedAt: nowMs - 10_000),
    ]
    let c2 = SmartProxyDetector.detectBrowserFailures(
      events: benignEvents, connections: benignConns, existingSmartRules: [], abandonedHosts: [], fallbackMatcher: fallbackAll, now: now)
    XCTAssertTrue(c2.isEmpty)

    // 3. Overseas stalled main_frame >= 1.4s with real TCP connection triggers ultra-fast failover
    let slowConn = RelayConnection(host: "slow.blocked.org", port: 443, startedAt: now.addingTimeInterval(-1.5), lastActivityAt: now.addingTimeInterval(-1.5), bytesDown: 120)
    let stalledMain: [BrowserRequestEvent] = [
      BrowserRequestEvent(id: UUID(), revision: 1, pageId: nil, tabId: 1, host: "slow.blocked.org", resourceType: "main_frame", phase: .pending, startedAt: nowMs - 1500),
    ]
    let c3 = SmartProxyDetector.detectBrowserFailures(
      events: stalledMain, connections: [slowConn], existingSmartRules: [], abandonedHosts: [], fallbackMatcher: fallbackAll,
      geoByHost: ["slow.blocked.org": .overseas(ip: "104.16.0.2")], now: now)
    XCTAssertEqual(c3.count, 1)
    XCTAssertEqual(c3.first?.host, "blocked.org")
    XCTAssertEqual(c3.first?.reason, "海外 IP · 页面无响应")

    // 4. Single overseas 0-byte TCP silence >= 1.2s triggers fast failover
    let overseasHang = RelayConnection(host: "fast.blocked.net", port: 443, startedAt: now.addingTimeInterval(-1.3), lastActivityAt: now.addingTimeInterval(-1.3), bytesDown: 0)
    let c4 = SmartProxyDetector.detect(
      connections: [overseasHang], existingSmartRules: [], abandonedHosts: [], fallbackMatcher: fallbackAll,
      geoByHost: ["fast.blocked.net": .overseas(ip: "1.1.1.1")], now: now)
    XCTAssertEqual(c4.count, 1)
    XCTAssertEqual(c4.first?.host, "blocked.net")
    XCTAssertEqual(c4.first?.reason, "海外 IP · 直连无响应")

    // 5. Domestic China IP does NOT false-positive on a single 2.5s stall or single error or browser stall
    let cnHang = RelayConnection(host: "slow.domestic.cn", port: 443, startedAt: now.addingTimeInterval(-2.5), lastActivityAt: now.addingTimeInterval(-2.5), bytesDown: 0)
    let cnSingleErr = RelayConnection(host: "blip.domestic.cn", port: 443, startedAt: now.addingTimeInterval(-2.0), lastActivityAt: now.addingTimeInterval(-1.0), closedAt: now.addingTimeInterval(-1.0), closeReason: .resetByUpstream, bytesDown: 0, rule: "Match", chains: ["DIRECT"])
    let cnGeo: [String: HostGeoProfile] = [
      "slow.domestic.cn": .china(ip: "223.5.5.5", cdn: nil),
      "blip.domestic.cn": .china(ip: "114.114.114.114", cdn: nil),
    ]
    XCTAssertTrue(SmartProxyDetector.detect(
      connections: [cnHang, cnSingleErr], existingSmartRules: [], abandonedHosts: [], fallbackMatcher: fallbackAll,
      geoByHost: cnGeo, now: now).isEmpty)
    XCTAssertTrue(SmartProxyDetector.detectBrowserFailures(
      events: [BrowserRequestEvent(id: UUID(), revision: 1, pageId: nil, tabId: 1, host: "slow.domestic.cn", resourceType: "main_frame", phase: .pending, startedAt: nowMs - 3000)],
      connections: [cnHang], existingSmartRules: [], abandonedHosts: [], fallbackMatcher: fallbackAll,
      geoByHost: cnGeo, now: now).isEmpty)

    // 6. Local/sinkhole IPs (127.0.0.1 / 192.168.1.1 / 0.0.0.0) NEVER trigger Smart Proxy
    let lanErr = RelayConnection(host: "nas.home.arpa", port: 443, startedAt: now.addingTimeInterval(-2.0), lastActivityAt: now.addingTimeInterval(-1.0), closedAt: now.addingTimeInterval(-1.0), closeReason: .connectFailed("refused"), bytesDown: 0, rule: "Match", chains: ["DIRECT"])
    XCTAssertTrue(SmartProxyDetector.detect(
      connections: [lanErr], existingSmartRules: [], abandonedHosts: [], fallbackMatcher: fallbackAll,
      geoByHost: ["nas.home.arpa": .local(ip: "192.168.1.1")], now: now).isEmpty)
  }

  func testChinaIPTableAndHostGeoClassifierAccuracy() {
    XCTAssertGreaterThan(ChinaIPTable.rangeCount, 3_500)
    // Well-known public China mainland DNS / ISP IPs
    XCTAssertTrue(ChinaIPTable.isChinaIPv4("223.5.5.5"))       // AliDNS
    XCTAssertTrue(ChinaIPTable.isChinaIPv4("119.29.29.29"))    // DNSPod
    XCTAssertTrue(ChinaIPTable.isChinaIPv4("114.114.114.114")) // 114DNS
    XCTAssertTrue(ChinaIPTable.isChinaIPv4("180.76.76.76"))    // Baidu DNS

    // Well-known public overseas DNS / CDN IPs
    XCTAssertFalse(ChinaIPTable.isChinaIPv4("1.1.1.1"))        // Cloudflare DNS
    XCTAssertFalse(ChinaIPTable.isChinaIPv4("8.8.8.8"))        // Google DNS
    XCTAssertFalse(ChinaIPTable.isChinaIPv4("9.9.9.9"))        // Quad9
    XCTAssertFalse(ChinaIPTable.isChinaIPv4("104.16.0.1"))     // Cloudflare Anycast
    XCTAssertFalse(ChinaIPTable.isChinaIPv4("140.82.121.4"))   // GitHub

    // Classification helpers
    XCTAssertEqual(HostGeoClassifier.classifyIPv4Literal("223.5.5.5"), .china(ip: "223.5.5.5", cdn: nil))
    XCTAssertEqual(HostGeoClassifier.classifyIPv4Literal("1.1.1.1"), .overseas(ip: "1.1.1.1"))
    XCTAssertEqual(HostGeoClassifier.classifyIPv4Literal("192.168.1.10"), .local(ip: "192.168.1.10"))
    XCTAssertEqual(HostGeoClassifier.classifyIPv4Literal("0.0.0.0"), .local(ip: "0.0.0.0"))
    XCTAssertEqual(HostGeoClassifier.classifyIPv4Literal("198.18.0.1"), .unresolved)

    // RelayRowStatus normal completed label
    let doneConn = RelayConnection(host: "ok.example.com", port: 443, closedAt: Date(), closeReason: .clientClosed, bytesDown: 1024)
    XCTAssertEqual(RelayRowStatus.classify(doneConn).label, "已完成")
  }

  func testBrowserLocalChannelHandlesLargeMultiChunkAFUnixFrames() throws {
    let sockURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("lukou-sock-\(UUID().uuidString.prefix(8)).sock")
    let server = BrowserObservationServer(socketURL: sockURL)
    defer { server.stop() }
    try server.start { req in
      BrowserObservationReply(
        requestId: req.requestId, accepted: true, online: true,
        routingMode: .rule, routeRevision: 1)
    }

    // Build a 200-event (~70 KiB) observation batch — far larger than macOS's 8 KiB AF_UNIX buffer
    let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
    let events = (0..<200).map { i in
      BrowserRequestEvent(
        id: UUID(), revision: 1, pageId: nil, tabId: 1, host: "cdn.example.com",
        port: 443, scheme: "https", method: "GET",
        path: "/assets/frames/Frame_\(String(format: "%05d", i))_\(String(repeating: "a", count: 140)).png",
        resourceType: "image", phase: .completed, startedAt: nowMs - 50, endedAt: nowMs, statusCode: 200)
    }
    let batch = BrowserObservationBatch(
      protocolVersion: BrowserObservationContract.protocolVersion,
      browserSessionId: UUID(), sequence: 1, sentAt: nowMs,
      pages: [], events: events, hosts: ["cdn.example.com"], droppedCount: nil)
    let req = BrowserBridgeRequest(
      type: "observation", protocolVersion: BrowserObservationContract.protocolVersion,
      requestId: "large-frame-test", batch: batch, hosts: nil, routingMode: nil, resourceRoute: nil)

    let encoded = try JSONEncoder().encode(req)
    XCTAssertGreaterThan(encoded.count, 50_000)

    let reply = try BrowserLocalChannel.exchangeRaw(encoded, socketURL: sockURL, timeoutSeconds: 5)
    XCTAssertEqual(reply.accepted, true)
    XCTAssertEqual(reply.online, true)
    XCTAssertEqual(reply.requestId, "large-frame-test")
  }
}
