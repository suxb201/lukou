import Darwin
import Foundation

public enum DebugMode {
  public static let flagURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent(".lukou/debug")

  public static var isEnabled: Bool {
    FileManager.default.fileExists(atPath: flagURL.path)
  }

  public static func setEnabled(_ enabled: Bool) throws {
    if enabled {
      try SecureFile.write(Data("1\n".utf8), to: flagURL)
    } else if FileManager.default.fileExists(atPath: flagURL.path) {
      try FileManager.default.removeItem(at: flagURL)
    }
  }
}

public enum DebugSanitizer {
  public static func text(_ raw: String, maxLength: Int = 180) -> String {
    var out = ""
    out.reserveCapacity(min(raw.count, maxLength))
    for scalar in raw.unicodeScalars where out.count < maxLength {
      if scalar.value >= 0x20 && scalar.value != 0x7F {
        out.unicodeScalars.append(scalar)
      } else {
        out.append(" ")
      }
    }
    return out.trimmingCharacters(in: .whitespaces)
  }

  public static func isValidEventName(_ s: String) -> Bool {
    let bytes = Array(s.utf8)
    guard !bytes.isEmpty, bytes.count <= 48, bytes[0] >= 97, bytes[0] <= 122 else { return false }
    return bytes.allSatisfy { b in
      (b >= 97 && b <= 122) || (b >= 48 && b <= 57) || b == 46 || b == 95 || b == 45
    }
  }
}

private final class DebugLogCoalescer: @unchecked Sendable {
  private struct Bucket {
    let directoryURL: URL
    let stem: String
    var data: Data
    var timer: DispatchWorkItem?
  }

  static let shared = DebugLogCoalescer()
  static let flushThresholdBytes = 64 * 1024

  private let ioQueue = DispatchQueue(label: "com.lukou.DebugLog", qos: .utility)
  private var buckets: [String: Bucket] = [:]

  func enqueue<T: Encodable & Sendable>(
    _ records: [T],
    directoryURL: URL,
    stem: String,
    flushInterval: TimeInterval
  ) {
    ioQueue.async { [self] in
      let payload = DebugLogWriter.encodeLines(records)
      guard !payload.isEmpty else { return }
      let key = "\(directoryURL.path)\u{0}\(stem)"
      if var existing = buckets[key] {
        existing.data.append(payload)
        buckets[key] = existing
      } else {
        buckets[key] = Bucket(directoryURL: directoryURL, stem: stem, data: payload, timer: nil)
      }

      if let current = buckets[key], current.data.count >= Self.flushThresholdBytes || flushInterval <= 0 {
        flushLocked(key: key)
        return
      }

      if buckets[key]?.timer == nil {
        let item = DispatchWorkItem { [self] in
          flushLocked(key: key)
        }
        buckets[key]?.timer = item
        ioQueue.asyncAfter(deadline: .now() + flushInterval, execute: item)
      }
    }
  }

  func flushSync(directoryURL: URL, stem: String) {
    let key = "\(directoryURL.path)\u{0}\(stem)"
    ioQueue.sync { [self] in
      flushLocked(key: key)
    }
  }

  func flushAllSync() {
    ioQueue.sync { [self] in
      for key in Array(buckets.keys) {
        flushLocked(key: key)
      }
    }
  }

  private func flushLocked(key: String) {
    guard let bucket = buckets.removeValue(forKey: key) else { return }
    bucket.timer?.cancel()
    guard !bucket.data.isEmpty else { return }
    DebugLogWriter.writeRawSync(bucket.data, directoryURL: bucket.directoryURL, stem: bucket.stem)
  }
}

public struct DebugLogWriter: Sendable {
  public static let maxFileBytes: Int64 = 4 * 1024 * 1024
  public static let maxFiles = 3
  public static let defaultFlushInterval: TimeInterval = 1.0

  public let directoryURL: URL
  public let stem: String
  public let flushInterval: TimeInterval
  private let isEnabledCheck: @Sendable () -> Bool

