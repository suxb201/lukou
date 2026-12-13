import Foundation

/// Tracks loopback ephemeral source-port lifetimes so Mihomo log lines and `/connections`
/// snapshots map back to the exact `RelayConnection` UUID (with 1.5s clock-skew tolerance).
public final class ClientConnectionOrigins: @unchecked Sendable {
  private struct Lifetime {
    let id: UUID
    let startedAt: Date
    var endedAt: Date?
  }

  private let lock = NSLock()
  private var byPort: [UInt16: [Lifetime]] = [:]
  private let retentionSeconds: TimeInterval = 45
  private let clockSkewTolerance: TimeInterval = 1.5

  public init() {}

  public func register(id: UUID, sourcePort: UInt16, at date: Date = Date()) {
    lock.lock(); defer { lock.unlock() }
    byPort[sourcePort, default: []].append(Lifetime(id: id, startedAt: date, endedAt: nil))
    if byPort.count > 512 { pruneLocked(now: date) }
  }

  public func close(id: UUID, sourcePort: UInt16, at date: Date = Date()) {
    lock.lock(); defer { lock.unlock() }
    guard var list = byPort[sourcePort] else { return }
    for i in list.indices where list[i].id == id { list[i].endedAt = date }
    byPort[sourcePort] = list
  }

  public func lookup(sourcePort: UInt16, at timestamp: Date) -> UUID? {
    lock.lock(); defer { lock.unlock() }
    guard let list = byPort[sourcePort] else { return nil }
    // Search newest first with clock-skew tolerance
    for item in list.reversed() {
      let minStart = item.startedAt.addingTimeInterval(-clockSkewTolerance)
      let maxEnd = (item.endedAt ?? Date.distantFuture).addingTimeInterval(clockSkewTolerance)
      if timestamp >= minStart && timestamp <= maxEnd { return item.id }
    }
    return nil
  }

  public func clear() {
    lock.lock(); byPort.removeAll(); lock.unlock()
  }

  private func pruneLocked(now: Date) {
    let cutoff = now.addingTimeInterval(-retentionSeconds)
    for (port, list) in byPort {
      let kept = list.filter { ($0.endedAt ?? now) >= cutoff }
      if kept.isEmpty { byPort.removeValue(forKey: port) } else { byPort[port] = kept }
    }
  }

  /// Fast, zero-regex extraction of `127.0.0.1:<port>` or `[::1]:<port>` from Mihomo log lines.
  public static func extractLoopbackPort(from line: String) -> UInt16? {
    for prefix in ["127.0.0.1:", "[::1]:"] {
      if let range = line.range(of: prefix) {
        let digits = line[range.upperBound...].prefix { $0 >= "0" && $0 <= "9" }
        if let p = UInt16(digits), p > 0 { return p }
      }
    }
    return nil
  }
}

/// Thread-safe relay connection table: keeps ALL active sockets + last `closedLimit` (300) closed sockets.
/// Eliminates per-chunk struct double-copying and strictly bounds `annotations` to live/retained IDs.
public final class RelayConnectionTable: @unchecked Sendable {
  public struct Annotation: Equatable, Sendable {
    public var process: ProcessIdentity?
    public var rule: String?
    public var chains: [String]?
    public var upstreamError: String?
  }

  private final class Entry {
    var connection: RelayConnection
    var parser = RelayProtocolObserver()
    var clientTLS = TLSHandshakeReader(expectingClientHello: true)
    var serverTLS = TLSHandshakeReader(expectingClientHello: false)
    var sampler = TurnaroundLatencySampler()
    init(_ connection: RelayConnection) { self.connection = connection }
  }

  private let lock = NSLock()
  private var active: [UUID: Entry] = [:]
  private var closed: [RelayConnection] = []
  private var closedByID: [UUID: Int] = [:]
  private var annotations: [UUID: Annotation] = [:]
  private var pendingDebugCloseIDs: [UUID] = []
  public let closedLimit: Int
  private let onClosed: (@Sendable (RelayConnection) -> Void)?

