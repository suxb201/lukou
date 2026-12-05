import Foundation

public struct RuleFinding: Identifiable, Equatable, Hashable, Sendable {
  public enum Kind: String, Equatable, Hashable, Sendable {
    case duplicate, conflicting, shadowedBySuffix, brokenTarget, overlyBroad, emptyGroupFallback
  }

  public enum Severity: Int, Comparable, Sendable {
    case info = 0, warning = 1, error = 2
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
  }

  public struct ID: Hashable, Sendable {
    public let ruleID: Int
    public let kind: Kind
    public init(ruleID: Int, kind: Kind) { self.ruleID = ruleID; self.kind = kind }
  }

  public var id: ID { ID(ruleID: ruleID, kind: kind) }
  public let ruleID: Int
  public let kind: Kind
  public let severity: Severity
  public let message: String

  public init(ruleID: Int, kind: Kind, severity: Severity, message: String) {
    self.ruleID = ruleID; self.kind = kind; self.severity = severity; self.message = message
  }
}

public enum RuleAudit {
  private static let overlyBroadDomains: Set<String> = [
    "com", "net", "org", "cn", "io", "ai", "dev", "app", "co", "gov", "edu", "me", "xyz",
  ]

  public static func findings(
    in rules: [RoutingRule],
    knownGroupNames: Set<String> = [],
    emptyGroupNames: Set<String> = []
  ) -> [RuleFinding] {
    var results: [RuleFinding] = []
    let knownLower = Set(knownGroupNames.map { $0.lowercased() })
    let emptyLower = Set(emptyGroupNames.map { $0.lowercased() })

    var seenExactKey: [String: RoutingRule] = [:]
    // suffix -> first rule defining that suffix (preserves deterministic order)
    var seenSuffix: [String: RoutingRule] = [:]

    for rule in rules {
      let normPayload = DomainNameGrouping.normalize(rule.payload)
      let matchKey = "\(rule.type)|\(normPayload)"

      // 1. Duplicate / Conflicting exact key (case-insensitive)
      if let prev = seenExactKey[matchKey] {
        if prev.target.caseInsensitiveCompare(rule.target) == .orderedSame {
          results.append(.init(ruleID: rule.id, kind: .duplicate, severity: .warning,
            message: "与第 \(prev.id + 1) 行规则重复"))
        } else {
          results.append(.init(ruleID: rule.id, kind: .conflicting, severity: .error,
            message: "与第 \(prev.id + 1) 行冲突（前规则指向「\(prev.target)」），本行不会生效"))
        }
      } else {
        seenExactKey[matchKey] = rule
      }

      // 2. Shadowed by an earlier broader DOMAIN-SUFFIX (O(labels) walk)
      if rule.type == "DOMAIN" || rule.type == "DOMAIN-SUFFIX" {
        var cursor = normPayload[...]
        if rule.type == "DOMAIN-SUFFIX", let dot = cursor.firstIndex(of: ".") {
          cursor = cursor[cursor.index(after: dot)...]
        } else if rule.type == "DOMAIN-SUFFIX" {
          cursor = ""[...]
        }
        while !cursor.isEmpty {
          if let earlier = seenSuffix[String(cursor)] {
            let same = earlier.target.caseInsensitiveCompare(rule.target) == .orderedSame
            results.append(.init(
              ruleID: rule.id,
              kind: same ? .shadowedBySuffix : .conflicting,
              severity: same ? .info : .error,
              message: same
                ? "已被第 \(earlier.id + 1) 行后缀规则 \(earlier.payload) 覆盖（可清理）"
                : "已被第 \(earlier.id + 1) 行后缀规则 \(earlier.payload) → 「\(earlier.target)」抢先命中，本行不会生效"))
            break
          }
          guard let dot = cursor.firstIndex(of: ".") else { break }
          cursor = cursor[cursor.index(after: dot)...]
        }
        if rule.type == "DOMAIN-SUFFIX", seenSuffix[normPayload] == nil {
          seenSuffix[normPayload] = rule
        }
      }

      // 3. Broken target / empty group fallback
      if !rule.isBuiltinTarget {
        let lowerTarget = rule.target.lowercased()
        let upperTarget = rule.target.uppercased()
        if upperTarget == "PROXY" || upperTarget.hasPrefix("GROUP:") || upperTarget.hasPrefix("NODE:") {
          results.append(.init(ruleID: rule.id, kind: .brokenTarget, severity: .warning,
            message: "旧格式目标「\(rule.target)」，建议改指用途分组"))
        } else if !knownLower.isEmpty, !knownLower.contains(lowerTarget) {
          results.append(.init(ruleID: rule.id, kind: .brokenTarget, severity: .error,
            message: "分组「\(rule.target)」不存在，运行时将回退到默认分组"))
        } else if emptyLower.contains(lowerTarget) {
          results.append(.init(ruleID: rule.id, kind: .emptyGroupFallback, severity: .warning,
            message: "分组「\(rule.target)」当前无可用节点，已临时回退到默认分组"))
        }
      }

      // 4. Overly broad suffix
      if rule.type == "DOMAIN-SUFFIX", overlyBroadDomains.contains(normPayload) {
        results.append(.init(ruleID: rule.id, kind: .overlyBroad, severity: .error,
          message: "顶级后缀 \(normPayload) 过于宽泛，建议细化"))
      }
    }

    return results
  }
}
