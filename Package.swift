// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ClaudeTokenRing",
    platforms: [.macOS(.v12)],
    targets: [
        // System-library shim for Homebrew's libzstd (statically linked).
        .systemLibrary(name: "CZstd", path: "Sources/CZstd"),
        .executableTarget(
            name: "ClaudeTokenRing",
            dependencies: ["CZstd"],
            linkerSettings: [
                // Link libzstd statically (pass the .a directly) so the .app is
                // self-contained and needs no Homebrew install at runtime.
                .unsafeFlags(["/opt/homebrew/lib/libzstd.a", "-lsqlite3"]),
            ]
        ),
    ]
)
