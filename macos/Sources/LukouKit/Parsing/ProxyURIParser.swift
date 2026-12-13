import Foundation

public enum ProxyURIError: Error, LocalizedError, Sendable {
  case unsupportedScheme(String)
  case malformedURL
  case missingHost
  case invalidPort
  case missingSecret
  case invalidEncoding

  public var errorDescription: String? {
    switch self {
    case .unsupportedScheme(let s): "不支持的代理协议：\(s)"
    case .malformedURL: "代理链接格式无效。"
    case .missingHost: "缺少服务器地址。"
    case .invalidPort: "端口必须在 1 到 65535 之间。"
    case .missingSecret: "缺少节点认证信息。"
    case .invalidEncoding: "Base64 或 JSON 编码无效。"
    }
  }
}

public enum ProxyURIParser {
  public static func parse(_ raw: String) throws -> ProxyNode {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let schemeEnd = trimmed.range(of: "://") else { throw ProxyURIError.malformedURL }
    let scheme = trimmed[..<schemeEnd.lowerBound].lowercased()
    switch scheme {
    case "socks5": return try parseStandard(trimmed, kind: .socks5)
    case "trojan": return try parseStandard(trimmed, kind: .trojan)
    case "anytls": return try parseStandard(trimmed, kind: .anyTLS)
    case "vless": return try parseStandard(trimmed, kind: .vless)
    case "hysteria2", "hy2": return try parseStandard(trimmed, kind: .hysteria2)
    case "tuic": return try parseStandard(trimmed, kind: .tuic)
    case "vmess": return try parseVMess(trimmed)
    case "ss": return try parseShadowsocks(trimmed)
    case "ssr": return try parseShadowsocksR(trimmed)
    default: throw ProxyURIError.unsupportedScheme(scheme)
    }
  }

  // MARK: - Unified Standard URI Parser (socks5, trojan, anytls, vless, hy2, tuic)

