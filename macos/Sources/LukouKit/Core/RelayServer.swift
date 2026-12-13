import Darwin
import Foundation
import Network

/// Local loopback TCP relay sitting in front of Mihomo's internal mixed port.
/// Fixes `.waiting(ECONNREFUSED)` FD leaks, `DispatchSemaphore` Swift thread-pool blocking,
/// half-close linger leaks, and eliminates mirror-image pump duplication.
public final class RelayServer: @unchecked Sendable {
  private let queue = DispatchQueue(label: "com.lukou.RelayServer", qos: .userInitiated)
  private let lock = NSLock()
  private var listener: NWListener?
  private var sessions: [UUID: ProxyRelaySession] = [:]
  private var publicPort: UInt16 = 0
  private var upstreamPort: UInt16 = 0
  private let ownerResolver: SocketOwnerResolver

  public let table: RelayConnectionTable
  public let origins = ClientConnectionOrigins()

  public init(relayDebugWriter: DebugLogWriter? = nil) {
    self.ownerResolver = SocketOwnerResolver(listeningPort: 0)
    if let relayDebugWriter {
      self.table = RelayConnectionTable(onClosed: { conn in
        guard !conn.displayHost.isEmpty || conn.isFailure else { return }
        relayDebugWriter.appendAsync([RelayCloseDebugRecord(connection: conn)])
      })
    } else {
      self.table = RelayConnectionTable()
    }
  }

  public func start(listeningOn port: UInt16, upstreamPort: UInt16) async throws {
    let newListener = try await makeReadyListener(port: port)
    let (oldListener, oldSessions): (NWListener?, [ProxyRelaySession]) = lock.withLock {
      let oldL = self.listener
      let oldS = Array(self.sessions.values)
      self.sessions.removeAll()
      self.listener = newListener
      self.publicPort = port
      self.upstreamPort = upstreamPort
      return (oldL, oldS)
    }

    ownerResolver.updateListeningPort(port)
    oldListener?.cancel()
    for s in oldSessions { s.cancel(reason: .relayStopped) }
  }

  public func updateUpstreamPort(_ newUpstreamPort: UInt16) {
    lock.withLock { self.upstreamPort = newUpstreamPort }
  }

  public func changePort(to newPort: UInt16) async throws {
    let alreadyRunning: Bool = lock.withLock {
      self.publicPort == newPort && self.listener != nil
    }
    if alreadyRunning { return }

    let newListener = try await makeReadyListener(port: newPort)
    let oldListener: NWListener? = lock.withLock {
      let oldL = self.listener
      self.listener = newListener
      self.publicPort = newPort
      return oldL
    }
    ownerResolver.updateListeningPort(newPort)
    oldListener?.cancel()
  }

  public func stop() {
    lock.lock()
    let l = listener; listener = nil
    let active = Array(sessions.values); sessions.removeAll()
    lock.unlock()
    l?.cancel()
    for s in active { s.cancel(reason: .relayStopped) }
    origins.clear()
  }

  public func closeSession(id: UUID) {
    lock.lock()
    let s = sessions[id]
    lock.unlock()
    s?.cancel(reason: .cancelled)
  }

