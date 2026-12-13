import CoreGraphics
import Foundation

// MARK: - Semantic Search

/// What a frame's vector was made from. Both kinds live in one vector space, so one query is compared with both.
public enum EmbeddingKind: Int, Sendable, CaseIterable {
    /// The frame's OCR text (with its window title).
    case text = 0
    /// The frame's screenshot.
    case image = 1
}

/// Settings keys and fixed values for semantic search (search by meaning).
public enum SemanticSearchSettings {
    /// UserDefaults key (suite `io.retrace.app`): whether semantic search is turned on. Off by default.
    public static let enabledDefaultsKey = "semanticSearchEnabled"
    /// UserDefaults key: whether screenshots are embedded too (needs the image encoder). Off by default.
    public static let imagesEnabledDefaultsKey = "semanticSearchImagesEnabled"

    /// The text model's file name inside the models folder.
    public static let modelFileName = "embeddinggemma-2-Q8_0.gguf"
    /// The image (and audio) encoders' file name inside the models folder.
    public static let imageModelFileName = "mmproj-embeddinggemma-2-Q8_0.gguf"

    /// Dimensions kept of the model's 768 (Matryoshka truncation, normalized again).
    public static let dimension = 256

    /// Soft tokens a screenshot is given. 280 is what a retrieval test on real screen history settled on:
    /// 560 found no more and took 2.7 times as long.
    public static let imageTokenBudget = 280

    /// What made a kind's stored vectors: model, quantization, input format and dimension.
    /// Vectors from different values never share an index; changing any part re-embeds that kind.
    public static func modelIdentifier(for kind: EmbeddingKind) -> String {
        switch kind {
        case .text: return "embeddinggemma-2-q8_0/text-v1/\(dimension)"
        case .image: return "embeddinggemma-2-q8_0/image\(imageTokenBudget)-v1/\(dimension)"
        }
    }

    /// Cosine similarity from which a match is taken at its word. Any query has frames that stand out from
    /// the rest, even one about something that was never on screen; what tells the two apart is how similar the
    /// best frames are in absolute terms. Callers show only a few matches below this value.
    ///
    /// It belongs to the model and input format above. Measured on 26,000 frames of one English-language
    /// history with 66 queries that have an answer and 40 that have none: no correct top-10 result of either
    /// kind fell below 0.69, and the best frame for a query with no answer was below it four times in five.
    public static let strongMatchCosine: Float = 0.69

    private static var defaults: UserDefaults {
        UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
    }

    public static var isEnabled: Bool {
        defaults.bool(forKey: enabledDefaultsKey)
    }

    /// Screenshots are embedded only when semantic search itself is on.
    public static var isImagesEnabled: Bool {
        isEnabled && defaults.bool(forKey: imagesEnabledDefaultsKey)
    }
}

/// A frame to embed: its OCR text, and where its screenshot is.
public struct FrameEmbeddingSource: Sendable, Equatable {
    /// Whether the frame's screenshot can be embedded yet.
    public enum ImageState: Sendable, Equatable {
        /// Encoded, OCR finished and any redaction applied: the pixels are final.
        case ready
        /// Still being encoded, processed or redacted, or waiting for a failed redaction to be retried.
        case pending
        /// Will never be readable or safe to embed (processing failed, the frame was deleted).
        case unavailable
    }

    public let frameID: Int64
    /// The frame's document id in the FTS index. Documents are numbered in the order they were indexed,
    /// so this is the cursor the embedding indexer walks.
    public let docID: Int64
    public let createdAt: Date
    public let windowName: String?
    public let text: String
    public let videoPath: String?
    public let frameIndex: Int
    public let videoFrameRate: Double?
    public let imageState: ImageState
    /// The user has deleted this frame and it is waiting to be removed from its video. Nothing is embedded
    /// from it.
    public let isMarkedForDeletion: Bool
    /// Changes whenever the frame is processed again or its video is rewritten. A screenshot vector is stored
    /// only if this is unchanged since the pixels were read.
    public let revision: String
    /// When the indexer first found it couldn't embed this frame's screenshot yet. Nil unless the frame came
    /// from `embeddingSources(retryingKind:model:beforeFrameID:limit:)`.
    public let retryingSince: Date?

