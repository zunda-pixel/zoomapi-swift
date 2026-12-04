// swift-tools-version: 6.4

import PackageDescription

let swiftSettings: [SwiftSetting] = [
  .enableUpcomingFeature("ExistentialAny"),
  .enableUpcomingFeature("InternalImportsByDefault"),
  .enableUpcomingFeature("MemberImportVisibility"),
  .enableUpcomingFeature("InferIsolatedConformances"),
  .enableUpcomingFeature("ImmutableWeakCaptures"),
  .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
  .defaultIsolation(nil),
  .strictMemorySafety(),
  .treatAllWarnings(as: .error),
]

let package = Package(
  name: "zoom-swift",
  platforms: [
    .iOS(.v27),
    .macOS(.v27),
  ],
  products: [
    .executable(name: "ZoomProbe", targets: ["ZoomProbe"]),
    .library(
      name: "ZoomAPI",
      targets: ["ZoomAPI"]
    ),
  ],
  dependencies: [
    .package(url: "https://github.com/vapor/jwt-kit.git", from: "5.9.1"),
    .package(url: "https://github.com/apple/swift-algorithms.git", from: "1.2.0"),
    .package(url: "https://github.com/apple/swift-async-algorithms.git", from: "1.0.0"),
    .package(url: "https://github.com/apple/swift-collections.git", from: "1.1.0"),
    .package(url: "https://github.com/apple/swift-http-types.git", from: "1.0.0"),
    .package(url: "https://github.com/fumoboy007/swift-retry.git", from: "0.2.4"),
    .package(url: "https://github.com/mtj0928/swift-async-operations.git", from: "0.5.0"),
    .package(url: "https://github.com/zunda-pixel/http-client.git", from: "0.5.0"),
    .package(url: "https://github.com/gohanlon/swift-memberwise-init-macro.git", from: "0.6.0"),
    .package(url: "https://github.com/compnerd/xylem.git", from: "0.0.1"),
  ],
  targets: [
    .executableTarget(name: "ZoomProbe", dependencies: ["ZoomAPI"], swiftSettings: swiftSettings),
    .target(
      name: "ZoomAPI",
      dependencies: [
        .product(name: "JWTKit", package: "jwt-kit"),
        .product(name: "Algorithms", package: "swift-algorithms"),
        .product(name: "AsyncAlgorithms", package: "swift-async-algorithms"),
        .product(name: "Collections", package: "swift-collections"),
        .product(name: "HTTPTypes", package: "swift-http-types"),
        .product(name: "HTTPTypesFoundation", package: "swift-http-types"),
        .product(name: "DMRetry", package: "swift-retry"),
        .product(name: "AsyncOperations", package: "swift-async-operations"),
        .product(name: "MemberwiseInit", package: "swift-memberwise-init-macro"),
        .product(name: "HTTPClient", package: "http-client"),
      ],
      swiftSettings: swiftSettings,
    ),
    .testTarget(
      name: "ZoomAPITests",
      dependencies: ["ZoomAPI"],
      swiftSettings: swiftSettings,
    ),
  ],
  swiftLanguageModes: [.v6]
)
