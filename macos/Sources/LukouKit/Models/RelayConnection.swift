import Foundation

// MARK: - DurationFormat

public enum DurationFormat {
  public static func precise(_ seconds: TimeInterval) -> String {
    guard seconds.isFinite else { return "—" }
    let clamped = max(0, seconds)
    if clamped < 1 {
      let ms = Int((clamped * 1_000).rounded())
      return "\(ms)ms"
    }
    return String(format: "%.3fs", clamped)
  }

  public static func compact(_ seconds: TimeInterval) -> String {
    guard seconds.isFinite else { return "—" }
    let clamped = max(0, seconds)
    if clamped < 1 { return "\(Int((clamped * 1_000).rounded()))ms" }
    if clamped < 60 { return String(format: "%.1fs", clamped) }
    let total = Int(clamped.rounded())
    if total < 3_600 { return "\(total / 60)m\(total % 60)s" }
    return "\(total / 3_600)h\((total % 3_600) / 60)m"
  }
}

// MARK: - Relay Connection Types

public enum InboundProtocol: String, Equatable, Sendable {
  case httpConnect = "HTTP CONNECT"
  case httpForward = "HTTP"
  case socks5 = "SOCKS5"
  case unknown = "TCP"
}

public enum RelayCloseReason: Equatable, Sendable {
  case clientClosed, upstreamClosed, resetByClient, resetByUpstream
  case connectFailed(String), silenceTimeout, proxyRejected(String)
  case relayStopped, cancelled, unknown(String)

  public var meta: (title: String, isFailure: Bool, explanation: String) {
    switch self {
    case .clientClosed: ("客户端关闭", false, "客户端正常结束连接")
    case .upstreamClosed: ("远端关闭", false, "上游或目标服务器正常关闭连接")
    case .resetByClient: ("客户端重置", false, "客户端发送 TCP RST")
    case .resetByUpstream: ("上游重置", true, "上游代理或目标服务器发送 TCP RST")
    case .connectFailed(let detail): ("连接失败", true, detail.isEmpty ? "无法建立上游连接" : detail)
    case .silenceTimeout: ("无响应超时", true, "连接在规定时间内未收到响应数据")
    case .proxyRejected(let detail): ("代理拒绝", true, detail.isEmpty ? "本地代理拒绝了该连接" : detail)
    case .relayStopped: ("服务停止", false, "本地中继停止或重载")
    case .cancelled: ("已取消", false, "连接被取消")
    case .unknown(let detail): ("异常关闭", true, detail.isEmpty ? "连接意外终止" : detail)
    }
  }

  public var title: String { meta.title }
  public var isFailure: Bool { meta.isFailure }
  public var explanation: String { meta.explanation }
}

public struct TLSHandshakeInfo: Equatable, Sendable {
  public var sni: String?
  public var clientALPN: [String]
  public var offeredTLS13: Bool
  public var serverVersion: String?
  public var negotiatedALPN: String?
  public var clientHelloAt: Date?
  public var serverHelloAt: Date?

  public init(
    sni: String? = nil, clientALPN: [String] = [], offeredTLS13: Bool = false,
    serverVersion: String? = nil, negotiatedALPN: String? = nil,
    clientHelloAt: Date? = nil, serverHelloAt: Date? = nil
  ) {
    self.sni = sni; self.clientALPN = clientALPN; self.offeredTLS13 = offeredTLS13
    self.serverVersion = serverVersion; self.negotiatedALPN = negotiatedALPN
    self.clientHelloAt = clientHelloAt; self.serverHelloAt = serverHelloAt
  }

  public var handshakeDuration: TimeInterval? {
    guard let start = clientHelloAt, let end = serverHelloAt, end >= start else { return nil }
    return end.timeIntervalSince(start)
  }
}

public struct TurnaroundLatency: Equatable, Sendable {
  public var sampleCount: Int
  public var latest: TimeInterval
  public var minimum: TimeInterval
  public var maximum: TimeInterval

  public init(sampleCount: Int = 0, latest: TimeInterval = 0, minimum: TimeInterval = 0, maximum: TimeInterval = 0) {
    self.sampleCount = sampleCount; self.latest = latest; self.minimum = minimum; self.maximum = maximum
  }
}