  public init(closedLimit: Int = 300, onClosed: (@Sendable (RelayConnection) -> Void)? = nil) {
    self.closedLimit = closedLimit
    self.onClosed = onClosed
  }

  public func open(id: UUID, clientPort: UInt16, at now: Date = Date()) {
    lock.lock(); defer { lock.unlock() }
    var conn = RelayConnection(id: id, clientPort: clientPort, startedAt: now)
    if let ann = annotations[id] { apply(ann, to: &conn) }
    active[id] = Entry(conn)
  }

  public func noteUpstreamConnected(id: UUID, sourcePort: UInt16?, at now: Date = Date()) {
    lock.lock(); defer { lock.unlock() }
    guard let e = active[id] else { return }
    e.connection.connectedAt = now
    e.connection.upstreamSourcePort = sourcePort
    e.connection.lastActivityAt = now
  }

  public func noteClientBytes(id: UUID, data: Data, at now: Date = Date()) {
    lock.lock(); defer { lock.unlock() }
    guard let e = active[id] else { return }
    e.connection.bytesUp += Int64(data.count)
    if e.connection.firstClientByteAt == nil { e.connection.firstClientByteAt = now }
    e.connection.lastActivityAt = now

    if !e.parser.isOpaqueTunnel {
      if let ep = e.parser.observeClient(data) {
        if e.connection.inbound == .unknown { e.connection.inbound = ep.inbound }
        if !ep.host.isEmpty { e.connection.host = ep.host }
        if ep.port > 0 { e.connection.port = ep.port }
        if ep.isWebSocketUpgrade { e.connection.isWebSocket = true }
      }
      // Only start turnaround sampling when sending real target bytes (not local SOCKS5/CONNECT handshake)
      if !e.parser.isHandshakingProxy {
        e.sampler.noteClientWrite(at: now)
      }
    } else {
      e.sampler.noteClientWrite(at: now)
      if e.connection.tls?.clientHelloAt == nil, let hello = e.clientTLS.feed(data),
        let parsed = TLSHelloParser.parseClientHello(hello)
      {
        var tls = e.connection.tls ?? TLSHandshakeInfo()
        tls.sni = parsed.sni; tls.clientALPN = parsed.alpn; tls.offeredTLS13 = parsed.tls13
        tls.clientHelloAt = now
        e.connection.tls = tls
        if e.connection.host.isEmpty, let sni = parsed.sni { e.connection.host = sni }
      }
    }
  }

  public func noteUpstreamBytes(id: UUID, data: Data, at now: Date = Date()) {
    lock.lock(); defer { lock.unlock() }
    guard let e = active[id] else { return }
    e.connection.lastActivityAt = now

    let res = e.parser.observeUpstream(data)
    if let rejected = res.rejectedReason {
      e.connection.closeReason = .proxyRejected(rejected)
    }

    // Only count real target-server bytes (exclude local Mihomo SOCKS5/CONNECT handshake replies!)
    guard let payload = res.targetPayload, !payload.isEmpty else { return }
    e.connection.bytesDown += Int64(payload.count)
    if e.connection.firstUpstreamByteAt == nil { e.connection.firstUpstreamByteAt = now }
    e.sampler.noteServerWrite(at: now)
    e.connection.turnaround = e.sampler.summary

    if e.parser.isOpaqueTunnel, e.connection.tls?.serverHelloAt == nil,
      let hello = e.serverTLS.feed(payload),
      let parsed = TLSHelloParser.parseServerHello(hello)
    {
      var tls = e.connection.tls ?? TLSHandshakeInfo()
      tls.serverVersion = parsed.version; tls.negotiatedALPN = parsed.alpn
      tls.serverHelloAt = now
      e.connection.tls = tls
    }
  }

  public func noteHalfClose(id: UUID, fromClient: Bool, at now: Date = Date()) {
    lock.lock(); defer { lock.unlock() }
    guard let e = active[id] else { return }
    if fromClient { e.connection.clientClosedAt = now } else { e.connection.serverClosedAt = now }
    e.connection.lastActivityAt = now
  }

