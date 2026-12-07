import XCTest
@testable import App
import Shared

final class CLIOutputContractTests: XCTestCase {
    func testLegacySearchQueryDecodesAsHybridAndExplicitModeRoundTrips() throws {
        let query = SearchQuery(text: "cobalt", retrievalMode: .fts)
        let encoded = try JSONEncoder().encode(query)
        XCTAssertEqual(try JSONDecoder().decode(SearchQuery.self, from: encoded).retrievalMode, .fts)
        var legacy = try jsonObject(from: encoded)
        legacy.removeValue(forKey: "retrievalMode")
        let decoded = try JSONDecoder().decode(SearchQuery.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(decoded.retrievalMode, .hybrid)
    }

    func testLayeredQueryAndCursorSurviveJSONAndLegacyPayloadStillDecodes() throws {
        let query = SearchQuery(text: "invoice subscription", cursor: SearchPageCursor(semanticRankOffset: 20),
            mode: .relevant, retrievalMode: .fts, semanticRankQuery: "charged twice")
        let encoded = try JSONEncoder().encode(query)
        let decoded = try JSONDecoder().decode(SearchQuery.self, from: encoded)
        XCTAssertEqual(decoded.semanticRankQuery, "charged twice")
        XCTAssertEqual(decoded.cursor?.semanticRankOffset, 20)
        var legacy = try jsonObject(from: encoded)
        legacy.removeValue(forKey: "semanticRankQuery")
        legacy["cursor"] = ["native": ["timestamp": 1, "frameID": 2]]
        let old = try JSONDecoder().decode(SearchQuery.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(old.semanticRankQuery)
        XCTAssertNil(old.cursor?.semanticRankOffset)
    }

    func testSearchHandoffPreservesModeAndLegacyPayloadDefaultsToHybrid() throws {
        let state = CLIDeeplinkSearchState(queryText: "cobalt", retrievalMode: .fts)
        let url = try XCTUnwrap(CLIDeeplinkBuilder.searchURL(state: state))
        XCTAssertEqual(CLIDeeplinkBuilder.decodedSearchState(from: url)?.retrievalMode, .fts)
        var legacy = try jsonObject(from: JSONEncoder().encode(state))
        legacy.removeValue(forKey: "retrievalMode")
        let decoded = try JSONDecoder().decode(CLIDeeplinkSearchState.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(decoded.retrievalMode ?? .hybrid, .hybrid)
    }

    func testLegacyTimelineStateWithoutSourceStillDecodes() throws {
        let decoded = try JSONDecoder().decode(CLIDeeplinkTimelineState.self, from: Data("{\"frameID\":42}".utf8))
        XCTAssertEqual(decoded.frameID, 42)
        XCTAssertNil(decoded.source)
    }

    func testOpenOutputEncodesStableTimelineKeys() throws {
        let encoder = JSONEncoder()
        CLIDateCoding.configure(encoder)

        let output = CLIOpenOutput(
            url: "retrace://timeline?state=abc",
            opened: true,
            route: "timeline",
            timeline: CLIDeeplinkTimelineState(
                timestamp: Date(timeIntervalSince1970: 1_704_067_200.123),
                frameID: 123_456
            )
        )

        let json = try jsonObject(from: encoder.encode(output))

        XCTAssertEqual(json["url"] as? String, "retrace://timeline?state=abc")
        XCTAssertEqual(json["opened"] as? Bool, true)
        XCTAssertEqual(json["route"] as? String, "timeline")

        let timeline = try XCTUnwrap(json["timeline"] as? [String: Any])
        XCTAssertEqual((timeline["frameID"] as? NSNumber)?.int64Value, 123_456)
        XCTAssertNotNil(timeline["timestamp"] as? String)
        XCTAssertNil(json["search"])
    }

    func testAppsListOutputEncodesStableKeys() throws {
        let output = CLIAppsListOutput(
            count: 1,
            apps: [
                CLIAppsListEntryOutput(
                    bundleID: "com.google.Chrome",
                    appName: "Google Chrome",
                    bundleSuffix: "Chrome",
                    installed: true
                )
            ]
        )

        let json = try jsonObject(from: JSONEncoder().encode(output))

        XCTAssertEqual(json["count"] as? Int, 1)
        let apps = try XCTUnwrap(json["apps"] as? [[String: Any]])
        let first = try XCTUnwrap(apps.first)
        XCTAssertEqual(first["bundleID"] as? String, "com.google.Chrome")
        XCTAssertEqual(first["appName"] as? String, "Google Chrome")
        XCTAssertEqual(first["bundleSuffix"] as? String, "Chrome")
        XCTAssertEqual(first["installed"] as? Bool, true)
    }

    func testHelpOutputEncodesStableKeys() throws {
        let output = CLIHelpOutput(
            topicPath: ["search"],
            summary: "Search history.",
            usage: "retrace search <query...>",
            notes: ["All commands emit JSON."],
            subcommands: [CLIHelpSubcommandOutput(name: "search", summary: "Search history.")],
            options: [CLIHelpOptionOutput(flag: "--range", valueName: "start..end", repeatable: true, description: "Date range.")],
            examples: ["retrace search openai"]
        )

        let json = try jsonObject(from: JSONEncoder().encode(output))

        XCTAssertEqual(json["topicPath"] as? [String], ["search"])
        XCTAssertEqual(json["summary"] as? String, "Search history.")
        XCTAssertEqual(json["usage"] as? String, "retrace search <query...>")
        XCTAssertNotNil(json["notes"] as? [String])
        XCTAssertNotNil(json["subcommands"] as? [[String: Any]])
        XCTAssertNotNil(json["options"] as? [[String: Any]])
        XCTAssertNotNil(json["examples"] as? [String])
    }

    func testCompletionsOutputEncodesStableKeys() throws {
        let output = CLICompletionsOutput(shell: .zsh, script: "#compdef retrace")
        let json = try jsonObject(from: JSONEncoder().encode(output))

        XCTAssertEqual(json["shell"] as? String, "zsh")
        XCTAssertEqual(json["script"] as? String, "#compdef retrace")
    }

    private func jsonObject(from data: Data) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: data, options: [])
        return try XCTUnwrap(object as? [String: Any])
    }
}
