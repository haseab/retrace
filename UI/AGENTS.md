# UI Module - Agent Instructions

You are the **UI** agent responsible for building the SwiftUI interface for Retrace.

**Status**: ✅ Fully implemented with modern SwiftUI design. Timeline, dashboard, search, settings, onboarding, feedback, and bundled crash-recovery helper integration all working. Global hotkeys functional (Cmd+Shift+T for timeline, Cmd+Shift+D for dashboard). Menu bar integration complete. Automatic move-to-Applications prompting has been removed. **Apple Silicon required**. Audio transcription UI not implemented (planned for future release).

## Your Directory

```
UI/
├── Localization/
│   ├── InterfaceCopy.swift             # Stable UI keys and English source strings
│   ├── InterfaceLanguage.swift         # Active snapshot and language preferences
│   ├── LanguageStore.swift             # Kit export, pack validation and local caches
│   └── LanguageSettingsCard.swift      # Settings controls and optional Apple Translation
├── Assets.xcassets/
│   ├── AppIcon.appiconset/             # App icon assets
│   ├── CreatorProfile.imageset/        # Creator profile image shown in onboarding/milestones
│   ├── InPageURLInstructions.imageset/ # Settings screenshot for Chromium browser in-page URL setup
│   ├── SafariInPageURLMenu.imageset/   # Safari screenshot: open Develop > Developer Settings
│   ├── SafariInPageURLToggle.imageset/ # Safari screenshot: enable Allow JavaScript from Apple Events
│   └── SafariInPageURLAllow.imageset/  # Safari screenshot: confirmation dialog with Allow button
├── Views/
│   ├── FullscreenTimeline/
│   │   └── PIPThumbnailView.swift      # Secondary-display thumbnail swap UI
│   ├── Timeline/
│   │   ├── TimelineView.swift           # Main timeline scrubber
│   │   ├── TimelineBar.swift            # Horizontal scrollable bar
│   │   ├── FrameThumbnail.swift         # Individual frame preview
│   │   └── SessionIndicator.swift       # App session markers
│   ├── FullscreenTimeline/
│   │   ├── SpotlightSearchOverlay.swift # Primary search overlay UI
│   │   ├── SearchFilterBar.swift        # Search filters and controls
│   │   ├── CommentComposerChrome.swift  # Shared header/button/chip/editor chrome for timeline and quick-comment composers
│   │   ├── CommentContextPreviewCard.swift # Shared context-preview card used by timeline and quick-comment composers
│   │   ├── StandaloneCommentComposerWindowController.swift # Floating quick-comment window controller
│   │   └── StandaloneQuickCommentView.swift # Dedicated standalone quick-comment UI
│   ├── Dashboard/
│   │   ├── DashboardView.swift          # Main dashboard
│   │   ├── DashboardWindowController.swift # Dashboard window lifecycle
│   │   ├── ChangelogView.swift          # Appcast-powered release notes view
│   │   ├── AppUsageListView.swift       # App, website, and window usage breakdown with automatic hyphen-prefix groups using the website/domain row hierarchy
│   │   ├── DashboardUsageActions.swift # Native usage context menus, exact grouping targets, and bulk hide/delete confirmations
│   │   ├── AppUsageHardDriveView.swift  # App usage treemap
│   │   ├── AppSessionsDetailView.swift # App/window session details
│   │   ├── MiniLineGraphView.swift      # Daily statistic graphs
│   │   ├── SystemMonitorView.swift     # CPU and memory monitor
│   │   └── SystemMonitorWindowController.swift # System Monitor window lifecycle
│   ├── Feedback/
│   │   ├── FeedbackFormView.swift       # Feedback sheet with form, sending, and success states
│   │   ├── FeedbackDiagnosticsPresentation.swift # Feedback diagnostics section building + readable formatting helpers
│   │   ├── FeedbackModels.swift         # Feedback launch context, diagnostics, and payload models
│   │   ├── FeedbackSubmissionExport.swift # Feedback export text/JSON generation + filtered payload builder
│   │   ├── FeedbackCrashCompaction.swift # Crash-report compaction helpers for feedback exports/submissions
│   │   ├── FeedbackCompression.swift    # Shared gzip compression utility for feedback payloads/exports
│   │   ├── FeedbackDiagnosticsCollector.swift # Diagnostic snapshot collection helpers (system/settings/perf/memory summaries)
│   │   ├── FeedbackLogSnapshotter.swift # Log-tail filtering/grouping/snapshot helpers for feedback diagnostics
│   │   ├── FeedbackSubmissionTransport.swift # Feedback submission request construction + network transport helpers
│   │   ├── FeedbackExportIO.swift      # Screenshot capture and feedback diagnostics/report export file I/O
│   │   └── FeedbackService.swift        # Feedback submission and export implementation
│   └── Settings/
│       ├── SettingsView.swift           # Thin settings shell hosting navigation, alerts, and top-level wiring
│       ├── SettingsSidebar.swift        # Sidebar navigation + content header
│       ├── SettingsSearchOverlay.swift  # Cmd+K overlay and card routing
│       ├── SettingsDefaults.swift       # Shared settings defaults + master-key setup support types
│       ├── SettingsTab.swift            # Tab metadata and reset routing
│       ├── SettingsSearchEntry.swift    # Search index entry model
│       ├── SettingsSearchField.swift    # AppKit-backed search field
│       ├── SettingsShortcutCaptureField.swift # Global shortcut recorder
│       ├── SettingsCard.swift           # Shared settings card container
│       ├── ExcludedAppChip.swift        # App exclusion chip
│       ├── RetentionAppsChip.swift      # Retention app exclusion chip
│       ├── RetentionTagsChip.swift      # Retention tag exclusion chip
│       ├── FlowLayout.swift             # Flow layout helper for settings chips
│       ├── DatabaseSchemaView.swift     # Database schema sheet content
│       ├── InPageURLInstructionViews.swift # Reusable in-page URL instructions UI
│       └── Sections/
│           ├── GeneralSettingsView.swift
│           ├── GeneralSettingsActions.swift
│           ├── CaptureSettingsView.swift
│           ├── CaptureSettingsActions.swift
│           ├── InPageURLCollectionSettingsView.swift
│           ├── InPageURLTargetSettingsActions.swift
│           ├── InPageURLVerificationSettingsActions.swift
│           ├── InPageURLVerificationScriptActions.swift
│           ├── StorageSettingsView.swift
│           ├── ExportDataSettingsView.swift
│           ├── PrivacySettingsView.swift
│           ├── PrivacyMasterKeyActions.swift
│           ├── PrivacySettingsActions.swift
│           ├── PhraseLevelRedactionSettingsView.swift
│           ├── PhraseRedactionMethodPicker.swift # Scramble/permanent selector with future-match scope and reveal explanation
│           ├── PrivateModeAutomationSettingsView.swift
│           ├── PowerSettingsView.swift
│           ├── TagManagementSettingsView.swift
│           ├── AdvancedSettingsActions.swift # CLI installation controls and background launcher operations
│           ├── AdvancedSettingsView.swift
│           ├── SemanticSearchSettingsView.swift # Semantic Search card (Advanced tab + settings search); observes the shared SemanticSearchSettingsModel
│           ├── SmarterSearchViews.swift # Consent sheet, model details, announcement and System Monitor card
│           ├── SettingsFeedbackActions.swift
│           ├── SettingsUtilityActions.swift
│           └── SettingsLaunchAndResetActions.swift
├── CrashRecoveryHelper/
│   └── main.swift                       # Bundled launch-agent XPC helper supervising unexpected app termination
├── CrashRecoverySupport/
│   └── CrashRecoverySupport.swift       # Shared crash-recovery constants, disconnect suppression, and XPC protocol
├── LaunchAgents/
│   └── io.retrace.app.crash-recovery.plist # SMAppService launch-agent plist for crash recovery
├── Components/
│   ├── CapturedURLPolicy.swift # HTTP(S)-only captured-link dispatch validation
│   ├── MasterKeyRedactionFlowCoordinator.swift # Shared missing-master-key prompt/recovery coordinator
│   ├── BoundingBoxOverlay.swift         # Text region highlighting
│   ├── WatchdogRecoveryState.swift      # Synchronous expected-exit guard shared with watchdog recovery
│   ├── CrashRecoveryManager.swift       # App-side SMAppService/XPC lifecycle manager
│   ├── SessionTimeline.swift            # App session visualization
│   ├── DeeplinkHandler.swift            # Search, timeline, and exact dashboard date/time URL routing
│   ├── LaunchMenuRouting.swift          # Shared dashboard/timeline/settings/system-monitor routing and frontmost-window checks for app/status menus
│   ├── DashboardRevealScheduler.swift  # Cancellable activation/reopen fallback giving URL delivery precedence
│   ├── AppMetadataCache.swift           # App name/icon lookup caches and app icon view
│   ├── FaviconProvider.swift            # Favicon memory+disk cache and favicon view
│   ├── FocusableTextInputSupport.swift  # Shared AppKit-backed text input wrapper and right-click deferral helpers for borderless UI surfaces
│   ├── ProcessCPUMonitor.swift          # Shared process CPU+memory sampler + bounded 12h tally aggregation
│   ├── ProcessMonitorHistoryStore.swift # Incremental bucket journal, legacy tally loading, bounded compaction and crash-safe reset
│   ├── ProcessUsageLogCleanup.swift     # Removes the unused legacy raw CPU log without reading it
│   ├── ProcessMemoryCardPresentation.swift # Local presentation controller + row builder for memory monitor card
│   ├── ProcessMonitorModels.swift       # System Monitor snapshot/models + ranking/build helpers
│   ├── HoverLatchedScrollMonitor.swift  # Shared nested-scroll latch helper for hover-routed inner scroll regions
│   ├── FilterPopoverComponents.swift   # Shared filters; date input preserves exact times and expands date-only bounds to full days
│   ├── ProcessCPUSummaryCard.swift      # System Monitor CPU table/card UI
│   ├── ProcessMemorySummaryCard.swift   # System Monitor memory table/card UI
│   ├── RetraceAboutPanel.swift          # Custom About panel content and window factory used by the app menu
│   ├── PreviewCacheMaintenance.swift # O(1) byte totals, bounded FIFO disk worker, batched cleanup, preview keys/costs
│   └── UIMemoryEstimators.swift         # Shared UI memory-estimation helpers for telemetry
├── ViewModels/
│   ├── SimpleTimelineViewModel.swift    # Fullscreen timeline state, caching, playback, filters, OCR overlays
│   ├── SearchViewModel.swift
│   ├── DashboardViewModel.swift
│   ├── DashboardViewModel+Metrics.swift # Extracted dashboard/timeline/system-monitor metric recording helpers
│   ├── TimelineMetrics.swift         # Timeline-scoped daily_metrics helpers and shared UI metric recorder glue
│   ├── TimelineYouTubeLinkSupport.swift # Shared YouTube timestamping + OCR markdown-link extraction helpers for timeline flows
│   ├── UIMetricsRecorder.swift       # Shared UI metric recording + JSON payload helpers
│   ├── CrashRecoveryBannerModel.swift   # Dashboard-facing banner state derived from crash recovery manager status
│   ├── CommentComposerTargetDisplayInfo.swift # Shared display metadata/title logic for timeline and quick-comment composers
│   ├── FeedbackViewModel.swift          # Feedback form state, diagnostics, export, submission
│   ├── FeedbackSubmissionProgress.swift # Feedback submission stage copy/progress metadata
│   ├── QuickCommentComposerViewModel.swift # Standalone quick-comment target, tag, attachment, and submit state
│   ├── SettingsViewModel.swift
│   └── Settings/
│       ├── SettingsShellViewModel.swift
│       ├── GeneralSettingsViewModel.swift
│       ├── CaptureSettingsViewModel.swift
│       ├── InPageURLSettingsViewModel.swift
│       ├── StorageSettingsViewModel.swift
│       ├── PrivacySettingsViewModel.swift
│       ├── PowerSettingsViewModel.swift
│       ├── TagsSettingsViewModel.swift
│       ├── AdvancedSettingsViewModel.swift
│       └── SemanticSearchSettingsModel.swift # One per AppCoordinator, outlives the card: switches, download-then-enable, reset, status polling pace
└── Tests/
    ├── Support/PreviewCacheMaintenanceTests.swift # Real-image/disk cleanup, invalidation, accounting, crop identity and queue-budget regressions
    ├── BuildInfoAndUpdaterTests.swift    # Build metadata formatting + updater version fallback tests
    ├── CommentComposerTargetContextTests.swift # Comment-target utilities and quick-comment persisted-preview source coverage
    ├── CrashRecoverySupportTests.swift   # Crash-recovery bundle resolution and registration policy coverage
    ├── CrashReportSupportTests.swift     # Dashboard crash/WAL report discovery and launch-context coverage
    ├── CumulativeScreenTimeTrackerTests.swift # Persisted screen-time reconciliation coverage for milestone/reminder thresholds
    ├── QuitConfirmationPresentationTests.swift # Quit alert anchor-window selection coverage
    ├── FeedbackExportTests.swift         # Feedback report formatting, gzip OCR error preservation and section-consent coverage
    ├── FeedbackSubmissionProgressTests.swift # Feedback sending-state sequence coverage
    ├── HyperlinkMappingTests.swift       # Stored hyperlink row to OCR-node mapping coverage
    ├── FaviconProviderTests.swift        # Favicon memory-vs-disk cache behavior coverage
    ├── HyperlinkResolutionTests.swift    # Hyperlink parsing/resolution coverage
    ├── AppNameResolverInstalledAppsTests.swift # Installed-app scan deduplication coverage
    ├── SearchViewModelAvailableAppsTests.swift # Search app-list merge/deduplication coverage
    ├── SpotlightSearchOverlayRecentEntryAppMapTests.swift # Recent entry app-name map deduplication coverage
    ├── Search/SearchPaginationCancellationTests.swift # Search stale-pagination cancellation coverage on mode/sort changes
    ├── Search/SearchLoadMoreDeduplicationTests.swift # A later page repeating frames already shown: no repeats, no stalled scrolling
    ├── DashboardAppUsageDateRangeTests.swift # Dashboard date/time range normalization and cache coverage
    ├── DashboardRevealSchedulerTests.swift # Activation/URL ordering, cancellation, and later Dock reopen coverage
    ├── DateRangePresetShortcutTests.swift # Date/time parsing, round-trip formatting, full-day bounds, and preset shortcuts
    ├── CaptureIntervalSettingsTests.swift # Live capture-interval config update coverage
    ├── ProcessCPUDisplayMetricsTests.swift # CPU sampler display math and live ranking coverage
    ├── SearchHighlightTooltipTests.swift # Search highlight tooltip hover/dismiss coverage
    ├── Dashboard/                        # Dashboard-specific XCTestCase files
    │   └── DashboardUsageActionsTests.swift # Real SQLite bulk-action scope, hidden exclusion, and preparation coverage
    ├── MenuBar/                          # Menu bar interaction tests
    ├── Search/                           # Search/deeplink/overlay XCTestCase files
    ├── Settings/                         # Settings-focused XCTestCase files, including shell/view-model coverage
    │   └── InterfaceLanguageTests.swift  # Kit round trips, live changes and fallback
    │   └── SemanticSearchSettingsModelTests.swift # Download-then-enable without a card, stop/reset, metrics-neutral reset, status polling pace
    ├── Support/                          # Shared XCTest helpers and support-only tests
    │   └── FocusableTextInputSupportTests.swift # Borderless text-input keyboard shortcut, right-click deferral, and menu-filter coverage
    ├── SystemMonitor/                    # System monitor XCTestCase files
    │   ├── ProcessMonitorHistoryStoreTests.swift # File-backed incremental writes, migration, retention, recovery and reset coverage
    │   └── ProcessUsageLogCleanupTests.swift # Large legacy log cleanup and tally/recording preservation
    ├── Timeline/TimelineCoordinatorVisibilityDecisionTests.swift # Timeline coordinator visibility generation/race policy coverage
    ├── Timeline/TimelineCopyFeedbackTests.swift # Timeline copy image/text toast feedback coverage
    ├── Timeline/TimelinePositionRecoveryHintTests.swift # Timeline reopen Cmd+Z recovery hint behavior and policy coverage
    └── Timeline/                         # Timeline XCTestCase files
```

