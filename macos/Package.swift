// swift-tools-version: 6.0

import PackageDescription

let package = Package(
  name: "Lukou",
  platforms: [
    .macOS(.v14)
  ],
  products: [
    .library(name: "LukouKit", targets: ["LukouKit"]),
    .executable(name: "Lukou", targets: ["Lukou"]),
    .executable(name: "LukouBrowserHost", targets: ["LukouBrowserHost"]),
  ],
  targets: [
    .target(name: "LukouKit"),
    .executableTarget(
      name: "Lukou",
      dependencies: ["LukouKit"]
    ),
    .executableTarget(name: "LukouBrowserHost", dependencies: ["LukouKit"]),
    .testTarget(name: "LukouKitTests", dependencies: ["LukouKit"]),
  ]
)
