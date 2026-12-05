import Foundation

public enum ProxySelectorError: Error, LocalizedError, Sendable {
  case fileTooLarge
  case invalidDocument(String)

  public var errorDescription: String? {
    switch self {
    case .fileTooLarge: "selectors.json 文件过大（上限 128 KiB）。"
    case .invalidDocument(let detail): "selectors.json 配置无效：\(detail)"
    }
  }
}

public struct ProxySelectorConfiguration: Codable, Sendable {
  public struct Group: Codable, Sendable {
    public var id: String
    public var name: String
    public var nodeIDs: [UUID]
    public var isDefault: Bool?
    public var preferredNodeID: UUID?
    public var preferredNodeName: String?
    public var filter: NodeNameFilter?
  }

  public var version: Int
  public var groups: [Group]

  public static let defaultGroupName = "PROXY"

  public static func normalizing(_ groups: [ProxyGroupDefinition]) -> [ProxyGroupDefinition] {
    var result = groups
    let realGroups = result.filter { $0.name.caseInsensitiveCompare(defaultGroupName) != .orderedSame }
    if !realGroups.isEmpty, realGroups.count < result.count {
      result = realGroups
    } else {
      for i in result.indices where result[i].name.caseInsensitiveCompare(defaultGroupName) == .orderedSame {
        result[i].name = "通用代理"
      }
    }
    if !result.contains(where: \.isDefault), !result.isEmpty {
      result[0].isDefault = true
    } else if result.filter(\.isDefault).count > 1 {
      var seen = false
      for i in result.indices where result[i].isDefault {
        if seen { result[i].isDefault = false }
        seen = true
      }
    }
    return result
  }

  public static func load(at url: URL, nodes: [ProxyNode]) throws -> [ProxyGroupDefinition]? {
    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
    let data = try Data(contentsOf: url)
    guard data.count <= 128 * 1024 else { throw ProxySelectorError.fileTooLarge }
    let document = try JSONDecoder().decode(Self.self, from: data)
    return try document.validated(nodes: nodes)
  }

  public func validated(nodes: [ProxyNode]) throws -> [ProxyGroupDefinition] {
    guard version == 1 else { throw ProxySelectorError.invalidDocument("不支持的版本 \(version)") }
    // Strip legacy PROXY wrapper BEFORE enforcing group count limit
    let nonShell = groups.filter {
      !($0.isDefault == true && $0.name.caseInsensitiveCompare(Self.defaultGroupName) == .orderedSame)
    }
    let source = nonShell.isEmpty ? groups : nonShell
    guard !source.isEmpty, source.count <= 32 else {
      throw ProxySelectorError.invalidDocument("分组数量必须在 1 到 32 之间")
    }

    let known = Set(nodes.map(\.id))
    let nodeNameByID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0.name) })
    var seenIDs = Set<String>(), seenNames = Set<String>(), seenRuntime = Set<String>()
    var definitions: [ProxyGroupDefinition] = []

    for g in source {
      var name = g.name.trimmingCharacters(in: .whitespacesAndNewlines)
      if name.caseInsensitiveCompare(Self.defaultGroupName) == .orderedSame { name = "通用代理" }
      guard RoutingPolicySet.isValidIdentifier(g.id), seenIDs.insert(g.id).inserted else {
        throw ProxySelectorError.invalidDocument("分组 ID 无效或重复：\(g.id)")
      }
      guard RoutingPolicySet.isValidGroupName(name), seenNames.insert(name.lowercased()).inserted else {
        throw ProxySelectorError.invalidDocument("分组名无效或重复：\(name)")
      }
      guard seenRuntime.insert(MihomoConfigExporter.runtimeGroupName(groupID: g.id)).inserted else {
        throw ProxySelectorError.invalidDocument("运行时分组名冲突：\(g.id)")
      }
      guard g.filter?.isValid != false else {
        throw ProxySelectorError.invalidDocument("分组「\(name)」正则筛选式无效")
      }

      var seenNodes = Set<UUID>()
      let validExplicit = g.nodeIDs.filter { known.contains($0) && seenNodes.insert($0).inserted }
      var def = ProxyGroupDefinition(
        id: g.id, name: name, nodeIDs: validExplicit, isDefault: g.isDefault ?? false,
        preferredNodeID: g.preferredNodeID, preferredNodeName: g.preferredNodeName, filter: g.filter)
      // Resolve active node strictly within this group's actual members (with same-name fallback!)
      let resolvedActive = def.activeNodeID(in: nodes)
      def.preferredNodeID = resolvedActive
      if let resolvedActive, let liveName = nodeNameByID[resolvedActive] {
        def.preferredNodeName = liveName
      }
      definitions.append(def)
    }
    return Self.normalizing(definitions)
  }

  public static func write(_ groups: [ProxyGroupDefinition], to url: URL, nodes: [ProxyNode] = []) throws {
    let normalized = Self.normalizing(groups)
    let nameByID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0.name) })
    let doc = Self(
      version: 1,
      groups: normalized.map {
        Group(
          id: $0.id, name: $0.name, nodeIDs: $0.nodeIDs,
          isDefault: $0.isDefault ? true : nil,
          preferredNodeID: $0.preferredNodeID,
          preferredNodeName: $0.preferredNodeID.flatMap { nameByID[$0] } ?? $0.preferredNodeName,
          filter: $0.filter)
      })
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    try SecureFile.write(try encoder.encode(doc), to: url)
  }
}
