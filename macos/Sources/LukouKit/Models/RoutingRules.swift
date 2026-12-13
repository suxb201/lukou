import Darwin
import Foundation

public enum IPAddress {
  public static func isLiteral(_ value: String) -> Bool {
    let s = stripBrackets(value)
    guard let last = s.utf8.last else { return false }
    guard (last >= 48 && last <= 57) || (last >= 65 && last <= 70) || (last >= 97 && last <= 102) || last == 58 else { return false }
    return bytes(for: s) != nil
  }

  public static func bytes(for value: String) -> [UInt8]? {
    let clean = stripBrackets(value)
    if clean.contains(":") {
      var a = in6_addr()
      guard clean.withCString({ inet_pton(AF_INET6, $0, &a) }) == 1 else { return nil }
      return withUnsafeBytes(of: &a) { Array($0) }
    }
    var a = in_addr()
    guard clean.withCString({ inet_pton(AF_INET, $0, &a) }) == 1 else { return nil }
    return withUnsafeBytes(of: &a) { Array($0) }
  }

  public static func stripBrackets(_ value: String) -> String {
    var s = value.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("[") && s.hasSuffix("]") { s = String(s.dropFirst().dropLast()) }
    return s
  }

  public static func cidrMatches(ipBytes: [UInt8], prefixBytes: [UInt8], prefixLength: Int) -> Bool {
    guard ipBytes.count == prefixBytes.count, prefixLength >= 0, prefixLength <= ipBytes.count * 8 else { return false }
    let full = prefixLength / 8
    for i in 0..<full where ipBytes[i] != prefixBytes[i] { return false }
    let rem = prefixLength % 8
    return rem == 0 || (ipBytes[full] & UInt8(0xFF << (8 - rem))) == (prefixBytes[full] & UInt8(0xFF << (8 - rem)))
  }

  public static func parseCIDR(_ value: String) -> (bytes: [UInt8], prefix: Int, isV6: Bool)? {
    let parts = value.split(separator: "/", omittingEmptySubsequences: false)
    guard parts.count == 2, let prefix = Int(parts[1]), let raw = bytes(for: String(parts[0])) else { return nil }
    let isV6 = raw.count == 16
    guard prefix >= 0, prefix <= (isV6 ? 128 : 32) else { return nil }
    return (raw, prefix, isV6)
  }
}

public enum DomainNameGrouping {
  private static let multiPartSuffixes: Set<String> = [
    "co.uk", "org.uk", "gov.uk", "ac.uk", "me.uk", "net.uk", "com.cn", "net.cn", "org.cn", "gov.cn", "edu.cn", "ac.cn",
    "com.hk", "org.hk", "edu.hk", "gov.hk", "net.hk", "com.tw", "org.tw", "edu.tw", "gov.tw", "net.tw", "idv.tw",
    "co.jp", "ne.jp", "or.jp", "go.jp", "ac.jp", "ed.jp", "co.kr", "or.kr", "go.kr", "com.sg", "org.sg", "edu.sg",
    "com.au", "net.au", "org.au", "co.nz", "com.br", "com.mx", "com.tr", "com.vn", "co.in", "co.id", "co.th",
    "com.my", "com.ph", "com.ar", "co.za", "co.il", "com.ua", "com.pl", "github.io", "pages.dev", "workers.dev",
    "vercel.app", "netlify.app", "appspot.com", "cloudfront.net", "amazonaws.com", "azureedge.net", "googleapis.com",
    "googleusercontent.com", "firebaseapp.com", "web.app",
  ]

  public static func normalize(_ value: String) -> String {
    var s = IPAddress.stripBrackets(value).lowercased()
    while s.hasSuffix(".") { s.removeLast() }
    return s
  }

  public static func isValidHost(_ value: String) -> Bool {
    let s = normalize(value)
    guard !s.isEmpty, s.count <= 253 else { return false }
    if IPAddress.isLiteral(s) { return true }
    return s.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
      guard !label.isEmpty, label.count <= 63 else { return false }
      let b = Array(label.utf8)
      return b.first != 45 && b.last != 45 && b.allSatisfy { ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 || $0 == 95 }
    }
  }

  public static func groupingSuffix(for host: String) -> String {
    let clean = normalize(host)
    if clean.isEmpty || IPAddress.isLiteral(clean) { return clean }
    let labels = clean.split(separator: ".")
    guard labels.count >= 2 else { return clean }
    let tail2 = "\(labels[labels.count - 2]).\(labels[labels.count - 1])"
    return (multiPartSuffixes.contains(tail2) && labels.count >= 3) ? "\(labels[labels.count - 3]).\(tail2)" : tail2
  }

  public static func host(_ host: String, matchesSuffix suffix: String) -> Bool {
    let h = normalize(host), s = normalize(suffix)
    return !h.isEmpty && !s.isEmpty && (h == s || h.hasSuffix(".\(s)"))
  }
}

