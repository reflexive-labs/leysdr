// swift-tools-version: 6.0
// SPDX-License-Identifier: Apache-2.0
// Leyline Mac app — SwiftPM package. See docs/dev/app.md for the module map and the rules.
//
// Targets:
//   LeylineClient      the Swift client façade over leyline.v1: dial, identity, the observable
//                      state mirror, the write coalescer, stream helpers. No UI, no DSP; builds
//                      and is tested on Linux as well as macOS, because the contract it wraps is
//                      the same one `ley` exercises from Go.
//   LeylineApp         the SwiftUI app (macOS only): renders what the mirror holds, writes through
//                      the coalescer, draws the bulk streams, and updates itself through Sparkle.
//                      Declared only when the manifest is evaluated on macOS, with Sparkle, so
//                      `swift build` on Linux builds and tests the façade.
//
// The app is a peer client of the daemon (AGENTS.md invariant 1) and a separate Apache-2.0 work
// beside the GPL engine (docs/decisions/D2-licensing.md): it depends on the `swift/LeylineProto`
// package for the generated contract and on the engine package not at all, so nothing GPL is in its
// graph and the app cannot bypass the wire protocol. `make license-check` refuses an
// `import EngineCore` under app/.
import PackageDescription

// Every target names each module it imports, the transitive ones included. SwiftPM recompiles a
// target when one of its sources or one of its listed dependencies' modules changes, and nothing
// else: a target that imported LeylineProto through LeylineClient was not recompiled when a
// regenerated message gained a field, while LeylineClient's own interface stayed the same, so it
// linked code that read the message at its old layout (the tests' SIGSEGV in
// `initializeWithCopy for Leyline_V1_Turn` on 2026-11-29).
let proto: Target.Dependency = .product(name: "LeylineProto", package: "LeylineProto")

var targets: [Target] = [
    .target(
        name: "LeylineClient",
        dependencies: [
            proto,
            .product(name: "GRPCCore", package: "grpc-swift-2"),
            .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
            .product(name: "GRPCProtobuf", package: "grpc-swift-protobuf"),
            .product(name: "SwiftProtobuf", package: "swift-protobuf"),
        ],
        path: "Sources/LeylineClient",
        // The band table as `ley bands --json` prints it (`make bands-json`; a Go test fails on
        // drift), so the app has no table of its own.
        resources: [.copy("Resources/bands.json")]
    ),
    .testTarget(
        name: "LeylineClientTests",
        dependencies: [
            "LeylineClient", proto,
            .product(name: "GRPCCore", package: "grpc-swift-2"),
            .product(name: "SwiftProtobuf", package: "swift-protobuf"),
        ],
        path: "Tests/LeylineClientTests"
    ),
    // Against the real daemon (`leylined --no-hardware` on a temp socket, an IQ fixture as the
    // radio). Skips itself unless LEYLINED_BIN names a built daemon; `make app-e2e` is the only
    // place it runs, as `go/internal/e2e` is for `ley`.
    .testTarget(
        name: "LeylineClientDaemonTests",
        dependencies: ["LeylineClient", proto],
        path: "Tests/LeylineClientDaemonTests"
    ),
]

var products: [Product] = [
    .library(name: "LeylineClient", targets: ["LeylineClient"])
]

var dependencies: [Package.Dependency] = [
    // The generated contract (`make proto`), its own package outside engine/. The versions
    // below are the engine's own pins, so every package resolves one graph.
    .package(name: "LeylineProto", path: "../swift/LeylineProto"),
    .package(url: "https://github.com/grpc/grpc-swift-2.git", from: "2.4.3"),
    .package(url: "https://github.com/grpc/grpc-swift-nio-transport.git", from: "2.9.2"),
    .package(url: "https://github.com/grpc/grpc-swift-protobuf.git", from: "2.4.1"),
    .package(url: "https://github.com/apple/swift-protobuf.git", from: "1.38.1"),
]

#if os(macOS)
    // Sparkle updates the distributed app (docs/plans/distribution.md, "Sparkle"). It is a binary
    // target, an xcframework SwiftPM downloads while resolving, so it is declared only here and a
    // Linux resolve never fetches it. A Linux resolve would also drop its pin from
    // Package.resolved, which is the macOS graph and pins the Sparkle a release ships, so on Linux
    // the Makefile's app targets pass --only-use-versions-from-resolved-file and never rewrite it.
    // `make license-check` accepts the file either way (a `swift-macos` row).
    dependencies.append(
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.0"))
    targets.append(
        .executableTarget(
            name: "LeylineApp",
            dependencies: [
                "LeylineClient", proto,
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/LeylineApp",
            // Copied into the bundle by scripts/bundle-app.sh, not compiled or bundled as
            // resources: the Info.plist and the daemon's launch agent.
            exclude: ["Info.plist", "com.leysdr.daemon.plist"]
        )
    )
    products.append(.executable(name: "LeylineApp", targets: ["LeylineApp"]))
#endif

let package = Package(
    name: "LeylineApp",
    platforms: [.macOS("26.0")],
    products: products,
    dependencies: dependencies,
    targets: targets,
    swiftLanguageModes: [.v6]
)