    public init(
        frameID: Int64,
        docID: Int64,
        createdAt: Date = Date(),
        windowName: String?,
        text: String,
        videoPath: String? = nil,
        frameIndex: Int = 0,
        videoFrameRate: Double? = nil,
        imageState: ImageState = .unavailable,
        isMarkedForDeletion: Bool = false,
        revision: String = "",
        retryingSince: Date? = nil
    ) {
        self.frameID = frameID
        self.docID = docID
        self.createdAt = createdAt
        self.windowName = windowName
        self.text = text
        self.videoPath = videoPath
        self.frameIndex = frameIndex
        self.videoFrameRate = videoFrameRate
        self.imageState = imageState
        self.isMarkedForDeletion = isMarkedForDeletion
        self.revision = revision
        self.retryingSince = retryingSince
    }
}

/// One row of `frame_embedding`: what the indexer concluded about a frame for one kind.
public struct FrameEmbeddingRecord: Sendable, Equatable {
    public enum State: Int, Sendable {
        /// `vector` holds `dimension` float16 values, little-endian, L2-normalized.
        case vector = 0
        /// The frame was looked at and has nothing to embed (too little text, a failed redaction, deleted).
        case nothingToEmbed = 1
        /// The frame could not be embedded yet (its screenshot wasn't final or couldn't be read) and should be
        /// tried again later.
        case retryLater = 2
    }

    public let frameID: Int64
    public let kind: EmbeddingKind
    public let docID: Int64
    public let state: State
    /// Empty unless `state` is `.vector`.
    public let vector: Data

    /// A vector, or (when `vector` is empty) a marker that the frame has nothing to embed.
    public init(frameID: Int64, kind: EmbeddingKind = .text, docID: Int64, vector: Data) {
        self.init(
            frameID: frameID,
            kind: kind,
            docID: docID,
            state: vector.isEmpty ? .nothingToEmbed : .vector,
            vector: vector
        )
    }

    public init(frameID: Int64, kind: EmbeddingKind, docID: Int64, state: State, vector: Data = Data()) {
        self.frameID = frameID
        self.kind = kind
        self.docID = docID
        self.state = state
        self.vector = state == .vector ? vector : Data()
    }
}

/// Database-backed retrieval shared by desktop and CLI. A scope is exhaustive:
/// every eligible frame must remain available for ranking keyword results.
public protocol VectorSearchStore: Actor {
    typealias Score = (frameID: Int64, kind: EmbeddingKind, cosine: Float, standing: Double)
    func vectorScores(query: [Float], limit: Int, scope: Set<Int64>?) async throws -> [Score]
    /// Cheap persisted state check, including training due after live writes.
    func hasPendingVectorWork() async throws -> Bool
    /// Recheck user and resource policy before committing a page or installing a trained model.
    func advanceVectorIndex(whileAllowed: @Sendable () -> Bool) async throws -> Bool
}

/// Storage for frame embeddings (the `frame_embedding` table).
/// Owner: DATABASE agent
public protocol EmbeddingStoreProtocol: Actor {
    /// Frames indexed after `docID` (ascending).
    func embeddingSources(afterDocID docID: Int64, limit: Int) async throws -> [FrameEmbeddingSource]

    /// Frames indexed before `docID` (descending).
    func embeddingSources(beforeDocID docID: Int64, limit: Int) async throws -> [FrameEmbeddingSource]

    /// Frames whose `kind` row says "try again later", newest first, as they are now. `beforeFrameID` pages
    /// through them: nil starts from the newest.
    func embeddingSources(
        retryingKind kind: EmbeddingKind,
        model: String,
        beforeFrameID: Int64?,
        limit: Int
    ) async throws -> [FrameEmbeddingSource]

