import Foundation

public enum BrowserObservationError: Error, LocalizedError, Sendable {
  case invalidMessage, messageTooLarge, unavailable, bridgeDisconnected
  public var errorDescription: String? {
    switch self {
    case .invalidMessage: "浏览器桥接消息格式无效。"
    case .messageTooLarge: "浏览器桥接消息超出体积限制。"
    case .unavailable: "路口浏览观察服务当前不可用。"
    case .bridgeDisconnected: "与路口的本地连接已断开。"
    }
  }
}

public enum BrowserObservationContract {
  public static let protocolVersion = 3, maxBatchBytes = 512 * 1024
  public static let maxPagesPerBatch = 64, maxEventsPerBatch = 256, maxHostsPerBatch = 512
  public static let hostName = "com.lukou.browser"
  public static let extensionID = "gfjndclcpfaagfagoeanadbdlppkkgga"
  public static func validHost(_ raw: String) -> Bool { DomainNameGrouping.isValidHost(raw) }
  public static func sanitizeASCII(_ raw: String?, maxLength: Int) -> String? {
    guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, t.count <= maxLength,
      t.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7E }) else { return nil }
    return t
  }
}

public enum BrowserRequestPhase: String, Codable, Sendable { case pending, completed, failed, cancelled, blocked }

public struct BrowserPageSnapshot: Codable, Equatable, Sendable {
  public var pageId: UUID, tabId: Int, host: String, title: String?, startedAt: Int64, lastSeenAt: Int64, closed: Bool?
}

public struct BrowserRequestEvent: Codable, Equatable, Sendable {
  public var id: UUID, revision: Int, pageId: UUID?, tabId: Int, host: String
  public var port: Int?, scheme: String?, method: String?, path: String?, queryKeys: [String]?
  public var resourceType: String?, mimeType: String?, initiatorHost: String?
  public var phase: BrowserRequestPhase, startedAt: Int64, endedAt: Int64?
  public var statusCode: Int?, errorCode: String?, fromCache: Bool?, via: String?

  public init(
    id: UUID = UUID(), revision: Int = 1, pageId: UUID? = nil, tabId: Int = 0, host: String,
    port: Int? = nil, scheme: String? = nil, method: String? = nil, path: String? = nil,
    queryKeys: [String]? = nil, resourceType: String? = nil, mimeType: String? = nil,
    initiatorHost: String? = nil, phase: BrowserRequestPhase, startedAt: Int64,
    endedAt: Int64? = nil, statusCode: Int? = nil, errorCode: String? = nil,
    fromCache: Bool? = nil, via: String? = nil
  ) {
    self.id = id; self.revision = revision; self.pageId = pageId; self.tabId = tabId; self.host = host
    self.port = port; self.scheme = scheme; self.method = method; self.path = path; self.queryKeys = queryKeys
    self.resourceType = resourceType; self.mimeType = mimeType; self.initiatorHost = initiatorHost
    self.phase = phase; self.startedAt = startedAt; self.endedAt = endedAt
    self.statusCode = statusCode; self.errorCode = errorCode; self.fromCache = fromCache; self.via = via
  }
}

public struct BrowserObservationBatch: Codable, Equatable, Sendable {
  public var protocolVersion: Int, browserSessionId: UUID, sequence: Int, sentAt: Int64
  public var pages: [BrowserPageSnapshot], events: [BrowserRequestEvent], hosts: [String]?, droppedCount: Int?

  public init(
    protocolVersion: Int = BrowserObservationContract.protocolVersion,
    browserSessionId: UUID, sequence: Int, sentAt: Int64,
    pages: [BrowserPageSnapshot] = [], events: [BrowserRequestEvent] = [],
    hosts: [String]? = nil, droppedCount: Int? = nil
  ) {
    self.protocolVersion = protocolVersion; self.browserSessionId = browserSessionId
    self.sequence = sequence; self.sentAt = sentAt
    self.pages = pages; self.events = events; self.hosts = hosts; self.droppedCount = droppedCount
  }