  public init(
    directoryURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".lukou/logs/debug", isDirectory: true),
    stem: String,
    flushInterval: TimeInterval = DebugLogWriter.defaultFlushInterval,
    isEnabled: @escaping @Sendable () -> Bool = { DebugMode.isEnabled }
  ) {
    self.directoryURL = directoryURL
    self.stem = stem
    self.flushInterval = flushInterval
    self.isEnabledCheck = isEnabled
  }

  /// Non-blocking fire-and-forget enqueue onto a background serial queue with coalesced flushing.
  public func appendAsync<T: Encodable & Sendable>(_ records: [T]) {
    guard !records.isEmpty, isEnabledCheck() else { return }
    DebugLogCoalescer.shared.enqueue(records, directoryURL: directoryURL, stem: stem, flushInterval: flushInterval)
  }

  public func append<T: Encodable>(_ records: [T]) {
    guard !records.isEmpty, isEnabledCheck() else { return }
    let payload = Self.encodeLines(records)
    guard !payload.isEmpty else { return }
    Self.writeRawSync(payload, directoryURL: directoryURL, stem: stem)
  }

  public func flushSync() {
    DebugLogCoalescer.shared.flushSync(directoryURL: directoryURL, stem: stem)
  }

  public static func flushAllSync() {
    DebugLogCoalescer.shared.flushAllSync()
  }

  fileprivate static func encodeLines<T: Encodable>(_ records: [T]) -> Data {
    let encoder = JSONEncoder()
    var payload = Data()
    for rec in records {
      if let line = try? encoder.encode(rec) {
        payload.append(line)
        payload.append(0x0A)
      }
    }
    return payload
  }

  fileprivate static func writeRawSync(_ payload: Data, directoryURL: URL, stem: String) {
    do { try SecureFile.ensureDirectory(directoryURL) } catch { return }
    guard !payload.isEmpty else { return }

    let lockPath = directoryURL.appendingPathComponent(".\(stem).lock").path
    let lockFD = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard lockFD >= 0 else { return }
    defer { Darwin.close(lockFD) }
    while flock(lockFD, LOCK_EX) != 0 {
      if errno != EINTR { return }
    }
    defer { _ = flock(lockFD, LOCK_UN) }

    let logURL = directoryURL.appendingPathComponent("\(stem).jsonl")
    var st = stat()
    if stat(logURL.path, &st) == 0, st.st_size + Int64(payload.count) > maxFileBytes {
      for idx in stride(from: maxFiles - 1, through: 1, by: -1) {
        let src = idx == 1 ? logURL.path : directoryURL.appendingPathComponent("\(stem).\(idx - 1).jsonl").path
        let dst = directoryURL.appendingPathComponent("\(stem).\(idx).jsonl").path
        _ = Darwin.rename(src, dst)
      }
    }

    let fd = Darwin.open(logURL.path, O_CREAT | O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
    defer { Darwin.close(fd) }
    payload.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      var offset = 0
      while offset < raw.count {
        let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
        if n < 0 { if errno == EINTR { continue }; break }
        offset += n
      }
    }
  }
}

public struct RelayCloseDebugRecord: Encodable, Sendable {
  public let kind: String
  public let t: Double
  public let id: String
  public let host: String
  public let port: Int
  public let inbound: String
  public let process: String?
  public let rule: String?
  public let chain: [String]?
  public let bytesUp: Int64
  public let bytesDown: Int64
  public let ageMs: Int
  public let handshakeMs: Int?
  public let firstByteMs: Int?
  public let turnaroundMs: Int?
  public let closeReason: String
  public let upstreamError: String?

  public init(connection: RelayConnection) {
    let closedAt = connection.closedAt ?? Date()
    self.kind = "relay.close"
    self.t = closedAt.timeIntervalSince1970 * 1_000
    self.id = connection.id.uuidString
    self.host = DebugSanitizer.text(connection.displayHost, maxLength: 128)
    self.port = connection.port
    self.inbound = connection.inbound.rawValue
    self.process = connection.process.map { DebugSanitizer.text($0.name, maxLength: 64) }
    self.rule = connection.rule.map { DebugSanitizer.text($0, maxLength: 128) }
    self.chain = connection.chains.isEmpty
      ? nil
      : connection.chains.prefix(8).map { DebugSanitizer.text($0, maxLength: 64) }
    self.bytesUp = connection.bytesUp
    self.bytesDown = connection.bytesDown
    self.ageMs = Int((max(0, closedAt.timeIntervalSince(connection.startedAt)) * 1_000).rounded())
    self.handshakeMs = connection.connectedAt.map {
      Int((max(0, $0.timeIntervalSince(connection.startedAt)) * 1_000).rounded())
    }
    self.firstByteMs = connection.firstByteDuration.map { Int(($0 * 1_000).rounded()) }
    self.turnaroundMs = connection.turnaround.map { Int((max(0, $0.latest) * 1_000).rounded()) }
    self.closeReason = connection.closeReason?.debugCode ?? "unknown"
    self.upstreamError = connection.upstreamError.map { DebugSanitizer.text($0, maxLength: 180) }
  }
}

