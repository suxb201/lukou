import Darwin
import Foundation

public enum HostGeoProfile: Equatable, Sendable {
  case china(ip: String, cdn: String?)
  case overseas(ip: String)
  case local(ip: String)
  case unresolved

  public var isChina: Bool {
    if case .china = self { return true }
    return false
  }

  public var isOverseas: Bool {
    if case .overseas = self { return true }
    return false
  }

  public var isLocal: Bool {
    if case .local = self { return true }
    return false
  }

  public var resolvedIP: String? {
    switch self {
    case .china(let ip, _), .overseas(let ip), .local(let ip): ip
    case .unresolved: nil
    }
  }

  public var shortLabel: String? {
    switch self {
    case .china(_, let cdn): cdn ?? "国内 IP"
    case .overseas: "海外 IP"
    case .local: "本地/内网"
    case .unresolved: nil
    }
  }
}

/// Non-blocking DNS + offline APNIC CN IPv4 classifier used by Smart Proxy to
/// distinguish overseas hosts from domestic mainland China and LAN/sinkhole hosts.
public actor HostGeoClassifier {
  private struct Entry {
    let profile: HostGeoProfile
    let expiresAt: Date
  }

  private var cache: [String: Entry] = [:]
  private var inFlight = Set<String>()
  public static let resolvedTTL: TimeInterval = 300
  public static let unresolvedTTL: TimeInterval = 30
  public static let maxConcurrent = 6
  public static let maxCacheEntries = 1_024

  public init() {}

  public func cachedProfile(for rawHost: String, now: Date = Date()) -> HostGeoProfile? {
    let host = DomainNameGrouping.normalize(rawHost)
    guard !host.isEmpty, let entry = cache[host], entry.expiresAt > now else { return nil }
    return entry.profile
  }

  /// Classifies a host asynchronously with bounded concurrency and TTL caching.
  /// Returns `nil` if the concurrency budget is currently saturated or the host is already in flight.
  public func classifyIfNeeded(host rawHost: String, now: Date = Date()) async -> HostGeoProfile? {
    let host = DomainNameGrouping.normalize(rawHost)
    guard !host.isEmpty else { return nil }

    if let entry = cache[host], entry.expiresAt > now {
      return entry.profile
    }
    if let direct = Self.classifyLiteralOrSpecial(host) {
      store(host: host, profile: direct, now: now)
      return direct
    }

    guard !inFlight.contains(host), inFlight.count < Self.maxConcurrent else { return nil }
    inFlight.insert(host)
    defer { inFlight.remove(host) }

    let profile = await Self.resolveWithTimeout(host: host, timeoutMs: 1_200)
    store(host: host, profile: profile, now: Date())
    return profile
  }

  public static func classifyIPv4(_ ip: UInt32, cdn: String? = nil) -> HostGeoProfile {
    let formatted = ChinaIPTable.formatIPv4(ip)
    if ChinaIPTable.isFakeIPv4(ip) { return .unresolved }
    if ChinaIPTable.isLocalOrPrivateIPv4(ip) { return .local(ip: formatted) }
    if ChinaIPTable.isChinaIPv4(ip) { return .china(ip: formatted, cdn: cdn) }
    return .overseas(ip: formatted)
  }

  public static func classifyIPv4Literal(_ raw: String, cdn: String? = nil) -> HostGeoProfile {
    guard let ip = ChinaIPTable.parseIPv4(raw) else { return .unresolved }
    return classifyIPv4(ip, cdn: cdn)
  }

  private static func classifyLiteralOrSpecial(_ host: String) -> HostGeoProfile? {
    if host == "localhost" || host.hasSuffix(".local") {
      return .local(ip: "127.0.0.1")
    }
    if let ip = ChinaIPTable.parseIPv4(host) {
      return classifyIPv4(ip)
    }
    if IPAddress.isLiteral(host) {
      return .unresolved
    }
    return nil
  }

  private func store(host: String, profile: HostGeoProfile, now: Date) {
    let ttl = profile == .unresolved ? Self.unresolvedTTL : Self.resolvedTTL
    cache[host] = Entry(profile: profile, expiresAt: now.addingTimeInterval(ttl))
    if cache.count > Self.maxCacheEntries {
      for (k, v) in cache where v.expiresAt <= now { cache.removeValue(forKey: k) }
      if cache.count > Self.maxCacheEntries {
        let dropCount = cache.count - (Self.maxCacheEntries * 3 / 4)
        for (k, _) in cache.sorted(by: { $0.value.expiresAt < $1.value.expiresAt }).prefix(dropCount) {
          cache.removeValue(forKey: k)
        }
      }
    }
  }

  private static func resolveWithTimeout(host: String, timeoutMs: Int) async -> HostGeoProfile {
    await withTaskGroup(of: HostGeoProfile?.self) { group in
      group.addTask {
        await Task.detached(priority: .utility) {
          Self.resolveSync(host: host)
        }.value
      }
      group.addTask {
        try? await Task.sleep(for: .milliseconds(timeoutMs))
        return nil
      }
      let first = await group.next() ?? nil
      group.cancelAll()
      return first ?? .unresolved
    }
  }

  private static func resolveSync(host: String) -> HostGeoProfile {
    var hints = addrinfo()
    hints.ai_family = AF_INET
    hints.ai_socktype = SOCK_STREAM
    hints.ai_flags = AI_CANONNAME
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, nil, &hints, &res) == 0, let head = res else {
      return .unresolved
    }
    defer { freeaddrinfo(head) }

    let cname = head.pointee.ai_canonname.map { String(cString: $0) }
    let cdn = DirectRouteProbe.domesticCDNProvider(forCNAME: cname)

    var firstOverseas: UInt32?
    var firstLocal: UInt32?
    var sawFakeIP = false

    var cursor: UnsafeMutablePointer<addrinfo>? = head
    while let node = cursor {
      if let sa = node.pointee.ai_addr, node.pointee.ai_family == AF_INET {
        var sin = sockaddr_in()
        memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
        let ip = UInt32(bigEndian: sin.sin_addr.s_addr)
        if ChinaIPTable.isFakeIPv4(ip) {
          sawFakeIP = true
        } else if ChinaIPTable.isLocalOrPrivateIPv4(ip) {
          if firstLocal == nil { firstLocal = ip }
        } else if ChinaIPTable.isChinaIPv4(ip) {
          return .china(ip: ChinaIPTable.formatIPv4(ip), cdn: cdn)
        } else {
          if firstOverseas == nil { firstOverseas = ip }
        }
      }
      cursor = node.pointee.ai_next
    }

    if let overseas = firstOverseas {
      return .overseas(ip: ChinaIPTable.formatIPv4(overseas))
    }
    if sawFakeIP {
      return .unresolved
    }
    if let local = firstLocal {
      return .local(ip: ChinaIPTable.formatIPv4(local))
    }
    return .unresolved
  }
}
