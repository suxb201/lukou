import Darwin
import Foundation

public enum SecureFile {
  public static func ensureDirectory(_ url: URL) throws {
    let fm = FileManager.default
    if !fm.fileExists(atPath: url.path) {
      try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
  }

  /// Writes `data` atomically with strict POSIX permissions from creation (zero 0644 window).
  public static func write(_ data: Data, to url: URL, mode: mode_t = 0o600) throws {
    let dir = url.deletingLastPathComponent()
    try ensureDirectory(dir)
    let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
    let fd = Darwin.open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    var succeeded = false
    defer {
      Darwin.close(fd)
      if !succeeded { _ = Darwin.unlink(tmp.path) }
    }
    try data.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      var written = 0
      while written < raw.count {
        let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
        if n < 0 {
          if errno == EINTR { continue }
          throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        written += n
      }
    }
    _ = Darwin.fchmod(fd, mode)
    guard Darwin.rename(tmp.path, url.path) == 0 else {
      throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    succeeded = true
  }
}
