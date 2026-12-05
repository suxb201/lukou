import CryptoKit
import Foundation

public enum EditableConfigurationError: Error, LocalizedError, Sendable {
  case invalidProxyLine(Int, String)
  case invalidRuleLine(Int, String)

  public var errorDescription: String? {
    switch self {
    case .invalidProxyLine(let line, let msg): "proxies.conf 第 \(line) 行无效：\(msg)"
    case .invalidRuleLine(let line, let msg): "rules.conf 第 \(line) 行无效：\(msg)"
    }
  }
}

public struct LoadedEditableConfiguration: Equatable, Sendable {
  public var directoryURL: URL
  public var proxiesURL: URL
  public var rulesURL: URL
  public var agentInstructionsURL: URL
  public var proxyText: String
  public var ruleText: String
  public var nodes: [ProxyNode]
  public var rules: [String]
}

public actor EditableConfigurationStore {
  public nonisolated let directoryURL: URL
  public nonisolated var proxiesURL: URL { directoryURL.appendingPathComponent("proxies.conf") }
  public nonisolated var rulesURL: URL { directoryURL.appendingPathComponent("rules.conf") }
  public nonisolated var agentInstructionsURL: URL { directoryURL.appendingPathComponent("AGENTS.md") }

  public init(directoryURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".lukou", isDirectory: true)) {
    self.directoryURL = directoryURL
  }

  public func loadOrCreate(defaultNodes: [ProxyNode] = [], defaultRules: [String]? = nil) throws -> LoadedEditableConfiguration {
    try SecureFile.ensureDirectory(directoryURL)
    if !FileManager.default.fileExists(atPath: proxiesURL.path) {
      let header = "# 路口代理节点：每行一个代理分享链接。\n"
      let body = defaultNodes.compactMap(\.rawSource).joined(separator: "\n")
      try SecureFile.write(Data((header + (body.isEmpty ? "" : body + "\n")).utf8), to: proxiesURL)
    }
    if !FileManager.default.fileExists(atPath: rulesURL.path) {
      let initial = (defaultRules ?? Self.defaultRules).joined(separator: "\n") + "\n"
      try SecureFile.write(Data(initial.utf8), to: rulesURL)
    }
    try ensureAgentInstructions()

    let proxyText = try String(contentsOf: proxiesURL, encoding: .utf8)
    let ruleText = try String(contentsOf: rulesURL, encoding: .utf8)
    let nodes = try Self.parseNodes(from: proxyText)
    let rules = try Self.parseRules(from: ruleText)
    return LoadedEditableConfiguration(
      directoryURL: directoryURL, proxiesURL: proxiesURL, rulesURL: rulesURL,
      agentInstructionsURL: agentInstructionsURL, proxyText: proxyText, ruleText: ruleText,
      nodes: nodes, rules: rules)
  }

  public func saveProxies(text: String) throws -> [ProxyNode] {
    let nodes = try Self.parseNodes(from: text)
    try SecureFile.ensureDirectory(directoryURL)
    try SecureFile.write(Data(text.utf8), to: proxiesURL)
    return nodes
  }

  public func saveRules(text: String) throws -> [String] {
    let rules = try Self.parseRules(from: text)
    try SecureFile.ensureDirectory(directoryURL)
    try SecureFile.write(Data(text.utf8), to: rulesURL)
    return rules
  }

  public func ensureAgentInstructions() throws {
    let existing = try? String(contentsOf: agentInstructionsURL, encoding: .utf8)
    if existing != Self.agentInstructions {
      try SecureFile.write(Data(Self.agentInstructions.utf8), to: agentInstructionsURL)
    }
  }

  // MARK: - Parsing

  public static func parseNodes(from text: String) throws -> [ProxyNode] {
    var nodes: [ProxyNode] = []
    var seen = Set<UUID>()
    for (idx, rawLine) in text.components(separatedBy: .newlines).enumerated() {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.isEmpty || line.hasPrefix("#") { continue }
      do {
        var node = try ProxyURIParser.parse(line)
        node.id = stableID(for: node)
        node.rawSource = line
        if seen.insert(node.id).inserted { nodes.append(node) }
      } catch {
        throw EditableConfigurationError.invalidProxyLine(idx + 1, error.localizedDescription)
      }
    }
    return nodes
  }

  public static func parseRules(from text: String) throws -> [String] {
    var rules: [String] = []
    for (idx, rawLine) in text.components(separatedBy: .newlines).enumerated() {
      let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.isEmpty || line.hasPrefix("#") { continue }
      guard let parsed = RoutingRule.parse(line, id: idx) else {
        throw EditableConfigurationError.invalidRuleLine(idx + 1, "格式应为 类型,匹配值,目标 或 FINAL,目标")
      }
      if !parsed.isBuiltinTarget {
        let upper = parsed.target.uppercased()
        let legacyOK = upper == "PROXY" || upper.hasPrefix("GROUP:") || upper.hasPrefix("NODE:")
        guard legacyOK || RoutingPolicySet.isValidGroupName(parsed.target) else {
          throw EditableConfigurationError.invalidRuleLine(idx + 1, "目标名称无效：\(parsed.target)")
        }
      }
      rules.append(parsed.line)
    }
    return rules
  }

  /// Preserves leading file comments & section comments while deduplicating and normalizing rules.
  public static func canonicalRuleText(from text: String) -> String {
    var leadingComments: [String] = []
    var parsedRules: [RoutingRule] = []
    var seenRuleKeys = Set<String>()
    var sawRule = false

    for (idx, rawLine) in text.components(separatedBy: .newlines).enumerated() {
      let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty { continue }
      if trimmed.hasPrefix("#") {
        if !sawRule { leadingComments.append(trimmed) }
        continue
      }
      sawRule = true
      guard let rule = RoutingRule.parse(trimmed, id: idx) else { continue }
      let dedupKey = "\(rule.type)|\(DomainNameGrouping.normalize(rule.payload))|\(rule.target.lowercased())|\(rule.options.joined(separator: ","))"
      if seenRuleKeys.insert(dedupKey).inserted {
        parsedRules.append(rule)
      }
    }

    // Stable bucket sort: DOMAIN -> DOMAIN-SUFFIX/KEYWORD -> Other -> IP -> FINAL
    let sorted = parsedRules.enumerated().sorted { a, b in
      let ba = a.element.canonicalBucket, bb = b.element.canonicalBucket
      return ba != bb ? ba < bb : a.offset < b.offset
    }.map(\.element.line)

    var out: [String] = []
    if !leadingComments.isEmpty {
      out.append(contentsOf: leadingComments)
      out.append("")
    }
    out.append(contentsOf: sorted)
    return out.joined(separator: "\n") + (out.isEmpty ? "" : "\n")
  }

  public static func upsertingManagedRules(_ plans: [ManagedRoutingRulePlan], into text: String) -> String {
    guard !plans.isEmpty else { return text }
    let removeHosts = plans.reduce(into: Set<String>()) { $0.formUnion($1.removeExactHosts) }
    let newParsed = plans.compactMap { RoutingRule.parse($0.newRule) }
    let newMatchKeys = Set(newParsed.map { "\($0.type)|\(DomainNameGrouping.normalize($0.payload))" })

    var keptLines: [String] = []
    for rawLine in text.components(separatedBy: .newlines) {
      let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty || trimmed.hasPrefix("#") {
        keptLines.append(rawLine)
        continue
      }
      guard let rule = RoutingRule.parse(trimmed) else { continue }
      let normPayload = DomainNameGrouping.normalize(rule.payload)
      let matchKey = "\(rule.type)|\(normPayload)"
      if newMatchKeys.contains(matchKey) { continue }
      if rule.type == "DOMAIN", removeHosts.contains(normPayload) { continue }
      if (rule.type == "IP-CIDR" || rule.type == "IP-CIDR6") {
        let bareIP = normPayload.hasSuffix("/32") ? String(normPayload.dropLast(3))
          : normPayload.hasSuffix("/128") ? String(normPayload.dropLast(4)) : normPayload
        if removeHosts.contains(bareIP) { continue }
      }
      keptLines.append(rule.line)
    }

    // Insert new rules right before FINAL/MATCH (or at end)
    let insertIndex = keptLines.firstIndex(where: { RoutingRule.parse($0)?.isFallback == true }) ?? keptLines.endIndex
    keptLines.insert(contentsOf: newParsed.map(\.line), at: insertIndex)
    return canonicalRuleText(from: keptLines.joined(separator: "\n"))
  }

  /// Deterministic UUID preserving 100% compatibility with existing nodes when optional fields are empty,
  /// while distinguishing gRPC serviceName, TUIC token, SS plugin, SSR obfs, and Hy2 portRange.
  public static func stableID(for node: ProxyNode) -> UUID {
    let base = [
      node.kind.rawValue, node.server.lowercased(), String(node.port),
      node.username ?? "", node.secret, node.cipher ?? "", node.flow ?? "",
      node.transport.kind.rawValue, node.transport.path ?? "", node.transport.host ?? "",
      node.tls?.serverName ?? "", node.reality?.publicKey ?? "",
    ].joined(separator: "|")

    let extras = [
      node.transport.serviceName ?? "", node.token ?? "", node.legacyProtocol ?? "",
      node.obfuscation ?? "", node.obfuscationPassword ?? "", node.plugin ?? "",
      node.portRange ?? "", node.reality?.shortID ?? "",
    ]
    let value = extras.allSatisfy(\.isEmpty) ? base : "\(base)|x:\(extras.joined(separator: "|"))"
    let digest = Array(SHA256.hash(data: Data(value.utf8)).prefix(16))
    return UUID(uuid: (
      digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
      digest[8], digest[9], digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]
    ))
  }

  public static let defaultRules: [String] = [
    "DOMAIN,localhost,DIRECT",
    "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve",
    "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve",
    "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve",
    "IP-CIDR6,::1/128,DIRECT,no-resolve",
    "FINAL,DIRECT",
  ]

  public static let agentInstructions = """
  # 路口（Lukou）Agent 配置说明

  本目录是路口的用户配置目录，采用三层解耦结构：`节点 (proxies.conf) → 分组 (selectors.json) ← 规则 (rules.conf)`。

  ## 文件说明
  - `proxies.conf`：每行一个代理分享链接（支持 socks5/ss/ssr/trojan/anytls/vless/vmess/hy2/tuic）。节点只被分组引用，规则不直指单个节点。
  - `selectors.json`：按用途自定义分组（默认 `通用代理`，可按需新建分组），每个分组通过 `nodeIDs` 和/或正则 `filter` 关联节点，并记住当前活跃节点（`preferredNodeID` / `preferredNodeName`）。节点过期时只需在分组里切换一次，无需批量修改规则。
  - `rules.conf`：每行一条规则，目标只能是 `selectors.json` 中的分组名（如 `DOMAIN-SUFFIX,example.com,通用代理`）或内置动作 `DIRECT`、`REJECT`、`REJECT-DROP`，以 `FINAL,DIRECT` 收尾。
  - `runtime/`：自动管理的运行态目录，请勿手工编辑。

  ## 边界原则
  1. 修改前先读现状，不删除用户未要求改动的节点、分组或规则。
  2. 不回显密码、订阅 URL 或 token；保持目录 `0700`、配置文件 `0600`、UTF-8。
  3. 不调用 `networksetup`，不修改 macOS 系统代理、DNS、默认路由或 TUN；本地监听仅限 `127.0.0.1:17890`。
  """
}
