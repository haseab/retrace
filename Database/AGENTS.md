# DATABASE Agent Instructions

You are responsible for the **Database** module of Retrace. Your job is to implement SQLite database operations including schema, migrations, CRUD operations, and full-text search indexing.

**Status**: ✅ Core tables fully implemented (segments, frames, searchRanking FTS5). Uses SQLCipher for optional encryption and Rewind database import compatibility. **Advanced tables not yet implemented** (app_sessions, encoding_queue, junction tables - planned for future release). Audio tables exist in schema but are not yet used.

## Your Directory

```
Database/
├── DatabaseManager.swift      # Main DatabaseProtocol implementation
├── DatabaseConnection.swift   # SQLite/SQLCipher connection wrappers + shared errors
├── ReadConnectionSupport.swift # Read-only connection factory, pool, and in-memory shared-connection bridge
├── FTSManager.swift           # FTSProtocol implementation
├── Schema.swift               # Table definitions
├── Migrations/
│   ├── MigrationRunner.swift  # Run migrations in order
│   ├── V1_InitialSchema.swift # Initial schema migration
│   ├── V2_UnfinalisedVideoTracking.swift
│   ├── V3_TagSystem.swift
│   ├── V4_DailyMetrics.swift
│   ├── V5_FTSUnicode61.swift
│   ├── V6_FrameProcessedAt.swift
│   ├── V7_FrameRedactionReason.swift
│   ├── V8_SegmentComments.swift
│   ├── V9_SegmentCommentFrameAnchor.swift
│   ├── V10_SegmentCommentSearchIndex.swift
│   ├── V11_SegmentCommentLinkCompositeIndex.swift
│   ├── V12_FrameMetadata.swift
│   ├── V13_RemoveInPageURLRects.swift
│   ├── V14_DBStorageSnapshot.swift
│   ├── V15_NodeRedactionFlag.swift
│   ├── V16_ProcessingQueueFrameIDIndex.swift
│   ├── V17_FrameCaptureTrigger.swift
│   ├── V18_DailyMetricsRecencyIndex.swift
│   ├── V19_FrameEncodedAt.swift
│   ├── V20_PartialProcessingStatusIndex.swift # Exclude OCR-completed frames from status index
│   ├── V21_MultiDisplaySupport.swift # Display metadata and frame focus
│   └── V22_FrameEmbeddings.swift # Semantic vectors, cleanup triggers and legacy Dev index repair
├── Queries/                  # Includes DisplayQueries.swift and FrameOCRRegionQueries.swift
│   ├── FrameQueries.swift     # Frame CRUD operations
│   ├── SegmentQueries.swift   # Segment CRUD operations
│   ├── DailyMetricsQueries.swift # Metric events and local-day counts, with optional exact timestamp bounds
│   ├── DocumentQueries.swift  # Document/FTS operations
│   ├── Vec1Store.swift       # SQLCipher Vec1 indexes, migration cursor, training and retrieval
│   └── EmbeddingQueries.swift # Indexer cursors, guarded vector writes, image activity, reads and deletes
└── Tests/                    # Real SQLite production V21 and legacy embedding V20 upgrade coverage
    ├── AsyncQueuePipelineTests.swift
    ├── RetentionVideoDeletionTests.swift # Real migrated SQLite retention guards and injected failure
    ├── DatabaseManagerTests.swift
    ├── SQLiteReadSafetyTests.swift # Text-buffer lifetime, missing/error distinction and bounded lock retries
    ├── EdgeCaseTests.swift
    ├── ProcessingStatusIndexTests.swift # V19 upgrade, index population and production query plans
    ├── ProcessingQueueBatchTests.swift # Atomic backlog enqueue, statement reuse and eligibility checks
    ├── FrameBatchDeletionTests.swift # Batched retention deletion, real SQLite/FTS, rollback and shared documents
    ├── FTSManagerTests.swift
    ├── FrameEmbeddingTests.swift # V22 migration, indexer cursors, guarded writes and cleanup triggers (real SQLite)
    ├── FrameEmbeddingLoadBenchmarks.swift # Opt-in: time to read N stored vectors into memory
    ├── IntegrationTests.swift
    ├── OCRPipelineTests.swift
    ├── QueryBuilderTests.swift
    └── TestLogger.swift
```

