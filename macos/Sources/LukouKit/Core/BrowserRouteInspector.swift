import Foundation

public enum BrowserRoutePathPolicy {
  public static func enrich(
    _ routes: [BrowserRouteDecision],
    selections: [String: String],
    displayNames: [String: String]
  ) -> [BrowserRouteDecision] {
    routes.map { route in
      guard route.kind == "proxy", let first = route.path?.first else { return route }
      var chain = [first]
      var cursor = first
      var seen = Set([cursor])
      for _ in 0..<8 {
        guard let nextRaw = selections[cursor], !nextRaw.isEmpty else { break }
        let friendly = displayNames[nextRaw] ?? nextRaw
        if !seen.insert(friendly).inserted { break }
        chain.append(friendly)
        cursor = nextRaw
      }
      guard chain.count > 1 else { return route }
      var updated = route
      updated.path = chain
      return updated
    }
  }
}

/// Caches `~/.lukou/runtime/config.yaml` by `(mtime, size)` and preserves last-known Mihomo
/// selector state on transient HTTP errors (never poisons cache with `nil`).
public actor BrowserRouteInspector {
  private struct CachedConfig {
    let mtime: Date
    let size: Int
    let controller: String
    let secret: String
  }

  private struct ProxyAPIResponse: Decodable {
    struct Item: Decodable { let now: String? }
    let proxies: [String: Item]
  }

  private let configURL: URL
  private let session: URLSession
  private var cachedConfig: CachedConfig?
  private var cachedSelections: [String: String]?
  private var fetchedAt: Date = .distantPast

  public init(
    configURL: URL = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".lukou/runtime/config.yaml")
  ) {
    self.configURL = configURL
    let cfg = URLSessionConfiguration.ephemeral
    cfg.connectionProxyDictionary = [:]
    cfg.httpCookieStorage = nil
    cfg.urlCache = nil
    cfg.timeoutIntervalForRequest = 1.5
    cfg.timeoutIntervalForResource = 2.0
    self.session = URLSession(configuration: cfg)
  }

  deinit { session.invalidateAndCancel() }

  public func liveSelections(now: Date = Date()) async -> [String: String]? {
    guard let cfg = loadConfigIfChanged() else { return nil }
    if let cached = cachedSelections, now.timeIntervalSince(fetchedAt) < 2.0 {
      return cached
    }
    guard let url = URL(string: "http://\(cfg.controller)/proxies") else { return cachedSelections }
    var req = URLRequest(url: url, timeoutInterval: 1.5)
    req.setValue("Bearer \(cfg.secret)", forHTTPHeaderField: "Authorization")

    do {
      let (data, resp) = try await session.data(for: req)
      guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
        return cachedSelections // Preserve last-good selections; do NOT poison cache!
      }
      let decoded = try JSONDecoder().decode(ProxyAPIResponse.self, from: data)
      var map: [String: String] = [:]
      for (k, v) in decoded.proxies {
        if let nowVal = v.now { map[k] = nowVal }
      }
      cachedSelections = map
      fetchedAt = now
      return map
    } catch {
      return cachedSelections
    }
  }

  private func loadConfigIfChanged() -> CachedConfig? {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: configURL.path),
      let mtime = attrs[.modificationDate] as? Date,
      let size = attrs[.size] as? Int
    else {
      cachedConfig = nil
      return nil
    }
    if let existing = cachedConfig, existing.mtime == mtime, existing.size == size {
      return existing
    }
    guard let data = try? Data(contentsOf: configURL),
      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let ctrl = obj["external-controller"] as? String, !ctrl.isEmpty,
      let sec = obj["secret"] as? String, !sec.isEmpty
    else { return nil }
    let parsed = CachedConfig(mtime: mtime, size: size, controller: ctrl, secret: sec)
    cachedConfig = parsed
    return parsed
  }
}
