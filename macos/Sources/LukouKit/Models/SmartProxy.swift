import Foundation

public struct SmartRule: Identifiable, Equatable, Sendable {
  public enum Origin: String, Equatable, Sendable { case automatic, manual }

  public let id: UUID
  public var host: String
  public var targetGroup: String
  public var reason: String
  public var matchSuffix: Bool
  public var createdAt: Date
  public var expiresAt: Date?
  public var origin: Origin
  public var successCount: Int
  public var failureCount: Int

  public init(
    id: UUID = UUID(), host: String, targetGroup: String, reason: String,
    matchSuffix: Bool = true,
    createdAt: Date = Date(), expiresAt: Date? = nil, origin: Origin = .automatic,
    successCount: Int = 0, failureCount: Int = 0
  ) {
    let norm = DomainNameGrouping.normalize(host)
    self.id = id; self.host = norm; self.targetGroup = targetGroup
    self.reason = reason; self.matchSuffix = matchSuffix && !IPAddress.isLiteral(norm)
    self.createdAt = createdAt; self.expiresAt = expiresAt
    self.origin = origin; self.successCount = successCount; self.failureCount = failureCount
  }

  public var ruleLine: String {
    if IPAddress.isLiteral(host) {
      let isV6 = host.contains(":")
      return RoutingRule.serialize(
        type: isV6 ? "IP-CIDR6" : "IP-CIDR", payload: "\(host)/\(isV6 ? 128 : 32)",
        target: targetGroup, options: ["no-resolve"])
    }
    return RoutingRule.serialize(
      type: matchSuffix ? "DOMAIN-SUFFIX" : "DOMAIN", payload: host, target: targetGroup)
  }

  public func matches(host candidate: String) -> Bool {
    let norm = DomainNameGrouping.normalize(candidate)
    guard !norm.isEmpty else { return false }
    return matchSuffix ? DomainNameGrouping.host(norm, matchesSuffix: host) : norm == host
  }

  public func isExpired(at now: Date) -> Bool {
    guard let expiresAt else { return false }
    return now >= expiresAt
  }
}

public enum SmartProxyDetector {
  public struct Candidate: Equatable, Sendable {
    public let host: String
    public let matchSuffix: Bool
    public let reason: String
    public let failureCount: Int

    public init(host: String, matchSuffix: Bool = true, reason: String, failureCount: Int) {
      self.host = host; self.matchSuffix = matchSuffix; self.reason = reason; self.failureCount = failureCount
    }
  }

  public struct OutcomeSummary: Equatable, Sendable {
    public let succeeded: Int
    public let failed: Int

    public init(succeeded: Int, failed: Int) {
      self.succeeded = succeeded; self.failed = failed
    }
  }

  public enum Outcome: Equatable, Sendable { case succeeded, failed }

  public static let window: TimeInterval = 30
  public static let silenceThreshold: TimeInterval = 2.2
  public static let singleSilenceThreshold: TimeInterval = 2.8
  public static let overseasSilenceThreshold: TimeInterval = 1.2
  public static let chinaSilenceThreshold: TimeInterval = 4.0
  public static let minimumSilentFailures = 2
  public static let browserStallThreshold: TimeInterval = 2.2
  public static let overseasBrowserMainFrameStallThreshold: TimeInterval = 1.4
  public static let overseasBrowserAssetStallThreshold: TimeInterval = 1.5