  private func makeReadyListener(port: UInt16) async throws -> NWListener {
    let tcpOpts = NWProtocolTCP.Options()
    tcpOpts.noDelay = true
    let params = NWParameters(tls: nil, tcp: tcpOpts)
    params.allowLocalEndpointReuse = true
    params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)
    let listener = try NWListener(using: params)

    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
      final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private let cont: CheckedContinuation<Void, Error>
        init(_ cont: CheckedContinuation<Void, Error>) { self.cont = cont }
        func finish(_ result: Result<Void, Error>) {
          let shouldResume: Bool = lock.withLock {
            guard !done else { return false }
            done = true; return true
          }
          if shouldResume { cont.resume(with: result) }
        }
      }
      let gate = Gate(cont)

      listener.stateUpdateHandler = { [weak self] state in
        switch state {
        case .ready:
          gate.finish(.success(()))
        case .failed(let err):
          gate.finish(.failure(err))
          self?.handleListenerFailure(listener)
        case .cancelled:
          gate.finish(.failure(CoreDriverError.controllerUnavailable("本地中继监听已取消")))
        default: break
        }
      }
      listener.newConnectionHandler = { [weak self] conn in
        self?.accept(conn)
      }
      listener.start(queue: self.queue)

      self.queue.asyncAfter(deadline: .now() + .seconds(4)) {
        gate.finish(.failure(CoreDriverError.startupTimeout("本地端口 \(port) 启动超时")))
      }
    }
    return listener
  }

  private func handleListenerFailure(_ failed: NWListener) {
    lock.lock()
    if listener === failed { listener = nil }
    lock.unlock()
    failed.cancel()
  }

  private func accept(_ client: NWConnection) {
    lock.lock()
    let upPort = upstreamPort
    lock.unlock()
    guard upPort > 0 else { client.cancel(); return }

    let id = UUID()
    let clientPort = Self.extractPort(client.endpoint) ?? 0
    table.open(id: id, clientPort: clientPort)
    if clientPort > 0 {
      ownerResolver.resolve(clientPort: clientPort) { [weak self] identity in
        self?.table.annotate(id: id, process: identity)
      }
    }

    let session = ProxyRelaySession(
      id: id, client: client, upstreamPort: upPort,
      table: table, origins: origins,
      onClose: { [weak self] in
        self?.lock.lock(); self?.sessions.removeValue(forKey: id); self?.lock.unlock()
      })
    lock.lock(); sessions[id] = session; lock.unlock()
    session.start()
  }

  fileprivate static func extractPort(_ endpoint: NWEndpoint?) -> UInt16? {
    guard case .hostPort(_, let port) = endpoint else { return nil }
    return port.rawValue
  }
}

private final class ProxyRelaySession: @unchecked Sendable {
  private let id: UUID
  private let client: NWConnection
  private let upstream: NWConnection
  private let queue: DispatchQueue
  private let table: RelayConnectionTable
  private let origins: ClientConnectionOrigins
  private let onClose: @Sendable () -> Void

  private var closed = false
  private var clientReady = false
  private var upstreamReady = false
  private var clientFIN = false
  private var serverFIN = false
  private var firstFINFromClient: Bool?
  private var upstreamSourcePort: UInt16?
  private var lingerTimer: DispatchWorkItem?
  private static let readChunkSize = 256 * 1024

