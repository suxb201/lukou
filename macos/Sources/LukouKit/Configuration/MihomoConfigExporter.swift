import Foundation

public struct MihomoRuntimeOptions: Equatable, Sendable {
  public var mixedPort: Int
  public var controllerPort: Int
  public var apiSecret: String
  public var mode: RoutingMode
  public var rules: [String]
  public var sendAnyTLSClientMetadata: Bool

  public init(
    mixedPort: Int = 17_890, controllerPort: Int = 19_090, apiSecret: String,
    mode: RoutingMode = .rule, rules: [String] = [], sendAnyTLSClientMetadata: Bool = false
  ) {
    self.mixedPort = mixedPort; self.controllerPort = controllerPort; self.apiSecret = apiSecret
    self.mode = mode; self.rules = rules; self.sendAnyTLSClientMetadata = sendAnyTLSClientMetadata
  }
}

public enum MihomoConfigError: Error, LocalizedError, Sendable {
  case invalidNode(String)
  case invalidPort
  case emptySecret
  case serializationFailed

  public var errorDescription: String? {
    switch self {
    case .invalidNode(let detail): "节点配置不完整：\(detail)"
    case .invalidPort: "本地代理端口必须在 1024 到 65535 之间。"
    case .emptySecret: "本地控制接口密钥不能为空。"
    case .serializationFailed: "无法生成 Mihomo 配置文件。"
    }
  }
}

public enum MihomoConfigExporter {
  public static let proxyGroupName = "PROXY"

  public static func runtimeNodeName(for node: ProxyNode) -> String {
    runtimeNodeName(for: node.id)
  }

  public static func runtimeNodeName(for id: UUID) -> String {
    "LUKOU_NODE_\(id.uuidString.replacingOccurrences(of: "-", with: ""))"
  }

  public static func runtimeGroupName(groupID: String) -> String {
    let cleaned = groupID.uppercased().utf8.map { b -> Character in
      ((b >= 65 && b <= 90) || (b >= 48 && b <= 57)) ? Character(UnicodeScalar(b)) : "_"
    }
    let suffix = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    return "LUKOU_GROUP_\(suffix.isEmpty ? "CUSTOM" : suffix)"
  }

  public static func export(
    nodes: [ProxyNode],
    groups: [ProxyGroupDefinition],
    selectedNodeID: UUID? = nil,
    options: MihomoRuntimeOptions
  ) throws -> Data {
    guard !nodes.isEmpty else { throw MihomoConfigError.invalidNode("没有可用节点") }
    try validate(options: options)

    var nameByID: [UUID: String] = [:]
    var exportedProxies: [[String: Any]] = []
    exportedProxies.reserveCapacity(nodes.count)

    for node in nodes {
      let rName = runtimeNodeName(for: node)
      nameByID[node.id] = rName
      exportedProxies.append(try serializeProxy(node, runtimeName: rName, options: options))
    }

    // Resolve groups directly via `resolvedNodeIDs(in:)` (fixes bug where filter-only groups were ignored!)
    let effectiveGroups = ProxySelectorConfiguration.normalizing(
      groups.isEmpty ? ProxyGrouping.inferredGroups(from: nodes) : groups)

    var proxyGroups: [[String: Any]] = []
    var groupRuntimeByLowerName: [String: String] = [:]
    var groupRuntimeByID: [String: String] = [:]
    var nonEmptyGroupRuntimes: [String] = []
    var emptyGroupPlaceholders: [(name: String, id: String, rName: String)] = []
    var defaultGroupRuntime: String?

    for group in effectiveGroups {
      let rName = runtimeGroupName(groupID: group.id)
      let members = group.resolvedNodeIDs(in: nodes).compactMap { nameByID[$0] }
      groupRuntimeByLowerName[group.name.lowercased()] = rName
      groupRuntimeByID[group.id] = rName

      if members.isEmpty {
        emptyGroupPlaceholders.append((group.name, group.id, rName))
        continue
      }

      var ordered = members
      if let activeID = group.activeNodeID(in: nodes), let activeName = nameByID[activeID],
        let idx = ordered.firstIndex(of: activeName), idx > 0
      {
        ordered.remove(at: idx)
        ordered.insert(activeName, at: 0)
      }
      if group.isDefault { defaultGroupRuntime = rName }
      nonEmptyGroupRuntimes.append(rName)
      proxyGroups.append(["name": rName, "type": "select", "proxies": ordered])
    }

    // Fallback default if the marked default group happened to be empty
    let fallbackRuntime: String
    if let def = defaultGroupRuntime {
      fallbackRuntime = def
    } else if let first = nonEmptyGroupRuntimes.first {
      fallbackRuntime = first
    } else {
      let allNames = nodes.compactMap { nameByID[$0.id] }
      let fallback = "LUKOU_GROUP_DEFAULT"
      proxyGroups.append(["name": fallback, "type": "select", "proxies": allNames])
      nonEmptyGroupRuntimes.append(fallback)
      fallbackRuntime = fallback
    }

    // Layer-2 Resilient Expiration Fallback: keep empty configured groups alive pointing to default group!
    for empty in emptyGroupPlaceholders {
      proxyGroups.append(["name": empty.rName, "type": "select", "proxies": [fallbackRuntime]])
    }

    // Outer PROXY selector lists default group first, followed by remaining non-empty groups
    var outerMembers = [fallbackRuntime]
    for r in nonEmptyGroupRuntimes where r != fallbackRuntime { outerMembers.append(r) }
    if let selectedNodeID, let activeNode = nameByID[selectedNodeID], nonEmptyGroupRuntimes.isEmpty {
      outerMembers.insert(activeNode, at: 0)
    }
    proxyGroups.insert(["name": proxyGroupName, "type": "select", "proxies": outerMembers], at: 0)

    // Normalize rules -> map group names to runtime group names; unknown targets fall back to PROXY
    let validRuntimeGroups = Set(proxyGroups.compactMap { $0["name"] as? String })
    var exportedRules: [String] = []
    var sawFallback = false
    for rawLine in options.rules {
      guard let parsed = RoutingRule.parse(rawLine) else { continue }
      let mappedTarget: String
      if parsed.isBuiltinTarget {
        mappedTarget = parsed.target.uppercased()
      } else {
        let upper = parsed.target.uppercased()
        if upper == proxyGroupName {
          mappedTarget = proxyGroupName
        } else if upper.hasPrefix("GROUP:"), let r = groupRuntimeByID[String(parsed.target.dropFirst(6))] {
          mappedTarget = r
        } else if let r = groupRuntimeByLowerName[parsed.target.lowercased()] {
          mappedTarget = r
        } else if validRuntimeGroups.contains(parsed.target) {
          mappedTarget = parsed.target
        } else {
          mappedTarget = proxyGroupName
        }
      }
      if parsed.isFallback { sawFallback = true }
      let outRule = RoutingRule(
        id: parsed.id, line: "", type: parsed.type, payload: parsed.payload,
        target: mappedTarget, options: parsed.options)
      exportedRules.append(outRule.mihomoLine)
    }
    if !sawFallback { exportedRules.append("MATCH,DIRECT") }

    let config: [String: Any] = [
      "mixed-port": options.mixedPort,
      "bind-address": "127.0.0.1",
      "allow-lan": false,
      "mode": options.mode.rawValue,
      "log-level": "info",
      "ipv6": false,
      "tcp-concurrent": true,
      "unified-delay": true,
      "external-controller": "127.0.0.1:\(options.controllerPort)",
      "secret": options.apiSecret,
      "dns": ["enable": false],
      "proxies": exportedProxies,
      "proxy-groups": proxyGroups,
      "rules": exportedRules,
    ]
    guard JSONSerialization.isValidJSONObject(config) else { throw MihomoConfigError.serializationFailed }
    return try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
  }

