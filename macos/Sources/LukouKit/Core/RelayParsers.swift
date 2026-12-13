import Foundation

// MARK: - Zero-Copy ByteCursor & TLS Sniffer

public struct ByteCursor {
  private let data: Data
  public private(set) var offset: Int
  public init(_ data: Data) { self.data = data; self.offset = data.startIndex }
  public var remaining: Int { data.endIndex - offset }
  public mutating func u8() -> UInt8? { guard remaining >= 1 else { return nil }; defer { offset += 1 }; return data[offset] }
  public mutating func u16() -> UInt16? { guard remaining >= 2 else { return nil }; defer { offset += 2 }; return (UInt16(data[offset]) << 8) | UInt16(data[offset + 1]) }
  public mutating func u24() -> Int? { guard remaining >= 3 else { return nil }; defer { offset += 3 }; return (Int(data[offset]) << 16) | (Int(data[offset + 1]) << 8) | Int(data[offset + 2]) }
  public mutating func skip(_ n: Int) -> Bool { guard n >= 0, remaining >= n else { return false }; offset += n; return true }
  public mutating func slice(_ n: Int) -> Data? { guard n >= 0, remaining >= n else { return nil }; defer { offset += n }; return data[offset..<(offset + n)] }
}

public struct TLSHandshakeReader: Sendable {
  private let expectedType: UInt8
  private var records = Data(), handshake = Data(), done = false
  private static let maxBuffer = 64 * 1024

  public init(expectingClientHello: Bool) { self.expectedType = expectingClientHello ? 1 : 2 }

  public mutating func feed(_ chunk: Data) -> Data? {
    guard !done, !chunk.isEmpty else { return nil }
    if records.count + chunk.count > Self.maxBuffer { reset(); return nil }
    records.append(chunk)
    while records.count >= 5 {
      guard records[records.startIndex] == 22 else { reset(); return nil }
      let len = (Int(records[records.startIndex + 3]) << 8) | Int(records[records.startIndex + 4])
      guard len > 0, len <= 18_432 else { reset(); return nil }
      guard records.count >= 5 + len else { return nil }
      let payload = records[(records.startIndex + 5)..<(records.startIndex + 5 + len)]
      records.removeFirst(5 + len)
      if handshake.count + payload.count > Self.maxBuffer { reset(); return nil }
      handshake.append(payload)
      if handshake.count >= 4 {
        let mLen = (Int(handshake[handshake.startIndex + 1]) << 16) | (Int(handshake[handshake.startIndex + 2]) << 8) | Int(handshake[handshake.startIndex + 3])
        guard handshake[handshake.startIndex] == expectedType, mLen > 0, mLen <= Self.maxBuffer else { reset(); return nil }
        if handshake.count >= 4 + mLen {
          let result = Data(handshake[handshake.startIndex..<(handshake.startIndex + 4 + mLen)])
          reset() // Free handshake buffers immediately
          return result
        }
      }
    }
    return nil
  }

  private mutating func reset() { done = true; records.removeAll(keepingCapacity: false); handshake.removeAll(keepingCapacity: false) }
}

public enum TLSHelloParser {
  public static func parseClientHello(_ msg: Data) -> (sni: String?, alpn: [String], tls13: Bool)? {
    var c = ByteCursor(msg)
    guard c.u8() == 1, c.u24() != nil, c.skip(34),
      let sid = c.u8(), c.skip(Int(sid)),
      let cs = c.u16(), c.skip(Int(cs)),
      let comp = c.u8(), c.skip(Int(comp))
    else { return nil }
    guard let extTotal = c.u16(), let extSlice = c.slice(Int(extTotal)) else { return (nil, [], false) }
    var ec = ByteCursor(extSlice), sni: String?, alpn: [String] = [], tls13 = false
    while ec.remaining >= 4 {
      guard let t = ec.u16(), let l = ec.u16(), let body = ec.slice(Int(l)) else { break }
      var bc = ByteCursor(body)
      if t == 0x0000, bc.u16() != nil, bc.u8() == 0, let nl = bc.u16(), let raw = bc.slice(Int(nl)) {
        sni = String(data: raw, encoding: .utf8)
      } else if t == 0x0010, let ll = bc.u16(), let ld = bc.slice(Int(ll)) {
        var ac = ByteCursor(ld)
        while let pl = ac.u8(), let p = ac.slice(Int(pl)), let s = String(data: p, encoding: .utf8) { alpn.append(s) }
      } else if t == 0x002B, let ll = bc.u8(), let ld = bc.slice(Int(ll)) {
        var vc = ByteCursor(ld)
        while let v = vc.u16() { if v == 0x0304 { tls13 = true } }
      }
    }
    return (sni, alpn, tls13)
  }