## Protocols You Must Implement

### 1. `DatabaseProtocol` (from `Shared/Protocols/DatabaseProtocol.swift`)
- Frame CRUD operations
- Segment CRUD operations
- Document CRUD operations
- Statistics

### 2. `FTSProtocol` (from `Shared/Protocols/DatabaseProtocol.swift`)
- Full-text search queries
- Match counting
- Index maintenance

### 3. `EmbeddingStoreProtocol` (from `Shared/Protocols/SemanticSearchProtocol.swift`)
- Storage for semantic search vectors in the `frame_embedding` table (V22)
- `DatabaseManager` conforms in `Queries/EmbeddingQueries.swift`
- A vector is written only if its frame still has the document and text it was made from; a screenshot vector also needs the frame's pixels to be final

## Schema Design

### Tables

```sql
-- Video segments (container files)
CREATE TABLE segments (
    id TEXT PRIMARY KEY,           -- SegmentID UUID
    start_time INTEGER NOT NULL,   -- Unix timestamp ms
    end_time INTEGER NOT NULL,     -- Unix timestamp ms
    frame_count INTEGER NOT NULL,
    file_size_bytes INTEGER NOT NULL,
    relative_path TEXT NOT NULL,
    created_at INTEGER DEFAULT (strftime('%s', 'now') * 1000)
);

-- Individual frames
CREATE TABLE frames (
    id TEXT PRIMARY KEY,           -- FrameID UUID
    segment_id TEXT NOT NULL,      -- FK to segments
    timestamp INTEGER NOT NULL,    -- Unix timestamp ms
    frame_index INTEGER NOT NULL,  -- Index within segment
    duration_ms INTEGER DEFAULT 2000,
    app_bundle_id TEXT,
    app_name TEXT,
    window_title TEXT,
    browser_url TEXT,
    created_at INTEGER DEFAULT (strftime('%s', 'now') * 1000),
    FOREIGN KEY (segment_id) REFERENCES segments(id) ON DELETE CASCADE
);

-- Indexed documents for FTS
CREATE TABLE documents (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    frame_id TEXT NOT NULL UNIQUE, -- FK to frames
    content TEXT NOT NULL,         -- Full extracted text
    app_name TEXT,
    window_title TEXT,
    browser_url TEXT,
    timestamp INTEGER NOT NULL,
    created_at INTEGER DEFAULT (strftime('%s', 'now') * 1000),
    FOREIGN KEY (frame_id) REFERENCES frames(id) ON DELETE CASCADE
);

-- FTS5 virtual table
CREATE VIRTUAL TABLE documents_fts USING fts5(
    content,
    app_name,
    window_title,
    content='documents',
    content_rowid='id',
    tokenize='porter unicode61'
);

-- Triggers to keep FTS in sync
CREATE TRIGGER documents_ai AFTER INSERT ON documents BEGIN
    INSERT INTO documents_fts(rowid, content, app_name, window_title)
    VALUES (new.id, new.content, new.app_name, new.window_title);
END;

CREATE TRIGGER documents_ad AFTER DELETE ON documents BEGIN
    INSERT INTO documents_fts(documents_fts, rowid, content, app_name, window_title)
    VALUES ('delete', old.id, old.content, old.app_name, old.window_title);
END;

CREATE TRIGGER documents_au AFTER UPDATE ON documents BEGIN
    INSERT INTO documents_fts(documents_fts, rowid, content, app_name, window_title)
    VALUES ('delete', old.id, old.content, old.app_name, old.window_title);
    INSERT INTO documents_fts(rowid, content, app_name, window_title)
    VALUES (new.id, new.content, new.app_name, new.window_title);
END;

-- Indexes
CREATE INDEX idx_frames_timestamp ON frames(timestamp);
CREATE INDEX idx_frames_segment ON frames(segment_id);
CREATE INDEX idx_frames_app ON frames(app_bundle_id);
CREATE INDEX idx_segments_time ON segments(start_time, end_time);
CREATE INDEX idx_documents_timestamp ON documents(timestamp);
```