  /// Explicit browser transport error codes that indicate direct connectivity failure
  /// (excludes cache misses, CORS, client ad-blockers, aborts, and network switches).
  public static let browserTransportErrors: Set<String> = [
    "net::ERR_CONNECTION_TIMED_OUT",
    "net::ERR_TIMED_OUT",
    "net::ERR_CONNECTION_RESET",
    "net::ERR_CONNECTION_CLOSED",
    "net::ERR_CONNECTION_REFUSED",
    "net::ERR_CONNECTION_ABORTED",
    "net::ERR_EMPTY_RESPONSE",
    "net::ERR_SSL_PROTOCOL_ERROR",
    "net::ERR_SSL_VERSION_OR_CIPHER_MISMATCH",
    "net::ERR_HTTP2_PROTOCOL_ERROR",
    "net::ERR_QUIC_PROTOCOL_ERROR",
    "net::ERR_ADDRESS_UNREACHABLE",
    "net::ERR_NAME_NOT_RESOLVED",
    "net::ERR_SOCKS_CONNECTION_FAILED",
    "net::ERR_TUNNEL_CONNECTION_FAILED",
  ]

  /// Resource types that should never legitimately long-poll without headers.
  private static let stallEligibleBrowserTypes: Set<String> = [
    "main_frame", "sub_frame", "script", "stylesheet", "image", "font",
  ]

  /// Extracts an IPv4 literal from a Mihomo dial error such as `dial tcp 104.16.0.1:443: i/o timeout`.
  private static func inferGeoFromError(_ raw: String?) -> HostGeoProfile? {
    guard let raw, let range = raw.range(of: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#, options: .regularExpression) else {
      return nil
    }
    let profile = HostGeoClassifier.classifyIPv4Literal(String(raw[range]))
    return profile == .unresolved ? nil : profile
  }

