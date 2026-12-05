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

public struct DebugLogWriter: Sendable {
  public static let maxFileBytes: Int64 = 4 * 1024 * 1024
  public static let maxFiles = 3
  private static let ioQueue = DispatchQueue(label: "com.lukou.DebugLog", qos: .utility)

  public let directoryURL: URL
  public let stem: String

  public init(
    directoryURL: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".lukou/logs/debug", isDirectory: true),
    stem: String
  ) {
    self.directoryURL = directoryURL
    self.stem = stem
  }

  /// Non-blocking fire-and-forget enqueue onto background serial queue (never blocks @MainActor).
  public func appendAsync<T: Encodable & Sendable>(_ records: [T]) {
    guard !records.isEmpty, DebugMode.isEnabled else { return }
    let dir = directoryURL, stem = stem
    Self.ioQueue.async {
      Self.writeSync(records, directoryURL: dir, stem: stem)
    }
  }

  public func append<T: Encodable>(_ records: [T]) {
    guard !records.isEmpty, DebugMode.isEnabled else { return }
    Self.writeSync(records, directoryURL: directoryURL, stem: stem)
  }

  private static func writeSync<T: Encodable>(_ records: [T], directoryURL: URL, stem: String) {
    do { try SecureFile.ensureDirectory(directoryURL) } catch { return }
    let encoder = JSONEncoder()
    var payload = Data()
    for rec in records {
      if let line = try? encoder.encode(rec) {
        payload.append(line)
        payload.append(0x0A)
      }
    }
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