    /// Lowest and highest document id that has a `kind` embedding from `model`, or nil when there are none.
    func embeddingDocIDBounds(kind: EmbeddingKind, model: String) async throws -> (min: Int64, max: Int64)?

    /// Highest document id in the FTS index, or nil when nothing is indexed.
    func latestIndexedDocID() async throws -> Int64?

    /// Stores records made by `model` from `sources`, replacing any the frames already have of the same kind,
    /// and returns the records that were written.
    ///
    /// A vector is written only if its source is unchanged since it was read: the frame still has the same
    /// document with the same text, it has not been deleted, and (for a screenshot) its `revision` is the same.
    /// Embedding takes time; if the frame was redacted, reprocessed or deleted meanwhile, a vector made from
    /// the old text or pixels must not be stored. A "nothing to embed" marker needs the same document and text
    /// too. A "retry later" marker only needs the frame and its document to exist, and keeps the time the frame
    /// was first marked.
    func storeFrameEmbeddings(
        _ records: [FrameEmbeddingRecord],
        from sources: [FrameEmbeddingSource],
        model: String
    ) async throws -> [FrameEmbeddingRecord]

    /// The frames among `frameIDs` that currently have a `kind` vector from `model` and are not deleted.
    func framesWithEmbedding(kind: EmbeddingKind, model: String, among frameIDs: [Int64]) async throws -> Set<Int64>

    /// `kind` vectors from `model` with a frame id above `frameID`, ascending. Markers are left out.
    func frameEmbeddings(
        kind: EmbeddingKind,
        model: String,
        afterFrameID frameID: Int64,
        limit: Int
    ) async throws -> [FrameEmbeddingRecord]

    /// Frames `model` has dealt with for `kind`: a vector, or a marker that there is nothing to embed.
    /// Frames waiting to be retried are not counted.
    func frameEmbeddingCount(kind: EmbeddingKind, model: String) async throws -> Int

    /// Number of frames with OCR text in the FTS index (what there is to embed).
    func indexedDocumentCount() async throws -> Int

    func semanticCoverage() async throws -> SemanticCoverage
    func missingEmbeddingSources(kind: EmbeddingKind, model: String, limit: Int) async throws -> [FrameEmbeddingSource]

    /// Removes `kind` vectors made by any other model. Returns how many were removed.
    func deleteFrameEmbeddings(kind: EmbeddingKind, exceptModel model: String) async throws -> Int

    /// Removes every vector of `kind`, or of all kinds when nil.
    func deleteAllFrameEmbeddings(kind: EmbeddingKind?) async throws
}

/// Reads a frame's screenshot for embedding.
public protocol FrameImageProviding: Sendable {
    func frameImage(for source: FrameEmbeddingSource) async throws -> CGImage

    /// Forgets any decoded or cached video state. Called before each batch, so every screenshot is read from the
    /// video file as it is now: a chunk rewritten to burn in a redaction must never be read through a decoder
    /// that was opened before the rewrite. Called again when the batch ends, so no decoder stays open once
    /// indexing has nothing left to do.
    func discardCachedFrames()
}

extension FrameImageProviding {
    public func discardCachedFrames() {}
}

/// A frame scored by meaning. Retrieval may apply a cutoff; scoped ordering does not.
public struct SemanticMatch: Sendable, Equatable {
    public let frameID: Int64
    /// How far this frame stands out among all frames for this query, in standard deviations.
    public let score: Double
    public let cosine: Float
    /// Which of the frame's vectors matched best.
    public let kind: EmbeddingKind

    public init(frameID: Int64, score: Double, cosine: Float, kind: EmbeddingKind = .text) {
        self.frameID = frameID
        self.score = score
        self.cosine = cosine
        self.kind = kind
    }
}