  public static func parseServerHello(_ msg: Data) -> (version: String, alpn: String?)? {
    var c = ByteCursor(msg)
    guard c.u8() == 2, c.u24() != nil, let legacy = c.u16(), c.skip(32),
      let sid = c.u8(), c.skip(Int(sid) + 3)
    else { return nil }
    var ver = versionName(legacy), alpn: String?
    if let extTotal = c.u16(), let extSlice = c.slice(Int(extTotal)) {
      var ec = ByteCursor(extSlice)
      while ec.remaining >= 4 {
        guard let t = ec.u16(), let l = ec.u16(), let body = ec.slice(Int(l)) else { break }
        var bc = ByteCursor(body)
        if t == 0x002B, let v = bc.u16() { ver = versionName(v) }
        if t == 0x0010, bc.u16() != nil, let pl = bc.u8(), let raw = bc.slice(Int(pl)) { alpn = String(data: raw, encoding: .utf8) }
      }
    }
    return (ver, alpn)
  }

  private static func versionName(_ v: UInt16) -> String {
    switch v { case 0x0304: "TLS 1.3"; case 0x0303: "TLS 1.2"; case 0x0302: "TLS 1.1"; case 0x0301: "TLS 1.0"; default: String(format: "0x%04x", v) }
  }
}

// MARK: - Inbound Handshake Parser (HTTP CONNECT / HTTP / SOCKS5)

public struct InboundEndpoint: Equatable, Sendable {
  public let inbound: InboundProtocol, host: String, port: Int, isTunnel: Bool, isWebSocketUpgrade: Bool
}

public struct RelayProtocolObserver: Sendable {
  private enum Phase { case undecided, httpHeaders, socksGreeting, socksAuth, socksRequest, opaque }
  private enum UpstreamHandshake { case none, connectReply, socksMethod, socksAuth, socksReply }
  private var phase: Phase = .undecided
  private var upstreamHandshake: UpstreamHandshake = .none
  private var buffer = Data(), serverBuffer = Data()
  private var detectedTunnel = false
  private static let maxHeaderBytes = 64 * 1024
  private static let crlfcrlf = Data([13, 10, 13, 10])

  public init() {}
  public var isOpaqueTunnel: Bool { detectedTunnel }
  public var isHandshakingProxy: Bool { upstreamHandshake != .none }

