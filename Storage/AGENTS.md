# STORAGE Agent Instructions

You are responsible for the **Storage** module of Retrace. Your job is to implement file storage operations including video segment writing, encryption/decryption, and disk space management.

**Status**: ✅ HEVC encoding with VideoToolbox hardware acceleration and per-frame lossless LZFSE recovery journals. Legacy raw WAL records remain readable. **Apple Silicon required** for hardware HEVC encoding. No audio segment storage yet.

## Your Directory

```
Storage/
├── GeneratorCachePolicy.swift   # Shared idle/LRU eviction policy for AVAsset generator caches
├── StorageManager.swift         # Main StorageProtocol implementation
├── ImageExtractor.swift         # Frame extraction and AVAsset generator caches
├── IncrementalSegmentWriter.swift # WAL-first recording, video finalization, and video/WAL preservation during recovery
├── CaptureWALJournal.swift       # Capture-time journal admission and shared writer receipts
├── SegmentWriterImpl.swift      # SegmentWriter implementation
├── StorageModuleError.swift     # Storage-local errors
├── FileManager/
│   ├── TemporaryVideoLink.swift # Scoped AVAssetReader links removed on success/error
│   ├── DirectoryManager.swift   # Directory structure management
│   └── StorageHealthMonitor.swift # Disk space + I/O + volume health monitoring
├── VideoEncoder/
│   ├── HEVCEncoder.swift        # VideoToolbox HEVC encoding
│   └── FrameConverter.swift     # Pixel format conversion
├── WAL/
│   ├── WALManager.swift         # Versioned lossless/raw records, checksums, random reads, decoded byte limits
│   └── RecoveryManager.swift    # Crash recovery and durable video-prefix reuse
└── Tests/
    ├── EncoderFileInspectionTests.swift # Lookup reuse, failure handling and real graphics/file regression checks
    ├── DirectoryManagerTests.swift
    ├── TemporaryVideoLinkTests.swift # Real file/link lifecycle regression
    ├── StorageManagerTests.swift
    ├── HEVCEncoderTests.swift
    └── TestLogger.swift
```

## Protocols You Must Implement

### 1. `StorageProtocol` (from `Shared/Protocols/StorageProtocol.swift`)
- Segment writer creation
- Frame reading from segments
- Encryption/decryption
- Storage management

### 2. `SegmentWriter` (from `Shared/Protocols/StorageProtocol.swift`)
- Append frames to video segment
- Finalize segment
- Cancel and cleanup

## Directory Structure on Disk

Location:
- App home: `~/Library/Application Support/Retrace/` for logs, caches, manifests, and temp files
- Active vault: explicit `vault-xxxxxx/` folder for `retrace.db`, SQLite sidecars, `chunks/`, and vault-local `wal/`

```
{appSupportRoot}/
├── .retrace-library.json          # Public library/origin metadata
├── logs/
├── models/
└── temp/                          # Temporary files during encoding

{vaultRoot}/
├── .retrace-vault.json            # Public vault metadata
├── retrace.db                     # SQLite database (owned by DATABASE)
├── retrace.db-wal                 # SQLite WAL sidecar
├── retrace.db-shm                 # SQLite shared-memory sidecar
├── chunks/YYYYMM/DD/{videoID}      # HEVC MP4 video files (not encrypted by this change)
├── wal/active_segment_{videoID}/
│   ├── frames.bin                 # Independently compressed image records
│   ├── frame_id_map.bin           # Database frame ID -> record offset
│   └── metadata.json              # Periodic screenshot metadata checkpoints and immediate durable video frontier
```

### WAL format and memory rules

- New records begin with `RTRCWAL3`, a UInt32 codec (0 = raw fallback, 1 = LZFSE), a UInt32 decoded size, and a 32-byte SHA-256 pixel digest. The existing 36-byte frame header, a UInt32 focus flag (0 = secondary, 1 = focused), metadata strings, and stored payload follow. Readers also accept RTRCWAL2 (without flags, default focused) and legacy raw records. Integers use little-endian encoding.
- Records are independent. Index scans skip payloads, while OCR/recovery decode one frame at a time. Loss of `metadata.json` must not prevent format detection or recovery.
- Preserve legacy raw record support, exact row stride/padding, and frame-ID offset mappings. Never silently fall back to a different frame index when an ID mapping is missing.
- Isolate metadata rebuild failures per session. Retain/quarantine unsupported or corrupt journals without deleting their bytes or blocking healthy recovery and recording startup.
- Compression runs serially on the WAL actor with a 64 KiB output scratch buffer. Incompressible images use a checksummed raw fallback without writing an intermediate raw copy.
- Validate decoded sizes against dimensions and the 256 MiB per-frame bound before allocating. Eager reads must enforce the decoded byte budget (512 MiB maximum), regardless of compressed file size.
- Aggregate compression statistics once per finalized segment; do not add per-frame metrics/log writes.

## Key Implementation Details

### 1. Video Encoding with VideoToolbox

Use Apple's hardware-accelerated HEVC encoder:

