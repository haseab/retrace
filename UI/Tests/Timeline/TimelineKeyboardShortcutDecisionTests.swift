import XCTest
import AppKit
import Combine
import Shared
import App
@testable import Retrace

@MainActor
final class TimelineKeyboardShortcutDecisionTests: XCTestCase {
    private let searchOverlayVisibilityDefaultsKey = "searchOverlayVisible"

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: searchOverlayVisibilityDefaultsKey)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: searchOverlayVisibilityDefaultsKey)
        super.tearDown()
    }

    func testQuickFilterShortcutsAreDistinctAndRequireOnlyOption() {
        for (keyCode, expected) in [(UInt16(3), TimelineQuickFilter.app), (32, .url), (13, .windowTitle)] {
            XCTAssertEqual(TimelineWindowController.quickFilterShortcut(keyCode: keyCode, modifiers: [.option]), expected)
            XCTAssertNil(TimelineWindowController.quickFilterShortcut(keyCode: keyCode, modifiers: []))
            XCTAssertNil(TimelineWindowController.quickFilterShortcut(keyCode: keyCode, modifiers: [.option, .command]))
        }
        XCTAssertNil(TimelineWindowController.quickFilterShortcut(keyCode: 17, modifiers: [.option]))
    }

    func testQuickFilterShortcutsDeferToTextEditors() {
        for keyCode: UInt16 in [3, 32, 13] {
            XCTAssertNil(TimelineWindowController.quickFilterShortcut(keyCode: keyCode, modifiers: [.option], isTextInputActive: true))
        }
    }

    func testQuickFiltersUseMetadataAsOneLiteralIncludeTerm() {
        let metadata = FrameMetadata(
            appBundleID: "com.example.browser",
            windowName: "Research, Notes | Draft - Browser",
            browserURL: "https://example.com/page?q=one,two&next=three"
        )
        let url = TimelineQuickFilter.url.criteria(for: metadata)
        let title = TimelineQuickFilter.windowTitle.criteria(for: metadata)
        XCTAssertEqual(TimelineAdvancedFilterDraftState.decodeMetadataFilter(url?.browserUrlFilter).includeTerms,
                       ["\"" + metadata.browserURL! + "\""])
        XCTAssertEqual(TimelineAdvancedFilterDraftState.decodeMetadataFilter(title?.windowNameFilter).includeTerms,
                       ["\"" + metadata.windowName! + "\""])
        XCTAssertNil(url?.selectedApps)
        XCTAssertNil(title?.browserUrlFilter)
        XCTAssertEqual(TimelineQuickFilter.app.criteria(for: metadata)?.selectedApps, ["com.example.browser"])
    }

    func testActiveQuickFiltersCanBeRemovedWithoutACurrentFrame() async {
        let viewModel = SimpleTimelineViewModel(coordinator: AppCoordinator())
        viewModel.filterCriteria = FilterCriteria(selectedApps: ["com.example.browser"],
            windowNameFilter: "Notes", browserUrlFilter: "https://example.com")
        viewModel.pendingFilterCriteria = viewModel.filterCriteria
        viewModel.test_windowFetchHooks.getFramesWithVideoInfo = { _, _, _, _, _ in [] }
        viewModel.test_windowFetchHooks.getFramesWithVideoInfoBefore = { _, _, _, _ in [] }
        viewModel.test_windowFetchHooks.getFramesWithVideoInfoAfter = { _, _, _, _ in [] }
        for filter in TimelineQuickFilter.allCases {
            viewModel.applyQuickFilter(filter, for: nil, trigger: "test")
            XCTAssertFalse(filter.isActive(in: viewModel.filterCriteria))
        }
        XCTAssertTrue(viewModel.activeQuickFilters.isEmpty)
        // With no frame an inactive filter cannot be enabled.
        viewModel.applyQuickFilter(.url, for: nil, trigger: "test")
        XCTAssertTrue(viewModel.activeQuickFilters.isEmpty)
        await viewModel.test_waitForFilterReload()
    }

    func testQuickFiltersAreUnavailableForMissingOrBlankMetadata() {
        let metadata = FrameMetadata(windowName: "  ", browserURL: "\n")
        for filter in TimelineQuickFilter.allCases {
            XCTAssertNil(filter.criteria(for: metadata))
        }
    }

    func testQuickFiltersCombineAndToggleOffIndependently() async {
        let viewModel = SimpleTimelineViewModel(coordinator: AppCoordinator())
        let metadata = FrameMetadata(appBundleID: "com.example.browser", windowName: "Research Notes", browserURL: "https://example.com/notes")
        let frame = FrameReference(id: FrameID(value: 10), timestamp: Date(timeIntervalSince1970: 1_780_000_000),
            segmentID: AppSegmentID(value: 10), frameIndexInSegment: 0, metadata: metadata)
        let input = TimelineFrame(frame: frame, videoInfo: nil, processingStatus: 2)
        viewModel.frames = [input]
        viewModel.test_windowFetchHooks.getFramesWithVideoInfo = { _, _, _, _, _ in
            [FrameWithVideoInfo(frame: frame, videoInfo: nil, processingStatus: 2)]
        }
        // Preserve unrelated advanced filters while stacking the three shortcuts.
        viewModel.filterCriteria.selectedTags = [42]
        viewModel.pendingFilterCriteria = viewModel.filterCriteria
        viewModel.applyQuickFilter(.windowTitle, for: input, trigger: "test")
        viewModel.applyQuickFilter(.url, for: input, trigger: "test")
        XCTAssertEqual(viewModel.activeQuickFilters, [.url, .windowTitle])
        viewModel.applyQuickFilter(.app, for: input, trigger: "test")
        XCTAssertEqual(viewModel.activeQuickFilters, [.app, .url, .windowTitle])
        XCTAssertEqual(viewModel.filterCriteria.selectedApps, ["com.example.browser"])
        XCTAssertEqual(viewModel.filterCriteria.browserUrlFilter, TimelineQuickFilter.url.criteria(for: metadata)?.browserUrlFilter)
        XCTAssertEqual(viewModel.filterCriteria.windowNameFilter, TimelineQuickFilter.windowTitle.criteria(for: metadata)?.windowNameFilter)

        viewModel.applyQuickFilter(.url, for: input, trigger: "test")
        XCTAssertEqual(viewModel.activeQuickFilters, [.app, .windowTitle])
        viewModel.applyQuickFilter(.windowTitle, for: input, trigger: "test")
        XCTAssertEqual(viewModel.activeQuickFilters, [.app])
        viewModel.applyQuickFilter(.app, for: input, trigger: "test")
        XCTAssertTrue(viewModel.activeQuickFilters.isEmpty)
        XCTAssertEqual(viewModel.filterCriteria.selectedTags, [42])
        await viewModel.test_waitForFilterReload()
    }

    func testLatestFilterWinsWhenAnEarlierQueryCompletesLate() async {
        let viewModel = SimpleTimelineViewModel(coordinator: AppCoordinator())
        let metadata = FrameMetadata(appBundleID: "com.example.browser", windowName: "Research Notes", browserURL: "https://example.com/notes")
        func frame(_ id: Int64) -> FrameReference {
            FrameReference(id: FrameID(value: id), timestamp: Date(timeIntervalSince1970: 1_780_000_000),
                segmentID: AppSegmentID(value: id), frameIndexInSegment: 0, metadata: metadata)
        }
        let input = TimelineFrame(frame: frame(10), videoInfo: nil, processingStatus: 2)
        let stale = FrameWithVideoInfo(frame: frame(100), videoInfo: nil, processingStatus: 2)
        let latest = FrameWithVideoInfo(frame: frame(200), videoInfo: nil, processingStatus: 2)
        let gate = QuickFilterQueryGate()
        viewModel.frames = [input]
        var displayedIDs: [Int64] = []
        let observation = viewModel.$frames.dropFirst().sink { frames in
            displayedIDs += frames.map { $0.frame.id.value }
        }
        viewModel.test_windowFetchHooks.getFramesWithVideoInfo = { _, _, _, criteria, _ in
            if criteria.selectedApps != nil && criteria.browserUrlFilter == nil {
                await gate.pause()
                return [stale]
            }
            return [latest]
        }
        viewModel.test_windowFetchHooks.getFramesWithVideoInfoBefore = { _, _, _, _ in [] }
        viewModel.test_windowFetchHooks.getFramesWithVideoInfoAfter = { _, _, _, _ in [] }
        viewModel.applyQuickFilter(.app, for: input, trigger: "test")
        await gate.waitUntilEntered()
        viewModel.applyQuickFilter(.url, for: input, trigger: "test")
        viewModel.applyQuickFilter(.windowTitle, for: input, trigger: "test")
        await gate.release()
        await viewModel.test_waitForFilterReload()
        XCTAssertEqual(viewModel.activeQuickFilters, [.app, .url, .windowTitle])
        XCTAssertEqual(viewModel.frames.map { $0.frame.id.value }, [200])
        XCTAssertFalse(displayedIDs.contains(100), "A superseded query must never replace the tape")
        withExtendedLifetime(observation) {}
    }

    func testOptionWPanelKeyEquivalentIsConsumedWithoutClosing() throws {
        let panel = KeyablePanel(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        var handled = 0
        panel.onQuickFilterKeyEquivalent = { event in
            guard TimelineWindowController.quickFilterShortcut(keyCode: event.keyCode, modifiers: event.modifierFlags) != nil else { return false }
            handled += 1
            return true
        }
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.option],
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: "∑", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13))
        XCTAssertTrue(panel.performKeyEquivalent(with: event))
        XCTAssertEqual(handled, 1)
        XCTAssertFalse(TimelineWindowController.shouldDismissTimelineWithCommandW(keyCode: 13, charactersIgnoringModifiers: "w", modifiers: [.option]))
    }

    func testFrameTextScanShortcutRequiresCommandShiftO() {
        XCTAssertTrue(TimelineWindowController.isFrameTextScanShortcut(keyCode: 31, modifiers: [.command, .shift]))
        XCTAssertFalse(TimelineWindowController.isFrameTextScanShortcut(keyCode: 31, modifiers: [.command]))
        XCTAssertFalse(TimelineWindowController.isFrameTextScanShortcut(keyCode: 31, modifiers: [.command, .shift, .option]))
        XCTAssertFalse(TimelineWindowController.isFrameTextScanShortcut(keyCode: 15, modifiers: [.command, .shift]))
    }

    func testShouldHandleKeyboardShortcutsWhenTimelineVisibleAndFrontmost() {
        XCTAssertTrue(
            TimelineWindowController.shouldHandleTimelineKeyboardShortcuts(
                isTimelineVisible: true,
                frontmostProcessID: 111,
                currentProcessID: 111
            )
        )
    }

    func testShouldIgnoreKeyboardShortcutsWhenTimelineHidden() {
        XCTAssertFalse(
            TimelineWindowController.shouldHandleTimelineKeyboardShortcuts(
                isTimelineVisible: false,
                frontmostProcessID: 111,
                currentProcessID: 111
            )
        )
    }

    func testShouldIgnoreKeyboardShortcutsWhenAnotherAppIsFrontmost() {
        XCTAssertFalse(
            TimelineWindowController.shouldHandleTimelineKeyboardShortcuts(
                isTimelineVisible: true,
                frontmostProcessID: 222,
                currentProcessID: 111
            )
        )
    }

    func testShouldIgnoreKeyboardShortcutsWhenFrontmostAppIsUnknown() {
        XCTAssertFalse(
            TimelineWindowController.shouldHandleTimelineKeyboardShortcuts(
                isTimelineVisible: true,
                frontmostProcessID: nil,
                currentProcessID: 111
            )
        )
    }

    func testShouldHandleKeysAddressedToKeyTimelinePanelWhenAnotherAppIsFrontmost() {
        XCTAssertTrue(
            TimelineWindowController.shouldHandleTimelineKeyboardShortcuts(
                isTimelineVisible: true,
                frontmostProcessID: 222,
                currentProcessID: 111,
                eventTargetsKeyTimelineWindow: true
            )
        )
    }

    func testShouldHandleKeysAddressedToKeyTimelinePanelWhenFrontmostAppIsUnknown() {
        XCTAssertTrue(
            TimelineWindowController.shouldHandleTimelineKeyboardShortcuts(
                isTimelineVisible: true,
                frontmostProcessID: nil,
                currentProcessID: 111,
                eventTargetsKeyTimelineWindow: true
            )
        )
    }

    func testHiddenTimelineDoesNotHandleKeysEvenWithMatchingWindow() {
        XCTAssertFalse(
            TimelineWindowController.shouldHandleTimelineKeyboardShortcuts(
                isTimelineVisible: false,
                frontmostProcessID: 222,
                currentProcessID: 111,
                eventTargetsKeyTimelineWindow: true
            )
        )
    }

    func testShouldToggleSearchOverlayShortcutWhenScrollIsNotActive() {
        XCTAssertTrue(
            TimelineWindowController.shouldToggleSearchOverlayFromShortcut(isActivelyScrolling: false)
        )
    }

    func testShouldNotToggleSearchOverlayShortcutWhenScrollIsActive() {
        XCTAssertFalse(
            TimelineWindowController.shouldToggleSearchOverlayFromShortcut(isActivelyScrolling: true)
        )
    }

    func testSearchOverlayShortcutOpensOverlayWhenHidden() {
        XCTAssertEqual(
            TimelineWindowController.searchOverlayShortcutAction(
                isSearchOverlayVisible: false,
                shouldRefocusSearchFieldBeforeClose: false
            ),
            .open
        )
    }

    func testSearchOverlayShortcutFocusesFieldBeforeClosingWhenVisibleResultsOwnFocus() {
        XCTAssertEqual(
            TimelineWindowController.searchOverlayShortcutAction(
                isSearchOverlayVisible: true,
                shouldRefocusSearchFieldBeforeClose: true
            ),
            .focusField
        )
    }

    func testSearchOverlayShortcutClosesOverlayWhenVisibleAndFieldAlreadyFocused() {
        XCTAssertEqual(
            TimelineWindowController.searchOverlayShortcutAction(
                isSearchOverlayVisible: true,
                shouldRefocusSearchFieldBeforeClose: false
            ),
            .close
        )
    }

    func testShouldDismissTimelineWithCommandW() {
        XCTAssertTrue(
            TimelineWindowController.shouldDismissTimelineWithCommandW(
                keyCode: 13,
                charactersIgnoringModifiers: "w",
                modifiers: [.command]
            )
        )
    }

    func testShouldNotDismissTimelineWithExtraModifierOrWrongKey() {
        XCTAssertFalse(
            TimelineWindowController.shouldDismissTimelineWithCommandW(
                keyCode: 13,
                charactersIgnoringModifiers: "w",
                modifiers: [.command, .shift]
            )
        )
        XCTAssertFalse(
            TimelineWindowController.shouldDismissTimelineWithCommandW(
                keyCode: 14,
                charactersIgnoringModifiers: "e",
                modifiers: [.command]
            )
        )
    }

    func testPresentSearchOverlayOpensWithoutClearingSearchQuery() {
        let viewModel = SimpleTimelineViewModel(coordinator: AppCoordinator())
        viewModel.searchViewModel.searchQuery = "network timeout"
        viewModel.isSearchOverlayVisible = false

        let didOpen = TimelineWindowController.presentSearchOverlay(
            on: viewModel,
            coordinator: nil,
            recentEntriesRevealDelay: 0.3
        )

        XCTAssertTrue(didOpen)
        XCTAssertTrue(viewModel.isSearchOverlayVisible)
        XCTAssertEqual(viewModel.searchViewModel.searchQuery, "network timeout")
    }

    func testPresentSearchOverlayDoesNotToggleClosedWhenAlreadyVisible() {
        let viewModel = SimpleTimelineViewModel(coordinator: AppCoordinator())
        viewModel.searchViewModel.searchQuery = "crash"
        viewModel.isSearchOverlayVisible = true

        let didOpen = TimelineWindowController.presentSearchOverlay(
            on: viewModel,
            coordinator: nil,
            recentEntriesRevealDelay: 0.3
        )

        XCTAssertFalse(didOpen)
        XCTAssertTrue(viewModel.isSearchOverlayVisible)
        XCTAssertEqual(viewModel.searchViewModel.searchQuery, "crash")
    }
}

private actor QuickFilterQueryGate {
    private var entered = false
    private var entryWaiter: CheckedContinuation<Void, Never>?
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func pause() async {
        entered = true
        entryWaiter?.resume()
        entryWaiter = nil
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilEntered() async {
        if entered { return }
        await withCheckedContinuation { entryWaiter = $0 }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