  public static func detect(
    connections: [RelayConnection],
    existingSmartRules: [SmartRule],
    abandonedHosts: Set<String>,
    fallbackMatcher: ((String) -> Bool)? = nil,
    geoByHost: [String: HostGeoProfile] = [:],
    now: Date = Date()
  ) -> [Candidate] {
    let cutoff = now.addingTimeInterval(-window)
    let abandonedLower = Set(abandonedHosts.map(DomainNameGrouping.normalize))

    var answeredHosts: Set<String> = []
    var answeredSuffixes: Set<String> = []
    var failuresByHost: [String: [RelayConnection]] = [:]

    func isFallbackDirect(_ c: RelayConnection, host: String) -> Bool {
      if c.isFallbackDirect { return true }
      // While TCP dial is still in progress (before Mihomo logs `match Match`), consult compiled rules.
      if c.rule == nil && c.chains.isEmpty, let fallbackMatcher {
        return fallbackMatcher(host)
      }
      return false
    }

    func effectiveGeo(for host: String, list: [RelayConnection]) -> HostGeoProfile {
      if let cached = geoByHost[host], cached != .unresolved { return cached }
      for c in list {
        if let inferred = inferGeoFromError(c.upstreamError) { return inferred }
      }
      return .unresolved
    }

    for c in connections where c.lastActivityAt >= cutoff {
      let host = DomainNameGrouping.normalize(c.displayHost)
      guard !host.isEmpty, !IPAddress.isLiteral(host),
        !host.hasSuffix(".local"), host != "localhost"
      else { continue }

      let fallbackDirect = isFallbackDirect(c, host: host)
      guard fallbackDirect else { continue }

      if c.bytesDown > 0, !c.isFailure {
        answeredHosts.insert(host)
        answeredSuffixes.insert(DomainNameGrouping.groupingSuffix(for: host))
        continue
      }

      let geo = geoByHost[host] ?? inferGeoFromError(c.upstreamError) ?? .unresolved
      if geo.isLocal { continue }

      let explicitFailure = c.isFailure && c.bytesDown == 0
      let minSilence = geo.isOverseas ? overseasSilenceThreshold : (geo.isChina ? chinaSilenceThreshold : silenceThreshold)
      let prolongedSilence = c.isActive && c.bytesDown == 0
        && now.timeIntervalSince(c.startedAt) >= minSilence
      if explicitFailure || prolongedSilence {
        failuresByHost[host, default: []].append(c)
      }
    }

    // Group failing hosts by suffix when whole domain is failing; stay exact if a sibling subdomain answered directly.
    var byTarget: [String: (matchSuffix: Bool, list: [RelayConnection], geo: HostGeoProfile)] = [:]
    for (host, list) in failuresByHost {
      guard !answeredHosts.contains(host) else { continue }
      let geo = effectiveGeo(for: host, list: list)
      guard !geo.isLocal else { continue }
      let suffix = DomainNameGrouping.groupingSuffix(for: host)
      let useSuffix = !answeredSuffixes.contains(suffix)
      let targetKey = useSuffix ? suffix : host
      guard !existingSmartRules.contains(where: { $0.matches(host: host) }),
        !abandonedLower.contains(host), !abandonedLower.contains(targetKey)
      else { continue }
      if var cur = byTarget[targetKey] {
        cur.list.append(contentsOf: list)
        // Prefer conservative .china if any host under the suffix resolved to China; otherwise upgrade .unresolved -> .overseas
        if geo.isChina { cur.geo = geo }
        else if cur.geo == .unresolved && geo.isOverseas { cur.geo = geo }
        byTarget[targetKey] = cur
      } else {
        byTarget[targetKey] = (useSuffix, list, geo)
      }
    }

    var candidates: [Candidate] = []
    for (targetHost, entry) in byTarget.sorted(by: { $0.key < $1.key }) {
      let list = entry.list
      let geo = entry.geo
      let hardErrors = list.filter { $0.isFailure && $0.closeReason != .silenceTimeout }

      if geo.isChina {
        // Domestic mainland China IP: conservative bar to prevent false positives on brief server hiccups.
        if hardErrors.count >= 2 {
          let title = hardErrors.compactMap(\.upstreamError).first.map(UpstreamErrorFormatter.shortTitle)
            ?? hardErrors.first?.closeReason?.title ?? "直连失败"
          candidates.append(Candidate(host: targetHost, matchSuffix: entry.matchSuffix, reason: "\(title) ×\(hardErrors.count)", failureCount: list.count))
        } else {
          let longSilent = list.filter { $0.isActive && $0.bytesDown == 0 && now.timeIntervalSince($0.startedAt) >= chinaSilenceThreshold }
          if longSilent.count >= 2 {
            candidates.append(Candidate(host: targetHost, matchSuffix: entry.matchSuffix, reason: "直连连续 \(longSilent.count) 次无响应", failureCount: longSilent.count))
          }
        }
        continue
      }

      if !hardErrors.isEmpty {
        let title = hardErrors.compactMap(\.upstreamError).first.map(UpstreamErrorFormatter.shortTitle)
          ?? hardErrors.first?.closeReason?.title ?? "直连失败"
        let reason = geo.isOverseas ? "海外 IP · \(title)" : title
        candidates.append(Candidate(host: targetHost, matchSuffix: entry.matchSuffix, reason: reason, failureCount: list.count))
      } else if geo.isOverseas {
        // Overseas IP with active 0-byte TCP silence >= 1.2s: fast failover.
        let reason = list.count >= 2 ? "海外 IP · 连续 \(list.count) 次无响应" : "海外 IP · 直连无响应"
        candidates.append(Candidate(host: targetHost, matchSuffix: entry.matchSuffix, reason: reason, failureCount: list.count))
      } else if list.count >= minimumSilentFailures {
        candidates.append(Candidate(host: targetHost, matchSuffix: entry.matchSuffix, reason: "直连连续 \(list.count) 次无响应", failureCount: list.count))
      } else if let oldest = list.map({ now.timeIntervalSince($0.startedAt) }).max(), oldest >= singleSilenceThreshold {
        candidates.append(Candidate(host: targetHost, matchSuffix: entry.matchSuffix, reason: "直连无响应超时", failureCount: list.count))
      }
    }
    return candidates
  }

