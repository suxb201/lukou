import Foundation

/// Neutral default proxy group bootstrapping.
/// Starts with a single default group ("通用代理") and lets users define any custom
/// groups they need locally in `~/.lukou/selectors.json` without opinionated presets.
public enum ProxyGrouping {
  private static let infoExclude =
    "剩余|到期|流量|官网|套餐|过期|重置|续费|expire|traffic|info"

  public static func inferredGroups(from nodes: [ProxyNode]) -> [ProxyGroupDefinition] {
    guard !nodes.isEmpty else { return [] }

    let generalFilter = NodeNameFilter(include: ".+", exclude: infoExclude)
    let preferred: ProxyNode? = {
      guard let compiled = NodeNameFilter.Compiled(generalFilter) else { return nodes.first }
      return nodes.first { compiled.matches($0.name) } ?? nodes.first
    }()

    return [
      ProxyGroupDefinition(
        id: "general", name: "通用代理", nodeIDs: [], isDefault: true,
        preferredNodeID: preferred?.id, preferredNodeName: preferred?.name,
        filter: generalFilter),
    ]
  }
}
