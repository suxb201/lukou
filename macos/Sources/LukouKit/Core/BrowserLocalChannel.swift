import Darwin
import Foundation

public enum BrowserLocalChannel {
  public static let socketURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".lukou/runtime/browser.sock")

  public static func exchange(
    _ request: BrowserBridgeRequest,
    socketURL: URL = Self.socketURL,
    timeoutSeconds: Int = 10
  ) throws -> BrowserObservationReply {
    let payload = try JSONEncoder().encode(request)
    return try exchangeRaw(payload, socketURL: socketURL, timeoutSeconds: timeoutSeconds)
  }

  public static func exchangeRaw(
    _ payload: Data,
    socketURL: URL = Self.socketURL,
    timeoutSeconds: Int = 10
  ) throws -> BrowserObservationReply {
    guard payload.count <= BrowserObservationContract.maxBatchBytes else {
      throw BrowserObservationError.messageTooLarge
    }
    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw BrowserObservationError.unavailable }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    defer { Darwin.close(fd) }

    var nosig: Int32 = 1
    _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
    var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = try makeAddress(socketURL)
    let rc = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard rc == 0 else { throw BrowserObservationError.bridgeDisconnected }

    try sendFrame(payload, to: fd)
    let replyData = try receiveFrame(from: fd)
    return try JSONDecoder().decode(BrowserObservationReply.self, from: replyData)
  }

  public static func sendFrame(_ payload: Data, to fd: Int32) throws {
    guard payload.count <= BrowserObservationContract.maxBatchBytes else {
      throw BrowserObservationError.messageTooLarge
    }
    var lenLE = UInt32(payload.count).littleEndian
    var frame = Data(bytes: &lenLE, count: 4)
    frame.append(payload)
    try frame.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      var written = 0
      while written < raw.count {
        let n = Darwin.send(fd, base.advanced(by: written), raw.count - written, 0)
        if n < 0 {
          if errno == EINTR { continue }
          throw BrowserObservationError.bridgeDisconnected
        }
        written += n
      }
    }
  }

  /// Single pre-allocated buffer receive (fixes quadratic buffer reallocation bug!).
  public static func receiveFrame(from fd: Int32) throws -> Data {
    let header = try readExact(4, from: fd)
    let length = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.load(as: UInt32.self))) }
    guard length > 0 else { throw BrowserObservationError.invalidMessage }
    guard length <= BrowserObservationContract.maxBatchBytes else {
      throw BrowserObservationError.messageTooLarge
    }
    return try readExact(length, from: fd)
  }

  private static func readExact(_ count: Int, from fd: Int32) throws -> Data {
    var buf = Data(count: count)
    try buf.withUnsafeMutableBytes { raw in
      guard let base = raw.baseAddress else { return }
      var offset = 0
      while offset < count {
        let n = Darwin.recv(fd, base.advanced(by: offset), count - offset, 0)
        if n < 0 {
          if errno == EINTR { continue }
          throw BrowserObservationError.bridgeDisconnected
        }
        if n == 0 { throw BrowserObservationError.bridgeDisconnected }
        offset += n
      }
    }
    return buf
  }

  fileprivate static func makeAddress(_ url: URL) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(url.path.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
      throw BrowserObservationError.invalidMessage
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
      for (i, b) in pathBytes.enumerated() { raw[i] = b }
      raw[pathBytes.count] = 0
    }
    return addr
  }
}

/// Non-blocking DispatchSource-driven Unix socket server with bounded GCD worker queue.
/// Fixes FD leaks on startup errors, close-during-accept UB, and Swift cooperative thread-pool starvation.
public final class BrowserObservationServer: @unchecked Sendable {
  public typealias Handler = @Sendable (BrowserBridgeRequest) async -> BrowserObservationReply

  private let socketURL: URL
  private let acceptQueue = DispatchQueue(label: "com.lukou.BrowserAccept", qos: .userInitiated)
  private let workerQueue = DispatchQueue(label: "com.lukou.BrowserWorker", qos: .userInitiated, attributes: .concurrent)
  private let workerLimit = DispatchSemaphore(value: 8)
  private let lock = NSLock()
  private var listenFD: Int32 = -1
  private var readSource: DispatchSourceRead?