## System Monitor History Persistence

- The sampler actor retains the bounded 12-hour tally while idle; it drops only derived chart state.
- `ProcessMonitorHistoryStore` reads the legacy tally JSON and migrates on the next changed save.
- Saves append changed time buckets, removed bucket keys, and latest-sample metadata once per minute. Closing the monitor and normal app termination flush pending history.
- The checkpoint is compacted after 30 minutes or before the update journal exceeds 4 MB. Sequence numbers prevent old journal records from replaying over a newer checkpoint or reset.
- Incomplete trailing appends are removed before the next write. Other corrupt history is preserved until an explicit Restart Baseline.
- File access stays on the sampler actor, including initial loading. Isolated tests supply a temporary storage root; never use the user's live history for mutation tests.

## Feature Requirements

### 1. Timeline View (Primary Interface)

**Activation**: Global keyboard shortcut `Cmd+Shift+T`

**Layout**:
```
┌─────────────────────────────────────────────────────┐
│  [Search Bar]                      [Settings] [•••] │
├─────────────────────────────────────────────────────┤
│                                                     │
│              [Large Frame Preview]                  │
│                  (current frame)                    │
│                                                     │
├─────────────────────────────────────────────────────┤
│  ◄──────────────────────────────────────────────►  │
│  [════════════════════════════════════════════]     │
│  ^                     ^                      ^     │
│  9:00 AM            12:00 PM               3:00 PM  │
│                                                     │
│  [Chrome] [VS Code] [Slack] [Chrome] [Terminal]    │
│   ━━━━━━  ━━━━━━━━  ━━━━━  ━━━━━━━━  ━━━━━━━━━     │
└─────────────────────────────────────────────────────┘
```

