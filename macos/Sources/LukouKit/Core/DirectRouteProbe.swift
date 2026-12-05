import Darwin
import Foundation

public struct DirectRouteSuggestion: Identifiable, Equatable, Sendable {
  public var id: String { host }
  public let host: String
  public let directMs: Int
  public let proxyMs: Int
  public let cnameProvider: String?
  public let detectedAt: Date

  public var reason: String {
    if let p = cnameProvider {
      return "\(p) 直连 \(directMs)ms（代理 \(proxyMs)ms）"
    }
    return "直连 \(directMs)ms（代理 \(proxyMs)ms）"
  }
}

/// Safe zero-byte TCP handshake probe to surface hosts that are dramatically faster
/// when accessed directly. Never sends application bytes (no TLS SNI/HTTP/Cookie) and
/// strictly skips auth/login/payment/account labels.
public actor DirectRouteProbe {
  public struct ProbeOutcome: Sendable {
    public let directMs: Int?
    public let cnameProvider: String?
  }

  private static let sensitiveExactLabels: Set<String> = ["auth", "sso", "oauth", "login", "signin", "pay", "wallet", "account", "id"]

  private var cooldownUntil: [String: Date] = [:]
  private var inFlight = Set<String>()
  public static let cooldownSeconds: TimeInterval = 900
  public static let maxConcurrent = 2

  public init() {}

  public static func isEligible(host rawHost: String) -> Bool {
    let host = DomainNameGrouping.normalize(rawHost)
    guard !host.isEmpty, !IPAddress.isLiteral(host),
      !host.hasSuffix(".local"), host != "localhost"
    else { return false }
    // Check exact label boundaries (so "sso" skips sso.example.com but NOT unrelated substrings)
    let labels = host.split(separator: ".").map(String.init)
    if labels.contains(where: { sensitiveExactLabels.contains($0) }) { return false }
    return true
  }

  public func probeIfEligible(host rawHost: String, port: Int = 443, proxyMs: Int, now: Date = Date()) async -> DirectRouteSuggestion? {
    let host = DomainNameGrouping.normalize(rawHost)
    guard proxyMs >= 80, Self.isEligible(host: host),
      inFlight.count < Self.maxConcurrent, !inFlight.contains(host),
      (cooldownUntil[host] ?? .distantPast) <= now
    else { return nil }

    inFlight.insert(host)
    cooldownUntil[host] = now.addingTimeInterval(Self.cooldownSeconds)
    defer { inFlight.remove(host) }

    let outcome = await Self.zeroByteProbe(host: host, port: port, timeoutMs: 1_200)
    guard let directMs = outcome.directMs else { return nil }
    let isFaster = directMs <= 50 && proxyMs >= directMs * 3 && proxyMs - directMs >= 90
    guard isFaster else { return nil }
    return DirectRouteSuggestion(
      host: host, directMs: directMs, proxyMs: proxyMs,
      cnameProvider: outcome.cnameProvider, detectedAt: now)
  }

  public static func zeroByteProbe(host: String, port: Int, timeoutMs: Int = 1_200) async -> ProbeOutcome {
    await withTaskGroup(of: ProbeOutcome?.self) { group in
      group.addTask {
        await Task.detached(priority: .utility) {
          Self.runSyncZeroByteProbe(host: host, port: port, timeoutMs: timeoutMs)
        }.value
      }
      group.addTask {
        try? await Task.sleep(for: .milliseconds(timeoutMs + 400))
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first ?? ProbeOutcome(directMs: nil, cnameProvider: nil)
    }
  }

  private static func runSyncZeroByteProbe(host: String, port: Int, timeoutMs: Int) -> ProbeOutcome {
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_STREAM
    hints.ai_flags = AI_CANONNAME
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &res) == 0, let head = res else {
      return ProbeOutcome(directMs: nil, cnameProvider: nil)
    }
    defer { freeaddrinfo(head) }

    let provider: String? = nil

    guard let sa = head.pointee.ai_addr else { return ProbeOutcome(directMs: nil, cnameProvider: provider) }
    var sin = sockaddr_in()
    memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
    guard isPublicRoutableIPv4(UInt32(bigEndian: sin.sin_addr.s_addr)) else {
      return ProbeOutcome(directMs: nil, cnameProvider: provider)
    }

    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return ProbeOutcome(directMs: nil, cnameProvider: provider) }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    defer { Darwin.close(fd) }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)

    let start = ContinuousClock.now
    let rc = withUnsafePointer(to: &sin) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    if rc != 0 && errno != EINPROGRESS {
      return ProbeOutcome(directMs: nil, cnameProvider: provider)
    }
    if rc != 0 {
      var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
      var remaining = timeoutMs
      while remaining > 0 {
        let pr = Darwin.poll(&pfd, 1, Int32(remaining))
        if pr > 0 { break }
        if pr == 0 { return ProbeOutcome(directMs: nil, cnameProvider: provider) }
        if errno != EINTR { return ProbeOutcome(directMs: nil, cnameProvider: provider) }
        let elapsed = Int(start.duration(to: .now).components.seconds * 1_000)
        remaining = timeoutMs - elapsed
      }
      var soErr: Int32 = 0
      var len = socklen_t(MemoryLayout<Int32>.size)
      guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0, soErr == 0 else {
        return ProbeOutcome(directMs: nil, cnameProvider: provider)
      }
    }

    let dur = start.duration(to: .now)
    let ms = max(1, Int(dur.components.seconds * 1_000) + Int(dur.components.attoseconds / 1_000_000_000_000_000))
    return ProbeOutcome(directMs: ms, cnameProvider: provider)
  }

  public static func isPublicRoutableIPv4(_ ip: UInt32) -> Bool {
    let a = (ip >> 24) & 0xFF, b = (ip >> 16) & 0xFF, c = (ip >> 8) & 0xFF
    if a == 0 || a == 10 || a == 127 || a >= 224 { return false }
    if a == 100 && (b >= 64 && b <= 127) { return false }
    if a == 169 && b == 254 { return false }
    if a == 172 && (b >= 16 && b <= 31) { return false }
    if a == 192 && b == 168 { return false }
    if a == 192 && b == 0 && (c == 0 || c == 2) { return false }
    if a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100)) { return false }
    if a == 203 && b == 0 && c == 113 { return false }
    return true
  }
}