public struct ExtensionRequestDebugRecord: Encodable, Sendable {
  public let kind: String
  public let t: Double
  public let rid: String
  public let page: String?
  public let pageHost: String?
  public let tab: Int
  public let host: String
  public let type: String
  public let phase: String
  public let status: Int?
  public let error: String?
  public let method: String?
  public let path: String?
  public let durationMs: Int?
  public let fromCache: Bool?
}

public enum BrowserDebugRecordBuilder {
  public static func records(
    from batch: BrowserObservationBatch,
    pageHosts: [UUID: String] = [:]
  ) -> [ExtensionRequestDebugRecord] {
    var hostsByPage = pageHosts
    for page in batch.pages {
      hostsByPage[page.pageId] = page.host
    }
    return batch.events.map { event in
      let kind: String
      let timestampMs: Double
      let durationMs: Int?
      switch event.phase {
      case .pending:
        if event.statusCode != nil {
          kind = "req.headers"
          timestampMs = Double(batch.sentAt)
        } else {
          kind = "req.start"
          timestampMs = Double(event.startedAt)
        }
        durationMs = nil
      case .completed, .failed, .cancelled, .blocked:
        kind = "req.end"
        let end = event.endedAt ?? batch.sentAt
        timestampMs = Double(end)
        durationMs = Int(max(0, end - event.startedAt))
      }
      return ExtensionRequestDebugRecord(
        kind: kind,
        t: timestampMs,
        rid: event.id.uuidString,
        page: event.pageId?.uuidString,
        pageHost: event.pageId.flatMap { hostsByPage[$0] },
        tab: event.tabId,
        host: event.host,
        type: event.resourceType ?? "other",
        phase: event.phase.rawValue,
        status: event.statusCode,
        error: event.errorCode,
        method: event.method,
        path: event.path,
        durationMs: durationMs,
        fromCache: event.fromCache == true ? true : nil
      )
    }
  }
}

public struct RelayDebugRecord: Encodable, Sendable {
  public let ts: Int64
  public let event: String
  public let id: String?
  public let host: String?
  public let port: Int?
  public let detail: String?

  public init(event: String, id: UUID? = nil, host: String? = nil, port: Int? = nil, detail: String? = nil) {
    self.ts = Int64(Date().timeIntervalSince1970 * 1_000)
    self.event = event; self.id = id?.uuidString
    self.host = host.map { DebugSanitizer.text($0, maxLength: 128) }
    self.port = port
    self.detail = detail.map { DebugSanitizer.text($0, maxLength: 180) }
  }
}

public struct SmartDebugRecord: Encodable, Sendable {
  public let ts: Int64
  public let event: String
  public let host: String
  public let target: String?
  public let detail: String?

  public init(event: String, host: String, target: String? = nil, detail: String? = nil) {
    self.ts = Int64(Date().timeIntervalSince1970 * 1_000)
    self.event = event
    self.host = DebugSanitizer.text(host, maxLength: 128)
    self.target = target.map { DebugSanitizer.text($0, maxLength: 64) }
    self.detail = detail.map { DebugSanitizer.text($0, maxLength: 180) }
  }
}

public struct BrowserDebugEntry: Codable, Sendable {
  public var ts: Int64
  public var event: String
  public var host: String?
  public var detail: String?
}

public struct BrowserDebugBatch: Codable, Sendable {
  public var entries: [BrowserDebugEntry]

  public func validated() -> [BrowserDebugEntry] {
    entries.prefix(200).compactMap { item in
      guard DebugSanitizer.isValidEventName(item.event) else { return nil }
      return BrowserDebugEntry(
        ts: item.ts, event: item.event,
        host: item.host.map { DebugSanitizer.text($0, maxLength: 128) },
        detail: item.detail.map { DebugSanitizer.text($0, maxLength: 180) })
    }
  }
}