## Key Implementation Details

### 1. Use SQLite Directly
- Use the C SQLite API via Swift's bridging (or a lightweight wrapper like GRDB)
- Enable WAL mode for concurrent reads during writes
- Enable FTS5 extension

```swift
sqlite3_exec(db, "PRAGMA journal_mode=WAL", nil, nil, nil)
sqlite3_exec(db, "PRAGMA synchronous=NORMAL", nil, nil, nil)
```

### 2. Actor-Based Thread Safety
```swift
public actor DatabaseManager: DatabaseProtocol {
    private var db: OpaquePointer?

    public func initialize() async throws {
        // Open database
        // Run migrations
        // Enable WAL mode
    }
}
```

### 3. Migration System
```swift
protocol Migration {
    static var version: Int { get }
    static func migrate(db: OpaquePointer) throws
}

// Track applied migrations
CREATE TABLE schema_migrations (
    version INTEGER PRIMARY KEY,
    applied_at INTEGER DEFAULT (strftime('%s', 'now') * 1000)
);
```

### 4. FTS Search with Snippets
```swift
func search(query: String, limit: Int, offset: Int) async throws -> [FTSMatch] {
    let sql = """
        SELECT
            d.id, d.frame_id, d.timestamp, d.app_name, d.window_title,
            snippet(documents_fts, 0, '<mark>', '</mark>', '...', 32) as snippet,
            bm25(documents_fts) as rank
        FROM documents_fts
        JOIN documents d ON documents_fts.rowid = d.id
        WHERE documents_fts MATCH ?
        ORDER BY rank
        LIMIT ? OFFSET ?
    """
    // Execute and map results
}
```

### 5. Date Handling
- Store all dates as Unix timestamps in milliseconds (INTEGER)
- Convert to/from Swift `Date` using:
```swift
let timestampMs = Int64(date.timeIntervalSince1970 * 1000)
let date = Date(timeIntervalSince1970: Double(timestampMs) / 1000)
```

## Error Handling

Use errors from `Shared/Models/Errors.swift`:
```swift
throw DatabaseError.queryFailed(query: sql, underlying: errorMessage)
throw DatabaseError.connectionFailed(underlying: errorMessage)
```

## Testing Strategy (TDD Philosophy)

### Core Principles

**Test-Driven Development (TDD)** is mandatory for this module. The goal is to have such comprehensive tests that you can confidently deploy based solely on tests passing—no manual inspection needed.

**The TDD Cycle:**
```
1. Write failing test (RED)
2. Write minimum code to pass (GREEN)
3. Refactor (REFACTOR)
4. Repeat
```

### Test Categories

We maintain 6 categories of tests, each serving a specific purpose:

#### 1. Schema Validation Tests (`SchemaValidationTests.swift`)
**Purpose:** Verify all SQL statements in `Schema.swift` compile correctly.
**What they catch:** Typos, syntax errors, missing commas, invalid SQL.

```swift
func testCreateFramesTable_IsValidSQL() {
    assertValidSQL(Schema.createSegmentsTable)
    assertValidSQL(Schema.createAppSessionsTable)
    assertValidSQL(Schema.createFramesTable)  // Depends on above
}
```

#### 2. Migration Tests (`MigrationTests.swift`)
**Purpose:** Verify migrations run correctly and create expected schema.
**What they catch:** Migration ordering issues, missing tables/indexes/triggers.

```swift
func testV1Migration_CreatesAllCoreTables() async throws {
    let runner = MigrationRunner(db: db!)
    try runner.runMigrations()
    XCTAssertTrue(tableExists("frames"))
}
```

#### 3. Query Builder Tests (`QueryBuilderTests.swift`)
**Purpose:** Unit test individual query builder methods in isolation.
**What they catch:** SQL bugs, parameter binding errors, parsing issues.

#### 4. Edge Case Tests (`EdgeCaseTests.swift`)
**Purpose:** Test boundary conditions, null handling, special characters.
**What they catch:** Bugs that only appear with unusual inputs.