  /// Detects fallback-direct hosts failing at the browser HTTP/TLS/HTTP2 layer (e.g. Cloudflare
  /// connections where TCP+TLS ServerHello succeeded so `bytesDown > 0`, but HTTP/2 streams hang
  /// or error out with `ERR_CONNECTION_TIMED_OUT` / `ERR_HTTP2_PROTOCOL_ERROR` / `ERR_CONNECTION_RESET`).
  ///
  /// Strictly requires a real TCP connection observed in `connections` (preventing ad-blocked or
  /// bypassed hosts with 0 Lukou TCP sockets from ever false-positiving), zero `blocked` events,
  /// and skips domestic China / LAN IPs.
  public static func detectBrowserFailures(
    events: [BrowserRequestEvent],
    connections: [RelayConnection],
    existingSmartRules: [SmartRule],
    abandonedHosts: Set<String>,
    fallbackMatcher: (String) -> Bool,
    geoByHost: [String: HostGeoProfile] = [:],
    now: Date = Date()
  ) -> [Candidate] {
    let nowMs = Int64(now.timeIntervalSince1970 * 1_000)
    let cutoff = now.addingTimeInterval(-window)
    let cutoffMs = nowMs - Int64(window * 1_000)
    let abandonedLower = Set(abandonedHosts.map(DomainNameGrouping.normalize))

    // Only consider hosts that actually opened a TCP connection through Lukou within the window.
    var relayObservedHosts = Set<String>()
    for c in connections where c.lastActivityAt >= cutoff {
      let h = DomainNameGrouping.normalize(c.displayHost)
      if !h.isEmpty { relayObservedHosts.insert(h) }
    }
    guard !relayObservedHosts.isEmpty else { return [] }

    struct HostStats {
      var completed = 0
      var blocked = 0
      var transportErrors: [String] = []
      var stalledMainFrame = 0
      var stalledAssets = 0
    }

    var statsByHost: [String: HostStats] = [:]
    for ev in events {
      let ref = ev.endedAt ?? ev.startedAt
      guard ref >= cutoffMs || ev.phase == .pending else { continue }
      let host = DomainNameGrouping.normalize(ev.host)
      guard !host.isEmpty, !IPAddress.isLiteral(host),
        !host.hasSuffix(".local"), host != "localhost",
        fallbackMatcher(host)
      else { continue }

      var st = statsByHost[host] ?? HostStats()
      if ev.phase == .blocked {
        st.blocked += 1
      } else if ev.phase == .completed, ev.fromCache != true, (ev.statusCode ?? 0) > 0 {
        st.completed += 1
      } else if ev.phase == .failed, let code = ev.errorCode, browserTransportErrors.contains(code) {
        st.transportErrors.append(code)
      } else if ev.phase == .pending, ev.statusCode == nil {
        let geo = geoByHost[host] ?? .unresolved
        let rtype = (ev.resourceType ?? "").lowercased()
        let waitedMs = nowMs - ev.startedAt
        if rtype == "main_frame" {
          let thresholdMs = Int64((geo.isOverseas ? overseasBrowserMainFrameStallThreshold : browserStallThreshold) * 1_000)
          if waitedMs >= thresholdMs { st.stalledMainFrame += 1 }
        } else if stallEligibleBrowserTypes.contains(rtype) {
          let thresholdMs = Int64((geo.isOverseas ? overseasBrowserAssetStallThreshold : browserStallThreshold) * 1_000)
          if waitedMs >= thresholdMs { st.stalledAssets += 1 }
        }
      }
      statsByHost[host] = st
    }

    var healthySuffixes: Set<String> = []
    for (host, st) in statsByHost where st.completed > 0 && st.transportErrors.isEmpty && st.stalledMainFrame == 0 && st.stalledAssets == 0 {
      healthySuffixes.insert(DomainNameGrouping.groupingSuffix(for: host))
    }

    var byTarget: [String: (matchSuffix: Bool, reason: String, count: Int)] = [:]
    for (host, st) in statsByHost.sorted(by: { $0.key < $1.key }) {
      // Never trigger on hosts with no real Lukou TCP connection, ad-blocked hosts, China mainland IPs, or LAN hosts.
      guard relayObservedHosts.contains(host), st.blocked == 0 else { continue }
      let geo = geoByHost[host] ?? .unresolved
      guard !geo.isChina, !geo.isLocal else { continue }

      var triggerReason: String?
      var failureCount = 0

      if (!st.transportErrors.isEmpty && st.completed == 0) || st.transportErrors.count >= 2 {
        let firstTitle = UpstreamErrorFormatter.shortTitle(st.transportErrors[0])
        let base = st.transportErrors.count > 1 ? "\(firstTitle) ×\(st.transportErrors.count)" : firstTitle
        triggerReason = geo.isOverseas ? "海外 IP · \(base)" : base
        failureCount = st.transportErrors.count
      } else if st.stalledMainFrame >= 1 && st.completed == 0 {
        triggerReason = geo.isOverseas ? "海外 IP · 页面无响应" : "页面直连无响应"
        failureCount = st.stalledMainFrame
      } else if (st.stalledAssets >= 2 && st.completed == 0) || st.stalledAssets >= 4 {
        triggerReason = geo.isOverseas ? "海外 IP · \(st.stalledAssets) 个资源无响应" : "直连 \(st.stalledAssets) 个资源无响应"
        failureCount = st.stalledAssets
      }

      guard let reason = triggerReason else { continue }
      let suffix = DomainNameGrouping.groupingSuffix(for: host)
      let useSuffix = !healthySuffixes.contains(suffix)
      let targetKey = useSuffix ? suffix : host
      guard !existingSmartRules.contains(where: { $0.matches(host: host) }),
        !abandonedLower.contains(host), !abandonedLower.contains(targetKey)
      else { continue }

      if let cur = byTarget[targetKey] {
        byTarget[targetKey] = (cur.matchSuffix, cur.reason, cur.count + failureCount)
      } else {
        byTarget[targetKey] = (useSuffix, reason, failureCount)
      }
    }

    return byTarget
      .sorted(by: { $0.key < $1.key })
      .map { Candidate(host: $0.key, matchSuffix: $0.value.matchSuffix, reason: $0.value.reason, failureCount: $0.value.count) }
  }