  public func validated() throws -> BrowserObservationBatch {
    guard protocolVersion == BrowserObservationContract.protocolVersion,
      pages.count <= BrowserObservationContract.maxPagesPerBatch,
      events.count <= BrowserObservationContract.maxEventsPerBatch,
      (hosts?.count ?? 0) <= BrowserObservationContract.maxHostsPerBatch
    else { throw BrowserObservationError.invalidMessage }

    let cleanPages: [BrowserPageSnapshot] = pages.compactMap { page in
      var p = page
      p.host = DomainNameGrouping.normalize(p.host)
      guard BrowserObservationContract.validHost(p.host) else { return nil }
      if let t = p.title { p.title = String(String.UnicodeScalarView(t.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })).prefix(240).description }
      return p
    }
    let cleanEvents: [BrowserRequestEvent] = events.compactMap { event in
      var e = event
      e.host = DomainNameGrouping.normalize(e.host)
      guard BrowserObservationContract.validHost(e.host) else { return nil }
      if let ih = e.initiatorHost { let n = DomainNameGrouping.normalize(ih); e.initiatorHost = BrowserObservationContract.validHost(n) ? n : nil }
      e.path = BrowserObservationContract.sanitizeASCII(e.path, maxLength: 256)
      e.queryKeys = e.queryKeys.map { Array($0.prefix(24).compactMap { BrowserObservationContract.sanitizeASCII($0, maxLength: 64) }) }
      e.method = BrowserObservationContract.sanitizeASCII(e.method, maxLength: 16)?.uppercased()
      e.errorCode = BrowserObservationContract.sanitizeASCII(e.errorCode, maxLength: 96)
      if let c = e.statusCode, c <= 0 { e.statusCode = nil }
      return e
    }
    let cleanHosts = hosts?.compactMap { let n = DomainNameGrouping.normalize($0); return BrowserObservationContract.validHost(n) ? n : nil }
    return BrowserObservationBatch(protocolVersion: protocolVersion, browserSessionId: browserSessionId, sequence: sequence, sentAt: sentAt, pages: cleanPages, events: cleanEvents, hosts: cleanHosts, droppedCount: droppedCount)
  }
}

public struct BrowserRoutingTargetOption: Codable, Equatable, Hashable, Sendable {
  public var id: String, label: String, kind: String, isDefault: Bool?
  public init(id: String, label: String, kind: String, isDefault: Bool? = nil) { self.id = id; self.label = label; self.kind = kind; self.isDefault = isDefault }
}

public enum BrowserResourceRouteScope: String, Codable, Sendable { case host, suffix }

public struct BrowserResourceRouteCommand: Codable, Equatable, Sendable {
  public var browserSessionId: UUID, pageId: UUID, host: String, targetId: String, scope: BrowserResourceRouteScope
  public func validated() throws -> BrowserResourceRouteCommand {
    let norm = DomainNameGrouping.normalize(host)
    let tid = targetId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard BrowserObservationContract.validHost(norm),
      tid == "direct" || tid == "reject" || (tid.hasPrefix("group:") && RoutingPolicySet.isValidIdentifier(String(tid.dropFirst(6))))
    else { throw BrowserObservationError.invalidMessage }
    return BrowserResourceRouteCommand(browserSessionId: browserSessionId, pageId: pageId, host: norm, targetId: tid, scope: scope)
  }
}

public struct BrowserRouteDecision: Codable, Equatable, Sendable {
  public var host: String, suffix: String, kind: String, label: String
  public var rule: String?, targetId: String?, path: [String]?, isFallback: Bool?, isTemporary: Bool?
  public init(host: String, suffix: String, kind: String, label: String, rule: String? = nil, targetId: String? = nil, path: [String]? = nil, isFallback: Bool? = nil, isTemporary: Bool? = nil) {
    self.host = host; self.suffix = suffix; self.kind = kind; self.label = label
    self.rule = rule; self.targetId = targetId; self.path = path; self.isFallback = isFallback; self.isTemporary = isTemporary
  }
}

public struct BrowserBridgeRequest: Codable, Equatable, Sendable {
  public var type: String, protocolVersion: Int, requestId: String?
  public var batch: BrowserObservationBatch?, hosts: [String]?, routingMode: RoutingMode?, resourceRoute: BrowserResourceRouteCommand?

