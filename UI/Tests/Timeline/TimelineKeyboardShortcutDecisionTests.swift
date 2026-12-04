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

    func testQuickFilterToggleComparesDecodedTermsAndRequiresNoOtherFilters() {
        let metadata = FrameMetadata(windowName: "Research, Notes", browserURL: "https://example.com/page")
        for filter in [TimelineQuickFilter.url, .windowTitle] {
            var applied = filter.criteria(for: metadata)!
            XCTAssertTrue(filter.matches(applied, metadata: metadata))
            applied.dateRanges = []
            applied.selectedTags = []
            XCTAssertTrue(filter.matches(applied, metadata: metadata))
            if filter == .url {
                applied.browserUrlFilter = "\"" + metadata.browserURL! + "\""
            } else {
                applied.windowNameFilter = "\"" + metadata.windowName! + "\""
            }
            XCTAssertTrue(filter.matches(applied, metadata: metadata))
            applied.selectedApps = ["com.example.browser"]
            XCTAssertFalse(filter.matches(applied, metadata: metadata))
            XCTAssertFalse(filter.matches(.none, metadata: metadata))
        }
    }

    func testQuickFiltersAreUnavailableForMissingOrBlankMetadata() {
        let metadata = FrameMetadata(windowName: "  ", browserURL: "\n")
        for filter in TimelineQuickFilter.allCases {
            XCTAssertNil(filter.criteria(for: metadata))
        }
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