public struct RoutingRule: Identifiable, Equatable, Hashable, Sendable {
  public static let finalType = "FINAL", legacyMatchType = "MATCH"
  public static let knownOptions: Set<String> = ["no-resolve", "src"]
  public static let builtinTargets: Set<String> = ["DIRECT", "REJECT", "REJECT-DROP"]

  public let id: Int, line: String, type: String, payload: String, target: String, options: [String]
  public var isFallback: Bool { type == Self.finalType || type == Self.legacyMatchType }
  public var isBuiltinTarget: Bool { Self.isBuiltinTarget(target) }
  public var isProxyTarget: Bool { !isBuiltinTarget }
  public static func isBuiltinTarget(_ value: String) -> Bool { builtinTargets.contains(value.trimmingCharacters(in: .whitespaces).uppercased()) }

  public static func parse(_ rawLine: String, id: Int = 0) -> RoutingRule? {
    let t = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !t.isEmpty, !t.hasPrefix("#") else { return nil }
    let parts = t.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
    guard parts.count >= 2 else { return nil }
    var rawType = parts[0].uppercased()
    guard !rawType.isEmpty else { return nil }
    if rawType == legacyMatchType { rawType = finalType }

    var end = parts.count, opts: [String] = []
    while end > 2, knownOptions.contains(parts[end - 1].lowercased()) {
      opts.insert(parts[end - 1].lowercased(), at: 0); end -= 1
    }
    if rawType == finalType {
      guard end == 2, !parts[1].isEmpty, !knownOptions.contains(parts[1].lowercased()) else { return nil }
      return RoutingRule(id: id, line: "\(finalType),\(parts[1])", type: finalType, payload: "", target: parts[1], options: [])
    }
    guard end >= 3 else { return nil }
    let target = parts[end - 1], payload = parts[1..<(end - 1)].joined(separator: ",")
    guard !payload.isEmpty, !target.isEmpty, !knownOptions.contains(target.lowercased()) else { return nil }
    return RoutingRule(id: id, line: serialize(type: rawType, payload: payload, target: target, options: opts), type: rawType, payload: payload, target: target, options: opts)
  }

  public static func parseAll(_ lines: [String]) -> [RoutingRule] { lines.enumerated().compactMap { parse($0.element, id: $0.offset) } }

  public static func serialize(type: String, payload: String, target: String, options: [String] = []) -> String {
    let t = type.uppercased() == legacyMatchType ? finalType : type.uppercased()
    return t == finalType ? "\(finalType),\(target)" : ([t, payload, target] + options).joined(separator: ",")
  }

  public var mihomoLine: String {
    let mt = isFallback ? Self.legacyMatchType : type
    return isFallback ? "\(mt),\(target)" : ([mt, payload, target] + options).joined(separator: ",")
  }

  public var canonicalBucket: Int {
    switch type { case "DOMAIN": 0; case "DOMAIN-SUFFIX", "DOMAIN-KEYWORD", "DOMAIN-REGEX": 1; case "IP-CIDR", "IP-CIDR6", "GEOIP": 3; case Self.finalType, Self.legacyMatchType: 4; default: 2 }
  }
}

public struct CompiledRuleSet: Sendable {
  public struct Match: Equatable, Sendable { public let target: String, rule: String, isFallback: Bool }
  private enum Matcher: Sendable { case domain(String), suffix(String), keyword(String), cidr([UInt8], Int), fallback, unresolvable }
  private struct Entry: Sendable { let matcher: Matcher, target: String, line: String, isFallback: Bool }
  private let entries: [Entry]

  public init(lines: [String]) {
    self.entries = RoutingRule.parseAll(lines).map { r in
      let np = DomainNameGrouping.normalize(r.payload)
      let m: Matcher = switch r.type {
      case "DOMAIN": .domain(np)
      case "DOMAIN-SUFFIX": .suffix(np)
      case "DOMAIN-KEYWORD": .keyword(r.payload.lowercased())
      case "IP-CIDR", "IP-CIDR6": IPAddress.parseCIDR(r.payload).map { .cidr($0.bytes, $0.prefix) } ?? .unresolvable
      case RoutingRule.finalType, RoutingRule.legacyMatchType: .fallback
      default: .unresolvable
      }
      return Entry(matcher: m, target: r.target, line: r.line, isFallback: r.isFallback)
    }
  }

