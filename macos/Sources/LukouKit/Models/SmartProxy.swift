import Foundation

public struct SmartRule: Identifiable, Equatable, Sendable {
  public enum Origin: String, Equatable, Sendable { case automatic, manual }

  public let id: UUID
  public var host: String
  public var targetGroup: String
  public var reason: String
  public var createdAt: Date
  public var expiresAt: Date?
  public var origin: Origin
  public var successCount: Int
  public var failureCount: Int

  public init(
    id: UUID = UUID(), host: String, targetGroup: String, reason: String,
    createdAt: Date = Date(), expiresAt: Date? = nil, origin: Origin = .automatic,
    successCount: Int = 0, failureCount: Int = 0
  ) {
    self.id = id; self.host = DomainNameGrouping.normalize(host); self.targetGroup = targetGroup
    self.reason = reason; self.createdAt = createdAt; self.expiresAt = expiresAt
    self.origin = origin; self.successCount = successCount; self.failureCount = failureCount
  }

  public var ruleLine: String {
    if IPAddress.isLiteral(host) {
      let isV6 = host.contains(":")
      return RoutingRule.serialize(
        type: isV6 ? "IP-CIDR6" : "IP-CIDR", payload: "\(host)/\(isV6 ? 128 : 32)",
        target: targetGroup, options: ["no-resolve"])
    }
    return RoutingRule.serialize(type: "DOMAIN", payload: host, target: targetGroup)
  }

  public func isExpired(at now: Date) -> Bool {
    guard let expiresAt else { return false }
    return now >= expiresAt
  }
}

public enum SmartProxyDetector {
  public struct Candidate: Equatable, Sendable {
    public let host: String
    public let reason: String
    public let failureCount: Int
  }

  public enum Outcome: Equatable, Sendable { case succeeded, failed }

  public static let window: TimeInterval = 30
  public static let silenceThreshold: TimeInterval = 4.0
  public static let minimumSilentFailures = 2

  public static func detect(
    connections: [RelayConnection],
    existingSmartHosts: Set<String>,
    abandonedHosts: Set<String>,
    now: Date = Date()
  ) -> [Candidate] {
    let cutoff = now.addingTimeInterval(-window)
    let smartLower = Set(existingSmartHosts.map(DomainNameGrouping.normalize))
    let abandonedLower = Set(abandonedHosts.map(DomainNameGrouping.normalize))

    var answeredHosts: Set<String> = []
    var failuresByHost: [String: [RelayConnection]] = [:]

    for c in connections where c.lastActivityAt >= cutoff {
      let host = DomainNameGrouping.normalize(c.displayHost)
      guard !host.isEmpty, !IPAddress.isLiteral(host),
        !host.hasSuffix(".local"), host != "localhost"
      else { continue }

      if c.isFallbackDirect, c.bytesDown > 0, !c.isFailure {
        answeredHosts.insert(host)
        continue
      }

      guard c.isFallbackDirect, !smartLower.contains(host), !abandonedLower.contains(host)
      else { continue }

      let explicitFailure = c.isFailure && c.bytesDown == 0
      let prolongedSilence = c.isActive && c.bytesDown == 0
        && now.timeIntervalSince(c.startedAt) >= silenceThreshold
      if explicitFailure || prolongedSilence {
        failuresByHost[host, default: []].append(c)
      }
    }

    var candidates: [Candidate] = []
    for (host, list) in failuresByHost.sorted(by: { $0.key < $1.key }) {
      guard !answeredHosts.contains(host) else { continue }
      let hardErrors = list.filter { $0.isFailure && $0.closeReason != .silenceTimeout }
      if !hardErrors.isEmpty {
        let reason = hardErrors.compactMap(\.upstreamError).first
          ?? hardErrors.first?.closeReason?.title ?? "直连失败"
        candidates.append(Candidate(host: host, reason: reason, failureCount: list.count))
      } else if list.count >= minimumSilentFailures {
        candidates.append(Candidate(host: host, reason: "直连连续 \(list.count) 次无响应", failureCount: list.count))
      }
    }
    return candidates
  }

  public static func outcome(
    for host: String, runtimeGroup: String, connections: [RelayConnection], since: Date
  ) -> Outcome? {
    let target = DomainNameGrouping.normalize(host)
    var sawFailure = false
    for c in connections where c.startedAt >= since {
      guard DomainNameGrouping.normalize(c.displayHost) == target else { continue }
      guard c.chains.contains(where: { $0 == runtimeGroup }) else { continue }
      if c.bytesDown > 0 && !c.isFailure { return .succeeded }
      if c.isFailure { sawFailure = true }
    }
    return sawFailure ? .failed : nil
  }
}