- Empty database queries (should return nil/empty, not crash)
- Null/optional fields stored and retrieved correctly
- Unicode, emoji, special characters
- SQL injection attempts (should be stored literally, not executed)
- Very long content
- Boundary timestamps (exact start/end, 1ms outside)
- Zero limits, huge offsets
- Duplicate ID handling

#### 5. Integration Tests (`IntegrationTests.swift`)
**Purpose:** Test complete workflows end-to-end.
**What they catch:** Module interaction bugs, cascade issues.

```swift
func testFullCaptureToSearchFlow() async throws {
    // 1. Create segment (simulate capture)
    // 2. Create frame with metadata
    // 3. Index document (simulate OCR)
    // 4. Search and find content
}
```

#### 6. FTS Manager Tests (`FTSManagerTests.swift`)
**Purpose:** Test full-text search functionality.
**What they catch:** Search bugs, ranking issues, filter problems.

### Writing New Tests

When adding any new feature, ALWAYS write the test first:

```swift
// 1. Write test (will fail - method doesn't exist)
func testNewFeature() async throws {
    let result = try await database.newMethod()
    XCTAssertEqual(result, expectedValue)
}

// 2. Run test → RED (fails)
// 3. Write minimum code to pass
// 4. Run test → GREEN (passes)
// 5. Refactor if needed
```

### Test File Structure

```
Database/Tests/
├── SchemaValidationTests.swift    # SQL syntax validation
├── MigrationTests.swift           # Migration execution
├── QueryBuilderTests.swift        # Query builder unit tests
├── EdgeCaseTests.swift            # Boundaries, nulls, errors
├── IntegrationTests.swift         # End-to-end workflows
├── DatabaseManagerTests.swift     # Manager-level tests
└── FTSManagerTests.swift          # Search tests
```

### Running Tests

```bash
swift test                                    # All tests
swift test --filter SchemaValidationTests    # Specific file
swift test --filter testFullCaptureToSearchFlow  # Specific test
```

### Test Checklist Before Deploying

- [ ] All schema SQL compiles
- [ ] Migration creates all tables/indexes/triggers
- [ ] Foreign keys enforced, cascades work
- [ ] Null fields handled correctly
- [ ] Unicode/special chars work
- [ ] SQL injection prevented
- [ ] Empty database queries don't crash
- [ ] Search finds correct content
- [ ] Search filters work
- [ ] Statistics accurate
- [ ] Concurrent access safe

## Dependencies

- **Input from**: PROCESSING module (ExtractedText to index)
- **Output to**: SEARCH module (FTSMatch results)
- **Uses types**: `FrameID`, `SegmentID`, `FrameReference`, `VideoSegment`, `IndexedDocument`, `FTSMatch`, `SearchFilters`

## DO NOT

- Modify any files outside `Database/`
- Import from other module directories (only `Shared/`)
- Create custom types that duplicate `Shared/Models/`
- Use Core Data or other ORMs—use SQLite directly
- Store binary data (images/video) in the database

## Performance Targets

- Insert: <5ms per frame
- Search: <100ms for typical queries
- Database size: <500MB per month of metadata
- Support 1M+ documents efficiently

## Getting Started

1. Create `Database/Schema.swift` with table definitions
2. Create `Database/Migrations/V1_InitialSchema.swift`
3. Implement `DatabaseManager` conforming to `DatabaseProtocol`
4. Implement `FTSManager` conforming to `FTSProtocol`
5. Write tests for all CRUD operations
6. Write tests for FTS search

Start with the schema and migrations, then build up the query layer.

## Schema Updates (V3)

### New Tables

#### 1. `app_sessions` - Application Focus Tracking

Tracks periods where a specific application had focus, similar to Rewind's "segment" concept.

```sql
CREATE TABLE app_sessions (
    id TEXT PRIMARY KEY,
    app_bundle_id TEXT NOT NULL,
    app_name TEXT,
    window_title TEXT,
    browser_url TEXT,
    display_id INTEGER,
    start_time INTEGER NOT NULL,
    end_time INTEGER,                    -- NULL = still active
    created_at INTEGER DEFAULT (strftime('%s', 'now') * 1000)
);
```