public struct TurnaroundLatencySampler: Sendable {
  private var lastClientSendAt: Date?
  public private(set) var summary: TurnaroundLatency?

  public init() {}

  public mutating func noteClientWrite(at date: Date) {
    if lastClientSendAt == nil { lastClientSendAt = date }
  }

  public mutating func noteServerWrite(at date: Date) {
    guard let sent = lastClientSendAt else { return }
    lastClientSendAt = nil
    let dt = max(0, date.timeIntervalSince(sent))
    if var current = summary {
      current.sampleCount += 1
      current.latest = dt
      current.minimum = min(current.minimum, dt)
      current.maximum = max(current.maximum, dt)
      summary = current
    } else {
      summary = TurnaroundLatency(sampleCount: 1, latest: dt, minimum: dt, maximum: dt)
    }
  }
}

public struct ProcessIdentity: Equatable, Hashable, Sendable {
  public var pid: Int32
  public var name: String
  public var executablePath: String?
  public var bundlePath: String?

  public init(pid: Int32, name: String, executablePath: String? = nil, bundlePath: String? = nil) {
    self.pid = pid; self.name = name; self.executablePath = executablePath; self.bundlePath = bundlePath
  }
}

public enum RelayConnectionState: Equatable, Sendable {
  case connecting, handshaking, established, closing, closed(RelayCloseReason)
}

public struct RelayConnection: Identifiable, Equatable, Sendable {
  public let id: UUID
  public var inbound: InboundProtocol
  public var clientPort: UInt16
  public var upstreamSourcePort: UInt16?
  public var host: String
  public var port: Int
  public var startedAt: Date
  public var connectedAt: Date?
  public var firstUpstreamByteAt: Date?
  public var firstClientByteAt: Date?
  public var lastActivityAt: Date
  public var closedAt: Date?
  public var clientClosedAt: Date?
  public var serverClosedAt: Date?
  public var closeReason: RelayCloseReason?
  public var bytesUp: Int64
  public var bytesDown: Int64
  public var tls: TLSHandshakeInfo?
  public var turnaround: TurnaroundLatency?
  public var process: ProcessIdentity?
  public var rule: String?
  public var chains: [String]
  public var upstreamError: String?
  public var isWebSocket: Bool

  public init(
    id: UUID = UUID(), inbound: InboundProtocol = .unknown, clientPort: UInt16 = 0,
    upstreamSourcePort: UInt16? = nil, host: String = "", port: Int = 0,
    startedAt: Date = Date(), connectedAt: Date? = nil, firstUpstreamByteAt: Date? = nil,
    firstClientByteAt: Date? = nil, lastActivityAt: Date? = nil, closedAt: Date? = nil,
    clientClosedAt: Date? = nil, serverClosedAt: Date? = nil, closeReason: RelayCloseReason? = nil,
    bytesUp: Int64 = 0, bytesDown: Int64 = 0, tls: TLSHandshakeInfo? = nil,
    turnaround: TurnaroundLatency? = nil, process: ProcessIdentity? = nil,
    rule: String? = nil, chains: [String] = [], upstreamError: String? = nil, isWebSocket: Bool = false
  ) {
    self.id = id; self.inbound = inbound; self.clientPort = clientPort
    self.upstreamSourcePort = upstreamSourcePort; self.host = host; self.port = port
    self.startedAt = startedAt; self.connectedAt = connectedAt
    self.firstUpstreamByteAt = firstUpstreamByteAt; self.firstClientByteAt = firstClientByteAt
    self.lastActivityAt = lastActivityAt ?? startedAt; self.closedAt = closedAt
    self.clientClosedAt = clientClosedAt; self.serverClosedAt = serverClosedAt
    self.closeReason = closeReason; self.bytesUp = bytesUp; self.bytesDown = bytesDown
    self.tls = tls; self.turnaround = turnaround; self.process = process
    self.rule = rule; self.chains = chains; self.upstreamError = upstreamError
    self.isWebSocket = isWebSocket
  }

  public var isActive: Bool { closedAt == nil }

  public var displayHost: String {
    let raw = host.isEmpty ? (tls?.sni ?? "") : host
    return IPAddress.stripBrackets(raw)
  }