**Features**:
- **Horizontal scrolling**: Click and drag, or use arrow keys
- **Zoom levels**: Hour / Day / Week views
- **Frame thumbnails**: Show every Nth frame based on zoom level
- **Session markers**: Color-coded bars showing app usage periods
- **Hover preview**: Show frame thumbnail on hover
- **Click to jump**: Click any point to jump to that timestamp
- **Smooth scrolling**: 60fps animations
- **Keyboard navigation**:
  - `←/→`: Previous/next frame
  - `Shift+←/→`: Jump 1 minute
  - `Cmd+←/→`: Jump 1 hour
  - `Space`: Play/pause auto-scroll
  - `/`: Focus search bar

**Session Indicators**:
- Each app session is a horizontal bar with:
  - App icon
  - App name
  - Duration
  - Color based on app bundle ID (consistent hashing)
- Click session to filter timeline to that app
- Hover to see metadata (window title, URL if browser)

**Performance**:
- Virtualized scrolling (only render visible thumbnails)
- Lazy load frames as needed
- Cache thumbnails in memory (LRU eviction)
- Background thumbnail generation

### 2. Search View

**Activation**:
- Keyboard shortcut: `Cmd+F`
- Click search bar in timeline

**Layout**:
```
┌─────────────────────────────────────────────────────┐
│  Search: [error message in chrome         ] [⌘F]   │
│  Filters: [App ▼] [Date ▼] [OCR/Audio ▼]           │
├─────────────────────────────────────────────────────┤
│  Results (142 matches)                              │
│  ┌──────────────────────────────────────────────┐  │
│  │ [Thumbnail] Chrome • 2:34 PM                 │  │
│  │             Error message in console.log     │  │
│  │             ...cannot read property of null  │  │
│  └──────────────────────────────────────────────┘  │
│  ┌──────────────────────────────────────────────┐  │
│  │ [Thumbnail] VS Code • 2:31 PM                │  │
│  │             // TODO: fix error handling      │  │
│  │             throw new Error('message')       │  │
│  └──────────────────────────────────────────────┘  │
│  ...                                                │
└─────────────────────────────────────────────────────┘
```

