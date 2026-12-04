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

#if os(Linux)
  let codecTargets: [Target] = [
    .systemLibrary(name: "CZlib", pkgConfig: "zlib", providers: [.apt(["zlib1g-dev"])]),
    .systemLibrary(
      name: "CCodecLibraries", pkgConfig: "libavcodec",
      providers: [.apt(["libavcodec-dev", "libavutil-dev", "libswscale-dev"])]),
    .systemLibrary(name: "COpus", pkgConfig: "opus", providers: [.apt(["libopus-dev"])]),
    .target(
      name: "CNativeCodecs", dependencies: ["CCodecLibraries", "COpus"],
      linkerSettings: [
        .linkedLibrary("avcodec"), .linkedLibrary("avutil"), .linkedLibrary("swscale"),
        .linkedLibrary("opus"),
      ]),
  ]
  let codecDependencies: [Target.Dependency] = ["CNativeCodecs"]
  let compressionDependencies: [Target.Dependency] = ["CZlib"]
#else
  let codecTargets: [Target] = []
  let codecDependencies: [Target.Dependency] = []
  let compressionDependencies: [Target.Dependency] = []
#endif

let package = Package(
  name: "zoom-swift",
  platforms: [
    .iOS(.v27),
    .macOS(.v27),
  ],
  products: [
    .executable(name: "ZoomProbe", targets: ["ZoomProbe"]),
    .library(name: "ZoomMedia", targets: ["ZoomMedia"]),
    .executable(name: "ZoomMediaProbe", targets: ["ZoomMediaProbe"]),
    .library(
      name: "ZoomAPI",
      targets: ["ZoomAPI"]
    ),
  ],
  dependencies: [
    .package(url: "https://github.com/vapor/websocket-kit.git", exact: "2.16.2"),
    .package(url: "https://github.com/apple/swift-nio.git", from: "2.105.3"),
    .package(
      url: "https://github.com/zunda-pixel/swift-webrtc.git",
      revision: "8b647b8e7aed9d0b997d41fb7e2a20c21cf890ba"),
    .package(url: "https://github.com/1amageek/swift-nio-udp.git", exact: "1.1.5"),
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
  targets: codecTargets + [
    .target(
      name: "ZoomWebSocket",
      dependencies: [
        .product(
          name: "WebSocketKit", package: "websocket-kit", condition: .when(platforms: [.linux])),
        .product(name: "NIOCore", package: "swift-nio", condition: .when(platforms: [.linux])),
        .product(name: "NIOHTTP1", package: "swift-nio", condition: .when(platforms: [.linux])),
        .product(name: "NIOPosix", package: "swift-nio", condition: .when(platforms: [.linux])),
        .product(name: "NIOWebSocket", package: "swift-nio", condition: .when(platforms: [.linux])),
      ]),
    .target(name: "NativeMediaCodecs", dependencies: codecDependencies),
    .target(
      name: "ZoomMediaTransport",
      dependencies: [
        .product(name: "WebRTC", package: "swift-webrtc"),
        .product(name: "WebRTCMedia", package: "swift-webrtc"),
        .product(name: "NIOUDPTransport", package: "swift-nio-udp"),
      ]),
    .executableTarget(
      name: "MediaTransportProbe", dependencies: ["ZoomMediaTransport", "NativeMediaCodecs"]),
    .testTarget(name: "ZoomMediaTransportTests", dependencies: ["ZoomMediaTransport"]),
    .executableTarget(name: "ZoomProbe", dependencies: ["ZoomAPI"], swiftSettings: swiftSettings),
    .executableTarget(
      name: "ZoomMediaProbe",
      dependencies: ["ZoomAPI", "ZoomMedia"]),
    .target(
      name: "ZoomMedia",
      dependencies: ["ZoomAPI", "ZoomMediaTransport", "NativeMediaCodecs", "ZoomWebSocket"]
        + compressionDependencies
    ),
    .target(
      name: "ZoomAPI",
      dependencies: [
        "ZoomWebSocket",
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
    .testTarget(name: "ZoomMediaTests", dependencies: ["ZoomMedia"]),
    .testTarget(
      name: "ZoomAPITests",
      dependencies: ["ZoomAPI"],
      swiftSettings: swiftSettings,
    ),
  ],
  swiftLanguageModes: [.v6]
)
