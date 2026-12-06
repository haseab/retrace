import Foundation

/// A local cross-encoder scores query/document pairs. Values are raw ranking scores,
/// not calibrated probabilities. Failure must leave retrieval results intact.
public protocol TextReranking: Sendable {
    func scores(query: String, documents: [String]) async throws -> [Double]
    func shutdown()
}

public enum TextRerankSettings {
    public static let enabledKey = "semanticRerankEnabled"
    public static let pythonPathKey = "semanticRerankPythonPath"
    public static let modelPathKey = "semanticRerankModelPath"
    public static let candidateLimit = 20
    public static let characterLimit = 6000
    public static let modelRepository = "cross-encoder/ettin-reranker-68m-v1"
    public static let modelRevision = "d166fa88ddde3c42bc3ee92f7df476d941c8204a"
    public static var isEnabled: Bool {
        let defaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
        return SemanticSearchSettings.isEnabled && defaults.bool(forKey: enabledKey)
    }
}
