import XCTest
@testable import App
import Shared

final class CLIAnswerLinksTests: XCTestCase {
    private func frame(source: FrameSource = .native) -> CLIFrameOutput {
        CLIFrameOutput(frameID: 42, timestamp: Date(timeIntervalSince1970: 1_704_067_200.123),
            appBundleID: nil, appName: nil, windowName: nil, browserURL: nil,
            segmentID: 1, videoID: 2, frameIndex: 0, source: source)
    }

    private func json<T: Encodable>(_ value: T) throws -> [String: Any] {
        let encoder = JSONEncoder()
        CLIDateCoding.configure(encoder)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(value)) as? [String: Any])
    }

    func testEveryEnvelopeIncludesAnswerInstructionsEvenWithoutHistory() throws {
        let output = try json(CLICommandEnvelope(command: "apps.list", result: CLIAppsListOutput(count: 0, apps: [])))
        let instructions = try XCTUnwrap(output["answerInstructions"] as? String)
        XCTAssertTrue(instructions.contains("Retrace moments"))
        XCTAssertTrue(instructions.contains("deepLinks"))
        XCTAssertEqual((output["deepLinks"] as? [Any])?.count, 0)
        XCTAssertNotNil(output["result"], "Existing result shape must remain available")
        let error = try json(CLIErrorEnvelope(error: CLIErrorPayload(code: "test", message: "Unavailable")))
        XCTAssertEqual(error["answerInstructions"] as? String, instructions)
        XCTAssertEqual((error["deepLinks"] as? [Any])?.count, 0)
        XCTAssertNotNil(error["error"])
    }

    func testAroundLinksRoundTripSourceAndFrameAndDeduplicateAnchor() throws {
        let anchor = frame()
        let output = CLIAroundOutput(
            anchor: CLIAroundAnchorOutput(requestedAt: nil, requestedFrameID: 42, matchedFrame: anchor),
            beforeCount: 0, afterCount: 1,
            frames: [CLIAroundFrameOutput(position: "anchor", frame: anchor),
                     CLIAroundFrameOutput(position: "after", frame: frame(source: .rewind))])
        let encoded = try json(CLICommandEnvelope(command: "around", result: output))
        let links = try XCTUnwrap(encoded["deepLinks"] as? [[String: Any]])
        XCTAssertEqual(links.count, 2, "Same frame ID in different sources must remain distinct")
        for (link, source) in zip(links, [FrameSource.native, .rewind]) {
            let url = try XCTUnwrap(URL(string: try XCTUnwrap(link["url"] as? String)))
            let state = try XCTUnwrap(CLIDeeplinkBuilder.decodedTimelineState(from: url))
            XCTAssertEqual(state.frameID, 42)
            XCTAssertEqual(state.source, source)
            XCTAssertEqual(try XCTUnwrap(state.timestamp).timeIntervalSince1970,
                           anchor.timestamp.timeIntervalSince1970, accuracy: 0.001)
        }
    }

    func testSearchIncludesReadyToCopyLinksAndEmptySearchHasNone() throws {
        let query = CLISearchQueryOutput(text: "example", exact: false, limit: 10, sort: .relevance,
            filters: CLISearchFiltersOutput(appBundleIDs: [], excludedAppBundleIDs: [], dateRanges: [],
                urlTerms: [], excludedURLTerms: [], windowTerms: [], excludedWindowTerms: [],
                tagNames: [], excludedTagNames: [], commentFilter: "all", hiddenFilter: "exclude"))
        let result = CLISearchResultOutput(resultID: 1, frameID: 42, timestamp: frame().timestamp,
            appBundleID: nil, appName: nil, windowName: nil, browserURL: nil,
            snippet: "example", matchedText: "example", relevanceScore: 1,
            segmentID: 1, videoID: 2, frameIndex: 0, source: .rewind)
        for results in [[result], []] {
            let output = CLISearchOutput(query: query, resultCount: results.count, searchTimeMs: 0,
                storedResultsAvailable: false, nextCursor: nil, results: results)
            let encoded = try json(CLICommandEnvelope(command: "search", result: output))
            let links = try XCTUnwrap(encoded["deepLinks"] as? [[String: Any]])
            XCTAssertEqual(links.count, results.count)
            if let link = links.first {
                let url = try XCTUnwrap(URL(string: try XCTUnwrap(link["url"] as? String)))
                let state = try XCTUnwrap(CLIDeeplinkBuilder.decodedTimelineState(from: url))
                XCTAssertEqual(state.frameID, result.frameID)
                XCTAssertEqual(state.source, result.source)
            }
        }
    }

    func testExtractRetainsLinkAfterSearchResultIsInspected() throws {
        let target = CLIExtractTargetOutput(requestedAt: nil, requestedFrameID: 42,
            requestedResultID: nil, matchedFrame: frame(source: .rewind))
        let encoded = try json(CLICommandEnvelope(command: "extract.text",
            result: CLIExtractTextOutput(target: target, text: "Example content", nodeCount: 1)))
        let links = try XCTUnwrap(encoded["deepLinks"] as? [[String: Any]])
        XCTAssertEqual(links.count, 1)
        let url = try XCTUnwrap(URL(string: try XCTUnwrap(links.first?["url"] as? String)))
        XCTAssertEqual(CLIDeeplinkBuilder.decodedTimelineState(from: url)?.source, .rewind)
    }

    func testUsageLinksCoverLongWindowWithValidDashboardRanges() throws {
        let start = Date(timeIntervalSince1970: 1_704_067_200)
        let end = start.addingTimeInterval(70 * 86_400)
        let output = CLIUsageAppsOutput(timeWindow: CLIUsageTimeWindowOutput(
            requestedFrom: "2024-01-01", requestedTo: "2024-03-11", resolvedFrom: start, resolvedTo: end),
            limit: 10, returnedCount: 0, totalDurationSeconds: 0, results: [])
        let encoded = try json(CLICommandEnvelope(command: "usage.apps", result: output))
        let links = try XCTUnwrap(encoded["deepLinks"] as? [[String: Any]])
        XCTAssertEqual(links.count, 3)
        var previousEnd = Int64(start.timeIntervalSince1970 * 1000)
        for link in links {
            let url = try XCTUnwrap(URLComponents(string: try XCTUnwrap(link["url"] as? String)))
            XCTAssertEqual(url.host, "dashboard")
            let items = Dictionary(uniqueKeysWithValues: (url.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            let from = try XCTUnwrap(Int64(items["start"] ?? ""))
            let to = try XCTUnwrap(Int64(items["end"] ?? ""))
            XCTAssertEqual(from, previousEnd)
            XCTAssertLessThanOrEqual(to - from, 31 * 86_400_000)
            previousEnd = to
        }
        XCTAssertEqual(previousEnd, Int64(end.timeIntervalSince1970 * 1000))
    }
}