**Why?**: UI needs to group frames by app session for timeline visualization. Without this, you'd have to scan all frames to determine session boundaries.

**Usage**: When app focus changes, close current session and create new one. Link frames to sessions for efficient queries like "show all Chrome usage today."

#### 2. `encoding_queue` - Async Encoding Jobs

Manages asynchronous frame encoding pipeline for both Intel (CPU) and Apple Silicon (hardware).

```sql
CREATE TABLE encoding_queue (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    frame_id TEXT NOT NULL UNIQUE,
    priority INTEGER DEFAULT 0,
    retry_count INTEGER DEFAULT 0,
    error_message TEXT,
    status TEXT DEFAULT 'pending',       -- pending, encoding, success, failed, cancelled
    created_at INTEGER DEFAULT (strftime('%s', 'now') * 1000),
    updated_at INTEGER DEFAULT (strftime('%s', 'now') * 1000),
    FOREIGN KEY (frame_id) REFERENCES frames(id) ON DELETE CASCADE
);
```

**Why?**: Encoding can be slow on Intel Macs. Async processing prevents blocking capture thread.

**Workflow**:
1. Frame captured → insert into `frame` with `processingStatus = 4` ("not yet readable")
2. Video writer flushes enough media for the frame to become readable from disk
3. `markFrameReadable` transitions `processingStatus` to `0` and records `encodedAt`
4. OCR/rewrite work continues via the processing queue

#### 3. `deletion_queue` - Async Cleanup