  public mutating func observeClient(_ data: Data) -> InboundEndpoint? {
    guard !data.isEmpty, phase != .opaque else { return nil }
    if buffer.count + data.count > Self.maxHeaderBytes {
      phase = .opaque; buffer.removeAll(keepingCapacity: false); return nil
    }
    buffer.append(data)

    while !buffer.isEmpty {
      switch phase {
      case .undecided:
        let b = buffer[buffer.startIndex]
        if b == 0x05 {
          phase = .socksGreeting
          upstreamHandshake = .socksMethod
        } else if b >= 65 && b <= 90 {
          phase = .httpHeaders
        } else {
          phase = .opaque; buffer.removeAll(keepingCapacity: false); return nil
        }

      case .socksGreeting:
        guard buffer.count >= 2 else { return nil }
        let n = Int(buffer[buffer.startIndex + 1])
        guard buffer.count >= 2 + n else { return nil }
        let methods = buffer[(buffer.startIndex + 2)..<(buffer.startIndex + 2 + n)]
        buffer.removeFirst(2 + n)
        phase = (methods.contains(0x02) && !methods.contains(0x00)) ? .socksAuth : .socksRequest

      case .socksAuth:
        guard buffer.count >= 2 else { return nil }
        let ulen = Int(buffer[buffer.startIndex + 1])
        guard buffer.count >= 3 + ulen else { return nil }
        let plen = Int(buffer[buffer.startIndex + 2 + ulen])
        guard buffer.count >= 3 + ulen + plen else { return nil }
        buffer.removeFirst(3 + ulen + plen)
        phase = .socksRequest

      case .socksRequest:
        guard buffer.count >= 4 else { return nil }
        guard buffer[buffer.startIndex] == 0x05 else { phase = .opaque; buffer.removeAll(keepingCapacity: false); return nil }
        guard let (host, port, total) = parseSOCKSAddress(atyp: buffer[buffer.startIndex + 3], from: buffer, offset: 4) else { return nil }
        buffer.removeFirst(total)
        phase = .opaque; buffer.removeAll(keepingCapacity: false)
        return InboundEndpoint(inbound: .socks5, host: host, port: port, isTunnel: true, isWebSocketUpgrade: false)

      case .httpHeaders:
        guard let range = buffer.range(of: Self.crlfcrlf) else { return nil }
        let text = String(data: buffer[buffer.startIndex..<range.lowerBound], encoding: .utf8) ?? ""
        phase = .opaque; buffer.removeAll(keepingCapacity: false)
        let lines = text.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let method = parts[0].uppercased(), target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
          if let colon = line.firstIndex(of: ":") {
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[k] = headers[k].map { "\($0), \(v)" } ?? v
          }
        }
        let isWS = method == "GET" && (headers["connection"] ?? "").lowercased().contains("upgrade")
          && (headers["upgrade"] ?? "").lowercased().contains("websocket")

        if method == "CONNECT" {
          let (host, port) = parseAuthority(target, fallback: headers["host"], defaultPort: 443)
          upstreamHandshake = .connectReply
          return InboundEndpoint(inbound: .httpConnect, host: host, port: port, isTunnel: true, isWebSocketUpgrade: false)
        }
        let (host, port) = parseForwardTarget(target, hostHeader: headers["host"])
        if isWS { detectedTunnel = true }
        return InboundEndpoint(inbound: .httpForward, host: host, port: port, isTunnel: false, isWebSocketUpgrade: isWS)

      case .opaque:
        return nil
      }
    }
    return nil
  }

  /// Strips local proxy handshake replies (SOCKS5 method/auth/connect and HTTP CONNECT 200)
  /// so `targetPayload` contains ONLY real bytes received from the remote target server.
  public mutating func observeUpstream(_ data: Data) -> (tunnelReady: Bool, rejectedReason: String?, targetPayload: Data?) {
    guard !data.isEmpty else { return (false, nil, nil) }
    if detectedTunnel || upstreamHandshake == .none {
      return (false, nil, data)
    }
    if serverBuffer.count + data.count > 8_192 {
      upstreamHandshake = .none; serverBuffer.removeAll(keepingCapacity: false); return (false, nil, nil)
    }
    serverBuffer.append(data)

    switch upstreamHandshake {
    case .none:
      return (false, nil, data)

    case .connectReply:
      guard let range = serverBuffer.range(of: Self.crlfcrlf) else { return (false, nil, nil) }
      let head = String(data: serverBuffer[serverBuffer.startIndex..<range.lowerBound], encoding: .utf8) ?? ""
      let leftover = Data(serverBuffer[range.upperBound...])
      serverBuffer.removeAll(keepingCapacity: false); upstreamHandshake = .none
      let first = head.components(separatedBy: "\r\n").first ?? ""
      let code = first.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
      if (200...299).contains(code) {
        detectedTunnel = true
        return (true, nil, leftover.isEmpty ? nil : leftover)
      }
      return (false, first.isEmpty ? "HTTP \(code)" : first, nil)

    case .socksMethod, .socksAuth, .socksReply:
      while true {
        switch upstreamHandshake {
        case .socksMethod:
          guard serverBuffer.count >= 2 else { return (false, nil, nil) }
          guard serverBuffer[serverBuffer.startIndex] == 0x05 else {
            upstreamHandshake = .none; serverBuffer.removeAll(keepingCapacity: false)
            return (false, "SOCKS5 协议版本异常", nil)
          }
          let m = serverBuffer[serverBuffer.startIndex + 1]
          serverBuffer.removeFirst(2)
          if m == 0xFF {
            upstreamHandshake = .none; serverBuffer.removeAll(keepingCapacity: false)
            return (false, "SOCKS5 无支持认证方式", nil)
          }
          upstreamHandshake = (m == 0x02) ? .socksAuth : .socksReply

        case .socksAuth:
          guard serverBuffer.count >= 2 else { return (false, nil, nil) }
          let status = serverBuffer[serverBuffer.startIndex + 1]
          serverBuffer.removeFirst(2)
          if status != 0x00 {
            upstreamHandshake = .none; serverBuffer.removeAll(keepingCapacity: false)
            return (false, "SOCKS5 认证失败", nil)
          }
          upstreamHandshake = .socksReply

        case .socksReply:
          guard serverBuffer.count >= 4 else { return (false, nil, nil) }
          guard serverBuffer[serverBuffer.startIndex] == 0x05 else {
            upstreamHandshake = .none; serverBuffer.removeAll(keepingCapacity: false)
            return (false, "SOCKS5 响应异常", nil)
          }
          let rep = serverBuffer[serverBuffer.startIndex + 1]
          guard let (_, _, total) = parseSOCKSAddress(atyp: serverBuffer[serverBuffer.startIndex + 3], from: serverBuffer, offset: 4) else {
            return (false, nil, nil)
          }
          let leftover = Data(serverBuffer[(serverBuffer.startIndex + total)...])
          serverBuffer.removeAll(keepingCapacity: false); upstreamHandshake = .none
          if rep == 0x00 {
            detectedTunnel = true
            return (true, nil, leftover.isEmpty ? nil : leftover)
          }
          return (false, "SOCKS5 拒绝（0x\(String(rep, radix: 16))）", nil)

        default:
          return (false, nil, nil)
        }
      }
    }
  }

  private func parseSOCKSAddress(atyp: UInt8, from d: Data, offset: Int) -> (String, Int, Int)? {
    let b = d.startIndex + offset
    switch atyp {
    case 0x01:
      guard d.count >= offset + 6 else { return nil }
      return ("\(d[b]).\(d[b+1]).\(d[b+2]).\(d[b+3])", (Int(d[b+4]) << 8) | Int(d[b+5]), offset + 6)
    case 0x03:
      guard d.count >= offset + 1 else { return nil }
      let dl = Int(d[b]); guard d.count >= offset + 3 + dl else { return nil }
      return (String(data: d[(b+1)..<(b+1+dl)], encoding: .utf8) ?? "", (Int(d[b+1+dl]) << 8) | Int(d[b+2+dl]), offset + 3 + dl)
    case 0x04:
      guard d.count >= offset + 18 else { return nil }
      var a = in6_addr(); _ = withUnsafeMutableBytes(of: &a) { d[b..<(b+16)].copyBytes(to: $0) }
      var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
      let host = inet_ntop(AF_INET6, &a, &buf, socklen_t(INET6_ADDRSTRLEN)).map { String(cString: $0) } ?? ""
      return (host, (Int(d[b+16]) << 8) | Int(d[b+17]), offset + 18)
    default: return nil
    }
  }

  private func parseAuthority(_ auth: String, fallback: String?, defaultPort: Int) -> (String, Int) {
    let s = auth.isEmpty ? (fallback ?? "") : auth
    if s.hasPrefix("["), let close = s.firstIndex(of: "]") {
      let rest = s[s.index(after: close)...]
      return (String(s[s.index(after: s.startIndex)..<close]), rest.hasPrefix(":") ? (Int(rest.dropFirst()) ?? defaultPort) : defaultPort)
    }
    if let colon = s.lastIndex(of: ":"), let port = Int(s[s.index(after: colon)...]) { return (String(s[..<colon]), port) }
    if !s.isEmpty { return (s, defaultPort) }
    return fallback.map { parseAuthority($0, fallback: nil, defaultPort: defaultPort) } ?? ("", defaultPort)
  }

  private func parseForwardTarget(_ target: String, hostHeader: String?) -> (String, Int) {
    if let u = URL(string: target), let h = u.host, !h.isEmpty {
      return (IPAddress.stripBrackets(h), u.port ?? (u.scheme?.lowercased() == "https" ? 443 : 80))
    }
    return parseAuthority(hostHeader ?? "", fallback: nil, defaultPort: 80)
  }
}