  public func close(id: UUID, reason: RelayCloseReason, at now: Date = Date()) {
    let closedConn: RelayConnection? = lock.withLock {
      guard let e = active.removeValue(forKey: id) else { return nil }
      var conn = e.connection
      conn.closedAt = now
      conn.lastActivityAt = now
      if conn.closeReason == nil || (conn.closeReason?.isFailure == false && reason.isFailure) {
        conn.closeReason = reason
      }
      if let ann = annotations[id] { apply(ann, to: &conn) }

      closed.append(conn)
      pendingDebugCloseIDs.append(id)
      if closed.count > closedLimit {
        let overflow = closed.count - closedLimit
        for evicted in closed.prefix(overflow) { annotations.removeValue(forKey: evicted.id) }
        closed.removeFirst(overflow)
        rebuildClosedIndexLocked()
      } else {
        closedByID[id] = closed.count - 1
      }
      return conn
    }
    if let closedConn {
      onClosed?(closedConn)
    }
  }

  public func annotate(
    id: UUID, process: ProcessIdentity? = nil, rule: String? = nil,
    chains: [String]? = nil, upstreamError: String? = nil
  ) {
    lock.lock(); defer { lock.unlock() }
    // Strictly ignore annotations for evicted IDs (fixes unbounded annotations leak!)
    let isLive = active[id] != nil
    let closedIdx = closedByID[id]
    guard isLive || closedIdx != nil else { return }

    var ann = annotations[id] ?? Annotation()
    if let process { ann.process = process }
    if let rule, !rule.isEmpty { ann.rule = rule }
    if let chains, !chains.isEmpty { ann.chains = chains }
    if let upstreamError, !upstreamError.isEmpty { ann.upstreamError = upstreamError }
    annotations[id] = ann

    if let e = active[id] { apply(ann, to: &e.connection) }
    if let idx = closedIdx, idx < closed.count { apply(ann, to: &closed[idx]) }
  }

  public func snapshot() -> [RelayConnection] {
    lock.lock(); defer { lock.unlock() }
    var out: [RelayConnection] = []
    out.reserveCapacity(active.count + closed.count)
    for e in active.values { out.append(e.connection) }
    out.append(contentsOf: closed)
    return out
  }

  /// Drains closed connections ready for debug logging (after Mihomo log attribution has landed).
  public func drainPendingClosed(olderThan cutoff: Date? = nil) -> [RelayConnection] {
    lock.lock(); defer { lock.unlock() }
    guard !pendingDebugCloseIDs.isEmpty else { return [] }
    var drained: [RelayConnection] = []
    var remaining: [UUID] = []
    for id in pendingDebugCloseIDs {
      guard let idx = closedByID[id], idx < closed.count else { continue }
      let conn = closed[idx]
      let ready = cutoff.map { (conn.closedAt ?? .distantPast) <= $0 } ?? true
      if ready || conn.rule != nil || conn.upstreamError != nil {
        drained.append(conn)
      } else {
        remaining.append(id)
      }
    }
    pendingDebugCloseIDs = remaining
    return drained
  }

  public func clearHistory(idleThreshold: TimeInterval = 30, now: Date = Date()) {
    lock.lock(); defer { lock.unlock() }
    for c in closed { annotations.removeValue(forKey: c.id) }
    closed.removeAll(keepingCapacity: true)
    closedByID.removeAll(keepingCapacity: true)
    pendingDebugCloseIDs.removeAll(keepingCapacity: true)
    _ = idleThreshold; _ = now
  }

  private func apply(_ ann: Annotation, to conn: inout RelayConnection) {
    if let p = ann.process { conn.process = p }
    if let r = ann.rule { conn.rule = r }
    if let ch = ann.chains { conn.chains = ch }
    if let err = ann.upstreamError { conn.upstreamError = err }
  }

  private func rebuildClosedIndexLocked() {
    closedByID.removeAll(keepingCapacity: true)
    for (i, c) in closed.enumerated() { closedByID[c.id] = i }
  }
}
