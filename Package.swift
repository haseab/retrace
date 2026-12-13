// swift-tools-version:5.9
import Foundation
import PackageDescription

// MARK: - Whisper.cpp Path Configuration (Bundled)
// ⚠️ RELEASE 2 ONLY - Audio transcription dependencies
// Uncomment these for Release 2 (January 1st) when audio features are re-enabled

/// Use bundled whisper.cpp library from Vendors directory
/// This makes the project self-contained - no external dependencies needed for building
// let whisperPath = "Vendors/whisper"
// let whisperIncludePath = whisperPath + "/include"
// let whisperLibPath = whisperPath + "/lib"

// MARK: - Package Definition

let package = Package(
    name: "Retrace",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "Shared", targets: ["Shared"]),
        .library(name: "Database", targets: ["Database"]),
        .library(name: "Storage", targets: ["Storage"]),
        .library(name: "Capture", targets: ["Capture"]),
        .library(name: "Processing", targets: ["Processing"]),
        .library(name: "Search", targets: ["Search"]),
        .library(name: "Migration", targets: ["Migration"]),
        .library(name: "App", targets: ["App"]),
        .library(name: "CrashRecoverySupport", targets: ["CrashRecoverySupport"]),
        .executable(name: "Retrace", targets: ["Retrace"]),
        .executable(name: "RetraceCLI", targets: ["RetraceCLI"]),
        .executable(name: "RetraceCrashRecoveryHelper", targets: ["RetraceCrashRecoveryHelper"]),
        .executable(name: "TestMostRecentFrame", targets: ["TestMostRecentFrame"]),
        .executable(name: "QueryRewindApps", targets: ["QueryRewindApps"]),
    ],
    dependencies: [
        // NOTE: Dependencies are bundled locally in Vendors/ or will be downloaded at runtime
        // ⚠️ RELEASE 2 ONLY:
        // whisper.cpp - bundled in Vendors/whisper/
        // Models (*.bin, *.gguf) - downloaded at runtime on first launch

        // SQLCipher for reading encrypted Rewind database
        .package(url: "https://github.com/skiptools/swift-sqlcipher.git", exact: "1.7.0"),
        // Sparkle for auto-updates
        .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.8.1"),
        // SwiftyChrono for natural language date parsing (batmac fork with Swift 5.5+ support)
        .package(url: "https://github.com/batmac/SwiftyChrono.git", revision: "e1bf3bde0f09112909157360b6bf39302f10ae5f")
    ],
    targets: [
        // MARK: - Shared models and protocols
        .target(
            name: "Shared",
            dependencies: [],
            path: "Shared"
        ),

        // MARK: - Database module
        // NOTE: Uses SQLCipher instead of system SQLite3 because Migration module
        // requires SQLCipher for Rewind database, and we can't mix both in one app.
        // SQLCipher works with unencrypted databases too (just don't set PRAGMA key).
        .target(
            name: "CVec1",
            dependencies: [.product(name: "SQLCipher", package: "swift-sqlcipher")],
            path: "Sources/CVec1",
            sources: ["bridge.c"]
        ),
        .target(
            name: "Database",
            dependencies: [
                "CVec1",
                "Shared",
                .product(name: "SQLCipher", package: "swift-sqlcipher")
            ],
            path: "Database",
            exclude: [
                "Tests",
                "README.md",
                "AGENTS.md",
                "PROGRESS.md"
            ]
        ),
        .testTarget(
            name: "DatabaseTests",
            dependencies: [
                "Database", "Shared", "Storage", "Processing", "Search",
                .product(name: "SQLCipher", package: "swift-sqlcipher")
            ],
            path: "Database/Tests",
            exclude: [
                "_future"  // Release 2+ tests
            ]
            // ⚠️ RELEASE 2 ONLY - Whisper linker settings removed for Release 1
        ),

        // MARK: - Storage module
        .target(
            name: "Storage",
            dependencies: ["Shared"],
            path: "Storage",
            exclude: [
                "Tests",
                "README.md",
                "AGENTS.md",
                "PROGRESS.md"
            ]
        ),
        .testTarget(
            name: "StorageTests",
            dependencies: ["Storage", "Shared"],
            path: "Storage/Tests"
            // ⚠️ RELEASE 2 ONLY - Whisper linker settings removed for Release 1
        ),

        // MARK: - Capture module
        .target(
            name: "Capture",
            dependencies: ["Shared"],
            path: "Capture",
            exclude: [
                "Tests",
                "README.md",
                "AGENTS.md",
                "PROGRESS.md"
            ]
        ),
        .testTarget(
            name: "CaptureTests",
            dependencies: ["Capture", "Shared"],
            path: "Capture/Tests"
            // ⚠️ RELEASE 2 ONLY - Whisper linker settings removed for Release 1
            // ⚠️ RELEASE 2 ONLY - Audio/Tests excluded for Release 1
        ),

        // MARK: - Processing module
        .target(
            name: "Processing",
            dependencies: [
                "Shared",
                "Database",
                "Storage",
                "Search"
            ],
            path: "Processing",
            exclude: [
                "Tests",
                "README.md",
                "AGENTS.md",
                "PROGRESS.md"
            ]
            // ⚠️ RELEASE 2 ONLY - Whisper cSettings and linkerSettings removed for Release 1
            // Re-add Accelerate, CoreML, Metal frameworks when audio transcription is re-enabled
        ),
        .testTarget(
            name: "ProcessingTests",
            dependencies: [
                "Processing", "Shared", "Database", "Storage",
                .product(name: "SQLCipher", package: "swift-sqlcipher")
            ],
            path: "Processing/Tests",
            resources: [.copy("Fixtures")]
            // ⚠️ RELEASE 2 ONLY - Whisper cSettings and linkerSettings removed for Release 1
            // ⚠️ RELEASE 2 ONLY - Audio/Tests excluded for Release 1
        ),

        // MARK: - Search module
        .target(
            name: "Search",
            dependencies: [
                "Shared"
            ],
            path: "Search",
            exclude: [
                "Tests",
                "VectorSearchTODO",  // Exclude vector search implementation
                "README.md",
                "AGENTS.md",
                "PROGRESS.md"
            ],
            resources: [.copy("Reranker")]
        ),
        .testTarget(
            name: "SearchTests",
            dependencies: ["Search", "Shared", "Database"],
            path: "Search/Tests"
        ),

        // MARK: - Migration module
        .target(
            name: "Migration",
            dependencies: [
                "Shared",
                .product(name: "SQLCipher", package: "swift-sqlcipher")
            ],
            path: "Migration",
            exclude: [
                "README.md",
                "AGENTS.md",
                "PROGRESS.md"
            ]
        ),

        // MARK: - App integration layer
        .target(
            name: "App",
            dependencies: [
                "Shared",
                "Database",
                "Storage",
                "Capture",
                "Processing",
                "Search",
                "Migration",
                .product(name: "SQLCipher", package: "swift-sqlcipher"),
                .product(name: "SwiftyChrono", package: "SwiftyChrono")
            ],
            path: "App",
            exclude: [
                "Tests",
                "README.md"
            ]
            // ⚠️ RELEASE 2 ONLY - Whisper cSettings and linkerSettings removed for Release 1
        ),
        .testTarget(
            name: "AppTests",
            dependencies: [
                "App",
                "Database",
                "Shared",
                "Search",
                "Storage",
                .product(name: "SQLCipher", package: "swift-sqlcipher")
            ],
            path: "App/Tests"
            // ⚠️ RELEASE 2 ONLY - Whisper cSettings and linkerSettings removed for Release 1
        ),

        // MARK: - Crash recovery support
        .target(
            name: "CrashRecoverySupport",
            dependencies: [],
            path: "UI/CrashRecoverySupport"
        ),

        // MARK: - UI module
        .executableTarget(
            name: "Retrace",
            dependencies: [
                "Shared",
                "App",
                "Database",
                "Storage",
                "Capture",
                "Processing",
                "Search",
                "Migration",
                "CrashRecoverySupport",
                .product(name: "Sparkle", package: "Sparkle"),
                .product(name: "SwiftyChrono", package: "SwiftyChrono")
            ],
            path: "UI",
            exclude: [
                "CrashRecoveryHelper",
                "CrashRecoverySupport",
                "LaunchAgents",
                "Tests",
                "README.md",
                "AGENTS.md",
                "Info.plist",
                "Retrace.entitlements"
            ],
            resources: [
                .process("Assets.xcassets")
            ]
            // ⚠️ RELEASE 2 ONLY - Whisper cSettings and linkerSettings removed for Release 1
        ),
        .executableTarget(
            name: "RetraceCrashRecoveryHelper",
            dependencies: ["CrashRecoverySupport"],
            path: "UI/CrashRecoveryHelper",
            sources: [
                "main.swift"
            ]
        ),
        .executableTarget(
            name: "RetraceCLI",
            dependencies: [
                "App",
                "Shared"
            ],
            path: "Sources/RetraceCLI"
        ),

        // MARK: - Test executable for getMostRecentFrameTimestamp
        .executableTarget(
            name: "TestMostRecentFrame",
            dependencies: [
                "Shared",
                "App"
            ],
            path: "Sources/TestMostRecentFrame"
        ),

        // MARK: - Query Rewind apps utility
        .executableTarget(
            name: "QueryRewindApps",
            dependencies: [
                "Shared",
                .product(name: "SQLCipher", package: "swift-sqlcipher")
            ],
            path: "Sources/QueryRewindApps"
        ),
        .testTarget(
            name: "RetraceTests",
            dependencies: ["Retrace", "CrashRecoverySupport", "Shared", "App", "Processing"],
            path: "UI/Tests"
            // ⚠️ RELEASE 2 ONLY - Whisper cSettings and linkerSettings removed for Release 1
        ),
    ]
)

// MARK: - Semantic search embedding helper (optional)
// RetraceEmbeddingHelper runs the embedding model on llama.cpp in its own process. It needs the static library
// that scripts/build_llama_embedding.sh builds into Vendors/llamacpp. Without that library the package builds as
// before and the app simply reports semantic search as unavailable.
if FileManager.default.fileExists(atPath: "\(Context.packageDirectory)/Vendors/llamacpp/lib/libllamacpp.a") {
    package.products.append(
        .executable(name: "RetraceEmbeddingHelper", targets: ["RetraceEmbeddingHelper"])
    )
    package.targets.append(
        .systemLibrary(name: "CLlamaEmbedding", path: "Sources/CLlamaEmbedding")
    )
    package.targets.append(
        .executableTarget(
            name: "RetraceEmbeddingHelper",
            dependencies: ["CLlamaEmbedding"],
            path: "Sources/RetraceEmbeddingHelper",
            linkerSettings: [
                .unsafeFlags(["-L\(Context.packageDirectory)/Vendors/llamacpp/lib"])
            ]
        )
    )
}