  public init(socketURL: URL = BrowserLocalChannel.socketURL) {
    self.socketURL = socketURL
  }

  public func start(handler: @escaping Handler) throws {
    stop()
    try SecureFile.ensureDirectory(socketURL.deletingLastPathComponent())
    _ = Darwin.unlink(socketURL.path)

    let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw BrowserObservationError.unavailable }
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)

    var bound = false
    do {
      var addr = try BrowserLocalChannel.makeAddress(socketURL)
      let prevMask = Darwin.umask(0o177) // Create socket atomically with 0600 permissions
      let brc = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
      }
      _ = Darwin.umask(prevMask)
      guard brc == 0 else { throw BrowserObservationError.unavailable }
      bound = true
      guard Darwin.listen(fd, 16) == 0 else { throw BrowserObservationError.unavailable }
    } catch {
      Darwin.close(fd)
      if bound { _ = Darwin.unlink(socketURL.path) }
      throw error
    }

    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
    source.setEventHandler { [weak self] in
      self?.drainAccepts(fd: fd, handler: handler)
    }
    source.setCancelHandler {
      Darwin.close(fd)
    }

    lock.lock()
    self.listenFD = fd
    self.readSource = source
    lock.unlock()
    source.resume()
  }

  public func stop() {
    lock.lock()
    let source = readSource; readSource = nil
    listenFD = -1
    lock.unlock()
    source?.cancel()
    _ = Darwin.unlink(socketURL.path)
  }

  private func drainAccepts(fd: Int32, handler: @escaping Handler) {
    while true {
      let clientFD = Darwin.accept(fd, nil, nil)
      if clientFD < 0 { break }
      _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
      // CRITICAL on macOS/BSD: accept() inherits O_NONBLOCK from listenFD!
      // Clear O_NONBLOCK so recv/send honor SO_RCVTIMEO/SO_SNDTIMEO on multi-chunk (>8 KiB) AF_UNIX frames.
      let flags = fcntl(clientFD, F_GETFL, 0)
      if flags >= 0, (flags & O_NONBLOCK) != 0 {
        _ = fcntl(clientFD, F_SETFL, flags & ~O_NONBLOCK)
      }

      // Strict peer UID verification
      var euid: uid_t = 0, egid: gid_t = 0
      guard Darwin.getpeereid(clientFD, &euid, &egid) == 0, euid == Darwin.getuid() else {
        Darwin.close(clientFD); continue
      }

      var nosig: Int32 = 1
      _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
      var rtv = timeval(tv_sec: 10, tv_usec: 0)
      var stv = timeval(tv_sec: 3, tv_usec: 0)
      _ = setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &rtv, socklen_t(MemoryLayout<timeval>.size))
      _ = setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &stv, socklen_t(MemoryLayout<timeval>.size))

      workerQueue.async { [weak self] in
        guard let self else { Darwin.close(clientFD); return }
        self.workerLimit.wait()
        self.handleClient(clientFD, handler: handler)
      }
    }
  }

  private func handleClient(_ fd: Int32, handler: @escaping Handler) {
    let data: Data
    do {
      data = try BrowserLocalChannel.receiveFrame(from: fd)
    } catch {
      Darwin.close(fd)
      workerLimit.signal()
      return
    }

    guard let request = try? JSONDecoder().decode(BrowserBridgeRequest.self, from: data) else {
      let errReply = BrowserObservationReply(accepted: false, online: true, error: "invalid_message")
      if let raw = try? JSONEncoder().encode(errReply) { try? BrowserLocalChannel.sendFrame(raw, to: fd) }
      Darwin.close(fd)
      workerLimit.signal()
      return
    }

    Task { [weak self] in
      defer {
        Darwin.close(fd)
        self?.workerLimit.signal()
      }
      let reply = await handler(request)
      if let raw = try? JSONEncoder().encode(reply) {
        try? BrowserLocalChannel.sendFrame(raw, to: fd)
      }
    }
  }
}
