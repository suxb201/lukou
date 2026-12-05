import Foundation

public enum RoutingMode: String, CaseIterable, Codable, Sendable {
  case rule, global, direct
  public var displayName: String {
    switch self { case .rule: "规则"; case .global: "全局"; case .direct: "直连" }
  }
}

public enum CoreState: Equatable, Sendable {
  case stopped, starting, running(nodeID: UUID), stopping, failed(message: String)
}

public enum DelayTestResult: Equatable, Sendable {
  case latency(Int), timeout, failed, cancelled
  public var milliseconds: Int? { if case .latency(let ms) = self { return ms }; return nil }
}

public struct NodeNameFilter: Codable, Equatable, Sendable {
  public var include: String
  public var exclude: String?
  public init(include: String, exclude: String? = nil) { self.include = include; self.exclude = exclude }

  public struct Compiled: Sendable {
    private let inc: NSRegularExpression
    private let exc: NSRegularExpression?
    public init?(_ filter: NodeNameFilter) {
      guard let i = NodeNameFilter.compile(filter.include) else { return nil }
      if let raw = filter.exclude, !raw.isEmpty {
        guard let e = NodeNameFilter.compile(raw) else { return nil }
        self.exc = e
      } else { self.exc = nil }
      self.inc = i
    }
    public func matches(_ name: String) -> Bool {
      let range = NSRange(name.startIndex..<name.endIndex, in: name)
      if let exc, exc.firstMatch(in: name, range: range) != nil { return false }
      return inc.firstMatch(in: name, range: range) != nil
    }
  }

  public var isValid: Bool { Compiled(self) != nil }
  public func matches(_ name: String) -> Bool? { Compiled(self)?.matches(name) }

  fileprivate static func compile(_ pattern: String) -> NSRegularExpression? {
    let t = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty, t.count <= 256 else { return nil }
    return try? NSRegularExpression(pattern: t, options: [.caseInsensitive])
  }
}

public struct ProxyGroupDefinition: Identifiable, Equatable, Sendable {
  public var id: String
  public var name: String
  public var nodeIDs: [UUID]
  public var isDefault: Bool
  public var preferredNodeID: UUID?
  public var preferredNodeName: String?
  public var filter: NodeNameFilter?

  public init(
    id: String, name: String, nodeIDs: [UUID] = [], isDefault: Bool = false,
    preferredNodeID: UUID? = nil, preferredNodeName: String? = nil, filter: NodeNameFilter? = nil
  ) {
    self.id = id; self.name = name; self.nodeIDs = nodeIDs; self.isDefault = isDefault
    self.preferredNodeID = preferredNodeID; self.preferredNodeName = preferredNodeName; self.filter = filter
  }

  public func resolvedNodeIDs(in nodes: [ProxyNode]) -> [UUID] {
    let known = Set(nodes.map(\.id))
    var resolved = nodeIDs.filter { known.contains($0) }
    var seen = Set(resolved)
    if let filter, let compiled = NodeNameFilter.Compiled(filter) {
      for n in nodes where !seen.contains(n.id) && compiled.matches(n.name) {
        seen.insert(n.id); resolved.append(n.id)
      }
    }
    return resolved
  }

  public func activeNodeID(in nodes: [ProxyNode]) -> UUID? {
    let members = resolvedNodeIDs(in: nodes)
    if let preferredNodeID, members.contains(preferredNodeID) { return preferredNodeID }
    if let preferredNodeName, !preferredNodeName.isEmpty {
      let set = Set(members)
      if let hit = nodes.first(where: { set.contains($0.id) && $0.name == preferredNodeName }) { return hit.id }
    }
    return members.first
  }
}

public enum RoutingPolicySet {
  public static let reservedGroupNames: Set<String> = ["PROXY", "DIRECT", "REJECT", "REJECT-DROP", "FINAL", "MATCH"]

  public static func isValidIdentifier(_ value: String) -> Bool {
    guard !value.isEmpty, value.count <= 48 else { return false }
    return value.utf8.allSatisfy { ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 || $0 == 95 }
  }

  public static func isValidGroupName(_ value: String) -> Bool {
    let t = value.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty, t.count <= 64, !t.contains(","),
      !t.unicodeScalars.contains(where: { CharacterSet.newlines.contains($0) })
    else { return false }
    let u = t.uppercased()
    return !reservedGroupNames.contains(u) && !u.hasPrefix("NODE:") && !u.hasPrefix("GROUP:")
  }

  public static func makeIdentifier(from name: String, existing: Set<String>) -> String {
    let slug = String(name.lowercased().unicodeScalars.map { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) ? Character($0) : "-" })
      .split(separator: "-").joined(separator: "-")
    let seed = slug.isEmpty ? "group" : String(slug.prefix(36))
    if !existing.contains(seed) { return seed }
    var n = 2
    while existing.contains("\(seed)-\(n)") { n += 1 }
    return "\(seed)-\(n)"
  }
}

public struct CoreRuntimeInfo: Equatable, Sendable {
  public var version: String
  public var mixedPort: Int
  public var internalMixedPort: Int?
  public var controllerPort: Int
  public var startedAt: Date
  public init(version: String, mixedPort: Int, internalMixedPort: Int? = nil, controllerPort: Int, startedAt: Date) {
    self.version = version; self.mixedPort = mixedPort; self.internalMixedPort = internalMixedPort
    self.controllerPort = controllerPort; self.startedAt = startedAt
  }
}

public enum ObservedApplicationProtocol: String, Equatable, Sendable {
  case https = "HTTPS", http = "HTTP", quic = "QUIC", ws = "WS", wss = "WSS"
  case dns = "DNS", ssh = "SSH", smtp = "SMTP", imap = "IMAP", pop3 = "POP3"
  case tcp = "TCP", udp = "UDP", unknown = "未知"

  public static func infer(network: String, destinationPort: Int, websocket: Bool = false) -> Self {
    if websocket { return destinationPort == 443 ? .wss : .ws }
    if network.lowercased() == "udp" { return destinationPort == 443 ? .quic : destinationPort == 53 ? .dns : .udp }
    switch destinationPort {
    case 443, 8443: return .https; case 80, 8080: return .http; case 22: return .ssh; case 53: return .dns
    case 25, 465, 587: return .smtp; case 143, 993: return .imap; case 110, 995: return .pop3
    default: return network.lowercased() == "tcp" ? .tcp : .unknown
    }
  }
}

public struct RuntimeRouteNames: Sendable {
  private let table: [String: String]
  public init(nodes: [ProxyNode], groups: [ProxyGroupDefinition], defaultGroupName: String? = nil) {
    var map: [String: String] = [:]
    map.reserveCapacity(nodes.count + groups.count + 2)
    for n in nodes { map[MihomoConfigExporter.runtimeNodeName(for: n)] = n.name }
    for g in groups { map[MihomoConfigExporter.runtimeGroupName(groupID: g.id)] = g.name }
    if let defaultGroupName { map["PROXY"] = defaultGroupName }
    self.table = map
  }
  public func friendly(_ raw: String) -> String { table[raw] ?? raw }
}