  // MARK: - Validation & Serialization

  private static func validate(options: MihomoRuntimeOptions) throws {
    guard (1_024...65_535).contains(options.mixedPort),
      (1_024...65_535).contains(options.controllerPort),
      options.mixedPort != options.controllerPort
    else { throw MihomoConfigError.invalidPort }
    guard !options.apiSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw MihomoConfigError.emptySecret
    }
  }

  private static func serializeProxy(
    _ node: ProxyNode, runtimeName: String, options: MihomoRuntimeOptions
  ) throws -> [String: Any] {
    guard !node.server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      (1...65_535).contains(node.port)
    else { throw MihomoConfigError.invalidNode("服务器地址或端口无效") }

    // Validate auth (fixes TUIC v4 token-only rejection!)
    switch node.kind {
    case .socks5: break
    case .tuic:
      let hasV5 = !(node.username ?? "").isEmpty && !node.secret.isEmpty
      let hasV4 = !(node.token ?? "").isEmpty || !node.secret.isEmpty
      guard hasV5 || hasV4 else { throw MihomoConfigError.invalidNode("TUIC 认证信息为空") }
    default:
      guard !node.secret.isEmpty else { throw MihomoConfigError.invalidNode("\(node.name) 认证信息为空") }
    }

    var p: [String: Any] = [
      "name": runtimeName, "server": IPAddress.stripBrackets(node.server),
      "port": node.port, "udp": node.supportsUDP,
    ]

    switch node.kind {
    case .socks5:
      p["type"] = "socks5"
      add(&p, "username", node.username)
      add(&p, "password", node.secret)
      applyTLS(&p, node.tls, includeFlag: true, sniKey: "servername")

    case .shadowsocks:
      guard let cipher = nonEmpty(node.cipher) else { throw MihomoConfigError.invalidNode("SS 缺少加密方式") }
      p["type"] = "ss"; p["cipher"] = cipher; p["password"] = node.secret
      if let plugin = nonEmpty(node.plugin) {
        p["plugin"] = plugin
        if !node.pluginOptions.isEmpty { p["plugin-opts"] = node.pluginOptions }
      }

    case .shadowsocksR:
      guard let cipher = nonEmpty(node.cipher), let proto = nonEmpty(node.legacyProtocol),
        let obfs = nonEmpty(node.obfuscation)
      else { throw MihomoConfigError.invalidNode("SSR 缺少加密/协议/混淆参数") }
      p["type"] = "ssr"; p["cipher"] = cipher; p["password"] = node.secret
      p["protocol"] = proto; p["obfs"] = obfs
      add(&p, "protocol-param", node.legacyProtocolParam)
      add(&p, "obfs-param", node.obfuscationParam)

    case .trojan:
      p["type"] = "trojan"; p["password"] = node.secret
      applyTLS(&p, node.tls, reality: node.reality, includeFlag: false, sniKey: "sni")
      applyTransport(&p, node.transport)

    case .anyTLS:
      p["type"] = "anytls"; p["password"] = node.secret
      p["min-idle-session"] = 4; p["idle-session-timeout"] = 120; p["idle-session-check-interval"] = 30
      applyTLS(&p, node.tls, includeFlag: false, sniKey: "sni")
      if options.sendAnyTLSClientMetadata { add(&p, "client-fingerprint", node.tls?.fingerprint ?? "chrome") }

    case .vless:
      p["type"] = "vless"; p["uuid"] = node.secret
      add(&p, "flow", node.flow); add(&p, "packet-encoding", node.packetEncoding)
      applyTLS(&p, node.tls, reality: node.reality, includeFlag: true, sniKey: "servername")
      applyTransport(&p, node.transport)

    case .vmess:
      p["type"] = "vmess"; p["uuid"] = node.secret
      p["alterId"] = node.alterID ?? 0; p["cipher"] = nonEmpty(node.cipher) ?? "auto"
      add(&p, "packet-encoding", node.packetEncoding)
      applyTLS(&p, node.tls, includeFlag: true, sniKey: "servername")
      applyTransport(&p, node.transport)

    case .hysteria2:
      p["type"] = "hysteria2"; p["password"] = node.secret
      add(&p, "ports", node.portRange)
      if let obfs = nonEmpty(node.obfuscation), obfs.lowercased() != "none" {
        p["obfs"] = obfs; add(&p, "obfs-password", node.obfuscationPassword)
      }
      if let up = node.upMbps, up > 0 { p["up"] = "\(up) Mbps" }
      if let down = node.downMbps, down > 0 { p["down"] = "\(down) Mbps" }
      applyTLS(&p, node.tls, includeFlag: false, sniKey: "sni")

    case .tuic:
      p["type"] = "tuic"
      if let uuid = nonEmpty(node.username), !node.secret.isEmpty {
        p["uuid"] = uuid; p["password"] = node.secret
      } else {
        p["token"] = nonEmpty(node.token) ?? node.secret
      }
      add(&p, "congestion-controller", node.congestionController)
      add(&p, "udp-relay-mode", node.udpRelayMode)
      applyTLS(&p, node.tls, includeFlag: false, sniKey: "sni")
    }
    return p
  }

  private static func applyTLS(
    _ p: inout [String: Any], _ tls: TLSOptions?, reality: RealityOptions? = nil,
    includeFlag: Bool, sniKey: String
  ) {
    let enabled = reality != nil || tls?.enabled == true
    if includeFlag { p["tls"] = enabled }
    guard let tls, enabled else { return }
    add(&p, sniKey, tls.serverName)
    if !tls.alpn.isEmpty { p["alpn"] = tls.alpn }
    if tls.allowInsecure { p["skip-cert-verify"] = true }
    add(&p, "client-fingerprint", tls.fingerprint)
    add(&p, "fingerprint", tls.certificateFingerprint)
    if let reality, !reality.publicKey.isEmpty {
      var opts: [String: Any] = ["public-key": reality.publicKey]
      add(&opts, "short-id", reality.shortID)
      p["reality-opts"] = opts
    }
  }

  private static func applyTransport(_ p: inout [String: Any], _ t: TransportOptions) {
    guard t.kind != .tcp else { return }
    p["network"] = t.kind.rawValue
    switch t.kind {
    case .webSocket:
      var opts: [String: Any] = [:]
      add(&opts, "path", t.path)
      if let h = nonEmpty(t.host) { opts["headers"] = ["Host": h] }
      if !opts.isEmpty { p["ws-opts"] = opts }
    case .grpc:
      if let svc = nonEmpty(t.serviceName) { p["grpc-opts"] = ["grpc-service-name": svc] }
    case .http, .http2:
      var opts: [String: Any] = [:]
      if let path = nonEmpty(t.path) { opts["path"] = t.kind == .http ? [path] : path }
      if let host = nonEmpty(t.host) { opts["host"] = [host] }
      if !opts.isEmpty { p[t.kind == .http ? "http-opts" : "h2-opts"] = opts }
    case .xHTTP:
      var opts: [String: Any] = [:]
      add(&opts, "path", t.path); add(&opts, "host", t.host)
      if !opts.isEmpty { p["xhttp-opts"] = opts }
    case .tcp: break
    }
  }

  private static func add(_ dict: inout [String: Any], _ key: String, _ value: String?) {
    if let v = nonEmpty(value) { dict[key] = v }
  }

  private static func nonEmpty(_ value: String?) -> String? {
    guard let t = value?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
    return t
  }
}