  private static func parseStandard(_ raw: String, kind: ProxyProtocolKind) throws -> ProxyNode {
    // Peel #fragment using firstIndex BEFORE URLComponents so unencoded spaces/emojis/| never fail
    let (withoutFrag, rawFrag) = splitFragment(raw)
    guard let comps = URLComponents(string: withoutFrag) else { throw ProxyURIError.malformedURL }
    guard let rawHost = comps.host, !rawHost.isEmpty else { throw ProxyURIError.missingHost }
    let host = IPAddress.stripBrackets(rawHost)
    let port = comps.port ?? kind.defaultPort
    guard (1...65_535).contains(port) else { throw ProxyURIError.invalidPort }

    let user = comps.percentEncodedUser.map(percentDecode) ?? ""
    let pass = comps.percentEncodedPassword.map(percentDecode)
    let fullAuth = pass.map { "\(user):\($0)" } ?? user
    let q = queryMap(comps)
    let name = displayName(rawFrag, fallback: "\(kind.shortName) · \(host)")
    let udp = !isExplicitlyFalse(q["udp"])

    switch kind {
    case .socks5:
      let tlsOn = isTruthy(q["tls"]) || q["security"]?.lowercased() == "tls"
      return ProxyNode(
        name: name, kind: .socks5, server: host, port: port,
        secret: pass ?? "", username: nonEmpty(user), supportsUDP: udp,
        tls: tlsOn ? tlsOptions(from: q, enabled: true) : nil)

    case .trojan, .anyTLS:
      guard !fullAuth.isEmpty else { throw ProxyURIError.missingSecret }
      let reality = realityOptions(from: q)
      let transport = kind == .trojan ? transportOptions(from: q) : TransportOptions()
      return ProxyNode(
        name: name, kind: kind, server: host, port: port, secret: fullAuth,
        supportsUDP: udp, transport: transport,
        tls: tlsOptions(from: q, enabled: true), reality: reality)

    case .vless:
      guard !user.isEmpty else { throw ProxyURIError.missingSecret }
      let sec = q["security"]?.lowercased() ?? ""
      let reality = realityOptions(from: q)
      let tlsEnabled = sec == "tls" || sec == "reality" || reality != nil
      return ProxyNode(
        name: name, kind: .vless, server: host, port: port, secret: user,
        flow: nonEmpty(q["flow"]), packetEncoding: nonEmpty(q["packetencoding"] ?? q["packet-encoding"]),
        supportsUDP: udp, transport: transportOptions(from: q),
        tls: tlsEnabled ? tlsOptions(from: q, enabled: true) : nil, reality: reality)

    case .hysteria2:
      guard !fullAuth.isEmpty else { throw ProxyURIError.missingSecret }
      let obfsRaw = nonEmpty(q["obfs"])
      let obfs = (obfsRaw?.lowercased() == "none") ? nil : obfsRaw
      return ProxyNode(
        name: name, kind: .hysteria2, server: host, port: port, secret: fullAuth,
        supportsUDP: udp, tls: tlsOptions(from: q, enabled: true),
        obfuscation: obfs, obfuscationPassword: nonEmpty(q["obfs-password"]),
        portRange: nonEmpty(q["mport"] ?? q["ports"]),
        upMbps: parseMbps(q["up"] ?? q["upmbps"]), downMbps: parseMbps(q["down"] ?? q["downmbps"]))

    case .tuic:
      // v5: uuid:password@host ; v4: token@host (treat empty password after ':' as token)
      let hasV5 = !user.isEmpty && !(pass ?? "").isEmpty
      let tokenVal = hasV5 ? nil : nonEmpty(q["token"] ?? (user.isEmpty ? nil : user))
      guard hasV5 || tokenVal != nil else { throw ProxyURIError.missingSecret }
      return ProxyNode(
        name: name, kind: .tuic, server: host, port: port,
        secret: hasV5 ? (pass ?? "") : "", username: hasV5 ? user : nil,
        supportsUDP: udp, tls: tlsOptions(from: q, enabled: true),
        congestionController: nonEmpty(q["congestion_control"] ?? q["congestion-controller"]),
        udpRelayMode: nonEmpty(q["udp_relay_mode"] ?? q["udp-relay-mode"]),
        token: tokenVal)

    default:
      throw ProxyURIError.malformedURL
    }
  }

  // MARK: - VMess