Implements deferred deletion for responsive UI (inspired by Rewind's `purge` table).

```sql
CREATE TABLE deletion_queue (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    entity_type TEXT NOT NULL,            -- 'frame', 'segment', 'document', 'app_session'
    entity_id TEXT NOT NULL,
    file_path TEXT,                       -- Video file to delete (if applicable)
    created_at INTEGER DEFAULT (strftime('%s', 'now') * 1000)
);
```

**Why?**: Deleting large video files blocks UI. Queue deletions for background processing.

**Workflow**:
1. User clicks delete → queue entity in `deletion_queue`
2. UI immediately hides entity (responds instantly)
3. Background job on next app launch:
   - Delete SQLite rows
   - Delete video files from disk
   - Remove from queue

### Updated Tables

#### `segments` - Added Dimensions

```sql
ALTER TABLE segments ADD COLUMN width INTEGER NOT NULL;
ALTER TABLE segments ADD COLUMN height INTEGER NOT NULL;
ALTER TABLE segments ADD COLUMN source TEXT DEFAULT 'native';
```

**Why?**: Multi-monitor setups have different resolutions. Need to know dimensions for proper video playback and timeline scrubbing.

#### `frame` - Added Readable-Timing Metadata

```sql
ALTER TABLE frame ADD COLUMN encodedAt INTEGER;
```

- `encodedAt`: Record when a frame became readable from the encoded video file

**Note**: Removed `duration_ms` - it was always 2000ms (fixed capture rate). Can derive from timestamp gaps if needed.

### Migration Strategy

Existing databases upgrade forward in migration order. Recent frame-pipeline migrations include:
- V15: rewrite/protected-text metadata
- V17: `capture_trigger`
- V18: `daily_metrics` recency index
- V19: `encodedAt`
- V22: `frame_embedding` table + cleanup triggers

New installations get the current schema plus all migrations applied during initialization.

### Indexes

Critical indexes for performance:

```sql
-- App sessions
CREATE INDEX idx_app_sessions_time ON app_sessions(start_time, end_time);
CREATE INDEX idx_app_sessions_app ON app_sessions(app_bundle_id);

-- Encoding queue
CREATE INDEX idx_encoding_queue_status ON encoding_queue(status, priority DESC);

-- Deletion queue
CREATE INDEX idx_deletion_queue_type ON deletion_queue(entity_type);

-- Frames (updated)
CREATE INDEX index_frame_on_createdat ON frame(createdAt);
CREATE INDEX index_frame_on_isstarred_createdat ON frame(isStarred, createdAt);
CREATE INDEX index_frame_on_segmentid_createdat ON frame(segmentId, createdAt);
CREATE INDEX index_frame_on_videoid ON frame(videoId);
CREATE INDEX idx_frame_encoded_at ON frame(encodedAt) WHERE encodedAt IS NOT NULL;
```

### Junction Tables - Critical at 40GB+ Scale

#### `document_sessions` - Fast Search Filtering

**The Problem**:
```sql
-- Slow query (3 JOINs on millions of rows)
SELECT d.*, f.*, s.*
FROM documents_fts
JOIN documents d ON d.id = documents_fts.rowid
JOIN frames f ON f.id = d.frame_id
JOIN app_sessions s ON s.id = f.session_id
WHERE documents_fts MATCH 'error'
  AND s.app_bundle_id = 'com.google.Chrome';
```

At Rewind's 26 MB/hour text growth rate, you'd have **~18 million documents** after a year. Those JOINs are brutal.

**The Solution**:
```sql
CREATE TABLE document_sessions (
    document_id INTEGER NOT NULL,
    session_id TEXT NOT NULL,
    timestamp INTEGER NOT NULL,
    PRIMARY KEY (document_id, session_id),
    FOREIGN KEY (document_id) REFERENCES documents(id) ON DELETE CASCADE,
    FOREIGN KEY (session_id) REFERENCES app_sessions(id) ON DELETE CASCADE
);
```

**Fast Query** (pre-joined, indexed lookup):
```sql
SELECT d.*, s.*
FROM documents_fts
JOIN documents d ON d.id = documents_fts.rowid
JOIN document_sessions ds ON ds.document_id = d.id
JOIN app_sessions s ON s.id = ds.session_id
WHERE documents_fts MATCH 'error'
  AND s.app_bundle_id = 'com.google.Chrome';
```

Avoids scanning `frames` table (largest table) entirely.

**Maintenance**: Populate when indexing documents:
```sql
INSERT INTO document_sessions (document_id, session_id, timestamp)
SELECT d.id, f.session_id, d.timestamp
FROM documents d
JOIN frames f ON f.id = d.frame_id;
```

#### `session_segments` - Efficient Video Retrieval

Links app sessions to video segments for fast playback.

**Why needed**:
- One session can span multiple 5-minute video segments
- One video segment can contain multiple app sessions (e.g., switching apps mid-segment)
- Many-to-many relationship requires junction table

**Usage**: "Play video of all Chrome usage between 2-3pm"
```sql
SELECT DISTINCT seg.*
FROM app_sessions s
JOIN session_segments ss ON ss.session_id = s.id
JOIN segments seg ON seg.id = ss.segment_id
WHERE s.app_bundle_id = 'com.google.Chrome'
  AND s.start_time BETWEEN ? AND ?;
```

Without this, you'd have to:
1. Find all frames in time range + app filter
2. Group by segment_id
3. Load each segment

With junction table: direct segment lookup.

#### `text_regions` - OCR Bounding Boxes

Stores spatial coordinates of detected text (inspired by Rewind's `node` table).

```sql
CREATE TABLE text_regions (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    frame_id TEXT NOT NULL,
    text TEXT NOT NULL,
    x INTEGER NOT NULL,
    y INTEGER NOT NULL,
    width INTEGER NOT NULL,
    height INTEGER NOT NULL,
    confidence REAL,
    FOREIGN KEY (frame_id) REFERENCES frames(id) ON DELETE CASCADE
);
```

**Critical for UI**: Click search result → jump to exact location on frame with highlighting.

**Storage cost**: ~150GB (200 bytes × 50 regions/frame × 15M frames). Worth it for professional UX.

#### `audio_captures` - Speech-to-Text (Future)

Scaffolding for audio transcription (Zoom/Meet/Teams).

```sql
CREATE TABLE audio_captures (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    session_id TEXT,
    text TEXT NOT NULL,
    start_time INTEGER NOT NULL,
    end_time INTEGER NOT NULL,
    speaker TEXT,
    source TEXT,                    -- 'zoom', 'system', 'microphone'
    confidence REAL,
    FOREIGN KEY (session_id) REFERENCES app_sessions(id) ON DELETE SET NULL
);
```

**Not implemented yet** - schema ready for v2 feature.

### Key Design Decisions

1. **App Sessions separate from Frames**: Cleaner queries, mirrors Rewind's architecture
2. **Junction tables**: **Critical for 40GB+ databases** - avoids expensive JOINs at query time
3. **Text regions**: **150GB storage** but essential for click-to-zoom UI
4. **Audio captures**: Future-proof for speech-to-text (v2)
5. **Async encoding**: Supports both Intel (slow) and Apple Silicon (fast) without blocking
6. **Deferred deletion**: Responsive UI, safe cleanup on next launch
7. **Source column**: Import Rewind/ScreenMemory/TimeScroll data
8. **Dimensions in segments**: Multi-monitor support

### Performance at Scale

With junction tables and proper indexes:
- **Search with app filter**: <100ms (vs 5-10s without junction tables)
- **Video segment lookup**: <10ms (vs 1-2s scanning frames)
- **Database size**: ~500MB metadata/month + ~150GB text regions + ~50MB junctions

Trade-off: Slightly more complex writes (populate junction tables + text regions), but **massive** read speedups and professional UI.

Local text reranking records `semantic_search_rerank` daily metrics with model,
candidate count, outcome and elapsed milliseconds, and `semantic_search_rerank_toggled`
with on/off only. Query text, OCR, frame identifiers and paths are not recorded.

The image_embedding_activity table counts successful image vector writes per Unix minute within the same savepoint as the vectors. New writes prune old minutes. The first monitor read after an upgrade can seed earlier minutes from saved image timestamps on a read connection.

EmbeddingQueries.semanticCoverage aggregates current eligible documents and separates vector, skipped and waiting counts for storage estimation and System Monitor. Daily metrics include fixed Smarter Search preparation actions.

Reranking metrics also distinguish presentation, refinement and scoring stages, with fixed skip/cancellation/timeout reasons. Diagnostic metadata still excludes query text, OCR and frame identifiers.

## Stored keyword protection mode

The existing `node.encryptedText` column stores either the reversible protected-text payload or the exact non-recoverable marker `rtx-permanent-v1`. Permanent markers keep nodes masked and discoverable for rewrite scheduling, but must be excluded from missing-master-key recovery checks. Propagate mode into `PendingNodeRedactionJob` and `SegmentRedactionTarget`; no schema migration is needed. Active query files use the declared SQLCipher module, avoiding mixed system SQLite/SQLCipher headers.

- Retention video deletion uses an atomic DELETE guarded by processingState=0 and absence of frame references. Report an already absent row as success for journal retry, but propagate SQLite errors before any file deletion.

### Batched frame deletion

- Retention, recent-frame deletion, and explicit frame-ID deletion share `FrameQueries` batching: at most 500 IDs per statement, reduced to the connection's SQLite variable limit. Preserve the existing requested-ID count semantics for explicit IDs.
- Delete affected `doc_segment` links in batches, then delete only affected FTS documents with no remaining links (including audio-only links). Never sweep unrelated orphan documents. Chunk document IDs separately because a frame may have many documents.
- Keep the complete operation in one transaction; when a caller owns a transaction, leave commit/rollback to that caller. Existing foreign-key cascades remain responsible for nodes, processing queue rows and frame anchors. No schema migration or new user action/metric is introduced.

### Batched OCR queue insertion

- `enqueueFramesForProcessing` uses one actor call, one reusable prepared INSERT, and a savepoint that commits as one standalone transaction or nests inside an existing transaction. Missing/non-pending frames and write failures roll back the complete batch, leaving pre-existing queue entries intact.
- Preserve the single-frame API's eligibility (`processingStatus = 0`), priority, zero retry count, timestamp behavior, and duplicate-ID behavior. The single-frame path does not acquire an additional explicit transaction.

### Partial processing-status index

V20 replaces `idx_frame_processing_status` with `ON frame(processingStatus) WHERE processingStatus != 2`. Add the explicit `!= 2` conjunct to status-driven unfinished-work queries: SQLite does not infer it from `= 0` or `IN (...)`. Do not add it to primary-key/timeline reads that need completed frames. V6's completed-frame backfill runs before this migration while the full index still exists. Status 7 (rewritten), retry/failed states, and future non-2 values remain indexed; NULL rows remain stored but are excluded by the predicate. MigrationRunner applies the replacement atomically and only once; dropping the full index frees reusable database pages without running VACUUM.

### Safe read iteration and text binding

- Bind temporary Swift/Foundation text using `SQLITE_TRANSIENT` (the destructor sentinel `unsafeBitCast(-1, to: sqlite3_destructor_type.self)`). SQLite must own a copy until the statement is finalized or rebound.
- Core frame/video/app and DatabaseManager SELECTs use `SQLiteReadStep.next`. Only `SQLITE_DONE` means no more rows; other errors must propagate rather than returning missing/empty/partial data.
- Retry a busy/locked read once, only before its first row, using the existing connection timeout. Never retry interruption, I/O/corruption errors, writes, or restart a result set after rows have been returned.

Capture-time AX: `Queries/AccessibilitySnapshotQueries.swift` owns the idempotent auxiliary table/cleanup triggers (independent of numbered migrations to coexist with encryption V21). Atomic native-frame insertion stores bounded JSON snapshots under the enclosing database encryption policy, with no separate encryption or Keychain access. Missing/encoding-failure states contain no text; legacy encrypted or malformed payloads fall back to ordinary OCR. Completion/failure/redaction staging clears payload in the same status update; delete triggers clean references with foreign keys on or off. `Tests/AccessibilitySnapshotTests.swift` covers bounded JSON round trips, legacy unreadable payloads, and real database lifecycle/failure cases.

### OCR window geometry

`Queries/FrameOCRRegionQueries.swift` owns the idempotent `frame_ocr_regions` auxiliary table (16 KiB/16-window bound, version 2 envelope) and explicit delete trigger. Native frame, AX reference, and OCR geometry inserts commit atomically. Geometry survives OCR completion for deterministic replay, but is deleted with its frame even when foreign keys are disabled. Absent/malformed geometry and the old fragment-array format use legacy OCR; an empty versioned window list means no eligible application windows. Ordered overlapping bounds round-trip without losing ownership order. `Tests/FrameOCRRegionTests.swift` exercises real SQLite round trips and deletion. `window_ocr` daily metrics contain aggregate counts/timing only.

V22 creates embeddings after production V20/V21. Its idempotent DDL retains existing Dev vectors, and repairs the recognizable full processing-status index left by unreleased embedding-V20 databases. Upgrade tests cover production V21, legacy embedding V20, preserved history/vectors and repeat application.


### Vec1 search indexes

`Queries/Vec1Store.swift` installs additive per-kind virtual tables after V22. Register the statically linked CVec1 module on each native writer and reader. The retrace_vec2 module reads normalized vectors through per-kind source views over frame_embedding. Only bucket numbers and PQ codes persist in the derived index. Retain the legacy vec1 module for upgrades. Check each page against canonical rows and verify membership before dropping old indexes in separate transactions. Previous-model rows require a valid saved vector and remain outside the active index until the encoder prunes them. Triggers keep changes and deletes atomic. The background indexer advances one persisted page per pass and trains a 256-bucket model per kind after 25,600 valid vectors. Use nprobe=256 for all buckets. A migration page and its cursor commit together. Check cancellation and the caller’s resource policy before saving the cursor and after training. A cursor of -1 means copying has finished. Training may still be pending. Keep model changes, retries, scoped ranking and read-only reopen covered in FrameEmbeddingTests.

### Live Smarter Search coverage

The monitor pins an initial read snapshot and records the first pre-change state of each touched frame in a temporary writer table. Keep frame, document, embedding and visibility changes transactional. Reconcile changed IDs and read index migration progress on each tick. A changed cutoff, external commit or journal overflow requires a fresh snapshot. Storage estimates use the full query for their rolling monthly window.