  public init(
    type: String, protocolVersion: Int = BrowserObservationContract.protocolVersion,
    requestId: String? = nil, batch: BrowserObservationBatch? = nil,
    hosts: [String]? = nil, routingMode: RoutingMode? = nil, resourceRoute: BrowserResourceRouteCommand? = nil
  ) {
    self.type = type; self.protocolVersion = protocolVersion; self.requestId = requestId
    self.batch = batch; self.hosts = hosts; self.routingMode = routingMode; self.resourceRoute = resourceRoute
  }
}

public struct BrowserObservationReply: Codable, Equatable, Sendable {
  public var protocolVersion: Int, requestId: String?, accepted: Bool, online: Bool
  public var routingMode: RoutingMode?, routeRevision: Int?, routes: [BrowserRouteDecision]?, routingTargets: [BrowserRoutingTargetOption]?, extensionBuildId: String?, error: String?
  public init(protocolVersion: Int = BrowserObservationContract.protocolVersion, requestId: String? = nil, accepted: Bool, online: Bool, routingMode: RoutingMode? = nil, routeRevision: Int? = nil, routes: [BrowserRouteDecision]? = nil, routingTargets: [BrowserRoutingTargetOption]? = nil, extensionBuildId: String? = nil, error: String? = nil) {
    self.protocolVersion = protocolVersion; self.requestId = requestId; self.accepted = accepted; self.online = online
    self.routingMode = routingMode; self.routeRevision = routeRevision; self.routes = routes; self.routingTargets = routingTargets; self.extensionBuildId = extensionBuildId; self.error = error
  }
}

public enum BrowserRoutePolicy {
  public static func resolver(mode: RoutingMode, rules: [String], groups: [ProxyGroupDefinition], nodes: [ProxyNode]) -> @Sendable (String) -> BrowserRouteDecision {
    let compiled = CompiledRuleSet(lines: rules)
    let defGroup = groups.first(where: \.isDefault) ?? groups.first
    let byLower = Dictionary(uniqueKeysWithValues: groups.map { ($0.name.lowercased(), $0) })
    let byID = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0) })
    let nodeNames = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0.name) })

    @Sendable func groupResult(_ host: String, _ suffix: String, _ group: ProxyGroupDefinition?, _ rule: String?, _ fb: Bool) -> BrowserRouteDecision {
      guard let g = group ?? defGroup else { return BrowserRouteDecision(host: host, suffix: suffix, kind: "unknown", label: "未确认", rule: rule, isFallback: fb) }
      var path = [g.name]
      if let aid = g.activeNodeID(in: nodes), let nn = nodeNames[aid] { path.append(nn) }
      return BrowserRouteDecision(host: host, suffix: suffix, kind: "proxy", label: g.name, rule: rule, targetId: "group:\(g.id)", path: path, isFallback: fb)
    }

    return { raw in
      let host = DomainNameGrouping.normalize(raw), suffix = DomainNameGrouping.groupingSuffix(for: host)
      switch mode {
      case .direct: return BrowserRouteDecision(host: host, suffix: suffix, kind: "direct", label: "DIRECT", rule: "MODE,DIRECT", targetId: "direct", path: ["DIRECT"], isFallback: false)
      case .global: return groupResult(host, suffix, defGroup, "MODE,GLOBAL", false)
      case .rule:
        guard let hit = compiled.match(host: host) else { return BrowserRouteDecision(host: host, suffix: suffix, kind: "unknown", label: "未确认", isFallback: true) }
        let u = hit.target.uppercased()
        if u == "DIRECT" { return BrowserRouteDecision(host: host, suffix: suffix, kind: "direct", label: "DIRECT", rule: hit.rule, targetId: "direct", path: ["DIRECT"], isFallback: hit.isFallback) }
        if u == "REJECT" || u == "REJECT-DROP" { return BrowserRouteDecision(host: host, suffix: suffix, kind: "reject", label: u, rule: hit.rule, targetId: "reject", path: [u], isFallback: hit.isFallback) }
        let g = u.hasPrefix("GROUP:") ? byID[String(hit.target.dropFirst(6))] : byLower[hit.target.lowercased()]
        return groupResult(host, suffix, g, hit.rule, hit.isFallback)
      }
    }
  }
}