  public var destination: String {
    let h = displayHost
    guard !h.isEmpty else { return port > 0 ? ":\(port)" : "未知目标" }
    let formatted = h.contains(":") ? "[\(h)]" : h
    return port > 0 ? "\(formatted):\(port)" : formatted
  }

  public var applicationProtocol: ObservedApplicationProtocol {
    ObservedApplicationProtocol.infer(network: "tcp", destinationPort: port, websocket: isWebSocket)
  }

  public var hasUnansweredUpstreamError: Bool {
    guard let upstreamError, !upstreamError.isEmpty else { return false }
    return bytesDown == 0
  }

  public var isFailure: Bool {
    if hasUnansweredUpstreamError { return true }
    if let closeReason, closeReason.isFailure { return true }
    if closedAt != nil, bytesDown == 0, closeReason == .upstreamClosed { return true }
    return false
  }

  public var state: RelayConnectionState {
    if let closedAt, closedAt >= startedAt {
      return .closed(closeReason ?? .unknown(""))
    }
    if clientClosedAt != nil || serverClosedAt != nil { return .closing }
    if firstUpstreamByteAt != nil || tls?.serverHelloAt != nil { return .established }
    if connectedAt != nil { return .handshaking }
    return .connecting
  }

  public var firstByteDuration: TimeInterval? {
    guard let first = firstUpstreamByteAt, first >= startedAt else { return nil }
    return first.timeIntervalSince(startedAt)
  }

  public var duration: TimeInterval {
    max(0, (closedAt ?? Date()).timeIntervalSince(startedAt))
  }

  public var isDirectRoute: Bool {
    chains.contains { $0.caseInsensitiveCompare("DIRECT") == .orderedSame }
  }

  public var isRejectRoute: Bool {
    chains.contains {
      $0.caseInsensitiveCompare("REJECT") == .orderedSame
        || $0.caseInsensitiveCompare("REJECT-DROP") == .orderedSame
    }
  }

  public var isFallbackDirect: Bool {
    guard isDirectRoute, let rule else { return false }
    let lower = rule.trimmingCharacters(in: .whitespaces).lowercased()
    return lower == "match" || lower == "final" || lower.hasPrefix("match,") || lower.hasPrefix("final,")
  }

  public var suggestsProxy: Bool {
    isFailure && isFallbackDirect
  }
}

public enum RelayActivityOrder {
  public static let failurePinWindow: TimeInterval = 120

  public static func isRecentlyFailed(_ c: RelayConnection, now: Date) -> Bool {
    guard c.isFailure else { return false }
    let ref = c.closedAt ?? c.lastActivityAt
    return now.timeIntervalSince(ref) <= failurePinWindow
  }

  public static func compare(_ lhs: RelayConnection, _ rhs: RelayConnection, now: Date = Date()) -> Bool {
    let lf = isRecentlyFailed(lhs, now: now), rf = isRecentlyFailed(rhs, now: now)
    if lf != rf { return lf }
    if lhs.isActive != rhs.isActive { return lhs.isActive }
    if lhs.startedAt != rhs.startedAt { return lhs.startedAt > rhs.startedAt }
    return lhs.id.uuidString < rhs.id.uuidString
  }
}

public enum RelayRowStatus: Equatable, Sendable {
  case failed(String)
  case waiting
  case active
  case closed(String)
  case rejected

  public static func classify(_ c: RelayConnection, now: Date = Date()) -> Self {
    if c.isRejectRoute { return .rejected }
    if c.isFailure {
      if let err = c.upstreamError, !err.isEmpty { return .failed(err) }
      return .failed(c.closeReason?.title ?? "失败")
    }
    if c.isActive {
      if c.bytesDown == 0 && now.timeIntervalSince(c.startedAt) >= 1.7 { return .waiting }
      return .active
    }
    return .closed(c.closeReason?.title ?? "已关闭")
  }

  public var label: String {
    switch self {
    case .failed(let msg): msg.isEmpty ? "失败" : msg
    case .waiting: "等待响应"
    case .active: "活跃"
    case .closed(let msg): msg
    case .rejected: "已拒绝"
    }
  }

  public var sortRank: Int {
    switch self {
    case .failed: 0
    case .waiting: 1
    case .active: 2
    case .rejected: 3
    case .closed: 4
    }
  }

  public var isFailure: Bool {
    if case .failed = self { return true }
    return false
  }
}
