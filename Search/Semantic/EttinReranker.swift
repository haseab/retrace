import Foundation
import Shared

/// Isolated, local-only Metal cross-encoder. Uses the bounded, timeout-protected
/// helper transport; idle unloading returns GPU memory to the system.
public final class EttinReranker: TextReranking, @unchecked Sendable {
    private let helper: EmbeddingHelperClient

    private static var resourceBundle: Bundle {
        #if SWIFT_PACKAGE
        return Bundle.module
        #else
        return Bundle(for: BundleMarker.self)
        #endif
    }

    public static func modelIdentityData() throws -> Data {
        guard let url = resourceBundle.url(forResource: "identity", withExtension: "json", subdirectory: "Reranker")
                ?? resourceBundle.url(forResource: "identity", withExtension: "json") else {
            throw EmbeddingHelperError.helperNotFound
        }
        return try Data(contentsOf: url)
    }

    public static var bundledRuntimeURL: URL? {
        let root = resourceBundle.resourceURL
        let candidate = [root?.appendingPathComponent("Reranker/Runtime/RetraceRerankerHelper"),
                root?.appendingPathComponent("Runtime/RetraceRerankerHelper")]
            .compactMap { $0 }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
        guard let candidate,
              let data = try? Data(contentsOf: candidate.deletingLastPathComponent().appendingPathComponent("runtime-info.json")),
              let info = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let minimum = info["minimum_macos"] as? [Int], minimum.count == 3 else { return nil }
        let os = ProcessInfo.processInfo.operatingSystemVersion
        guard ![os.majorVersion, os.minorVersion, os.patchVersion].lexicographicallyPrecedes(minimum) else { return nil }
        return candidate
    }

    public init(executableURL: URL, modelPath: String) {
        helper = EmbeddingHelperClient(helperURL: executableURL, modelPath: modelPath,
            idleTimeout: 120, requestTimeout: 10, startupTimeout: 120,
            environment: ["HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "HF_HUB_DISABLE_TELEMETRY": "1",
                          "PYTORCH_ENABLE_MPS_FALLBACK": "0", "TOKENIZERS_PARALLELISM": "false",
                          "OMP_NUM_THREADS": "2", "VECLIB_MAXIMUM_THREADS": "2"])
    }

    public init(pythonURL: URL, modelPath: String, requestTimeout: TimeInterval = 10) throws {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle(for: BundleMarker.self)
        #endif
        guard let script = bundle.url(forResource: "ettin_helper", withExtension: "py", subdirectory: "Reranker")
                ?? bundle.url(forResource: "ettin_helper", withExtension: "py") else {
            throw EmbeddingHelperError.helperNotFound
        }
        helper = EmbeddingHelperClient(
            helperURL: pythonURL, modelPath: modelPath, idleTimeout: 120,
            requestTimeout: requestTimeout, startupTimeout: 120,
            argumentPrefix: ["-u", script.path],
            environment: ["HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1",
                          "HF_HUB_DISABLE_TELEMETRY": "1", "PYTORCH_ENABLE_MPS_FALLBACK": "0",
                          "TOKENIZERS_PARALLELISM": "false", "OMP_NUM_THREADS": "2",
                          "VECLIB_MAXIMUM_THREADS": "2"]
        )
    }

    public func scores(query: String, documents: [String]) async throws -> [Double] {
        guard documents.count <= TextRerankSettings.candidateLimit else {
            throw EmbeddingHelperError.requestFailed("too many reranking candidates")
        }
        return try await helper.rerank(query: query, documents: documents)
    }

    public func shutdown() { helper.shutdown() }
    private final class BundleMarker {}
}