**Features**:
- **Real-time search**: Results update as you type (debounced 300ms)
- **Filters**:
  - App filter (multiselect dropdown)
  - Date range picker
  - Content type (OCR text / Audio transcription)
- **Result row shows**:
  - Frame thumbnail
  - Timestamp (formatted: "Today 2:34 PM", "Yesterday", "Jan 15")
  - App icon + name
  - Text snippet with **highlighted match**
  - Relevance score (FTS ranking)
- **Click result**: Opens frame viewer with highlights
- **Keyboard navigation**:
  - `↑/↓`: Navigate results
  - `Enter`: Open selected result
  - `Esc`: Close search
  - `Cmd+↑/↓`: Jump to first/last result

**Deeplinks**:

Format (canonical): `retrace://search?q={query}&t={unix_ms}&app={bundle_id}`
Legacy compatibility: `timestamp={unix_ms}` is also accepted.

Examples:
```
retrace://search?q=error&t=1704067200000
retrace://search?q=password&app=com.google.Chrome
retrace://search?timestamp=1704067200000
```

Implementation:
```swift
// In DeeplinkHandler.swift
func handleURL(_ url: URL) {
    guard url.scheme == "retrace" else { return }

    let params = url.queryParameters
    let timestampMs = params["t"] ?? params["timestamp"]   // support both keys
    let timestamp = timestampMs.flatMap(Int64.init).map { Date(timeIntervalSince1970: TimeInterval($0) / 1000.0) }

    switch url.host {
    case "search":
        let query = params["q"]
        let app = params["app"]

        openSearch(query: query, timestamp: timestamp, app: app)
    case "timeline":
        openTimeline(at: timestamp)
    default:
        break
    }
}
```

**Share functionality**:
- Right-click result → Copy Link
- Generates deeplink to share with others (or paste into notes)

**Dashboard breakdown links**:

Timeline and search deeplinks open their overlay without revealing a hidden dashboard.
AppKit activation/reopen fallbacks wait 150 ms for URL delivery and are cancelled
when a valid deeplink arrives. Automatic reveals stay suppressed until the timeline
opens or closes; explicit dashboard commands and dashboard links still work.
The timeline controller shares that scheduler: any explicit timeline open cancels
older automatic reveals, and every completed/failed show attempt releases suppression.
Cold-start automatic reveals are tracked separately from explicit dashboard requests,
so a queued timeline/search link cannot inherit an earlier automatic dashboard request.