```swift
import VideoToolbox

actor HEVCEncoder {
    private var compressionSession: VTCompressionSession?

    func initialize(width: Int, height: Int, config: VideoEncoderConfig) throws {
        var session: VTCompressionSession?

        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: [
                kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
            ] as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )

        guard status == noErr, let session else {
            throw StorageError.encodingFailed(underlying: "Failed to create session: \(status)")
        }

        // Configure for screen content
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_HEVC_Main_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)

        // Every frame is a keyframe at 0.5fps
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 1 as CFNumber)

        self.compressionSession = session
    }

    func encodeFrame(_ pixelBuffer: CVPixelBuffer, timestamp: CMTime) throws -> Data {
        // Encode and return compressed data
    }
}
```

### 2. Encryption with CryptoKit

Use AES-256-GCM for authenticated encryption:

```swift
import CryptoKit

struct EncryptionManager {
    private let key: SymmetricKey

    init(key: SymmetricKey) {
        self.key = key
    }

    func encrypt(data: Data) throws -> Data {
        let sealedBox = try AES.GCM.seal(data, using: key)
        // Return nonce + ciphertext + tag combined
        return sealedBox.combined!
    }

    func decrypt(data: Data) throws -> Data {
        let sealedBox = try AES.GCM.SealedBox(combined: data)
        return try AES.GCM.open(sealedBox, using: key)
    }
}
```

### 3. Keychain Key Storage

```swift
import Security

struct KeychainHelper {
    static func saveKey(_ key: Data, service: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: key,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]

        SecItemDelete(query as CFDictionary)  // Remove if exists
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw StorageError.keyNotFound
        }
    }

    static func loadKey(service: String, account: String) throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            throw StorageError.keyNotFound
        }
        return data
    }
}
```

### 4. Segment Writer Implementation

```swift
public actor SegmentWriterImpl: SegmentWriter {
    public let segmentID: SegmentID
    public private(set) var frameCount: Int = 0
    public let startTime: Date

    private let encoder: HEVCEncoder
    private let fileHandle: FileHandle
    private let encryptionManager: EncryptionManager?
    private var lastFrameTime: Date?

    public func appendFrame(_ frame: CapturedFrame) async throws {
        // 1. Convert frame data to CVPixelBuffer
        // 2. Encode with HEVC
        // 3. Encrypt if enabled
        // 4. Write to file
        // 5. Increment frameCount
    }

    public func finalize() async throws -> VideoSegment {
        // 1. Flush encoder
        // 2. Close file handle
        // 3. Get file size
        // 4. Return VideoSegment metadata
    }
}
```

### 5. Pixel Buffer Creation

Convert raw image data to CVPixelBuffer for encoding:

```swift
func createPixelBuffer(from frame: CapturedFrame) throws -> CVPixelBuffer {
    var pixelBuffer: CVPixelBuffer?

    let attrs: [String: Any] = [
        kCVPixelBufferCGImageCompatibilityKey as String: true,
        kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
    ]

    let status = CVPixelBufferCreate(
        kCFAllocatorDefault,
        frame.width,
        frame.height,
        kCVPixelFormatType_32BGRA,
        attrs as CFDictionary,
        &pixelBuffer
    )

    guard status == kCVReturnSuccess, let buffer = pixelBuffer else {
        throw StorageError.encodingFailed(underlying: "Failed to create pixel buffer")
    }

    CVPixelBufferLockBaseAddress(buffer, [])
    defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

    let baseAddress = CVPixelBufferGetBaseAddress(buffer)
    frame.imageData.copyBytes(to: baseAddress!.assumingMemoryBound(to: UInt8.self),
                               count: frame.imageData.count)

    return buffer
}
```

### 6. Reading Frames from Segments

To read a specific frame, you'll need to decode the video:

```swift
import AVFoundation

func readFrame(segmentID: SegmentID, frameIndex: Int) async throws -> Data {
    let path = try await getSegmentPath(id: segmentID)

    // Decrypt file first if needed
    let decryptedURL = try await decryptSegmentToTemp(path)
    defer { try? FileManager.default.removeItem(at: decryptedURL) }

    let asset = AVAsset(url: decryptedURL)
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.requestedTimeToleranceBefore = .zero
    generator.requestedTimeToleranceAfter = .zero

    // Calculate time for frame index (at 0.5fps, each frame is 2 seconds)
    let time = CMTime(seconds: Double(frameIndex) * 2.0, preferredTimescale: 600)

    let cgImage = try generator.copyCGImage(at: time, actualTime: nil)

    // Encode directly to JPEG; no intermediate TIFF/AppKit bitmap conversion.
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
        data as CFMutableData, "public.jpeg" as CFString, 1, nil
    ) else {
        throw StorageError.fileReadFailed(path: path.path, underlying: "Failed to create JPEG encoder")
    }
    CGImageDestinationAddImage(destination, cgImage,
        [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
        throw StorageError.fileReadFailed(path: path.path, underlying: "Failed to finalize JPEG")
    }
    return data as Data
}
```

## File Naming Convention