/// Finds frames by meaning.
/// Owner: SEARCH agent
public protocol SemanticSearchProtocol: Sendable {
    /// Frames whose meaning stands out for `query`, best first. Empty when semantic search is off,
    /// the model is missing, or nothing stands out. Never throws: keyword search must keep working.
    func matches(for query: String, limit: Int) async -> [SemanticMatch]
}

/// Orders an explicit set of eligible frames without a similarity cutoff or global top-K truncation.
/// Missing or stale vectors are omitted from the scores; callers retain those frames as an unranked tail.
public protocol ScopedSemanticRanking: SemanticSearchProtocol {
    func rank(for query: String, frameIDs: Set<Int64>) async -> [SemanticMatch]
}

/// Progress of the embedding index, for Settings.
public struct SemanticIndexStatus: Sendable, Equatable {
    public enum State: String, Sendable {
        case off
        case modelMissing
        case helperMissing
        case indexing
        case upToDate
        case paused
        case failed
    }

    public let state: State
    /// Frames whose OCR text has been looked at.
    public let embeddedFrames: Int
    /// Frames whose screenshot has been looked at.
    public let embeddedImages: Int
    /// Frames in the FTS index (what there is to embed).
    public let indexedFrames: Int
    /// Whether screenshots are being embedded too.
    public let imagesEnabled: Bool
    public let detail: String?
    public let currentRecordingDate: Date?

    public init(
        state: State,
        embeddedFrames: Int,
        embeddedImages: Int = 0,
        indexedFrames: Int,
        imagesEnabled: Bool = false,
        detail: String? = nil,
        currentRecordingDate: Date? = nil
    ) {
        self.state = state
        self.embeddedFrames = embeddedFrames
        self.embeddedImages = embeddedImages
        self.indexedFrames = indexedFrames
        self.imagesEnabled = imagesEnabled
        self.detail = detail
        self.currentRecordingDate = currentRecordingDate
    }
}

// MARK: - Result check (prototype)

/// Settings for the result check: a small local decision model looks at the best semantic results and says how
/// sure it is that each one shows what was searched for. Results it is not sure enough about are left out, and
/// the rest are ordered by how sure it is.
///
/// Prototype. There is no Settings UI and nothing is downloaded: the check runs only when the defaults below
/// name a `llama-server` binary, a decision model and its image encoder that exist on disk.
public enum SemanticCheckSettings {
    /// UserDefaults keys (suite `io.retrace.app`).
    public static let enabledDefaultsKey = "semanticCheckEnabled"
    public static let serverPathDefaultsKey = "semanticCheckServerPath"
    public static let modelPathDefaultsKey = "semanticCheckModelPath"
    public static let projectorPathDefaultsKey = "semanticCheckProjectorPath"
    public static let cutoffDefaultsKey = "semanticCheckCutoff"

    /// Results looked at per search, best first: every semantic-only result search returns (it returns at most
    /// 30). Measured with vllm-d3 lite on one history: against stopping at 20, the right result of a
    /// single-answer search was found for 60 of 70 searches instead of 57 and came first for 48 instead of 44;
    /// looking at 40 or 50 added next to nothing on the first page. A check takes about 0.4 s on an M5 Pro with
    /// the frame read, so thirty take about 12 s.
    public static let depth = 30
    /// Confidence a result needs to stay. Measured with vllm-d3 lite: at 0.4, first-ten precision went from
    /// 71% to 88% on held-out searches with 93% of right results kept, and all ten searches about things that
    /// never happened came back empty.
    public static let defaultCutoff = 0.4
    /// Tokens a screenshot may take. Half of this is 2.3 times as fast and a little less accurate.
    public static let imageTokens = 1024
    /// Longest side of the screenshot sent to the model, in pixels.
    public static let imageWidth = 1536
    /// What the model is asked. The wording matters a great deal: longer, more careful questions did much
    /// worse on all five models tried.
    public static func question(for query: String) -> String {
        "Does this screenshot show: \(query)?"
    }