- `retrace://dashboard` opens the dashboard and preserves the current range.
- `retrace://dashboard?start={start}&end={end}` opens the existing app/window breakdown for that range.
- Both bounds are required when either is supplied. Accept Unix **milliseconds**, ISO 8601 datetimes with `Z` or an explicit offset, or date-only `YYYY-MM-DD` values.
- Exact times are preserved. A date-only start is local midnight; a date-only end is local 23:59:59.999, respecting daylight saving time and including the final millisecond.
- Invalid, reversed, incomplete, or greater-than-31-calendar-day ranges are rejected.
- Apply the range to the controller-owned dashboard model before creating the window, so cold launches do not briefly load the default range or scan all storage.
- Show the window before awaiting statistics. Controller/appearance/refresh triggers join one in-flight load for the same range, and a completed cold-link load is reused on first appearance.
- Dashboard engagement counts use exact timestamp bounds; date-only inputs already provide full-day bounds. Reopened picker text preserves millisecond precision.
- `launchSurfaceReveal` records dashboard deeplink entry; the existing dashboard range metrics record filter application/outcomes with source `dashboard_deeplink`.

Example from another macOS app or shell:

```sh
open 'retrace://dashboard?start=2026-11-06T05:00:00-08:00&end=2026-11-06T06:10:00-08:00'
```

Use `DeeplinkHandler.generateDashboardLink(start:end:)` to generate canonical millisecond links.
macOS URL dispatch requires an updated app bundle registered for the `retrace` scheme. For a standalone SwiftPM/dev run, use the existing `RETRACE_DEV_DEEPLINK_URL` startup hook to test routing without changing the registered release app.

### 3. Frame Viewer with Bounding Box Highlighting

**When**: Opened by clicking a search result

**Layout**:
```
┌─────────────────────────────────────────────────────┐
│  ← Back to Results        Chrome • 2:34 PM    [×]   │
├─────────────────────────────────────────────────────┤
│                                                     │
│          ┌─────────────────────────┐               │
│          │  [Screenshot]           │               │
│          │                         │               │
│          │  ┏━━━━━━━━━━━┓         │  <-- Highlighted │
│          │  ┃error message┃         │      bounding   │
│          │  ┗━━━━━━━━━━━┛         │      boxes      │
│          │                         │               │
│          └─────────────────────────┘               │
│                                                     │
│  OCR Text Detected:                                │
│  • "error message" (confidence: 0.98) [MATCH]      │
│  • "console.log"   (confidence: 0.95)              │
│  • "cannot read"   (confidence: 0.92) [MATCH]      │
│                                                     │
│  [< Previous Match]        [Next Match >]          │
└─────────────────────────────────────────────────────┘
```

**Features**:
- **Bounding boxes**: Red rectangles around search matches
- **Hover box**: Show confidence score and full text
- **Multiple matches**: Navigate between matches on same frame
- **Zoom/pan**: Pinch to zoom, drag to pan
- **Copy text**: Right-click box → Copy text
- **OCR list**: Show all detected text regions below frame
- **Keyboard shortcuts**:
  - `Tab`: Next match on frame
  - `Shift+Tab`: Previous match
  - `Cmd++/-`: Zoom in/out
  - `Esc`: Close viewer

**Implementation**:
```swift
struct BoundingBoxOverlay: View {
    let regions: [TextRegion]
    let searchQuery: String
    @State private var hoveredRegion: TextRegion?

    var body: some View {
        GeometryReader { geometry in
            ForEach(regions) { region in
                Rectangle()
                    .stroke(region.matchesQuery ? Color.red : Color.blue, lineWidth: 2)
                    .frame(width: region.width, height: region.height)
                    .position(x: region.x, y: region.y)
                    .onHover { isHovered in
                        hoveredRegion = isHovered ? region : nil
                    }
                    .popover(isPresented: .constant(hoveredRegion == region)) {
                        VStack {
                            Text(region.text)
                            Text("Confidence: \(region.confidence ?? 0, format: .percent)")
                        }
                    }
            }
        }
    }
}
```

### 4. Dashboard View

**Activation**: Default landing screen

**Layout**:
```
┌─────────────────────────────────────────────────────┐
│  Retrace Dashboard                    [Settings ⚙]  │
├─────────────────────────────────────────────────────┤
│  ┌──────────────┐  ┌──────────────┐  ┌───────────┐ │
│  │ 2.3M Frames  │  │ 147 GB Total │  │ 127 Days  │ │
│  │ Captured     │  │ Storage Used │  │ Recording │ │
│  └──────────────┘  └──────────────┘  └───────────┘ │
│                                                     │
│  Recent Activity                                    │
│  ┌─────────────────────────────────────────────┐  │
│  │ [Chart: Frames captured per hour]           │  │
│  │                                              │  │
│  └─────────────────────────────────────────────┘  │
│                                                     │
│  Top Apps                                          │
│  1. Chrome         14.2 hours (23%)               │
│  2. VS Code        11.7 hours (19%)               │
│  3. Slack           8.3 hours (14%)               │
│                                                     │
│  ┌─────────────────────────────────────────────┐  │
│  │ Import from Rewind AI                        │  │
│  │ [Scan for Data] or [Select Folder...]       │  │
│  │                                              │  │
│  │ Status: Ready to import                      │  │
│  └─────────────────────────────────────────────┘  │
│                                                     │
│  Made with ♥ by @haseab • x.com/haseab_            │
└─────────────────────────────────────────────────────┘
```

**Analytics Cards**:

1. **Capture Stats**:
   - Total frames captured
   - Frames today / this week
   - Average FPS achieved
   - Deduplication rate

2. **Storage Stats**:
   - Total storage used (GB)
   - Video files vs metadata
   - Frames per GB ratio
   - Estimated time until disk full

3. **Time Tracked**:
   - Days of recording
   - Active vs idle time
   - Longest continuous session
   - Recording uptime %

4. **Search Stats**:
   - Total searchable documents
   - Text regions indexed
   - Average search latency
   - Most searched terms

5. **Activity Chart** (SwiftUI Charts):
   - Line chart: Frames captured per hour (last 7 days)
   - Bar chart: App usage by day
   - Heatmap: Activity by hour of day

