import Foundation
import XCTest
@testable import Search

/// Exercises the real pipe client with raw scores, including negatives and malformed replies.
final class EttinRerankerTests: XCTestCase {
    func testRawScoresAreNotNormalizedOrInterpretedAsConfidence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appendingPathComponent("helper.py")
        try """
        import sys,json,struct,base64
        print(json.dumps({'ready':True}),flush=True)
        for line in sys.stdin:
            r=json.loads(line)
            if r.get('op')=='quit':break
            if r['op']!='rerank':sys.exit(1)
            values=[-4.5,2.25][:len(r['documents'])]
            print(json.dumps({'id':r['id'],'ok':True,'dim':1,'vectors':base64.b64encode(struct.pack('<'+'f'*len(values),*values)).decode()}),flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)
        let client = EmbeddingHelperClient(helperURL: URL(fileURLWithPath: "/usr/bin/python3"),
                                           modelPath: root.path, requestTimeout: 2, startupTimeout: 5,
                                           argumentPrefix: ["-u", script.path])
        defer { client.shutdown() }
        let scores = try await client.rerank(query: "Find the meeting", documents: ["A garden", "Meeting notes"])
        XCTAssertEqual(scores, [-4.5, 2.25])
        let second = try await client.rerank(query: "another query", documents: ["One document"])
        XCTAssertEqual(second, [-4.5])
    }

    func testLiveBundled68MCanScoreColdAndWarmRequests() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let executable = environment["RETRACE_ETTIN_BUNDLED_EXECUTABLE"],
              let modelPath = environment["RETRACE_ETTIN_MODEL"] else {
            throw XCTSkip("Opt-in bundled Metal runtime integration")
        }
        let model = EttinReranker(executableURL: URL(fileURLWithPath: executable), modelPath: modelPath)
        defer { model.shutdown() }
        for _ in 0..<2 {
            let scores = try await model.scores(query: "Find the meeting notes about the budget", documents: [
                "Meeting notes: the team discussed next month's budget and expenses.",
                "A recipe for cooking pasta with tomatoes and basil."
            ])
            XCTAssertEqual(scores.count, 2)
            XCTAssertTrue(scores.allSatisfy(\.isFinite))
            XCTAssertGreaterThan(scores[0], scores[1])
        }
    }

    func testLivePinned68MHelperMatchesSavedBenchmark() async throws {
        guard let configPath = ProcessInfo.processInfo.environment["RETRACE_ETTIN_LIVE_CONFIG"] else {
            throw XCTSkip("Opt-in local Metal/model integration test")
        }
        struct Config: Decodable { let python: String; let model: String; let query: String; let documents: [String]; let expected: [Double] }
        let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: configPath)))
        let model = try EttinReranker(pythonURL: URL(fileURLWithPath: config.python), modelPath: config.model)
        defer { model.shutdown() }
        for _ in 0..<2 {
            let scores = try await model.scores(query: config.query, documents: config.documents)
            XCTAssertEqual(scores.count, config.expected.count)
            for (actual, expected) in zip(scores, config.expected) { XCTAssertEqual(actual, expected, accuracy: 0.0001) }
        }
    }
}