    /// Longest side, in pixels, of the second screenshot the model is shown when the search asks for a picture.
    /// At this size it can still make out a photo and can no longer read the words around it.
    public static let pictureImageWidth = 512

    private static let pictureWords: Set<String> = [
        "photo", "photos", "photograph", "photographs", "picture", "pictures", "pic", "pics",
    ]

    /// Whether `query` asks for a picture of something and not for the words: "photo of a leather jacket",
    /// "image of a bar chart", "whiteboard picture".
    ///
    /// A page that only mentions the thing is then a wrong result, and the model on its own does not see that:
    /// shown the full screenshot it reads "leather jacket" in a paragraph and says yes. So for these searches it
    /// looks twice, once at a screenshot too small to read (see `SemanticCheckService`), and it also judges the
    /// frames keyword search found. Measured with vllm-d3 lite on six such searches (73 right frames, 62 wrong):
    /// one look kept 70 right and 9 wrong, two looks 68 right and 2 wrong.
    ///
    /// Deliberately narrow, because a search this is wrong about loses its keyword results: "image" counts only
    /// as "image of …" ("docker image" and "disk image" are not pictures), and a quoted phrase never counts.
    public static func asksForPicture(_ query: String) -> Bool {
        var words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            .filter { !$0.hasPrefix("-") && !$0.contains(":") }
        if let last = words.last, pictureWords.contains(last), words.count >= 2 { return true }
        if let first = words.first, ["a", "an", "the", "some"].contains(first) { words.removeFirst() }
        guard words.count >= 3, words[1] == "of" else { return false }
        return pictureWords.contains(words[0]) || words[0] == "image" || words[0] == "images"
    }

    /// Whether the check may judge this result of a search for `query`, and take it out. Results found by meaning
    /// alone always; a frame that contains the words only when the search asks for a picture, where the words
    /// being on screen is not what was asked for.
    public static func judges(_ result: SearchResult, in query: String) -> Bool {
        result.isSemanticOnly || asksForPicture(query)
    }

    private static var defaults: UserDefaults {
        UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard
    }

    public static var serverPath: String? { defaults.string(forKey: serverPathDefaultsKey) }
    public static var modelPath: String? { defaults.string(forKey: modelPathDefaultsKey) }
    public static var projectorPath: String? { defaults.string(forKey: projectorPathDefaultsKey) }

    /// On only with semantic search itself, the switch, and all three files in place.
    public static var isEnabled: Bool {
        guard SemanticSearchSettings.isEnabled, defaults.bool(forKey: enabledDefaultsKey) else { return false }
        return [serverPath, modelPath, projectorPath].allSatisfy { path in
            path.map { FileManager.default.fileExists(atPath: $0) } ?? false
        }
    }

    public static var cutoff: Double {
        let stored = defaults.double(forKey: cutoffDefaultsKey)
        return stored > 0 && stored < 1 ? stored : defaultCutoff
    }
}

/// One semantic result, as the check needs it: where its screenshot is and what window it was.
public struct SemanticCheckCandidate: Sendable, Equatable {
    public let frameID: Int64
    public let appName: String?
    public let windowName: String?
    public let videoPath: String?
    public let frameIndex: Int
    public let videoFrameRate: Double?

    public init(
        frameID: Int64,
        appName: String?,
        windowName: String?,
        videoPath: String?,
        frameIndex: Int,
        videoFrameRate: Double?
    ) {
        self.frameID = frameID
        self.appName = appName
        self.windowName = windowName
        self.videoPath = videoPath
        self.frameIndex = frameIndex
        self.videoFrameRate = videoFrameRate
    }
}