6. **Top Apps** (Ranked list):
   - App icon
   - Name
   - Total time in focus
   - Percentage of total
   - Click to filter timeline

**Migration UI**:

```
┌─────────────────────────────────────────────────────┐
│  Import from Third-Party Apps                       │
│                                                     │
│  Available Sources:                                 │
│  ☑ Rewind AI   (43 GB found)   [Import]           │
│  ☐ ScreenMemory (Not installed)                    │
│  ☐ TimeScroll   (Not installed)                    │
│                                                     │
│  Importing from Rewind...                           │
│  ┌─────────────────────────────────────────────┐  │
│  │ ████████████░░░░░░░░░░░░░░░░░░░ 45%         │  │
│  └─────────────────────────────────────────────┘  │
│  2,847 videos processed • 1.2M frames imported     │
│  Estimated time remaining: 3 hours 12 minutes      │
│                                                     │
│  [Pause Import]  [Cancel]                          │
└─────────────────────────────────────────────────────┘
```

**Migration Features**:
- Auto-detect installed apps
- Show data size before import
- Real-time progress bar
- Pausable/resumable
- Shows frames imported, deduplicated
- Error handling (show failed videos)
- "Import Complete" notification

**Support Link**:
- Small footer: "Made with ♥ by @haseab"
- Links to: `https://x.com/haseab_`
- Opens in default browser

### 5. Settings View

**Activation**: `Cmd+,` or click gear icon

**Layout**: Sidebar with categories

```
┌──────────────┬──────────────────────────────────────┐
│ General      │ General Settings                      │
│ Capture      │                                       │
│ Storage      │ Launch at Login:  [✓]                │
│ Privacy      │ Show Menu Bar Icon: [✓]               │
│ Search       │ Theme: [Auto ▼] Light / Dark / Auto  │
│ Advanced     │                                       │
│              │ Keyboard Shortcuts:                   │
│              │ Timeline:  [⌘⇧T]  [Edit]             │
│              │ Search:    [⌘F]   [Edit]             │
│              │                                       │
└──────────────┴──────────────────────────────────────┘
```

#### 5.1 General Settings

- **Launch at login**: Checkbox
- **Show menu bar icon**: Checkbox (status item in macOS menu bar)
- **Theme**: Auto / Light / Dark
- **Keyboard shortcuts**: Customize all shortcuts
- **Notification preferences**: When to show notifications

#### 5.2 Capture Settings

- **Capture rate**: 0.5 FPS (default) / 1 FPS / 2 FPS
- **Resolution**: Original / 1080p / 720p / Custom
- **Active display only**: Checkbox (vs all displays)
- **Exclude cursor**: Checkbox
- **Pause when**:
  - Screen locked
  - On battery (< X%)
  - Idle for X minutes

#### 5.3 Storage Settings

- **Storage location**: Folder picker
- **Retention policy**:
  - Keep forever (default)
  - Keep last N days
  - Keep until disk < X GB free
- **Max storage**: Slider (10 GB - 1 TB)
- **Compression quality**: Low / Medium / High / Lossless
- **Auto-cleanup**:
  - Delete frames with no text
  - Delete duplicate frames
  - Delete frames older than X

#### 5.4 Privacy Settings

- **Excluded apps**: Multiselect list
  - Pre-populate: 1Password, Bitwarden, banking apps
  - Add/remove apps
  - Import from file
- **Excluded windows**:
  - Private browsing (default: ON)
  - Incognito mode (default: ON)
  - Custom window titles (regex)
- **Pause recording**: Global hotkey to temporarily stop
- **Delete recent**:
  - Delete last 5 min / 1 hour / 1 day
  - Secure deletion (overwrite)
- **Permissions status**:
  - Screen Recording: [Granted ✓]
  - Accessibility: [Granted ✓]
  - Buttons to open System Settings if denied

#### 5.5 Search Settings

- **Search suggestions**: Show as you type
- **Result limit**: Default 100, max 1000
- **Snippet length**: How many characters around match
- **Include audio**: Search audio transcriptions (when implemented)
- **Ranking**: Relevance vs Recency slider

#### 5.6 Advanced Settings

- **Database optimization**:
  - Vacuum database
  - Rebuild FTS index
  - Repair corrupted segments
- **Encoding**:
  - Hardware acceleration (VideoToolbox)
  - Encoder preset: Fast / Balanced / Quality
  - Async encoding queue size
- **Logging**:
  - Log level: Error / Warning / Info / Debug
  - Log file location
  - [Open Logs Folder]
- **Developer**:
  - Show frame IDs in UI
  - Export database schema
  - Export sample data (anonymized)
- **Danger zone**:
  - Reset all settings
  - Delete all data
  - Uninstall Retrace

### 6. Keyboard Shortcuts Reference

| Shortcut | Action |
|----------|--------|
| `Cmd+Shift+T` | Open Timeline |
| `Cmd+F` | Open Search |
| `Cmd+Shift+O` | Scan text in the current timeline frame |
| `Cmd+,` | Open Settings |
| `/` | Focus search bar |
| `←/→` | Previous/Next frame |
| `Shift+←/→` | Jump 1 minute |
| `Cmd+←/→` | Jump 1 hour |
| `Space` | Play/Pause timeline |
| `Tab` | Next search match |
| `Shift+Tab` | Previous search match |
| `Cmd++/-` | Zoom in/out |
| `Esc` | Close current view |
| `Cmd+Q` | Quit Retrace |

## Design System

### Colors

```swift
extension Color {
    static let retraceAccent = Color.blue
    static let retraceDanger = Color.red
    static let retraceSuccess = Color.green
    static let retraceWarning = Color.orange

    // Session colors (hashed from bundle ID)
    static func sessionColor(for bundleID: String) -> Color {
        let hash = bundleID.hashValue
        let hue = Double(abs(hash) % 360) / 360.0
        return Color(hue: hue, saturation: 0.6, brightness: 0.8)
    }
}
```

