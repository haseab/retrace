# Retrace - Agent Guide

> **Standard**: This file follows the [AGENTS.md](https://agents.md) specification - a vendor-agnostic standard for AI agent guidance. For human-readable project information, see [README.md](README.md).

Retrace is a local-first screen recording and search application for macOS, inspired by Rewind AI. It captures screens, extracts text via OCR, and makes everything searchable—all locally on-device.

**Status**: Core screen capture (CGWindowListCapture), OCR (Vision), full-text search (FTS5), HEVC encoding, and Rewind import are working. Semantic search over OCR text and, optionally, screenshots (EmbeddingGemma 2 on llama.cpp) is implemented behind Settings toggles, off by default. Audio transcription is planned for a future release.

---

## Quick Reference

- **Module-Specific Instructions**: Each module has its own `AGENTS.md` file in its directory
- **Human Documentation**: [README.md](README.md), [CONTRIBUTING.md](CONTRIBUTING.md), and [AI_ISSUE_TEMPLATE.md](AI_ISSUE_TEMPLATE.md)
- **Issue Reporting**: Use `AI_ISSUE_TEMPLATE.md` and `gh issue create --body-file ...` for AI-authored GitHub issues
- **External Contributions**: Submit bug reports and feature proposals as issues. The maintainer handles implementation and opens PRs; external agents should not submit PRs.
- **Technical Audit Docs**: `local/docs/` (includes deep-dive implementation and performance audit notes)

---

## Project Commands

### Cloudflare Accounts

- Use the installed account wrappers: `wrangler personal ...` and `wrangler work ...`. Do not use bare `wrangler` commands.
- `wrangler personal` selects the personal Cloudflare account (`hullah3000@gmail.com`); use it for Retrace's `retrace` R2 bucket and release DMG uploads.
- `wrangler work` selects the work Cloudflare account (`haseab@f.inc`); use it for work resources, not Retrace's release bucket.
- Verify identity and resource access with the selected wrapper, for example `wrangler personal whoami` and `wrangler personal r2 bucket list`. A successful identity check alone does not prove R2 permission.
- Upload releases with `wrangler personal r2 object put retrace/Retrace-v<VERSION>.dmg --file=<DMG_PATH> --remote`, then verify the public artifact before deploying the appcast.

### Build & Test

```bash
# Build all targets
swift build

# Run all tests
swift test

# Run specific module tests
swift test --filter DatabaseTests

# Run specific test
swift test --filter testSpecificMethod

# Clean build artifacts
rm -rf .build/

# Optional: build llama.cpp so the next swift build includes RetraceEmbeddingHelper (semantic search)
scripts/build_llama_embedding.sh
```

`Package.swift` adds the `RetraceEmbeddingHelper` target only when `Vendors/llamacpp/lib/libllamacpp.a` exists. SwiftPM caches the evaluated manifest and does not notice that file appearing or disappearing, so `scripts/build_llama_embedding.sh` clears SwiftPM's manifest cache each time it runs. If the helper target is missing although the library is there, run the script again.

---

## Project Structure

```
retrace/
├── AGENTS.md                    # This file - main agent coordination
├── .env.example                 # Template for local release credentials (copy to .env)
├── .github/                     # GitHub configuration
│   ├── CODEOWNERS
│   ├── FUNDING.yml
│   └── ISSUE_TEMPLATE/
│       └── bug_report.yml       # GitHub bug report form aligned with AI issue template
├── AI_ISSUE_TEMPLATE.md         # Canonical markdown template for AI-authored bug reports
├── SECURITY.md                  # Private vulnerability reporting policy
├── README.md                    # Human-readable project overview
├── CONTRIBUTING.md              # Contribution guidelines
├── THIRD_PARTY_NOTICES.md       # Licence notices: llama.cpp, code ported from DigUp, the EmbeddingGemma 2 model
├── Package.swift                # Swift Package Manager configuration
├── scripts/                     # Build/release/validation scripts
│   ├── check_no_bundled_models.py # Release guard: reject model weights in the app bundle
│   ├── test_no_bundled_models.py # Filesystem regression checks for the release guard
│   ├── create-release.sh        # Signed Release archive/export helper
│   ├── validate_metal_bf16.py # Real-kernel BF16 regression and embedding parity check
│   ├── patches/llama-metal-bf16-language.patch # Match BF16 runtime support to Metal shader language
│   ├── dev_app_identity.py # Pins and verifies the Dev bundle/code-signing identifier
│   ├── build_ettin_runtime.py # Freezes the standalone local reranker runtime
│   ├── sign_ettin_runtime.sh # Signs nested generated runtime code before release
│   ├── setup_ettin_reranker.py # Optional pinned Ettin 68M runtime/model preparation
│   ├── build_llama_embedding.sh # Builds pinned llama.cpp (library + llama-server) into Vendors/llamacpp, then clears SwiftPM's manifest cache
│   ├── check_no_nanoseconds_sleep.sh # Guardrail for Task.sleep(nanoseconds:)
│   ├── benchmark_retrace_cli.sh # JSON benchmark helper for hot CLI commands
│   ├── validate_sleep_wake_stability.sh # Sleep/wake soak validation workflow
│   └── validate_darkwake_watchdog.sh # Automated darkwake watchdog regression validation
│
├── Shared/                      # CRITICAL: Shared types and protocols
│   ├── OCRDiagnostics.swift     # Bounded persistent OCR health, safe error codes, cache/disk context and feedback summaries
│   ├── Logging.swift            # Privacy-safe bounded background logging, batching, routine summaries and async flush
│   ├── AppPaths.swift           # Application path configuration
│   ├── DisplayIdentity.swift    # Shared UUID identity registry with collision-safe persistence
│   ├── BGRAImageUtilities.swift # Shared BGRA conversion + patch extraction helpers
│   ├── MasterKeyManager.swift   # Keychain-backed master key creation + recovery phrase export
│   ├── ReversibleOCRScrambler.swift # Deterministic reversible OCR patch scrambling + text protection
│   ├── Models/                  # Data types used across modules
│   │   ├── Frame.swift          # FrameID, CapturedFrame, VideoSegment, optional normalized OCR geometry
│   │   ├── AccessibilitySnapshot.swift # Bounded saved capture-time OCR correction references
│   │   ├── Text.swift           # ExtractedText, OCRTextRegion
│   │   ├── TextRegion.swift     # OCR text region types
│   │   ├── Search.swift         # SearchQuery, SearchRetrievalMode (hybrid/fts/semantic), SearchResult
│   │   ├── Segment.swift        # Segment data model
│   │   ├── ConferencePrivacy.swift # Shared call kinds and capture privacy outcome events
│   │   ├── Config.swift         # Configuration types and per-node PhraseRedactionMode
│   │   ├── Errors.swift         # Error types
│   │   ├── Audio.swift          # Audio model types (Release 2)
│   │   ├── FilterCriteria.swift # Timeline/search filter criteria
│   │   ├── Source.swift         # Data source enum (native, rewind, etc.)
│   │   ├── Tag.swift            # Tag model types
│   │   └── Comment.swift        # Segment comment and attachment models
│   └── Protocols/               # Module interfaces
│       ├── DatabaseProtocol.swift
│       ├── StorageProtocol.swift
│       ├── CaptureProtocol.swift
│       ├── ProcessingProtocol.swift
│       ├── SearchProtocol.swift
│       ├── TextReranking.swift    # Local raw-score text reranking protocol and settings
│       ├── SemanticSearchProtocol.swift # Semantic search settings, EmbeddingStoreProtocol, VectorSearchStore, ScopedSemanticRanking, SemanticMatch, index status
│       └── MigrationProtocol.swift
│
├── Database/                    # SQLite + FTS5 storage
│   ├── AGENTS.md                # Module-specific agent instructions
│   ├── DatabaseManager.swift    # Main database coordinator
│   ├── DatabaseConnection.swift # SQLite connection management
│   ├── DatabaseConfig.swift     # Database configuration
│   ├── FTSManager.swift         # Full-text search management
│   ├── IDMappingService.swift   # ID mapping between sources
│   ├── Schema.swift             # Current schema definition
│   ├── Migrations/              # Through V22_FrameEmbeddings.swift, following production V20/V21
│   ├── Queries/                 # Includes Vec1Store.swift, EmbeddingQueries.swift, DisplayQueries.swift and FrameOCRRegionQueries.swift
│   └── Tests/                   # Real SQLite migrations, embedding lifecycle and retention guards
│
├── Storage/                     # File I/O, HEVC encoding
│   ├── AGENTS.md
│   ├── StorageManager.swift
│   ├── ImageExtractor.swift     # Extract frames from video files
│   ├── CaptureWALJournal.swift   # Capture-time persistence before queued encoding
│   ├── IncrementalSegmentWriter.swift
│   ├── SegmentWriterImpl.swift
│   ├── FileManager/             # File system utilities, including scoped TemporaryVideoLink
│   ├── VideoEncoder/            # HEVC video encoding
│   ├── WAL/                     # Write-Ahead Log (WALManager, RecoveryManager)
│   └── Tests/                  # Includes TemporaryVideoLinkTests (real symlink lifetime)
│
├── Capture/                     # CGWindowListCapture integration
│   ├── AGENTS.md
│   ├── CaptureManager.swift
│   ├── ScreenCapture/           # Screen capture implementation
│   │   ├── CaptureFrameCandidate.swift # Native-image exact-duplicate check before BGRA materialization
│   │   └── ConferenceFaceBlurProcessor.swift # Vision face detection + irreversible conference-call face blur
│   ├── Deduplication/           # Pixel-sampling deduplication
│   ├── Metadata/                # AppInfoProvider, BrowserURLExtractor, WindowOCRGeometry.swift
│   │   ├── ConferenceCallActivityProvider.swift # Window-specific active-call accessibility controls
│   │   └── ConferenceSessionPrivacyPolicy.swift # Conferencing-app rules + call-session consent tracking
│   └── Tests/                  # Includes CaptureFrameCandidateTests (real screenshot pixels)
│
├── Processing/                  # OCR and text extraction
│   ├── AGENTS.md
│   ├── ProcessingManager.swift
│   ├── FrameProcessingQueue.swift # Async frame processing queue
│   ├── URLExtractor.swift       # URL extraction from OCR text
│   ├── OCR/                     # Vision framework OCR, including WindowOCR.swift region isolation
│   ├── Accessibility/           # Accessibility API integration
│   ├── TextMerger/              # Text merging utilities
│   └── Tests/
│
├── Search/                      # Full-text search
│   ├── AGENTS.md
│   ├── SearchManager.swift
│   ├── IngestionManager.swift   # Search index ingestion
│   ├── QueryParser/             # Query parsing (app:, date:, -exclude)
│   ├── Ranking/                 # Result ranking implementation
│   ├── Reranker/                # Bundled local Ettin helper and pinned asset checksums
│   ├── Semantic/                # Semantic search: helper client, vector index, image sizing, service, background indexer
│   │   ├── EttinReranker.swift   # Bounded local Metal OCR/title reranker
│   │   └── SemanticCheckService.swift # Optional local decision-model result checker (prototype)
│   ├── VectorSearchTODO/        # Earlier Nomic-based prototype, superseded by Semantic/ (excluded from build)
│   └── Tests/
│
├── Migration/                   # Import from other apps
│   ├── AGENTS.md
│   ├── MigrationManager.swift
│   └── Importers/               # Source-specific importers (Rewind)
│
├── App/                         # Main application coordinator
│   ├── CLI/                     # App-layer CLI parsing, task/search help guides, deeplink/result-store helpers, launcher install helpers, IPC transport, output models, and coordinator facade
│   ├── AppCoordinator.swift     # Central coordinator (orchestrates all modules)
│   ├── DataAdapter.swift        # Data layer adapter (DB queries, transformations)
│   ├── FeedbackRecentMetricSupport.swift # Shared feedback-export metric models and sanitization helpers
│   ├── NaturalLanguageDateParser.swift # Shared natural-language date parsing for CLI + timeline date jumps
│   ├── ServiceContainer.swift   # Dependency injection container
│   ├── AppLifecycle.swift       # App lifecycle management
│   ├── ModelManager.swift       # Model downloads from the Retrace R2 CDN (pinned checksums, progress)
│   ├── OnboardingManager.swift  # First-run onboarding flow
│   ├── RetentionDeletionJournal.swift # Durable retries for database-first video deletion
│   ├── RetentionManager.swift   # Data retention policies
│   └── Tests/
│       ├── CLIAnswerLinksTests.swift # Per-response answer instructions and source-preserving deep-link contracts
│       ├── CLIArgumentParserTests.swift # CLI argument parsing, help/usage parsing, isolated config and unsafe-setting guards
│       ├── CLIImageExportIPCTests.swift # App-backed image export IPC round trips and traversal, identity, size, symlink, age guards
│       ├── CLILauncherManagerTests.swift # Terminal command launcher install/repair/remove coverage
│       ├── CLIOutputContractTests.swift # Stable JSON key/output contract coverage for CLI surfaces
│       ├── CLIResultStoreTests.swift # Latest-search result-store, isolated SQLite search integration, opt-in private labeled-corpus evaluation, diagnostic scope coverage
│       ├── CLITimeParserTests.swift # Shared natural-language time parser coverage for CLI + timeline
│       ├── RetentionDeletionJournalTests.swift # Real-file deletion failure and retry coverage
│       ├── FeedbackRecentMetricSupportTests.swift # Feedback-export metric sanitization coverage
│       ├── InPageURLCaptureRoutingTests.swift
│       ├── OCRDiagnosticsTests.swift # Original error-chain privacy, persistence, classification and recovery coverage
│       ├── DiagnosticLoggingTests.swift # Background log writes, bounded buffering, flush, summaries and release suppression
│       ├── PrivacyProtectionTests.swift # Logging privacy, permanent pixel removal, and redaction mode defaults
│       ├── MasterKeyManagerTests.swift
│       ├── ModelManagerDownloadTests.swift # One download per model file, cancellation, checksum and cleanup (real files)
│       ├── SemanticSearchAdapterTests.swift # Semantic matches through DataAdapter.search (+ env-gated live test)
│       ├── ServiceContainerRewindCutoffTests.swift # Rewind cutoff defaults and latest-frame probe coverage
│       ├── TestLogger.swift
│       ├── TimelineStillDiskWriterTests.swift
│       ├── CaptureJournalPipelineTests.swift # WAL-before-encoding and real recovery coverage
│       ├── RecordingDatabaseFailureTests.swift # Real recording pipeline with an injected metadata insert failure
│       └── UnexpectedRecordingStopHeuristicTests.swift # Watchdog and automatic write-recovery pipeline integration coverage
│
├── Sources/
│   ├── CVec1/                   # Pinned Vec1 C source, SQLCipher bridge, include/CVec1.h and module.modulemap
│   ├── CLlamaEmbedding/         # Module map for the llama.cpp static library in Vendors/llamacpp
│   ├── RetraceEmbeddingHelper/  # Embedding model (text + image encoder) as a child process; built only when llama.cpp is (SwiftPM; the Xcode target always builds it)
│   ├── RetraceCLI/              # JSON terminal executable; flushes diagnostics before exit
│   ├── QueryRewindApps/         # Rewind database inspection helper
│   └── TestMostRecentFrame/     # Latest-frame probe helper
│
└── UI/                          # SwiftUI interface
    ├── AGENTS.md
    ├── RetraceApp.swift         # App entry point
    ├── ContentView.swift        # Root content view
    ├── CrashRecoveryHelper/     # Bundled crash-recovery XPC helper executable
    ├── CrashRecoverySupport/    # Shared crash-recovery support code for app + helper targets
    ├── LaunchAgents/            # Embedded SMAppService launch-agent plists
    ├── Components/              # Reusable UI components (MenuBarManager, HotkeyManager, etc.)
    │   ├── MasterKeyRedactionFlowCoordinator.swift # Shared missing-master-key prompt/recovery coordinator
    │   ├── HoverLatchedScrollMonitor.swift # Shared nested-scroll latch helper for hover-routed inner scroll regions
    │   ├── CapturedURLPolicy.swift # HTTP(S)-only policy for captured browser/OCR links
    │   ├── PreviewCacheMaintenance.swift # Incremental cache totals, bounded disk worker, batched cleanup and preview identity
    │   └── ProcessMonitorModels.swift # System Monitor snapshot/models + ranking helpers
    ├── ViewModels/              # View models (Dashboard, Search, Timeline, Feedback, Settings)
    │   └── Settings/            # Settings-specific view models and extracted helper logic
    │       └── SemanticSearchSettingsModel.swift # Shared model for the Semantic Search card: switches, downloads, index status
    ├── Views/
    │   ├── Dashboard/           # App usage analytics views and confirmed bulk segment hide/delete actions
    │   ├── FullscreenTimeline/  # Timeline scrubbing & playback (includes PIPThumbnailView.swift)
    │   ├── Search/              # Search UI (SearchView, ResultRow, FrameViewer)
    │   ├── Settings/            # Settings shell, support components, and extracted section/action files
    │   │   └── Sections/        # Concern-split settings sections, verification flows, and shared actions
    │   ├── Onboarding/          # Onboarding flow
    │   └── Feedback/            # Feedback form, diagnostics presentation, and submission/export helpers
    └── Tests/
        ├── Dashboard/           # Dashboard-specific XCTestCase files
        ├── MenuBar/             # Menu bar XCTestCase files
        ├── Search/              # Search/deeplink XCTestCase files
        ├── Settings/            # Settings XCTestCase files
        ├── Support/             # Shared XCTest helpers and support-only tests
        ├── SystemMonitor/       # System monitor XCTestCase files
        └── Timeline/            # Timeline XCTestCase files
```

---

## Module Ownership & Responsibilities

| Module         | Directory     | Agent File             | Responsibility                                                     |
| -------------- | ------------- | ---------------------- | ------------------------------------------------------------------ |
| **DATABASE**   | `Database/`   | `Database/AGENTS.md`   | SQLite schema, FTS5, CRUD operations, migrations                   |
| **STORAGE**    | `Storage/`    | `Storage/AGENTS.md`    | File I/O, HEVC video encoding (working, not optimized), encryption |
| **CAPTURE**    | `Capture/`    | `Capture/AGENTS.md`    | CGWindowListCapture API, frame deduplication, metadata extraction  |
| **PROCESSING** | `Processing/` | `Processing/AGENTS.md` | Vision OCR, Accessibility API (no audio transcription yet)         |
| **SEARCH**     | `Search/`     | `Search/AGENTS.md`     | Query parsing, FTS5 queries, result ranking, semantic search       |
| **MIGRATION**  | `Migration/`  | `Migration/AGENTS.md`  | Import from Rewind AI (Rewind only, others planned)                |
| **APP**        | `App/`        | —                      | Coordinator, DI container, data adapter, lifecycle management, CLI facade |
| **UI**         | `UI/`         | `UI/AGENTS.md`         | SwiftUI interface (timeline, dashboard, settings, search)          |

**Rule**: Each agent should **ONLY** modify files in their assigned module directory. Cross-module changes require explicit coordination.

---

## Coding Conventions

### Language & Style

- **Language**: Swift 5.9+
- **Async/Await**: Required for all I/O operations
- **Actors**: Use for stateful classes needing synchronization
- **Sendable**: All public APIs must be `Sendable`
- **Value Types**: Prefer structs/enums over classes

### Module Boundaries

1. **Depend only on protocols** - Import from `Shared/Protocols/` only
2. **Use shared types** - All cross-module data uses `Shared/Models/`
3. **No direct imports** - Never import from another module's directory
4. **Protocol conformance** - Each module implements its protocol from `Shared/`

### Error Handling

- Use error types from `Shared/Models/Errors.swift`
- Throw specific errors, not generic ones
- Add new error cases to your module's directory only

### Testing

- **Write tests first when behavior changes in a meaningful, testable way** - Follow TDD: RED -> GREEN -> REFACTOR when a reliable behavioral test exists
- **Test locations**: `{Module}/Tests/`
- **Test against protocols** - Not implementations
- **Mock dependencies** - Using protocol conformance
- **Do not widen tiny fixes into test work by default** - Single-line fixes, constant/default/threshold changes, disabling a debug guardrail, log-only changes, copy edits, formatting, and straightforward wiring corrections usually should not get new tests unless they add new branching logic or there is a clear regression case worth locking down
- **Do not add contrived tests for insignificant or non-behavioral edits** - Skip tests for copy tweaks, comments, formatting, tiny visual polish, mechanical renames, or other changes where no meaningful behavioral assertion exists
- **Prefer existing verification for narrow fixes** - For small changes, run the closest existing targeted tests or build checks first; add a new test only when it materially reduces recurrence risk
- **If tests are skipped, say why briefly** - Note that the change is insignificant or not behaviorally testable

### ⚠️ CRITICAL: Test with REAL Input Data, Not Fake Structures

Many tests "play cop and thief" - creating fake data structures and validating the fake data they created. This provides **zero confidence** about real system behavior.

**USELESS** — tests that Swift can assign struct fields:

```swift
let appInfo = AppInfo(bundleID: "com.apple.Safari", ...)
let result = AccessibilityResult(appInfo: appInfo, ...)
XCTAssertEqual(result.appInfo.bundleID, "com.apple.Safari")  // circular
```

**USEFUL** — tests that exercise real system APIs:

```swift
let tables = try await database.getTables()
XCTAssertTrue(tables.contains("segment"))  // validates real SQLite schema
```

**What makes a test useful:**

- ✅ Tests real system APIs (SQLite, FileManager, Vision OCR)
- ✅ Uses real production input (real screenshots, real OCR output)
- ✅ Validates end-to-end workflows (screenshot → OCR → database → search)
- ❌ NOT testing struct field assignment or string concatenation
- ❌ NOT adding low-signal tests just to satisfy policy for insignificant or non-behavioral edits

---

## Architecture & Data Flow

### Data Flow by Module

```
CAPTURE Module:
  Input:  CGWindowListCapture API (every 2 seconds)
  Output: CGImage + AppInfo metadata → deduplication (~95% filtered)

STORAGE Module (Video Path):
  Input:  CGImage stream
  Output: .mp4 file (HEVC encoded) → {AppPaths.storageRoot}/videos/

PROCESSING Module (OCR Path):
  Input:  CGImage
  Output: ExtractedText with OCRRegion[] (bounds + text)

DATABASE Module:
  Input:  AppInfo + ExtractedText + Video metadata
  Output: Core tables:
    • segment (app/window context)
    • frame (screenshot metadata)
    • node (OCR bounding boxes)
    • searchRanking (FTS5 full-text index)
    • doc_segment (linking table)
    • video (file metadata)

SEARCH Module:
  Input:  Query string (with filters: app:, date:, -exclude)
  Output: SearchResult[] with frameId + snippet + highlighting

SEMANTIC SEARCH (optional, off by default):
  Indexing: SemanticIndexer walks indexed frames (newest first, then history), per kind:
            text       OCR text + window title            (tens of ms a frame)
            image      the screenshot, once OCR is done and any redaction is burned in   (0.24–0.34 s a frame measured, on power)
            → RetraceEmbeddingHelper (EmbeddingGemma 2 on llama.cpp, separate process)
            → 256-dim float16 vector per frame and kind in frame_embedding
  Query:    App and CLI search both Vec1 indexes with all 256 buckets and rescore candidates from frame_embedding.
            Scoped ranking scores all eligible IDs. The indexer builds compact indexes from saved vectors in resumable batches before encoding new frames.
            → DataAdapter.search applies the query's filters and adds them to page 1 of the results
              (Relevance order: reciprocal rank fusion with the keyword order; date order: after the keyword matches)
```

### Database Relationships

```sql
segment (1) ──< (N) frame (N) >── (1) video
                    │
                    └──< (N) node

frame (1) ──< (1) doc_segment >── (1) searchRanking_content
```

### Architecture Diagram

```
                +---------------------------+
                |        App Layer          |
                |  (Integration + UI)       |
                +------------+--------------+
                             |
     +-----------------------+-----------------------+
     |                       |                       |
     v                       v                       v
+----------------+     +------------------+     +----------------+
|    Capture     |     |   Processing     |     |     Search     |
|    Module      |     |     Module       |     |     Module     |
+-------+--------+     +--------+---------+     +-------+--------+
        |                       |                       |
        v                       v                       v
+----------------+     +------------------+     +----------------+
|    Storage     |     |    Database      |     |    Database    |
|    Module      |     |     (FTS)        |     |   (Vectors)    |
+----------------+     +------------------+     +----------------+
```

---

## Tech Stack

| Component           | Technology              | Notes                                  |
| ------------------- | ----------------------- | -------------------------------------- |
| Language            | Swift 5.9+              | Actors, async/await, Sendable required |
| UI Framework        | SwiftUI                 | Fully implemented                      |
| Screen Capture      | CGWindowListCapture     | Legacy API, no privacy indicator       |
| Video Encoding      | VideoToolbox (HEVC)     | Hardware encoding on Apple Silicon     |
| OCR                 | Vision framework        | macOS native OCR                       |
| Database            | SQLite + FTS5           | Full-text search built-in              |
| Encryption          | CryptoKit (AES-256-GCM) | Optional on-device encryption          |
| Audio Transcription | whisper.cpp             | Planned (bundled but disabled)         |
| Semantic Search     | EmbeddingGemma 2 on llama.cpp | Optional; llama.cpp built by scripts/build_llama_embedding.sh; helper built by SwiftPM when that library exists (always by the Xcode project) |

---

## System Requirements

- **macOS**: 13.0+ (Ventura or later)
- **Hardware**: **Apple Silicon required** (M1/M2/M3) - Intel not supported
- **Permissions**:
  - Screen Recording permission (required)
  - Accessibility permission (required for app context extraction)

---

## Performance Targets

- **CPU**: <20% of single core during capture
- **Memory**: <1GB total app usage
- **Storage**: ~15-20GB per month of continuous use
- **Search**: <100ms for keyword search
- **OCR**: <500ms per frame on Apple Silicon

---

## Debug Logging

Use `Shared/Logging.swift` (`Log.debug`, `Log.info`, `Log.warning`, `Log.error`) with the correct category.

### Writing Debug Logs

```swift
Log.debug("[TIMELINE] Play button tapped", category: .ui)
Log.info("[TIMELINE] Playback started at \(position)", category: .ui)
```

### Best Practice: Scope Logs to User Actions

Prefer event-scoped logging over high-frequency frame-by-frame logging during normal debugging.

### Debugging Philosophy: Trace Execution First

**When debugging, add logging to trace the actual execution path BEFORE making assumptions.**

Don't assume you know which code is running. Add logs at each layer to verify:

```swift
Log.debug("[VM] Calling coordinator", category: .ui)
Log.debug("[COORDINATOR] Calling adapter", category: .app)
Log.debug("[ADAPTER] Taking FILTERED path", category: .database)  // Reveals which path
```

Then check which path actually executes and fix the right code.

---

## Critical Rules for All Agents

### 0. Issues Instead of External Pull Requests

- External contributors and their agents should submit bug reports and feature proposals through GitHub Issues rather than opening pull requests. The maintainer handles implementation and creates PRs. Repository settings restrict PR creation to collaborators.
- **Why:** An issue is easier for the maintainer to digest, understand, and use to decide which implementation best fits the product. Reviewing a PR takes significantly more time: the maintainer must assess the implementation and its product fit, then verify that it has not undone existing changes or regressed other behavior.
- For bugs, provide a concrete reproduction, expected and actual behavior, and relevant evidence using [AI_ISSUE_TEMPLATE.md](AI_ISSUE_TEMPLATE.md). For features, explain the user problem and desired behavior. Suggested approaches are welcome in the issue; a finished patch is not required.
- Agents helping external contributors should focus on investigating and explaining the issue, not preparing or submitting an unsolicited PR. Local investigation is welcome. Obtain the user's authorization before posting an issue or comment.
- Report security vulnerabilities privately as described in [SECURITY.md](SECURITY.md), rather than in public issues.
- This policy does not add an approval step for agents working directly for the maintainer. Continue authorized development and PR work normally.

### 1. Stay In Your Lane

- **ONLY** modify files in your assigned directory
- **NEVER** modify files in `Shared/` without explicit coordination
- **NEVER** modify another agent's directory

### 2. Depend Only on Protocols

- Import from `Shared/` only
- Never import from another module's directory
- Your implementation must conform to protocols in `Shared/Protocols/`

### 3. Use Shared Types

- All data passed between modules uses types from `Shared/Models/`
- Don't create duplicate types - use what exists
- If you need a new shared type, document the need (don't create it)

### 4. Testing is Required for Meaningful Behavior Changes

- Write tests BEFORE implementation when the change has meaningful, behaviorally testable impact
- Test against protocols, not implementations
- Cover edge cases thoroughly when behavior changes
- Do not treat every behavior-affecting tweak as a new-test trigger; one-line fixes and config/default/threshold flips should usually rely on existing coverage unless the bug has a stable reproducer or the new test is obviously high-value
- Do not add contrived tests for insignificant or non-behavioral edits
- All relevant tests must pass before submitting changes

### 5. Keep AGENTS.md Up-to-Date

- **Whenever you add, rename, move, or delete files/directories**, update the relevant `AGENTS.md` (root or module-level) in the **same commit**
- This includes: new Swift files, new subdirectories, new model/protocol types in `Shared/`, and changes to module structure
- If you notice AGENTS.md is out of date while working, fix it immediately — don't leave it for later
- The project structure tree, module ownership table, and shared type listings must always reflect reality

### 6. Main Thread & Hang Prevention (Mandatory)

- Treat the main thread as **UI-only**: state publication, view updates, input handling, and presentation.
- **Never** do blocking work on main for timeline/search open paths, startup checks, or settings pickers.
- Move heavy work off main (`Task.detached`, actors, background queues): SQLite/file validation, OCR, screenshot capture, metadata/icon lookup, image decode, and large layout calculations.
- **Do not use blocking primitives on UI paths**: `DispatchSemaphore.wait()`, `DispatchQueue.sync`, `Thread.sleep`, or equivalent blocking waits.
- For duplicate triggers (`onAppear` + controller calls), **coalesce** with an in-flight task/join pattern; do not silently skip important loads.
- In SwiftUI render paths (`body`, cell builders), avoid synchronous system/file APIs (`NSWorkspace`, `FileManager`, SQLite, image decoding). Use async caches/view models.
- Keep list/grid identity stable (`result.id`, model IDs). Avoid index-based IDs and avoid forcing full subtree recreation via generation `.id(...)` on large containers.
- Guard geometry/preference-driven state writes with an epsilon to prevent layout/preference feedback loops.
- Cache expensive derived layout data (timeline/treemap block geometry) with explicit invalidation keys (snapshot revision, frame count, zoom, etc.).
- Prefer natural `@Published` updates; avoid manual broad invalidation (`objectWillChange.send()`) unless there is a documented, minimal-scope reason.
- Instrument critical UX paths with `Log.recordLatency` and watch p50/p95 (timeline open, search open, live screenshot/OCR, picker validation). Regressions should block merge.
- Required smoke checks before merge for UI/perf-sensitive changes:
  - Timeline close → reopen (prerendered path): no stale tape, no hitching.
  - Search overlay open and navigate: no full-grid teardown thrash.
  - Settings/storage picker validation: no UI freeze while verifying paths.

### 7. Daily Metrics Instrumentation (Mandatory)

- **Any newly added feature or user action must add `daily_metrics` instrumentation in the same change**.
- Add a new `DailyMetricsQueries.MetricType` (and metadata schema) when no existing metric accurately represents the action.
- Wire the metric emission at the action entry/outcome points (for example: opened, submitted, succeeded, failed/no-results where applicable).

---

## Additional Resources

- **AGENTS.md Specification**: https://agents.md
- **Contribution Guide**: [CONTRIBUTING.md](CONTRIBUTING.md)
- **Human README**: [README.md](README.md)

---

_This file follows the AGENTS.md standard for AI agent guidance. Last updated: 2026-12-06_

## Isolated local experiments

`local/decision-rerank/` is an ignored local-only experiment with its own AGENTS.md.
It compares saved 256-dimensional image retrieval with local decision scores,
without changing production preferences or recording databases. Setup, workers,
measurements and local review artifacts remain separate from application behavior.

`local/corpus-benchmark/` contains the ignored full-corpus benchmark coordinator.
The opt-in `SemanticSearchLiveTests.testFullCorpusBenchmark` exercises copied
database indexing and DataAdapter retrieval without production preferences.

Optional Ettin 68M reranking uses `Shared/Protocols/TextReranking.swift`,
`Search/Semantic/EttinReranker.swift` and bundled `Search/Reranker/` resources.
`Search/Tests/EttinRerankerTests.swift` checks pipe scores and an opt-in pinned
Metal integration. Setup uses `scripts/setup_ettin_reranker.py`; it downloads
public pinned assets separately from local inference and can register an existing
verified runtime. Settings exposes the optional switch after runtime preparation.

Smarter Search consent and storage estimates use shared SemanticCoverage, SmarterSearchStorageEstimate and SmarterSearchSettings in Shared/Protocols/SemanticSearchProtocol.swift. scripts/build_ettin_runtime.py freezes an optional relocatable Ettin helper into ignored Search/Reranker/Runtime resources before release; setup weights remain pinned and separately downloaded from the Retrace R2 CDN. The signed app bundles inference code, never model weights; create-release.sh enforces this with check_no_bundled_models.py.

`scripts/sign_ettin_runtime.sh` signs generated nested reranker code before the release archive. `create-release.sh` now requires a packaged standalone runtime; developer-only Python registration is not a release fallback.

SemanticIndexStatus includes the current recording batch date. SemanticCoverage distinguishes historical coverage from newly captured frames using the accepted activation cutoff. The adapter exposes optional UI refinement separately from initial retrieval; CLI/default search retains synchronous refinement behavior.

`local/dev-deployment/` holds ignored Dev packaging and date-range copy tools. Its generated source copy uses a separate development namespace, preferences, storage root and instance lock. Dev installation preserves the prior app, leaves capture paused and keeps model setup behind consent.

Retrace Dev uses `io.retrace.app.dev` for both its bundle and code-signing identifiers. `scripts/dev_app_identity.py` is the canonical pin: Dev packaging must use its `sign` command and verify the result before installation. Keep the existing signing certificate stable across updates; never derive a signing identifier from a binary UUID or use ad-hoc signing for Dev updates.

App integration explicitly supplies the reranker enablement callback from its app preference source; Shared fallback and Settings reads both use standard preferences if the named suite cannot be created. The callback continues to honor both Smart Search and reranking switches.



### Privacy protection modes and diagnostics

- Keyword redaction defaults to scrambling. The Settings permanent option applies to newly processed matches, replacing text with spaces and pixels with opaque black. Existing recordings are not converted by changing the setting.
- `PhraseRedactionMode` is stored per node: `rtx-permanent-v1` is a non-recoverable marker in the existing protected-text column. It contains no original text. Never infer an older node's mode from the current setting.
- Permanent nodes cannot be revealed and do not require a master key; scrambling still requires one. Missing keys must prevent indexing a matched region unprotected.
- Excluded-window masking failures drop the frame. Only geometrically exposed excluded regions are masked, including their edges. Preceding on-screen layer-zero windows with alpha >= 1 subtract coverage; explicitly translucent windows do not. Window alpha does not prove per-pixel opacity.
- `PrivacyLogMessage` strips free-form interpolated values before every logging sink; only primitive numbers and booleans are retained. Preformatted `String` messages are removed as a whole. Do not bypass this by explicitly constructing string literals from captured content.
- Legacy diagnostic logs are discarded on logger initialization and are excluded from feedback reads, including the error channel. Timeline capture-time stills remain available while video is encoding, including when keyword protection is enabled; these temporary previews can precede OCR redaction. Stale preview copies are invalidated after rewrite. Search disk previews remain bypassed while keyword protection is enabled.

### Diagnostic logging write policy

- Release `Log.debug` and `Log.verbose` calls do not evaluate their messages. Keep lifecycle events, unusual outcomes, warnings and errors; record routine capture/OCR successes through the fixed `Log.RoutineEvent` counters.
- All console, unified-log and diagnostic-file sinks run on a serial background queue. Admission only takes a short memory lock. Buffer limits reserve space for errors; overflow produces a count-only warning rather than unbounded memory growth.
- Retained messages flush after two seconds or 64 KiB; errors request an immediate background drain. Active routine counters summarize once per minute and on explicit flush. Idle logging has no repeating timer wakeup.
- Await `Log.flush()` before asynchronous feedback snapshots and normal quit. Feedback export must not synchronously wait on the writer from the main thread. A hard crash can lose the pending batch.

### Preview cache maintenance

- Timeline cache byte totals are maintained on insert/replace/remove; access-only touches must remain O(1). Compressed JPEG NSCache entries carry their byte cost with a 64 MiB cost limit plus the existing count limit.
- Search thumbnails have a 32 MiB estimated decoded-byte budget plus a 60-image count limit. Maintain costs incrementally and estimate from representation dimensions without forcing image decoding on main.
- `PreviewCacheDiskWorker` serializes UI cache writes, JPEG serialization, deletion batches and folder pruning. Thumbnail trims coalesce bursts and run at most once per minute during continuing writes. Pending write payloads are bounded to 64 MiB; skipped persistence must not block display.
- Preview keys describe source/frame/video identity, render dimensions, highlight geometry, and content revision. Queries do not belong in keys. Redaction completion advances the persisted revision and invalidates queued writes. Preserve the search keyword-protection bypass and canonical preview paths used by the redaction purger. Do not disable the timeline still fallback merely because keyword protection is enabled.

### Stable development app identity

- Use one persistent development app: bundle ID `io.retrace.app.dev`, app name `Retrace Dev`, installed at `/Applications/Retrace Dev.app`. Reuse this identity and location across branches and rebuilds; do not create PR-specific or timestamped app identities.
- Agent UI testing through Computer Use requires a bundled macOS app. Use `/Applications/Retrace Dev.app` for these tests, with its stable identity and development data namespace; a bare `.build/debug/Retrace` executable is not the supported Computer Use test target.
- `./dev.sh` builds a complete app bundle, signs and verifies it, installs it at the fixed location, and launches it. Use `./dev.sh --build-only` when the native desktop helper will launch it for UI tests. `./dev.sh --package-only` stages a signed bundle in the build cache for an authorized remote installation; it includes the CLI, embedding helper, crash helper and packaged reranker. Dev uses the separate `retrace-dev` launcher, preference suite, result cache and export/deeplink routes. `RETRACE_BUILD_PATH` reuses a scratch build and `RETRACE_DEV_SIGNING_IDENTITY` selects the certificate. It refuses to replace a running dev app.
- Sign successive builds with the same certificate-backed signing identity and team, keeping the designated requirement stable. Ad-hoc signing ties identity to the binary hash and is unsuitable for preserving permissions across rebuilds. If the certificate and private key are unavailable, report the signing prerequisite instead of silently falling back to ad-hoc signing.
- Keep a persistent development namespace for settings, library, caches, logs, Keychain items, and instance locks, separate from production. Preserve development data and permissions across normal rebuilds.
- Build and sign on `hac-mini`. When using the authorized MacBook visual-testing fallback, transfer the prebuilt app; the fallback does not authorize builds or source edits on the MacBook.
- Expect initial Screen Recording and Accessibility grants on each Mac. Stable signing should normally preserve recognition across rebuilds, but macOS can still require reauthorization. Codex computer-use launch confirmations are separate from macOS privacy permissions.

### Recording maintenance and deletion safety

- WAL append handles use an eight-entry LRU cache within active sessions; close them on finalization, quarantine, reset, and append failure. Append/register extends the offset index in place. Recovery counts/indexes must rescan and validate headers instead of trusting a writer's cached offsets.
- Retention persists pending video-deletion IDs under the library root before deleting any video rows. Delete only completed videos with no remaining frame references, then remove the file; preserve failed operations for retry after restart. Keep journal access on the retention actor and coalesce overlapping cleanup runs.
- Native capture candidates have already passed window/conference privacy masking. Reuse prior BGRA pixels only when image bytes and rendering properties match exactly; preserve the existing perceptual threshold, mouse-trigger semantics, and metadata. Retain at most the last kept native image and account for it in the memory ledger. Near duplicates still require the normal BGRA conversion.
- Temporary MP4 links owned by local AVAssetReader operations must be removed after reader completion and on error. Generator-cache links retain their existing longer lifetime until eviction. Do not sweep arbitrary historical UUID links from the shared temporary directory.
- Captured browser/OCR links may launch only HTTP(S) URLs with a host. Validate before default-browser lookup, NSWorkspace fallback dispatch, or successful-open metrics.
- Orphan-node scans require actual frame deletions. Routine DB storage sampling runs every 15 minutes; orphan-video polling runs every 10 minutes in addition to startup recovery. These are maintenance fixes, not new user actions requiring new daily metrics.

- Ordinary timeline-cache misses do not advance the global cache epoch. Entry eviction invalidates only that frame; keep per-frame epochs alive while reads/writes overlap and release miss-only epochs when the final operation finishes. Clear/redaction still invalidates all work.

### Capture-time accessibility correction

- `Shared/Models/AccessibilitySnapshot.swift` is the bounded screenshot-pixel AX reference/JSON model. `CapturedFrame` carries it through native capture.
- `Capture/Metadata/AccessibilitySnapshotCollector.swift` samples the matched visible primary window immediately after capture (750 nodes, 60 ms best-effort deadline, 128 KiB encoded cap). Unsupported/hidden/secure/occluded content is skipped; AX is never required for recording. This is not an atomic macOS screenshot/AX transaction or all-window AX coverage.
- `Database/Queries/AccessibilitySnapshotQueries.swift` installs the additive auxiliary table and cleanup triggers independently of numbered migrations, preserving compatibility with the pending encryption V21. Frame and bounded JSON snapshot/status insert atomically. References follow the enclosing database encryption policy without separate keys or Keychain access. Unsupported legacy encrypted references fall back to ordinary OCR. Raw AX never enters logs or diagnostic metrics.
- OCR uses the saved reference only, before keyword redaction/indexing. `Processing/Accessibility/AccessibilityOCRCorrector.swift` preserves OCR geometry/order and adds no AX-only text. Reliable alignment can correct letters, numbers, names, and identifier tokens. Ambiguous matches stay unchanged.
- Saved AX payloads survive pending/retry/restart and clear atomically when OCR completes, fails permanently, or stages redaction. Frame deletion removes the reference even when foreign-key enforcement is disabled. Reprocessing completed frames therefore has no old AX reference.
- Pending/active OCR across all videos takes priority over starting video rewrites; active rewrites finish normally. Correction metrics contain counts only, batched once per minute and worker stop.

Bundled development runs use `AppPaths` to isolate settings, library, Keychain service, logs, preview caches and instance locks for `io.retrace.app.dev`. Never launch a dev build against hardcoded production domains. The production crash-recovery launch agent stays disarmed in the dev app; debugging one app must not manage the other app’s helper.

### Window-aware OCR coordination

Capture, Shared, Database and Processing jointly carry geometry-only, front-to-back application-window bounds in `FrameMetadata.ocrRegions` from image acquisition to historical OCR. No new shared type is introduced: the optional rectangles use existing CoreGraphics types. The database protocol exposes saved geometry without changing existing metadata JSON used by browser links. Each meaningfully visible normal application window creates one masked OCR crop; fully covered windows, tiny slivers, system layers and desktop fragments create no requests. Versioned saved geometry rejects the superseded fragment layout. Recognition operates solely on privacy-filtered screenshots; tests use CoreGraphics/CoreText pixels, real Vision and SQLite.

Shared/Processing ledger coordination: fire-and-forget telemetry is capped at 256 pending writes. `MemoryLedger.remove` is async and waits for capacity and completion rather than dropping cleanup; `removeOrdered` uses the same bounded admission. OCR crop cleanup awaits removal on success, failure and cancellation before releasing its two-request limiter. Ordered non-removal writes remain lossless and their callers must await them. This is maintenance instrumentation, with no new user action or daily metric.

CLI and app searches share uppercase AND/OR parsing (implicit AND, AND precedence) and independently select hybrid, FTS-only, or semantic-only retrieval. Boolean requirements apply to FTS; semantic results retain meaning-based matching. Legacy SearchQuery/deeplink payloads default to hybrid.

Every CLI success/error JSON envelope includes `answerInstructions` and `deepLinks`. `App/CLI/CLIAnswerLinks.swift` builds source-aware frame links for search, jump, around, extraction and inspection, and dashboard range links for usage. Keep the response contract independent of help discovery; preserve the existing result/error payload keys.

The CLI search playbook is included in `retrace search --help`. Focused help topics use `retrace help search <topic>`: strategy, syntax, filters, dates, limits, visual, and troubleshooting. Analytics and calculation guidance lives in `retrace usage --help`, alongside the usage command list. Help topics are documentation paths, not executable search subcommands. Keep examples aligned with the shared query tokenizer, DataAdapter retrieval/filter behavior, and CLITimeParser; search cursors are returned but are not accepted as CLI resume arguments.

CLI review fixes coordinate App and UI: result selection carries FrameSource through lookup, timeline deeplinks and image-export IPC; ambiguous bare frame IDs fail rather than choosing a source. Usage session exports request overlapping segments and clip to the requested interval. CLI FTS reranking prepares only the ranking service, separately from semantic retrieval. These correct existing actions and retain their daily metrics.

CLI launcher operations recognize complete current/legacy wrapper contents before replacing or removing a command. Unknown files, symlinks, and unreadable entries are conflicts; administrator commands repeat the ownership check after authorization. Existing launcher-operation metrics cover conflicts.

CLI config writes reject non-finite numeric values and validate excluded-app JSON against the capture/Settings schema before changing defaults. Invalid input preserves existing settings; [] explicitly clears exclusions. The Xcode App framework declares SwiftyChrono directly, and the bundled CLI Release target enables hardened runtime.

### OCR failure diagnostics

`Shared/OCRDiagnostics.swift` captures original Vision errors before Processing wraps them.
It retains fixed error-domain categories, numeric codes (up to four underlying errors), known
E5RT classification/code, OCR/processing stage, first/last failure and success timestamps, retry counts,
and failed-frame counts. Missing recording sources and frame-processing errors are captured too;
Vision request failures and processing failures have separate counters. Eight error groups and 256 queued updates bound telemetry memory;
dropped updates are counted. Disk/cache checks and atomic, throttled Application Support writes
run on a utility queue. Cache directory presence is explicitly unverified, not proof that model
files are intact. No raw error descriptions, userInfo, paths, window metadata or OCR text persist.
Feedback prepends reserved OCRHealth/OCRFailure JSON entries to the existing recent-errors
section, outside the ordinary log tail, and flushes on async collection. Entries remain below
the existing server size limits and are excluded when users deselect recent errors. No new
user action or daily metric is introduced by this maintenance instrumentation.
