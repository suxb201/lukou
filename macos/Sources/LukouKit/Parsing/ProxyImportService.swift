import Foundation

public enum ProxyImportError: Error, LocalizedError, Sendable {
  case emptyInput
  case unsupportedURL
  case responseTooLarge
  case networkFailure(String)
  case noValidNodes

  public var errorDescription: String? {
    switch self {
    case .emptyInput: "请输入节点分享链接或订阅地址。"
    case .unsupportedURL: "仅支持 HTTPS 订阅地址。"
    case .responseTooLarge: "订阅内容超过 5 MiB 限制。"
    case .networkFailure(let detail): "订阅下载失败：\(detail)"
    case .noValidNodes: "未解析出任何有效代理节点。"
    }
  }
}

public struct ProxyImportResult: Equatable, Sendable {
  public var links: [String]
  public var nodes: [ProxyNode]
  public var skippedCount: Int
}

private final class HTTPSOnlyRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    if request.url?.scheme?.lowercased() == "https" {
      completionHandler(request)
    } else {
      completionHandler(nil) // Block HTTPS -> HTTP downgrade
    }
  }
}

public enum ProxyImportService {
  private static let maxBytes = 5 * 1024 * 1024
  private static let dummyKeywords = ["traffic:", "expire:", "剩余流量", "套餐到期", "过期时间", "官网地址", "重置剩余"]

  public static func resolve(input: String, timeout: TimeInterval = 15) async throws -> ProxyImportResult {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw ProxyImportError.emptyInput }

    let content: String
    if let url = URL(string: trimmed), !trimmed.contains("\n"),
      let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
    {
      guard scheme == "https", url.host != nil else { throw ProxyImportError.unsupportedURL }
      content = try await downloadHTTPS(url, timeout: timeout)
    } else {
      content = trimmed
    }