### Typography

```swift
extension Font {
    static let retraceTitle = Font.system(size: 28, weight: .bold)
    static let retraceHeadline = Font.system(size: 17, weight: .semibold)
    static let retraceBody = Font.system(size: 15, weight: .regular)
    static let retraceCaption = Font.system(size: 13, weight: .regular)
    static let retraceMono = Font.system(size: 13, weight: .regular, design: .monospaced)
}
```

### Spacing

```swift
extension CGFloat {
    static let spacingXS: CGFloat = 4
    static let spacingS: CGFloat = 8
    static let spacingM: CGFloat = 16
    static let spacingL: CGFloat = 24
    static let spacingXL: CGFloat = 32
}
```

## Performance Requirements

- **Timeline rendering**: 60 FPS scrolling
- **Search results**: <300ms to display (for 100K documents)
- **Frame viewer load**: <100ms
- **Thumbnail generation**: Background queue, low priority
- **Memory usage**: <500 MB for UI (excluding frame cache)
- **Launch time**: <2 seconds cold start

## Dependencies

You depend on:
- `DatabaseProtocol` - Query frames, documents, sessions
- `SearchProtocol` - Full-text search
- `StorageProtocol` - Load frame images
- `MigrationProtocol` - Import progress updates

## Testing Requirements

- SwiftUI Preview for views where a preview is practical
- Add UI tests for keyboard shortcuts, search flow, and timeline navigation when those behaviors change and can be exercised reliably
- Add accessibility tests when VoiceOver or keyboard navigation behavior changes and can be exercised reliably
- Do not add low-signal tests for insignificant visual polish or other non-behavioral edits

## Accessibility

- All interactive elements have labels
- Support VoiceOver navigation
- Support Dynamic Type (text scaling)
- Keyboard-only navigation possible
- High contrast mode support

## Files You Own

- `UI/` - All files in this directory
- Do NOT modify files in other modules

## Getting Started

1. Create SwiftUI views starting with `TimelineView`
2. Implement `DeeplinkHandler` for URL routing
3. Build `SpotlightSearchOverlay` with FTS integration
4. Add `BoundingBoxOverlay` component
5. Create `SettingsView` with all preferences
6. Build `DashboardView` with analytics
7. Add keyboard shortcut handling
8. Add UI tests for behaviorally significant flows when warranted

Focus on getting the timeline + search working first before polishing dashboard/settings.

The Semantic Search card includes optional Ettin 68M relevance reranking after
a verified runtime is configured. Its switch is shared through
`SemanticSearchSettingsModel`, disabled until semantic search and model availability
are ready, and reports user changes through the coordinator daily metrics.

UI/Views/Settings/Sections/SmarterSearchViews.swift contains the shared opt-in confirmation, model details, blue Dashboard announcement, and native System Monitor preparation card. The shared settings model owns consent, storage estimates and pause state. Power Settings uses the same preparation pause as System Monitor. OCR has an independent pause. Plugged-in and Low Power Mode rules apply to both.
Closing the Smart Search confirmation (X or Escape) leaves the announcement visible. Only the announcement's own X persists dismissal; Settings can still reopen setup.
The opt-in `SemanticSearchSettingsModelTests.testInteractiveSmarterSearchPreview` hosts the native components in an isolated XCTest window with sample history and mocked downloads. It does not initialize production services. Computer-use verification still requires actual observed interaction evidence; creating this window alone is not a visual pass.

Dashboard observes the shared Smart Search preparation state while visible. Its active status hint opens System Monitor at the stable Smarter Search progress anchor. Model download rows retain verified completion across stage changes and pauses; progress navigation records the fixed `progress_opened` daily-metrics action.

Smarter Search monitors refresh on OCRPowerSettingsNotification.didApply, so power-setting changes do not wait for the paused-card polling interval. During a Vec1 upgrade, show pending saved embeddings separately from text and screenshot coverage. Pause and resume use the persisted preparation setting and wake the shared indexer without restarting completed downloads.

Native Settings commands route to the dashboard settings page through LaunchMenuRouting. The Settings scene uses NativeSettingsRouteView to close and redirect restored or externally opened native windows; it must never contain an empty placeholder. UI/Tests/Settings/NativeSettingsRoutingTests.swift exercises the real AppKit window close and coalesced navigation behavior.

System Monitor owns the one-second Smarter Search refresh while visible. Keep coverage polling independent of system stats and the save ledger so a slow initial snapshot cannot stall them. Dashboard and Settings resume polling when it closes. The image activity chart loads the current minute and 29 previous calendar minutes from the database, including while preparation is paused. Never infer writes from changes in coverage.

Smarter Search renders minute activity with the same ActivityBarChart used by OCR and encoding, including empty bars, time axis, scaling and hover details. Its dated history is provided by the shared settings model.

Search refinement is cancelled by explicit navigation, selection, dismissal or a new query, never by passive result-area hover. Existing local reranking metrics distinguish presentation requests, publication and discard from backend scoring outcomes.

SearchFilterBar exposes a per-window Text reranking on/off chip in Relevance order. Switching cancels pending refinement and re-runs retrieval to restore the original hybrid order when off. Global consent/settings still apply; local control changes use fixed semantic_search_rerank control metrics.

## Privacy controls

- Phrase Level Redaction offers Scramble (default) and Permanently redact. Permanent mode requires no master key; switching an enabled feature back to scrambling without a key disables it and starts the existing key-setup flow.
- The method selection emits `phrase_level_redaction_mode_updated` with `{mode, source}`; never include keyword contents.
- Permanent-node tooltips are noninteractive and say “Permanently redacted”; reveal and clipboard paths must never recover their removed text or pixels.
- Feedback log readers accept only the privacy-safe logger format and strip its format marker before normal grouping. All legacy file lines, including error and grouped channels, are excluded.
- Timeline still previews remain available while keyword protection is enabled so unencoded frames can display their captured image. These temporary stills may precede OCR redaction. Search disk previews remain bypassed while keyword protection is enabled. Completed rewrites invalidate preview images without resetting timeline filters or search queries.