  public func match(host rawHost: String, destinationIP: String? = nil) -> Match? {
    let host = DomainNameGrouping.normalize(rawHost)
    guard !host.isEmpty else { return nil }
    let isIP = IPAddress.isLiteral(host)
    let ipBytes = isIP ? IPAddress.bytes(for: host) : destinationIP.flatMap(IPAddress.bytes(for:))

    for e in entries {
      switch e.matcher {
      case .domain(let d): if !isIP && host == d { return Match(target: e.target, rule: e.line, isFallback: false) }
      case .suffix(let s): if !isIP && (host == s || host.hasSuffix(".\(s)")) { return Match(target: e.target, rule: e.line, isFallback: false) }
      case .keyword(let kw): if !isIP && host.contains(kw) { return Match(target: e.target, rule: e.line, isFallback: false) }
      case .cidr(let net, let pre): if let ipBytes, IPAddress.cidrMatches(ipBytes: ipBytes, prefixBytes: net, prefixLength: pre) { return Match(target: e.target, rule: e.line, isFallback: false) }
      case .fallback: return Match(target: e.target, rule: e.line, isFallback: true)
      case .unresolvable: return nil
      }
    }
    return nil
  }
}

public enum RuleHostMatcher {
  public static func isFallbackRule(_ line: String) -> Bool { RoutingRule.parse(line)?.isFallback ?? false }
  public static func target(forHost host: String, rules: [String]) -> String? { CompiledRuleSet(lines: rules).match(host: host)?.target }
  public static func changedHosts(previous: [String], updated: [String], candidates: [String]) -> [String] {
    let p = CompiledRuleSet(lines: previous), n = CompiledRuleSet(lines: updated)
    return candidates.filter { p.match(host: $0)?.target != n.match(host: $0)?.target }
  }
}

public struct ManagedRoutingRulePlan: Equatable, Sendable {
  public let newRule: String, removeExactHosts: Set<String>, target: String
}

public enum ManagedRuleScope: Sendable {
  case automatic, exact, suffix
}

public enum ManagedRoutingRulePolicy {
  public static func plan(
    destination: String, target: String, forceExact: Bool = false,
    observedHosts: [String] = [], existingRules: [String] = []
  ) -> ManagedRoutingRulePlan {
    plan(
      destination: destination, target: target,
      scope: forceExact ? .exact : .automatic,
      observedHosts: observedHosts, existingRules: existingRules)
  }

  public static func plan(
    destination: String, target: String, scope: ManagedRuleScope,
    observedHosts: [String] = [], existingRules: [String] = []
  ) -> ManagedRoutingRulePlan {
    let host = DomainNameGrouping.normalize(destination)
    if IPAddress.isLiteral(host) {
      let v6 = host.contains(":")
      return ManagedRoutingRulePlan(
        newRule: RoutingRule.serialize(type: v6 ? "IP-CIDR6" : "IP-CIDR", payload: "\(host)/\(v6 ? 128 : 32)", target: target, options: ["no-resolve"]),
        removeExactHosts: [host], target: target)
    }
    let suffix = DomainNameGrouping.groupingSuffix(for: host)
    let promote: Bool = switch scope {
    case .exact:
      false
    case .suffix:
      true
    case .automatic:
      suffix == host
        || observedHosts.contains { let n = DomainNameGrouping.normalize($0); return n != host && DomainNameGrouping.host(n, matchesSuffix: suffix) }
        || RoutingRule.parseAll(existingRules).contains { $0.type == "DOMAIN-SUFFIX" && DomainNameGrouping.normalize($0.payload) == suffix }
    }

    if promote {
      var remove: Set<String> = [host, suffix]
      for r in RoutingRule.parseAll(existingRules) where r.type == "DOMAIN" {
        let p = DomainNameGrouping.normalize(r.payload)
        if DomainNameGrouping.host(p, matchesSuffix: suffix),
          r.target.caseInsensitiveCompare(target) == .orderedSame || (r.target.uppercased() == "DIRECT" && target.uppercased() != "DIRECT")
        { remove.insert(p) }
      }
      return ManagedRoutingRulePlan(newRule: RoutingRule.serialize(type: "DOMAIN-SUFFIX", payload: suffix, target: target), removeExactHosts: remove, target: target)
    }
    return ManagedRoutingRulePlan(newRule: RoutingRule.serialize(type: "DOMAIN", payload: host, target: target), removeExactHosts: [host], target: target)
  }
}

public enum RelayRuleText {
  public static func short(_ raw: String) -> String {
    let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if let r = RoutingRule.parse(t) { return r.isFallback ? "FINAL" : "\(r.type),\(r.payload)" }
    if t.lowercased() == "match" || t.lowercased() == "final" { return "FINAL" }
    if let open = t.firstIndex(of: "("), t.hasSuffix(")") {
      let head = String(t[..<open]), body = String(t[t.index(after: open)..<t.index(before: t.endIndex)])
      let map = ["Domain": "DOMAIN", "DomainSuffix": "DOMAIN-SUFFIX", "DomainKeyword": "DOMAIN-KEYWORD", "IPCIDR": "IP-CIDR", "IPCIDR6": "IP-CIDR6", "GeoIP": "GEOIP"]
      if let mapped = map[head] { return "\(mapped),\(body)" }
    }
    return t
  }
}