    return try parseContent(content)
  }

  public static func parseContent(_ content: String) throws -> ProxyImportResult {
    // 1. Surge INI [Proxy] section
    if content.range(of: #"(?m)^\[Proxy\]\s*$"#, options: .regularExpression) != nil {
      return try finalize(convertSurgeProxies(content))
    }

    // 2. Direct URIs (partial-success: skips blank/comment/info lines cleanly)
    let directLines = content.components(separatedBy: .newlines)
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    if directLines.contains(where: { $0.contains("://") }) {
      return try finalize(directLines)
    }

    // 3. Base64-encoded subscription list
    let compact = content.components(separatedBy: .whitespacesAndNewlines).joined()
    if let data = ProxyURIParser.decodeBase64URL(compact),
      let decoded = String(data: data, encoding: .utf8),
      decoded.contains("://")
    {
      let lines = decoded.components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty && !$0.hasPrefix("#") }
      return try finalize(lines)
    }

    throw ProxyImportError.noValidNodes
  }

  // MARK: - Streaming HTTPS Download (5 MiB cap, no HTTP downgrade)

  private static func downloadHTTPS(_ url: URL, timeout: TimeInterval) async throws -> String {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = timeout
    config.timeoutIntervalForResource = timeout
    config.httpCookieStorage = nil
    config.urlCache = nil
    let delegate = HTTPSOnlyRedirectDelegate()
    let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    defer { session.invalidateAndCancel() }

    var req = URLRequest(url: url, timeoutInterval: timeout)
    req.setValue("Lukou/2.0", forHTTPHeaderField: "User-Agent")

    do {
      let (bytes, response) = try await session.bytes(for: req)
      guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        throw ProxyImportError.networkFailure("HTTP \(code)")
      }
      var buffer = Data()
      for try await byte in bytes {
        buffer.append(byte)
        if buffer.count > maxBytes { throw ProxyImportError.responseTooLarge }
      }
      guard let text = String(data: buffer, encoding: .utf8) else {
        throw ProxyImportError.networkFailure("响应编码非 UTF-8")
      }
      return text
    } catch let err as ProxyImportError {
      throw err
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      // Never echo the subscription URL (which contains token) in error descriptions
      throw ProxyImportError.networkFailure("网络连接异常或超时")
    }
  }

  // MARK: - Surge [Proxy] Converter

  private static func convertSurgeProxies(_ text: String) -> [String] {
    var inProxy = false
    var links: [String] = []
    for raw in text.components(separatedBy: .newlines) {
      let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
      if line.hasPrefix("[") && line.hasSuffix("]") {
        inProxy = line.lowercased() == "[proxy]"
        continue
      }
      guard inProxy, let eq = line.firstIndex(of: "=") else { continue }
      let name = line[..<eq].trimmingCharacters(in: .whitespaces)
      let rhs = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
      if isDummyName(name) { continue }
      let fields = splitCSV(rhs)
      guard fields.count >= 3, let port = Int(fields[2]), (1...65_535).contains(port) else { continue }
      let kind = fields[0].lowercased()
      let server = IPAddress.stripBrackets(fields[1])
      let opts = optionMap(Array(fields.dropFirst(3)))

      if let link = buildSurgeURI(kind: kind, name: name, server: server, port: port, opts: opts) {
        links.append(link)
      }
    }
    return links
  }

  private static func buildSurgeURI(kind: String, name: String, server: String, port: Int, opts: [String: String]) -> String? {
    let hostPart = server.contains(":") ? "[\(server)]" : server
    let frag = percentEncode(name)
    switch kind {
    case "trojan", "anytls":
      guard let pw = ProxyURIParser.nonEmpty(opts["password"]) else { return nil }
      var q = tlsQuery(opts)
      if opts["ws"]?.lowercased() == "true" {
        q.append(("type", "ws"))
        if let path = ProxyURIParser.nonEmpty(opts["ws-path"]) { q.append(("path", path)) }
      }
      if ProxyURIParser.isExplicitlyFalse(opts["udp-relay"]) { q.append(("udp", "0")) }
      return "\(kind)://\(percentEncode(pw))@\(hostPart):\(port)\(encodeQuery(q))#\(frag)"

    case "socks5", "socks5-tls":
      var auth = ""
      if let u = ProxyURIParser.nonEmpty(opts["username"]) {
        auth = percentEncode(u) + (ProxyURIParser.nonEmpty(opts["password"]).map { ":\(percentEncode($0))" } ?? "") + "@"
      }
      var q = tlsQuery(opts)
      if kind == "socks5-tls" || ProxyURIParser.isTruthy(opts["tls"]) { q.append(("tls", "1")) }
      return "socks5://\(auth)\(hostPart):\(port)\(encodeQuery(q))#\(frag)"

    case "ss":
      guard let method = ProxyURIParser.nonEmpty(opts["encrypt-method"] ?? opts["method"]),
        let pw = ProxyURIParser.nonEmpty(opts["password"])
      else { return nil }
      let b64 = Data("\(method):\(pw)".utf8).base64EncodedString()
      var q: [(String, String)] = []
      if let obfs = ProxyURIParser.nonEmpty(opts["obfs"]) {
        let hostOpt = ProxyURIParser.nonEmpty(opts["obfs-host"]).map { ";obfs-host=\($0)" } ?? ""
        q.append(("plugin", "obfs-local;obfs=\(obfs)\(hostOpt)"))
      }
      return "ss://\(b64)@\(hostPart):\(port)\(encodeQuery(q))#\(frag)"

    case "hysteria2":
      guard let pw = ProxyURIParser.nonEmpty(opts["password"]) else { return nil }
      var q = tlsQuery(opts)
      if let ports = ProxyURIParser.nonEmpty(opts["port-hopping"] ?? opts["ports"]) { q.append(("mport", ports)) }
      return "hysteria2://\(percentEncode(pw))@\(hostPart):\(port)\(encodeQuery(q))#\(frag)"

    case "tuic":
      let q = tlsQuery(opts)
      let auth: String
      if let u = ProxyURIParser.nonEmpty(opts["uuid"]), let pw = ProxyURIParser.nonEmpty(opts["password"]) {
        auth = "\(percentEncode(u)):\(percentEncode(pw))"
      } else if let tok = ProxyURIParser.nonEmpty(opts["token"]) {
        auth = percentEncode(tok)
      } else { return nil }
      return "tuic://\(auth)@\(hostPart):\(port)\(encodeQuery(q))#\(frag)"

    default:
      return nil
    }
  }

  // MARK: - Partial-Success Finalization & Deduplication

  private static func finalize(_ candidates: [String]) throws -> ProxyImportResult {
    var links: [String] = []
    var nodes: [ProxyNode] = []
    var seen = Set<UUID>()
    var skipped = 0

    for line in candidates {
      guard var node = try? ProxyURIParser.parse(line) else {
        skipped += 1
        continue
      }
      if isDummyName(node.name) { skipped += 1; continue }
      node.id = EditableConfigurationStore.stableID(for: node)
      node.rawSource = line
      if seen.insert(node.id).inserted {
        links.append(line)
        nodes.append(node)
      }
    }
    guard !nodes.isEmpty else { throw ProxyImportError.noValidNodes }
    return ProxyImportResult(links: links, nodes: nodes, skippedCount: skipped)
  }

  private static func isDummyName(_ name: String) -> Bool {
    let lower = name.trimmingCharacters(in: .whitespaces).lowercased()
    if lower == "direct" || lower == "reject" { return true }
    return dummyKeywords.contains { lower.contains($0) }
  }

  private static func tlsQuery(_ opts: [String: String]) -> [(String, String)] {
    var q: [(String, String)] = []
    if let sni = ProxyURIParser.nonEmpty(opts["sni"] ?? opts["server-name"]) { q.append(("sni", sni)) }
    if ProxyURIParser.isTruthy(opts["skip-cert-verify"]) { q.append(("insecure", "1")) }
    if let alpn = ProxyURIParser.nonEmpty(opts["alpn"]) { q.append(("alpn", alpn)) }
    if let fp = ProxyURIParser.nonEmpty(opts["server-cert-fingerprint-sha256"]) { q.append(("fingerprint", fp)) }
    return q
  }

  private static func encodeQuery(_ items: [(String, String)]) -> String {
    guard !items.isEmpty else { return "" }
    return "?" + items.map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }.joined(separator: "&")
  }

  private static func percentEncode(_ s: String) -> String {
    var allowed = CharacterSet.urlQueryAllowed
    allowed.remove(charactersIn: "&=+#/?:@")
    return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
  }

  private static func splitCSV(_ value: String) -> [String] {
    var out: [String] = [], cur = ""
    var quote: Character?
    for ch in value {
      if let q = quote {
        if ch == q { quote = nil } else { cur.append(ch) }
      } else if ch == "\"" || ch == "'" {
        quote = ch
      } else if ch == "," {
        out.append(cur.trimmingCharacters(in: .whitespaces)); cur = ""
      } else {
        cur.append(ch)
      }
    }
    out.append(cur.trimmingCharacters(in: .whitespaces))
    return out
  }

  private static func optionMap(_ fields: [String]) -> [String: String] {
    var map: [String: String] = [:]
    for f in fields {
      guard let eq = f.firstIndex(of: "=") else { continue }
      map[f[..<eq].trimmingCharacters(in: .whitespaces).lowercased()] =
        f[f.index(after: eq)...].trimmingCharacters(in: .whitespaces)
    }
    return map
  }
}
