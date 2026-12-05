import Foundation

public enum ProxyProtocolKind: String, CaseIterable, Codable, Sendable {
  case socks5 = "SOCKS5", shadowsocks = "Shadowsocks", shadowsocksR = "ShadowsocksR"
  case trojan = "Trojan", anyTLS = "AnyTLS", vless = "VLESS", vmess = "VMess"
  case hysteria2 = "Hysteria2", tuic = "TUIC"

  public var defaultPort: Int {
    switch self {
    case .socks5: 1080
    case .shadowsocks, .shadowsocksR: 8388
    default: 443
    }
  }

  public var shortName: String {
    switch self {
    case .shadowsocks: "SS"
    case .shadowsocksR: "SSR"
    case .hysteria2: "Hy2"
    default: rawValue
    }
  }
}

public enum TransportKind: String, CaseIterable, Codable, Sendable {
  case tcp, webSocket = "ws", grpc, http, http2 = "h2", xHTTP = "xhttp"
}

public struct TransportOptions: Codable, Equatable, Sendable {
  public var kind: TransportKind
  public var path: String?
  public var host: String?
  public var serviceName: String?

  public init(kind: TransportKind = .tcp, path: String? = nil, host: String? = nil, serviceName: String? = nil) {
    self.kind = kind; self.path = path; self.host = host; self.serviceName = serviceName
  }
}

public struct TLSOptions: Codable, Equatable, Sendable {
  public var enabled: Bool
  public var serverName: String?
  public var alpn: [String]
  public var allowInsecure: Bool
  public var fingerprint: String?
  public var certificateFingerprint: String?

  public init(
    enabled: Bool = true, serverName: String? = nil, alpn: [String] = [],
    allowInsecure: Bool = false, fingerprint: String? = nil, certificateFingerprint: String? = nil
  ) {
    self.enabled = enabled; self.serverName = serverName; self.alpn = alpn
    self.allowInsecure = allowInsecure; self.fingerprint = fingerprint
    self.certificateFingerprint = certificateFingerprint
  }
}

public struct RealityOptions: Codable, Equatable, Sendable {
  public var publicKey: String
  public var shortID: String?

  public init(publicKey: String, shortID: String? = nil) {
    self.publicKey = publicKey; self.shortID = shortID
  }
}

public struct ProxyNode: Identifiable, Codable, Equatable, Sendable {
  public var id: UUID
  public var name: String
  public var kind: ProxyProtocolKind
  public var server: String
  public var port: Int
  public var secret: String
  public var username: String?
  public var cipher: String?
  public var alterID: Int?
  public var flow: String?
  public var packetEncoding: String?
  public var supportsUDP: Bool
  public var transport: TransportOptions
  public var tls: TLSOptions?
  public var reality: RealityOptions?
  public var obfuscation: String?
  public var obfuscationPassword: String?
  public var legacyProtocol: String?
  public var legacyProtocolParam: String?
  public var obfuscationParam: String?
  public var plugin: String?
  public var pluginOptions: [String: String]
  public var congestionController: String?
  public var udpRelayMode: String?
  public var token: String?
  public var portRange: String?
  public var upMbps: Int?
  public var downMbps: Int?
  public var rawSource: String?

  public init(
    id: UUID = UUID(), name: String, kind: ProxyProtocolKind, server: String, port: Int,
    secret: String = "", username: String? = nil, cipher: String? = nil, alterID: Int? = nil,
    flow: String? = nil, packetEncoding: String? = nil, supportsUDP: Bool = true,
    transport: TransportOptions = TransportOptions(), tls: TLSOptions? = nil,
    reality: RealityOptions? = nil, obfuscation: String? = nil, obfuscationPassword: String? = nil,
    legacyProtocol: String? = nil, legacyProtocolParam: String? = nil, obfuscationParam: String? = nil,
    plugin: String? = nil, pluginOptions: [String: String] = [:],
    congestionController: String? = nil, udpRelayMode: String? = nil, token: String? = nil,
    portRange: String? = nil, upMbps: Int? = nil, downMbps: Int? = nil, rawSource: String? = nil
  ) {
    self.id = id; self.name = name; self.kind = kind; self.server = server; self.port = port
    self.secret = secret; self.username = username; self.cipher = cipher; self.alterID = alterID
    self.flow = flow; self.packetEncoding = packetEncoding; self.supportsUDP = supportsUDP
    self.transport = transport; self.tls = tls; self.reality = reality
    self.obfuscation = obfuscation; self.obfuscationPassword = obfuscationPassword
    self.legacyProtocol = legacyProtocol; self.legacyProtocolParam = legacyProtocolParam
    self.obfuscationParam = obfuscationParam; self.plugin = plugin; self.pluginOptions = pluginOptions
    self.congestionController = congestionController; self.udpRelayMode = udpRelayMode
    self.token = token; self.portRange = portRange; self.upMbps = upMbps; self.downMbps = downMbps
    self.rawSource = rawSource
  }

  public var endpointDescription: String {
    server.contains(":") && !server.hasPrefix("[") ? "[\(server)]:\(port)" : "\(server):\(port)"
  }

  public var hasTLS: Bool {
    if reality != nil { return true }
    if let tls { return tls.enabled }
    return kind == .trojan || kind == .anyTLS || kind == .hysteria2 || kind == .tuic
  }
}