/// Looks at semantic results and says how sure it is that each shows what was searched for.
public protocol SemanticResultChecking: Sendable {
    /// Confidence from 0 to 1 per frame id, for as many of `candidates` as could be checked before `deadline`
    /// ran out, taken in order. Empty when the check could not run at all. Never throws: search must keep working.
    func confidences(
        for query: String,
        candidates: [SemanticCheckCandidate],
        deadline: Duration
    ) async -> [Int64: Double]

    /// The same answers one at a time, each as soon as it is known, in the order of `candidates`. The stream
    /// ends when every candidate was looked at or `deadline` ran out; ending it early stops the check.
    func verdicts(
        for query: String,
        candidates: [SemanticCheckCandidate],
        deadline: Duration
    ) -> AsyncStream<SemanticCheckVerdict>
}

extension SemanticResultChecking {
    /// For a checker that only answers all at once: every answer arrives together, when it is done.
    public func verdicts(
        for query: String,
        candidates: [SemanticCheckCandidate],
        deadline: Duration
    ) -> AsyncStream<SemanticCheckVerdict> {
        AsyncStream { continuation in
            let work = Task {
                let answers = await confidences(for: query, candidates: candidates, deadline: deadline)
                for candidate in candidates {
                    if let confidence = answers[candidate.frameID] {
                        continuation.yield(SemanticCheckVerdict(frameID: candidate.frameID, confidence: confidence))
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }
}

/// How sure the check model is that one result shows what was searched for.
public struct SemanticCheckVerdict: Sendable, Equatable {
    public let frameID: Int64
    public let confidence: Double

    public init(frameID: Int64, confidence: Double) {
        self.frameID = frameID
        self.confidence = confidence
    }
}

/// What the result check reports about one page of results while it works through it.
public enum SemanticCheckEvent: Sendable, Equatable {
    /// The check has begun and will look at this many results.
    case started(asked: Int)
    /// One result was looked at. `isKept` is false when the model was not sure enough: the result should go.
    case decided(frameID: Int64, confidence: Double, isKept: Bool)
}

/// Shared consent and scheduling keys. Existing OCR power choices also govern embedding work.
public enum SmarterSearchSettings {
    public static let announcementKey = "smarterSearchAnnouncementDismissedV1"
    public static let acceptedKey = "smarterSearchAcceptedV1"
    public static let historyCutoffKey = "smarterSearchHistoryCutoff"
    public static let preparingKey = "smarterSearchPreparationPending"
    public static let pausedKey = "smarterSearchPreparationPaused"

    public static func pauseReason(
        defaults: UserDefaults = UserDefaults(suiteName: AppPaths.settingsSuiteName) ?? .standard,
        onPower: Bool, lowPower: Bool
    ) -> String? {
        if defaults.bool(forKey: pausedKey) { return "Preparation paused" }
        if defaults.object(forKey: "ocrEnabled") as? Bool == false { return "Paused with OCR in Power Settings" }
        if defaults.bool(forKey: "ocrOnlyWhenPluggedIn") && !onPower { return "Waiting for power" }
        if defaults.bool(forKey: "ocrPauseInLowPowerMode") && lowPower { return "Paused in Low Power Mode" }
        return nil
    }
}

/// Counts only the current eligible document and matching model. Markers are separate from searchable vectors.
public struct SemanticCoverage: Sendable, Equatable {
    public var total: Int
    public var text: Int
    public var images: Int
    public var skippedText: Int
    public var skippedImages: Int
    public var pendingImages: Int
    public var awaitingOCR: Int
    public var historicalTotal: Int?
    public var historicalText: Int?
    public var historicalImages: Int?
    public var recentFrames: Int
    public var observedDays: Double?
    public init(total: Int, text: Int = 0, images: Int = 0, skippedText: Int = 0, skippedImages: Int = 0, pendingImages: Int = 0, awaitingOCR: Int = 0, historicalTotal: Int? = nil, historicalText: Int? = nil, historicalImages: Int? = nil, recentFrames: Int = 0, observedDays: Double? = nil) {
        self.total = total; self.text = text; self.images = images
        self.skippedText = skippedText; self.skippedImages = skippedImages; self.pendingImages = pendingImages
        self.awaitingOCR = awaitingOCR
        self.historicalTotal = historicalTotal; self.historicalText = historicalText; self.historicalImages = historicalImages
        self.recentFrames = recentFrames; self.observedDays = observedDays
    }
    /// Existing embeddings still awaiting the one-time Vec1 upgrade.
    public var pendingIndexVectors: Int = 0
    public var potentialTotal: Int { total + awaitingOCR }
    public var remainingVectors: Int { max(0, total - text - skippedText) + max(0, total - images - skippedImages) + awaitingOCR * 2 }
}

public struct SmarterSearchStorageEstimate: Sendable, Equatable {
    public let coverage: SemanticCoverage
    public let missingModelBytes: Int64
    public let freeBytes: Int64
    public let rerankerReady: Bool
    public let bundledRuntimeBytes: Int64
    /// Existing recording and durable database growth, projected from the Dashboard's last seven days.
    public let monthlyRecordingBytes: Int64?
    /// The upper bound for vector payload; unavailable OCR/pixels may reduce it.
    public var vectorBytes: Int64 { Int64(coverage.remainingVectors) * Int64(SemanticSearchSettings.dimension * 2) }
    /// Conservative SQLite allowance, separately labeled as an estimate in the UI.
    private static let indexBytesPerVector: Int64 = 1536
    public var databaseAllowanceBytes: Int64 {
        Int64(coverage.remainingVectors) * (256 + Self.indexBytesPerVector)
            + Int64(coverage.pendingIndexVectors) * Self.indexBytesPerVector
            + (coverage.remainingVectors > 0 ? 4 * 1024 * 1024 : 0)
    }
    public var additionalBytes: Int64 { missingModelBytes + vectorBytes + databaseAllowanceBytes }
    /// Projects a 30-day month from up to 30 days of retained eligible history.
    /// Includes both Float16 vectors, their Vec1 indexes and SQLite allowance, regardless of indexing progress.
    public var monthlySearchBytes: Int64? {
        guard let days = coverage.observedDays, days >= 1, days.isFinite else { return nil }
        let bytesPerFrame = Double(2 * (Int64(SemanticSearchSettings.dimension * 2 + 256) + Self.indexBytesPerVector))
        return Int64((Double(coverage.recentFrames) * bytesPerFrame * 30 / days).rounded(.up))
    }
    public var monthlyStorageIncreasePercent: Double? {
        guard let baseline = monthlyRecordingBytes, baseline > 0,
              let additional = monthlySearchBytes else { return nil }
        return Double(additional) / Double(baseline) * 100
    }
    /// Leave room for a Vec1 rebuild transaction, its WAL and ongoing recording.
    public static let recordingReserveBytes: Int64 = 256 * 1024 * 1024
    public var requiredFreeBytes: Int64 { additionalBytes + missingModelBytes + Self.recordingReserveBytes }
    public var hasCapacity: Bool { freeBytes >= requiredFreeBytes }
    public init(coverage: SemanticCoverage, missingModelBytes: Int64, freeBytes: Int64, rerankerReady: Bool, bundledRuntimeBytes: Int64 = 0, monthlyRecordingBytes: Int64? = nil) {
        self.coverage = coverage; self.missingModelBytes = missingModelBytes
        self.freeBytes = freeBytes; self.rerankerReady = rerankerReady
        self.bundledRuntimeBytes = bundledRuntimeBytes
        self.monthlyRecordingBytes = monthlyRecordingBytes
    }
}

public extension EmbeddingStoreProtocol {
    func missingEmbeddingSources(kind: EmbeddingKind, model: String, limit: Int) async throws -> [FrameEmbeddingSource] { [] }
    func semanticCoverage() async throws -> SemanticCoverage {
        SemanticCoverage(total: try await indexedDocumentCount())
    }
}