  public static func detect(
    connections: [RelayConnection],
    existingSmartHosts: Set<String>,
    abandonedHosts: Set<String>,
    now: Date = Date()
  ) -> [Candidate] {
    let existingRules = existingSmartHosts.map { SmartRule(host: $0, targetGroup: "", reason: "", matchSuffix: false) }
    return detect(connections: connections, existingSmartRules: existingRules, abandonedHosts: abandonedHosts, now: now)
  }

  /// Counts distinct succeeded and failed connections routed through `runtimeGroup` since `rule.createdAt`.
  public static func outcomeSummary(
    for rule: SmartRule, runtimeGroup: String, connections: [RelayConnection]
  ) -> OutcomeSummary {
    var succeeded = 0
    var failed = 0
    for c in connections where c.startedAt >= rule.createdAt {
      guard rule.matches(host: c.displayHost) else { continue }
      guard c.chains.contains(where: { $0 == runtimeGroup }) else { continue }
      if c.bytesDown > 0 && !c.isFailure {
        succeeded += 1
      } else if c.isFailure && c.bytesDown == 0 {
        failed += 1
      }
    }
    return OutcomeSummary(succeeded: succeeded, failed: failed)
  }

  public static func outcome(
    for host: String, runtimeGroup: String, connections: [RelayConnection], since: Date
  ) -> Outcome? {
    let rule = SmartRule(host: host, targetGroup: "", reason: "", matchSuffix: false, createdAt: since)
    let summary = outcomeSummary(for: rule, runtimeGroup: runtimeGroup, connections: connections)
    if summary.succeeded > 0 { return .succeeded }
    return summary.failed > 0 ? .failed : nil
  }
}