public final class BrowserObservationStore {
  private struct SessionKey: Hashable { let session: UUID, id: UUID }
  private struct StoredEvent { var event: BrowserRequestEvent, receivedAt: Date }

  private var pages: [SessionKey: BrowserPageSnapshot] = [:]
  private var pageHosts: [SessionKey: Set<String>] = [:]
  private var sessionHosts: [UUID: Set<String>] = [:]
  private var events: [SessionKey: StoredEvent] = [:]
  private var clearedQueue: [SessionKey] = [], clearedSet: Set<SessionKey> = []

  public init() {}

  public func consume(_ batch: BrowserObservationBatch, now: Date = Date()) {
    let sid = batch.browserSessionId
    for p in batch.pages {
      let k = SessionKey(session: sid, id: p.pageId)
      pages[k] = p; pageHosts[k, default: []].insert(p.host); sessionHosts[sid, default: []].insert(p.host)
    }
    for e in batch.events {
      let ek = SessionKey(session: sid, id: e.id)
      if clearedSet.contains(ek) { continue }
      if let cur = events[ek], (cur.event.phase != .pending && e.phase == .pending) || e.revision < cur.event.revision { continue }
      events[ek] = StoredEvent(event: e, receivedAt: now)
      if let pid = e.pageId { pageHosts[SessionKey(session: sid, id: pid), default: []].insert(e.host) }
      sessionHosts[sid, default: []].insert(e.host)
    }
    for h in batch.hosts ?? [] { sessionHosts[sid, default: []].insert(h) }
    if events.count > 2_200 || pages.count > 350 { prune(now: now) }
  }

  public func containsResource(sessionId: UUID, pageId: UUID, host: String) -> Bool {
    let n = DomainNameGrouping.normalize(host), pk = SessionKey(session: sessionId, id: pageId)
    return pageHosts[pk]?.contains(n) == true || pages[pk]?.host == n || sessionHosts[sessionId]?.contains(n) == true
  }

  public func observedHosts(sessionId: UUID, pageId: UUID) -> [String] {
    Array(pageHosts[SessionKey(session: sessionId, id: pageId)] ?? []).sorted()
  }

  public func recentEvents(since cutoff: Date) -> [BrowserRequestEvent] {
    let cutoffMs = Int64(cutoff.timeIntervalSince1970 * 1_000)
    var out: [BrowserRequestEvent] = []
    for stored in events.values {
      let ev = stored.event
      let ref = ev.endedAt ?? ev.startedAt
      if ref >= cutoffMs || (ev.phase == .pending && stored.receivedAt >= cutoff) {
        out.append(ev)
      }
    }
    return out
  }

  public func knownPageHosts(sessionId: UUID) -> [UUID: String] {
    var out: [UUID: String] = [:]
    for (key, page) in pages where key.session == sessionId {
      out[key.id] = page.host
    }
    return out
  }

  public func clear() {
    for k in events.keys where clearedSet.insert(k).inserted { clearedQueue.append(k) }
    if clearedQueue.count > 8_000 {
      let n = clearedQueue.count - 8_000
      for old in clearedQueue.prefix(n) { clearedSet.remove(old) }
      clearedQueue.removeFirst(n)
    }
    events.removeAll(keepingCapacity: true)
    for k in pages.keys where pages[k]?.closed == true { pages.removeValue(forKey: k); pageHosts.removeValue(forKey: k) }
  }

  private func prune(now: Date) {
    for (k, v) in events where v.event.phase == .pending && now.timeIntervalSince(v.receivedAt) > 60 { events.removeValue(forKey: k) }
    if events.count > 2_000 {
      for (k, _) in events.filter({ $0.value.event.phase != .pending }).sorted(by: { $0.value.event.startedAt < $1.value.event.startedAt }).prefix(events.count - 2_000) {
        events.removeValue(forKey: k)
      }
    }
    if pages.count > 300 {
      for (k, _) in pages.filter({ $0.value.closed == true }).sorted(by: { $0.value.lastSeenAt < $1.value.lastSeenAt }).prefix(pages.count - 300) {
        pages.removeValue(forKey: k); pageHosts.removeValue(forKey: k)
      }
    }
  }
}