```
segment_{uuid}.hevc.enc    # Encrypted HEVC video
segment_{uuid}.hevc        # Unencrypted (if encryption disabled)
```

## Error Handling

Use errors from `Shared/Models/Errors.swift`:
```swift
throw StorageError.fileWriteFailed(path: path, underlying: error.localizedDescription)
throw StorageError.encryptionFailed(underlying: "Invalid key")
throw StorageError.insufficientDiskSpace
```

## Testing Strategy

1. Test HEVC encoding with sample frames
2. Test encryption round-trip (encrypt → decrypt)
3. Test keychain operations
4. Test segment creation and finalization
5. Test frame reading from segments
6. Test disk space monitoring
7. Test cleanup of old segments

## Dependencies

- **Input from**: CAPTURE module (CapturedFrame to encode and store)
- **Output to**: UI (frame data for playback), DATABASE (VideoSegment metadata via App layer)
- **Uses types**: `CapturedFrame`, `VideoSegment`, `SegmentID`, `StorageConfig`, `VideoEncoderConfig`, `EncryptionConfig`

## DO NOT

- Modify any files outside `Storage/`
- Import from other module directories (only `Shared/`)
- Store metadata in the database (that's DATABASE's job)
- Handle OCR or text extraction (that's PROCESSING's job)
- Make decisions about what to capture (that's CAPTURE's job)

## Performance Targets

- Encoding: <100ms per frame on Apple Silicon (hardware accelerated)
- Encryption: <10ms per frame
- File size: ~50-200KB per frame (varies by content complexity)
- Storage: ~15-20GB per month of continuous capture

## Getting Started

1. Create `Storage/VideoEncoder/HEVCEncoder.swift` with VideoToolbox encoding
2. Create `Storage/Encryption/EncryptionManager.swift` with CryptoKit
3. Create `Storage/Encryption/KeychainHelper.swift`
4. Create `Storage/SegmentWriterImpl.swift`
5. Create `Storage/StorageManager.swift` conforming to `StorageProtocol`
6. Write tests for encoding and encryption

Start with the HEVC encoder since that's the core complexity, then add encryption on top.

## Permanent keyword redaction

`SegmentRedactionTarget.mode` is captured from stored node metadata, not current settings. Permanent targets overwrite the whole patch with opaque black and require no secret; scramble targets retain the existing keyed permutation. Invalid rectangles or patch extraction failures abort the atomic rewrite. Mixed plans require a secret if any target uses scrambling. Recovery keeps the existing write/swap/commit cleanup contract.

### Screenshot metadata checkpoints

- Frame count/dimensions are reconstructible from `frames.bin`; checkpoint them at most once per 30 seconds during append instead of rewriting `metadata.json` for each screenshot.
- Durable video frontier updates still persist immediately. Merge them into later session-copy checkpoints so the persisted frontier never regresses.
- Recovery reconciles even structurally valid stale metadata against the complete WAL record prefix, preserving its durable frontier. Missing metadata remains recoverable. Checkpoint state is cleared with all other session caches.

- Maintain an eight-entry LRU of WAL writer handles and extend offsets incrementally within an active session, but force validation scans for recovery. Close handles on session removal/reset and failed appends, including seek failures. Failed appends invalidate both offset caches; truncate a partial record only if the initial seek returned a valid offset.
- Local video readers use TemporaryVideoLink through a defer covering every return/error; cached AVAssetImageGenerator links remain alive until generator eviction.

### Encoder output inspection

Keep the pre-append existence check for recovery before writing the next frame. After append, `outputFileSizeIfPresent` performs one attributes lookup for both missing-file detection and fragment size/frontier tracking. Missing paths trigger immediate recreation; empty existing files are not missing. Other metadata I/O failures propagate without treating the file as deleted or recreating the writer. Fragment thresholds and durable-frontier accounting remain unchanged.


### JPEG frame extraction

`ImageExtractor` implementations and `StorageManager` encode CGImage frames directly with ImageIO at quality 0.8. Do not reintroduce an NSImage/TIFF/NSBitmapImageRep round trip. JPEG conversion telemetry uses the `storage.videoDecoding.jpegEncoding` tag and a one-frame-plus-output-headroom proxy; this is an estimate, not measured allocation or a memory limit. Existing frame reading and real video/redaction regressions exercise decoded JPEGs. The paired encoder comparison used the same native decoded frames as both inputs and verified identical JPEG bytes for the sampled recordings.

### Capture-time journal admission

`CaptureWALJournal` serially persists privacy-filtered screenshots and synchronizes each record before returning a receipt to capture. Receipt-bearing frames use the same incremental writer and WAL index during encoding; never append their pixels twice. Rotate capture journals at the per-segment frame limit or dimension changes. Keep a WAL whenever its journaled count exceeds the encoded prefix, including interrupted finalization. Normal shutdown drains the delivery stream before finalizing writers and closing database/storage services. `CaptureWALJournalTests` and `App/Tests/CaptureJournalPipelineTests.swift` cover pre-encoding recovery and real encoding/database delivery.
