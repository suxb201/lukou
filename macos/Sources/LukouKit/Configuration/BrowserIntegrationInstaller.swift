import CryptoKit
import Foundation

public enum BrowserIntegrationTarget: String, CaseIterable, Identifiable, Sendable {
  case helium, chrome, chromium, edge, brave

  public var id: String { rawValue }
  public var displayName: String {
    switch self {
    case .helium: "Helium"; case .chrome: "Chrome"; case .chromium: "Chromium"
    case .edge: "Edge"; case .brave: "Brave"
    }
  }

  public var nativeMessagingDirectory: URL {
    let appSupport = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support", isDirectory: true)
    let rel: String = switch self {
    case .helium: "net.imput.helium/NativeMessagingHosts"
    case .chrome: "Google/Chrome/NativeMessagingHosts"
    case .chromium: "Chromium/NativeMessagingHosts"
    case .edge: "Microsoft Edge/NativeMessagingHosts"
    case .brave: "BraveSoftware/Brave-Browser/NativeMessagingHosts"
    }
    return appSupport.appendingPathComponent(rel, isDirectory: true)
  }
}

public enum BrowserExtensionBuild {
  public static let files = [
    "manifest.json", "core.mjs", "icon.mjs", "request-summary.mjs",
    "background.mjs", "popup.html", "popup.css", "popup.mjs", "video-watch.js",
  ]
  public static let iconFiles = ["icons/brand-16.png", "icons/brand-32.png", "icons/brand-48.png", "icons/brand-128.png"]

  public static func computeBuildID(in directory: URL) -> String {
    var hasher = SHA256()
    for rel in files + iconFiles {
      let url = directory.appendingPathComponent(rel)
      if let data = try? Data(contentsOf: url) {
        hasher.update(data: Data(rel.utf8))
        hasher.update(data: data)
      }
    }
    return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
  }

  public static func installedID(
    baseDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".lukou/browser", isDirectory: true)
  ) -> String? {
    let url = baseDirectory.appendingPathComponent("extension/build-id.mjs")
    guard let text = try? String(contentsOf: url, encoding: .utf8),
      let range = text.range(of: #"BUILD_ID = "[0-9a-f]{8,64}""#, options: .regularExpression)
    else { return nil }
    return String(text[range].dropFirst("BUILD_ID = \"".count).dropLast())
  }
}

public struct BrowserIntegrationInstallResult: Equatable, Sendable {
  public var extensionDirectory: URL
  public var helperURL: URL
  public var manifestURLs: [URL]
  public var buildID: String
}

public enum BrowserIntegrationInstaller {
  public static let hostName = BrowserObservationContract.hostName

  public static func install(
    appBundleURL: URL,
    targets: [BrowserIntegrationTarget] = BrowserIntegrationTarget.allCases,
    extensionOriginIDs: [String] = [],
    baseDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".lukou/browser", isDirectory: true)
  ) throws -> BrowserIntegrationInstallResult {
    let fm = FileManager.default
    let bundledExt = appBundleURL.appendingPathComponent("Contents/Resources/browser-extension", isDirectory: true)
    let bundledHelper = appBundleURL.appendingPathComponent("Contents/MacOS/LukouBrowserHost")
    guard fm.fileExists(atPath: bundledExt.path), fm.fileExists(atPath: bundledHelper.path) else {
      throw BrowserObservationError.unavailable
    }

    try SecureFile.ensureDirectory(baseDirectory)
    let extDir = baseDirectory.appendingPathComponent("extension", isDirectory: true)
    try SecureFile.ensureDirectory(extDir)
    let iconsDir = extDir.appendingPathComponent("icons", isDirectory: true)
    try SecureFile.ensureDirectory(iconsDir)

    for rel in BrowserExtensionBuild.files + BrowserExtensionBuild.iconFiles {
      let src = bundledExt.appendingPathComponent(rel)
      guard fm.fileExists(atPath: src.path) else {
        if BrowserExtensionBuild.files.contains(rel) { throw BrowserObservationError.unavailable }
        continue
      }
      let dst = extDir.appendingPathComponent(rel)
      let data = try Data(contentsOf: src)
      try data.write(to: dst, options: .atomic)
    }

    let buildID = BrowserExtensionBuild.computeBuildID(in: extDir)
    try "export const BUILD_ID = \"\(buildID)\";\n".data(using: .utf8)?
      .write(to: extDir.appendingPathComponent("build-id.mjs"), options: .atomic)

    // Atomic 0700 helper install (no TOCTOU world-readable/executable window)
    let helperURL = baseDirectory.appendingPathComponent("LukouBrowserHost")
    let helperData = try Data(contentsOf: bundledHelper)
    try SecureFile.write(helperData, to: helperURL, mode: 0o700)

    let origins: [String] = extensionOriginIDs.isEmpty
      ? ["chrome-extension://\(BrowserObservationContract.extensionID)/"]
      : extensionOriginIDs.map { $0.hasPrefix("chrome-extension://") ? $0 : "chrome-extension://\($0)/" }

    let manifestObj: [String: Any] = [
      "name": hostName,
      "description": "路口（Lukou）本地浏览器请求观察与路由控制桥接",
      "path": helperURL.path,
      "type": "stdio",
      "allowed_origins": origins,
    ]
    let manifestData = try JSONSerialization.data(
      withJSONObject: manifestObj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])

    var manifestURLs: [URL] = []
    for target in targets {
      let dir = target.nativeMessagingDirectory
      if fm.fileExists(atPath: dir.deletingLastPathComponent().path) {
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let manifestFile = dir.appendingPathComponent("\(hostName).json")
        try? manifestData.write(to: manifestFile, options: .atomic)
        manifestURLs.append(manifestFile)
      }
    }

    return BrowserIntegrationInstallResult(
      extensionDirectory: extDir, helperURL: helperURL, manifestURLs: manifestURLs, buildID: buildID)
  }
}