  init(
    id: UUID, client: NWConnection, upstreamPort: UInt16,
    table: RelayConnectionTable, origins: ClientConnectionOrigins,
    onClose: @escaping @Sendable () -> Void
  ) {
    self.id = id
    self.client = client
    self.queue = DispatchQueue(label: "com.lukou.Relay.\(id.uuidString.prefix(8))", qos: .userInitiated)
    let tcp = NWProtocolTCP.Options()
    tcp.noDelay = true
    tcp.connectionTimeout = 5
    let params = NWParameters(tls: nil, tcp: tcp)
    self.upstream = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: upstreamPort)!, using: params)
    self.table = table
    self.origins = origins
    self.onClose = onClose
  }

  private func beginIfBothReady() {
    guard clientReady && upstreamReady && !closed else { return }
    pump(from: client, to: upstream, fromClient: true)
    pump(from: upstream, to: client, fromClient: false)
  }

  func start() {
    client.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      switch state {
      case .ready:
        self.clientReady = true; self.beginIfBothReady()
      case .failed(let err):
        self.finish(reason: Self.isReset(err) ? .resetByClient : .clientClosed)
      case .waiting(let err):
        self.finish(reason: .connectFailed(err.localizedDescription))
      case .cancelled:
        self.finish(reason: .clientClosed)
      default: break
      }
    }

    upstream.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      switch state {
      case .ready:
        self.upstreamReady = true
        let srcPort = RelayServer.extractPort(self.upstream.currentPath?.localEndpoint)
        self.upstreamSourcePort = srcPort
        let now = Date()
        if let srcPort { self.origins.register(id: self.id, sourcePort: srcPort, at: now) }
        self.table.noteUpstreamConnected(id: self.id, sourcePort: srcPort, at: now)
        self.beginIfBothReady()
      // CRITICAL FIX: .waiting on loopback (ECONNREFUSED when Mihomo restarts) previously leaked FDs forever!
      case .waiting(let err):
        self.finish(reason: .connectFailed("本地核心拒绝连接：\(err.localizedDescription)"))
      case .failed(let err):
        if !self.upstreamReady {
          self.finish(reason: .connectFailed(err.localizedDescription))
        } else if self.clientFIN || self.serverFIN {
          let closer = self.firstFINFromClient ?? false
          self.finish(reason: closer ? .clientClosed : .upstreamClosed)
        } else if Self.isReset(err) {
          self.finish(reason: .resetByUpstream)
        } else {
          self.finish(reason: .upstreamClosed)
        }
      case .cancelled:
        self.finish(reason: .upstreamClosed)
      default: break
      }
    }

    client.start(queue: queue)
    upstream.start(queue: queue)
  }

  func cancel(reason: RelayCloseReason) {
    queue.async { [weak self] in self?.finish(reason: reason) }
  }

  private func pump(from source: NWConnection, to dest: NWConnection, fromClient: Bool) {
    guard !closed else { return }
    source.receive(minimumIncompleteLength: 1, maximumLength: Self.readChunkSize) { [weak self] data, _, isComplete, error in
      guard let self, !self.closed else { return }
      let now = Date()

      if let data, !data.isEmpty {
        if fromClient {
          self.table.noteClientBytes(id: self.id, data: data, at: now)
        } else {
          self.table.noteUpstreamBytes(id: self.id, data: data, at: now)
        }
        let final = isComplete && error == nil
        dest.send(content: data, contentContext: final ? .finalMessage : .defaultMessage, isComplete: true, completion: .contentProcessed { [weak self] sendErr in
          guard let self, !self.closed else { return }
          if let sendErr {
            self.finish(reason: fromClient ? (Self.isReset(sendErr) ? .resetByUpstream : .upstreamClosed) : .clientClosed)
            return
          }
          if final {
            self.handleEOF(fromClient: fromClient, dest: dest, sentFinal: true)
          } else {
            self.pump(from: source, to: dest, fromClient: fromClient)
          }
        })
        return
      }

      if let error {
        let reset = Self.isReset(error)
        self.finish(reason: fromClient ? (reset ? .resetByClient : .clientClosed) : (reset ? .resetByUpstream : .upstreamClosed))
        return
      }

      if isComplete {
        self.handleEOF(fromClient: fromClient, dest: dest, sentFinal: false)
      } else {
        self.pump(from: source, to: dest, fromClient: fromClient)
      }
    }
  }

  private func handleEOF(fromClient: Bool, dest: NWConnection, sentFinal: Bool) {
    guard !closed else { return }
    table.noteHalfClose(id: id, fromClient: fromClient)
    if firstFINFromClient == nil { firstFINFromClient = fromClient }
    if fromClient { clientFIN = true } else { serverFIN = true }

    let finalizeHalfClose: @Sendable () -> Void = { [weak self] in
      guard let self else { return }
      self.queue.async {
        guard !self.closed else { return }
        let closerIsClient = self.firstFINFromClient ?? fromClient
        if self.clientFIN && self.serverFIN {
          self.finish(reason: closerIsClient ? .clientClosed : .upstreamClosed)
        } else {
          self.lingerTimer?.cancel()
          let timer = DispatchWorkItem { [weak self = self] in
            self?.finish(reason: closerIsClient ? .clientClosed : .upstreamClosed)
          }
          self.lingerTimer = timer
          self.queue.asyncAfter(deadline: .now() + .seconds(10), execute: timer)
        }
      }
    }

    if sentFinal {
      finalizeHalfClose()
    } else {
      dest.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
        finalizeHalfClose()
      })
    }
  }

  private func finish(reason: RelayCloseReason) {
    guard !closed else { return }
    closed = true
    lingerTimer?.cancel(); lingerTimer = nil
    let now = Date()
    if let srcPort = upstreamSourcePort { origins.close(id: id, sourcePort: srcPort, at: now) }
    table.close(id: id, reason: reason, at: now)
    client.stateUpdateHandler = nil; upstream.stateUpdateHandler = nil
    client.cancel(); upstream.cancel()
    onClose()
  }

  private static func isReset(_ err: NWError) -> Bool {
    if case .posix(let code) = err { return code == .ECONNRESET || code == .EPIPE }
    return false
  }
}