  private static func parseVMess(_ raw: String) throws -> ProxyNode {
    let (body, rawFrag) = splitFragment(raw)
    let encoded = String(body.dropFirst("vmess://".count))
    guard let data = decodeBase64URL(encoded),
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { throw ProxyURIError.invalidEncoding }

    guard let rawHost = jsonString(json["add"]) else { throw ProxyURIError.missingHost }
    let host = IPAddress.stripBrackets(rawHost)
    guard let port = jsonInt(json["port"]), (1...65_535).contains(port) else { throw ProxyURIError.invalidPort }
    guard let uuid = jsonString(json["id"]) else { throw ProxyURIError.missingSecret }

    // Lowercased map for case-insensitive key lookups
    var lower: [String: Any] = [:]
    for (k, v) in json { lower[k.lowercased()] = v }

    let tlsVal = lower["tls"]
    let tlsEnabled = (tlsVal as? Bool == true)
      || (jsonString(tlsVal)?.lowercased() == "tls")
      || (jsonString(tlsVal)?.lowercased() == "true")
    let allowInsecure = jsonBool(lower["allowinsecure"]) || jsonBool(lower["insecure"])
      || jsonBool(lower["skip-cert-verify"]) || jsonBool(lower["skip_cert_verify"])
    let sni = jsonString(lower["sni"]) ?? jsonString(lower["host"])
    let alpn = (jsonString(lower["alpn"]) ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    let tls = tlsEnabled ? TLSOptions(enabled: true, serverName: sni, alpn: alpn, allowInsecure: allowInsecure, fingerprint: jsonString(lower["fp"])) : nil

    let net = jsonString(lower["net"])?.lowercased() ?? "tcp"
    let tKind = TransportKind(rawValue: net) ?? (net == "websocket" ? .webSocket : .tcp)
    let transport = TransportOptions(
      kind: tKind, path: jsonString(lower["path"]), host: jsonString(lower["host"]),
      serviceName: tKind == .grpc ? jsonString(lower["path"]) : nil)
    let name = jsonString(lower["ps"]) ?? displayName(rawFrag, fallback: "VMess · \(host)")

    return ProxyNode(
      name: name, kind: .vmess, server: host, port: port, secret: uuid,
      cipher: jsonString(lower["scy"]) ?? "auto", alterID: jsonInt(lower["aid"]) ?? 0,
      supportsUDP: !isExplicitlyFalse(jsonString(lower["udp"])), transport: transport, tls: tls)
  }

  // MARK: - Shadowsocks (SIP002 & Legacy)

  private static func parseShadowsocks(_ raw: String) throws -> ProxyNode {
    let (withoutFrag, rawFrag) = splitFragment(raw)
    let body = String(withoutFrag.dropFirst("ss://".count))
    let (mainPart, queryStr) = splitQuery(body)
    let q = parseQueryString(queryStr)

    var method = "", password = "", host = "", port = 0
    if let at = mainPart.lastIndex(of: "@") {
      let userInfo = String(mainPart[..<at])
      let hostPort = String(mainPart[mainPart.index(after: at)...])
      let decodedInfo = userInfo.contains(":") ? percentDecode(userInfo)
        : (decodeBase64URL(userInfo).flatMap { String(data: $0, encoding: .utf8) } ?? percentDecode(userInfo))
      guard let colon = decodedInfo.firstIndex(of: ":") else { throw ProxyURIError.missingSecret }
      method = String(decodedInfo[..<colon])
      password = String(decodedInfo[decodedInfo.index(after: colon)...])
      (host, port) = try splitHostPort(hostPort)
    } else {
      guard let decoded = decodeBase64URL(mainPart).flatMap({ String(data: $0, encoding: .utf8) }),
        let at = decoded.lastIndex(of: "@")
      else { throw ProxyURIError.invalidEncoding }
      let creds = String(decoded[..<at])
      guard let colon = creds.firstIndex(of: ":") else { throw ProxyURIError.missingSecret }
      method = String(creds[..<colon])
      password = String(creds[creds.index(after: colon)...])
      (host, port) = try splitHostPort(String(decoded[decoded.index(after: at)...]))
    }

    guard !method.isEmpty, !password.isEmpty else { throw ProxyURIError.missingSecret }
    var plugin: String?
    var pluginOpts: [String: String] = [:]
    if let rawPlugin = nonEmpty(q["plugin"]) {
      let pieces = rawPlugin.split(separator: ";").map(String.init)
      let pName = pieces.first ?? ""
      plugin = (pName == "obfs-local" || pName == "simple-obfs") ? "obfs" : pName
      for item in pieces.dropFirst() {
        if let eq = item.firstIndex(of: "=") {
          let k = String(item[..<eq])
          let v = String(item[item.index(after: eq)...])
          let mappedKey = (plugin == "obfs" && k == "obfs") ? "mode"
            : (plugin == "obfs" && k == "obfs-host") ? "host" : k
          pluginOpts[mappedKey] = v
        }
      }
    }
    let name = displayName(rawFrag, fallback: "SS · \(host)")
    return ProxyNode(
      name: name, kind: .shadowsocks, server: IPAddress.stripBrackets(host), port: port,
      secret: password, cipher: method, supportsUDP: !isExplicitlyFalse(q["udp"]),
      plugin: plugin, pluginOptions: pluginOpts)
  }

  // MARK: - ShadowsocksR

  private static func parseShadowsocksR(_ raw: String) throws -> ProxyNode {
    let (body, rawFrag) = splitFragment(raw)
    let encoded = String(body.dropFirst("ssr://".count))
    guard let decoded = decodeBase64URL(encoded).flatMap({ String(data: $0, encoding: .utf8) }) else {
      throw ProxyURIError.invalidEncoding
    }
    let (core, queryStr) = splitQuery(decoded.replacingOccurrences(of: "/?", with: "?"))
    // Parse from the right so IPv6 addresses in host don't break colon splitting
    let parts = core.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    guard parts.count >= 6 else { throw ProxyURIError.malformedURL }
    let n = parts.count
    let passB64 = parts[n - 1], obfs = parts[n - 2], method = parts[n - 3], proto = parts[n - 4]
    guard let port = Int(parts[n - 5]), (1...65_535).contains(port) else { throw ProxyURIError.invalidPort }
    let host = IPAddress.stripBrackets(parts[0..<(n - 5)].joined(separator: ":"))
    guard !host.isEmpty else { throw ProxyURIError.missingHost }
    guard let password = decodeBase64URL(passB64).flatMap({ String(data: $0, encoding: .utf8) }), !password.isEmpty else {
      throw ProxyURIError.missingSecret
    }
    let q = parseQueryString(queryStr)
    let remark = q["remarks"].flatMap(decodeBase64URL).flatMap { String(data: $0, encoding: .utf8) }
    let protoParam = q["protoparam"].flatMap(decodeBase64URL).flatMap { String(data: $0, encoding: .utf8) }
    let obfsParam = q["obfsparam"].flatMap(decodeBase64URL).flatMap { String(data: $0, encoding: .utf8) }
    let name = nonEmpty(remark) ?? displayName(rawFrag, fallback: "SSR · \(host)")
    return ProxyNode(
      name: name, kind: .shadowsocksR, server: host, port: port, secret: password,
      cipher: method, supportsUDP: !isExplicitlyFalse(q["udp"]),
      obfuscation: obfs, legacyProtocol: proto,
      legacyProtocolParam: nonEmpty(protoParam), obfuscationParam: nonEmpty(obfsParam))
  }

  // MARK: - Shared Helpers

  public static func decodeBase64URL(_ raw: String) -> Data? {
    var s = raw.components(separatedBy: .whitespacesAndNewlines).joined()
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let rem = s.count % 4
    if rem != 0 { s += String(repeating: "=", count: 4 - rem) }
    return Data(base64Encoded: s, options: [.ignoreUnknownCharacters])
  }

  public static func nonEmpty(_ value: String?) -> String? {
    guard let t = value?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
    return t
  }

  public static func isTruthy(_ value: String?) -> Bool {
    guard let v = value?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
    return v == "1" || v == "true" || v == "yes"
  }

  public static func isExplicitlyFalse(_ value: String?) -> Bool {
    guard let v = value?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
    return v == "0" || v == "false" || v == "no"
  }

  private static func tlsOptions(from q: [String: String], enabled: Bool) -> TLSOptions {
    let sni = nonEmpty(q["sni"] ?? q["peer"] ?? q["servername"])
    let alpn = (q["alpn"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    let insecure = isTruthy(q["insecure"] ?? q["allowinsecure"] ?? q["allow_insecure"] ?? q["allow-insecure"] ?? q["skip-cert-verify"])
    let fp = nonEmpty(q["fp"] ?? q["client-fingerprint"])
    let certFP = nonEmpty(q["fingerprint"] ?? q["pinsha256"])
    return TLSOptions(enabled: enabled, serverName: sni, alpn: alpn, allowInsecure: insecure, fingerprint: fp, certificateFingerprint: certFP)
  }

  private static func realityOptions(from q: [String: String]) -> RealityOptions? {
    guard let pbk = nonEmpty(q["pbk"] ?? q["public-key"]) else { return nil }
    return RealityOptions(publicKey: pbk, shortID: nonEmpty(q["sid"] ?? q["short-id"]))
  }

  private static func transportOptions(from q: [String: String]) -> TransportOptions {
    let raw = (q["type"] ?? q["network"] ?? "tcp").lowercased()
    let kind: TransportKind = switch raw {
    case "ws", "websocket": .webSocket
    case "grpc": .grpc
    case "http": .http
    case "h2", "http2": .http2
    case "xhttp": .xHTTP
    default: .tcp
    }
    return TransportOptions(
      kind: kind, path: nonEmpty(q["path"]), host: nonEmpty(q["host"]),
      serviceName: nonEmpty(q["servicename"] ?? q["service-name"] ?? q["grpc-service-name"]))
  }

  private static func splitFragment(_ raw: String) -> (String, String?) {
    guard let idx = raw.firstIndex(of: "#") else { return (raw, nil) }
    return (String(raw[..<idx]), String(raw[raw.index(after: idx)...]))
  }

  private static func splitQuery(_ s: String) -> (String, String) {
    guard let idx = s.firstIndex(of: "?") else { return (s, "") }
    return (String(s[..<idx]), String(s[s.index(after: idx)...]))
  }

  private static func splitHostPort(_ s: String) throws -> (String, Int) {
    let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
      let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
      let rest = trimmed[trimmed.index(after: close)...]
      guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()), (1...65_535).contains(port) else {
        throw ProxyURIError.invalidPort
      }
      return (host, port)
    }
    guard let colon = trimmed.lastIndex(of: ":") else { throw ProxyURIError.invalidPort }
    let host = String(trimmed[..<colon])
    guard !host.isEmpty else { throw ProxyURIError.missingHost }
    guard let port = Int(trimmed[trimmed.index(after: colon)...]), (1...65_535).contains(port) else {
      throw ProxyURIError.invalidPort
    }
    return (host, port)
  }

  private static func queryMap(_ comps: URLComponents) -> [String: String] {
    var map: [String: String] = [:]
    for item in comps.queryItems ?? [] { map[item.name.lowercased()] = item.value ?? "" }
    return map
  }

  private static func parseQueryString(_ qs: String) -> [String: String] {
    var map: [String: String] = [:]
    for pair in qs.split(separator: "&") {
      if let eq = pair.firstIndex(of: "=") {
        map[percentDecode(String(pair[..<eq])).lowercased()] = percentDecode(String(pair[pair.index(after: eq)...]))
      }
    }
    return map
  }

  private static func percentDecode(_ value: String) -> String {
    value.removingPercentEncoding ?? value
  }

  private static func displayName(_ rawFrag: String?, fallback: String) -> String {
    guard let rawFrag else { return fallback }
    let decoded = percentDecode(rawFrag).trimmingCharacters(in: .whitespacesAndNewlines)
    return decoded.isEmpty ? fallback : decoded
  }

  private static func parseMbps(_ raw: String?) -> Int? {
    guard let s = nonEmpty(raw) else { return nil }
    let digits = s.prefix { $0.isNumber }
    return Int(digits)
  }

  private static func jsonString(_ any: Any?) -> String? {
    if let s = any as? String { return nonEmpty(s) }
    if let n = any as? NSNumber { return nonEmpty(n.stringValue) }
    return nil
  }

  private static func jsonInt(_ any: Any?) -> Int? {
    if let i = any as? Int { return i }
    if let n = any as? NSNumber { return n.intValue }
    if let s = any as? String { return Int(s.trimmingCharacters(in: .whitespaces)) }
    return nil
  }

  private static func jsonBool(_ any: Any?) -> Bool {
    if let b = any as? Bool { return b }
    if let n = any as? NSNumber { return n.intValue != 0 }
    if let s = any as? String { return isTruthy(s) }
    return false
  }
}