- Visible search cards reload thumbnails with a generation-keyed task after rewrite invalidation; keep card identity stable.

- Async feedback collection awaits the background logger flush before reading the diagnostic file; normal termination awaits the same flush without blocking main. Keep queue diagnostic errors in feedback even when routine queue-detail messages are dropped.

## Preview cache I/O and budgets

Timeline index touches do not rescan sizes. JPEG NSCache entries have compressed-byte costs (64 MiB cost limit). Search LRU costs use decoded representation estimates (32 MiB, 60 entries); no CGImage decode is forced for accounting. Cache disk operations go through the shared FIFO utility worker; a brief admission lock only bounds pending memory. Coalesce thumbnail trim scans (burst debounce, 60-second minimum interval), batch deletions, and prune by request-time cutoff so new files survive delayed cleanup. Invalidation epochs and main-actor generations prevent stale completions from restoring cleared previews. Search keys use render identity and a persisted revision, with highlighted geometry kept distinct. Changing the rendering algorithm must advance the key format version. The search keyword privacy bypass and redaction purge paths remain mandatory; timeline still caching must remain available while video encodes.

### Captured link policy

- `UI/Components/CapturedURLPolicy.swift` allows HTTP(S) URLs with a host for captured browser/OCR links. Apply it before NSWorkspace/browser lookup in every captured-link open path. Existing comment-authored links are outside this policy. `HyperlinkResolutionTests` covers allowed and rejected schemes.

- PreviewCacheEntryEpochs in PreviewCacheMaintenance.swift isolates frame eviction from unrelated reads/writes. Release read-miss epochs after all overlapping operations finish; keep whole-cache invalidation for clear/redaction.

Bundled development runs use `AppPaths` to isolate settings, library, Keychain service, logs, preview caches and instance locks for `io.retrace.app.dev`. Never launch a dev build against hardcoded production domains. The production crash-recovery launch agent stays disarmed in the dev app; debugging one app must not manage the other app’s helper.

- `Tests/QuitRecoveryTests.swift` covers intentional quit cancellation of pending watchdog recovery.

### On-demand timeline OCR

The timeline's Scan Text button and Cmd+Shift+O run session-only Vision OCR for native,
imported, and live images. The button displays scanning, success, no-text, failure/retry,
and protected-frame states. Historical scans check saved redaction metadata first;
protected frames retain their existing overlays. Saved OCR and search indexes are unchanged.
Navigation, a new live screenshot, and closing the timeline invalidate pending results.
`timeline_text_scan` records entry/outcome without recognized text; manual OCR latency uses
`timeline.manual_ocr.total_ms`.

Manual scans recheck saved protection before publishing, wait for native privacy processing when enabled, and are invalidated by redaction-completion notifications. Fresh OCR outlines use the same zoom and pan transform as the frame.

Persisted native deletion intent broadcasts `FrameDeletionNotification.didDelete` on
MainActor, scoped to the coordinator. Open timelines remove affected union-tape frames,
invalidate pinned/PIP and image/overlay work, and refill without resetting filters.
Invalidate generations before reloading so stale asynchronous results cannot restore
removed content. This notification precedes potentially deferred video rewrites.

### Timeline quick filters

The tape context menu's Filter submenu offers App (Option+F), URL (Option+U), and
Window Title (Option+W). Menu actions use the clicked frame; shortcuts use the
playhead frame. App, URL, and Window Title are independent toggles: enabling one
preserves the others and advanced filters; repeating it removes only that category.
Missing metadata disables inactive rows; active filters can be removed even with no
current frame. Checkmarks and a persistent label show all active types.
Filter reloads coalesce and reject superseded results. URL/title actions use quoted literal phrases
through the advanced metadata filter path and existing timeline-filter daily metrics.
Quick-filter shortcuts defer to focused text editors and are consumed by the timeline
panel before native key-equivalent handling.

The search filter bar exposes Hybrid, Keywords (FTS), and Semantic candidate selection separately from order and text reranking. SearchViewModel caches the selection, propagates it through pagination/deeplinks, and records search_retrieval_mode_changed.
New and reset UI searches default to Keywords (FTS), all matches, newest first, even when Smarter Search is available. Explicit cached selections are restored. CLI searches retain hybrid retrieval and relevance ordering by default.

CLI timeline links preserve an optional FrameSource through frame lookup and navigation filters; legacy links without a source retain their existing behavior. App-hosted CLI image exports carry the resolved source as well as the frame ID.

CLI installation displays Command Conflict for unrelated command entries and disables Install, Repair, and Remove. The existing command location remains visible; users can move or rename that file themselves.

Smarter Search history bars show independent completion estimates from a bounded five-minute window of historical coverage. Estimates warm up for 15 seconds and reset on pauses, settings changes, read failures and monitoring gaps. A falling ready count resets only its own rate. Changes to the eligible total update remaining work. Idle bars report no recent progress or a wait for active text history. The visible power note links to Background Processing through the fixed power_settings_opened daily-metrics action.

Only successful, current-generation coverage reads may add ETA samples. Cached counts remain visible during read failures but cannot acquire a new sample timestamp or inflate the recovery rate.

## Interface language

Use L10n with an InterfaceCopy case for display text. Keep case names stable and edit the English raw value when wording changes. Insert dynamic values with numbered placeholders after lookup. Never add user content, paths, capture text, identifiers, analytics payloads or routing constants to the catalog. Subscribe display views to InterfaceLanguage.shared for live changes. LanguageStore owns file operations. Keep the Apple Translation integration optional on macOS 15 and later.
