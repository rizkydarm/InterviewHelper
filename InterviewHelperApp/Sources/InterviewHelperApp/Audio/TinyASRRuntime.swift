import Darwin
import Foundation
import NoteCore
#if canImport(CTinyASR)
import CTinyASR
#endif

// MARK: - Asset Availability Contract (shared with model installer)

struct TinyASRAssetPaths: Sendable, Equatable {
    let asrModelURL: URL
    let vadModelURL: URL
}

enum TinyASRAssetAvailability: Sendable, Equatable {
    case ready(TinyASRAssetPaths)
    case missing
    case invalid(reason: String)
    case downloading(fraction: Double?)
}

protocol TinyASRAssetLocator: Sendable {
    func availability(for localeIdentifier: String) async -> TinyASRAssetAvailability
    func installAssets(
        for localeIdentifier: String,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws
}

/// Default read-only filesystem locator for verified `.tzf` + `silero_vad.onnx` files.
/// Explicit model download/verification is owned by the dedicated model installer.
struct FileSystemTinyASRAssetLocator: TinyASRAssetLocator {
    private let resolvePaths: @Sendable (String) -> TinyASRAssetPaths?

    private let missingReason: String?

    init(paths: TinyASRAssetPaths? = nil, missingReason: String? = nil) {
        self.resolvePaths = { _ in paths }
        self.missingReason = missingReason
    }

    init(resolvePaths: @escaping @Sendable (String) -> TinyASRAssetPaths?) {
        self.resolvePaths = resolvePaths
        self.missingReason = nil
    }

    func availability(for localeIdentifier: String) async -> TinyASRAssetAvailability {
        guard TinyASRLocaleNormalizer.japaneseLanguageCode(for: localeIdentifier) != nil else {
            return .missing
        }
        guard let paths = resolvePaths(localeIdentifier) else {
            return missingReason.map { .invalid(reason: $0) } ?? .missing
        }
        let fm = FileManager.default
        let asrPath = paths.asrModelURL.path
        let vadPath = paths.vadModelURL.path

        guard fm.fileExists(atPath: asrPath), fm.fileExists(atPath: vadPath) else {
            return .missing
        }

        guard let asrAttrs = try? fm.attributesOfItem(atPath: asrPath),
              let vadAttrs = try? fm.attributesOfItem(atPath: vadPath),
              let asrSize = asrAttrs[.size] as? NSNumber,
              let vadSize = vadAttrs[.size] as? NSNumber,
              asrSize.int64Value > 0,
              vadSize.int64Value > 0
        else {
            return .invalid(reason: "tinyASR model or VAD file is empty or unreadable.")
        }

        return .ready(paths)
    }

    func installAssets(
        for localeIdentifier: String,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws {
        throw STTProviderError.assetsMissing
    }
}

// MARK: - Native Worker Configuration & FFI Abstraction

struct TinyASRNativeConfiguration: Sendable, Equatable {
    /// Worker threads passed to `tinyasr_set_threads`. Conservative default preserves headroom for Zoom on M1 8 GB.
    let threadCount: UInt32
    /// Beam width for full-context second-pass passes (`0` = library default 4, `1` = greedy).
    let beamWidth: UInt32
    /// Enables upstream low-CPU mode when `true`.
    let lowCPU: Bool
    /// Bounded pending PCM chunks before signaling queue overflow.
    let maxQueuedChunks: Int

    init(
        threadCount: UInt32 = 2,
        beamWidth: UInt32 = 0,
        lowCPU: Bool = false,
        maxQueuedChunks: Int = 64
    ) {
        self.threadCount = max(1, threadCount)
        self.beamWidth = beamWidth
        self.lowCPU = lowCPU
        self.maxQueuedChunks = max(1, maxQueuedChunks)
    }
}

/// Queue-confined native tinyASR session handle. Not `Sendable`: must only be accessed on the worker queue.
protocol TinyASRNativeSession: AnyObject {
    var languageCode: String? { get }
    /// Feeds 16 kHz mono float32 PCM samples and copies the returned C JSON into owned `Data` before returning.
    func push(samples: [Float]) throws -> Data
    /// Flushes remaining events and copies the returned C JSON into owned `Data` before returning.
    func finish() throws -> Data
    /// Idempotently frees the underlying native session handle.
    func destroy()
}

/// Queue-confined native tinyASR models handle. Not `Sendable`: must only be accessed on the worker queue.
/// All sessions created from a models handle MUST be destroyed before `destroy()` is called.
protocol TinyASRNativeModels: AnyObject {
    var supportedLanguages: [String] { get }
    var chunkDurationMilliseconds: UInt32 { get }
    func createSession(
        languageCode: String,
        beamWidth: UInt32,
        lowCPU: Bool
    ) throws -> any TinyASRNativeSession
    /// Idempotently frees the underlying native models handle.
    func destroy()
}

/// Factory boundary around the pinned `CTinyASR` static C ABI (`include/tinyasr.h`, API v10).
protocol TinyASRNativeLibrary: Sendable {
    var isLinked: Bool { get }
    func apiVersion() -> UInt32
    func loadModels(
        asrPath: String,
        vadPath: String,
        threadCount: UInt32
    ) throws -> any TinyASRNativeModels
}

// MARK: - Live CTinyASR C ABI Implementation

#if canImport(CTinyASR)
private func tinyASRMonotonicClockSeconds() -> Double {
    Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000.0
}

private final class CTinyASRSessionHandle: TinyASRNativeSession {
    private var pointer: OpaquePointer?

    init(pointer: OpaquePointer) {
        self.pointer = pointer
    }

    deinit {
        destroy()
    }

    var languageCode: String? {
        guard let pointer, let raw = tinyasr_session_lang(pointer) else {
            return nil
        }
        return String(cString: raw)
    }

    func push(samples: [Float]) throws -> Data {
        guard let pointer else {
            throw STTProviderError.runtimeFailure(reason: "tinyASR session handle is already freed.")
        }
        let rawJSON: UnsafePointer<CChar>? = samples.withUnsafeBufferPointer { buffer in
            tinyasr_session_push(pointer, buffer.baseAddress, buffer.count)
        }
        guard let rawJSON else {
            throw STTProviderError.runtimeFailure(reason: "tinyasr_session_push returned NULL.")
        }
        // Immediately copy C-owned UTF-8 JSON into owned Swift Data before any subsequent C call.
        let byteCount = strlen(rawJSON)
        return Data(bytes: rawJSON, count: byteCount)
    }

    func finish() throws -> Data {
        guard let pointer else {
            throw STTProviderError.runtimeFailure(reason: "tinyASR session handle is already freed.")
        }
        guard let rawJSON = tinyasr_session_finish(pointer) else {
            throw STTProviderError.runtimeFailure(reason: "tinyasr_session_finish returned NULL.")
        }
        // Immediately copy C-owned UTF-8 JSON into owned Swift Data before freeing the session.
        let byteCount = strlen(rawJSON)
        return Data(bytes: rawJSON, count: byteCount)
    }

    func destroy() {
        guard let pointer else {
            return
        }
        self.pointer = nil
        tinyasr_session_free(pointer)
    }
}

private final class CTinyASRModelsHandle: TinyASRNativeModels {
    private var pointer: OpaquePointer?
    let supportedLanguages: [String]
    let chunkDurationMilliseconds: UInt32

    init(pointer: OpaquePointer) {
        self.pointer = pointer
        self.chunkDurationMilliseconds = tinyasr_chunk_ms(pointer)

        let count = tinyasr_lang_count(pointer)
        var languages: [String] = []
        languages.reserveCapacity(Int(count))
        for index in 0..<count {
            if let raw = tinyasr_lang(pointer, index) {
                languages.append(String(cString: raw))
            }
        }
        self.supportedLanguages = languages
    }

    deinit {
        destroy()
    }

    func createSession(
        languageCode: String,
        beamWidth: UInt32,
        lowCPU: Bool
    ) throws -> any TinyASRNativeSession {
        guard let pointer else {
            throw STTProviderError.initializationFailed(reason: "tinyASR models handle is already freed.")
        }
        var errBuffer = [CChar](repeating: 0, count: 512)
        let sessionPointer: OpaquePointer? = languageCode.withCString { cLang in
            errBuffer.withUnsafeMutableBufferPointer { errPtr in
                tinyasr_session_new(
                    pointer,
                    cLang,
                    tinyASRMonotonicClockSeconds,
                    beamWidth,
                    lowCPU ? 1 : 0,
                    errPtr.baseAddress,
                    errPtr.count
                )
            }
        }
        guard let sessionPointer else {
            let reason = Self.extractErrorMessage(from: errBuffer, fallback: "tinyasr_session_new failed.")
            throw STTProviderError.initializationFailed(reason: reason)
        }
        return CTinyASRSessionHandle(pointer: sessionPointer)
    }

    func destroy() {
        guard let pointer else {
            return
        }
        self.pointer = nil
        tinyasr_free(pointer)
    }

    fileprivate static func extractErrorMessage(from buffer: [CChar], fallback: String) -> String {
        let trimmed = buffer.withUnsafeBufferPointer { ptr -> String in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed.isEmpty ? fallback : trimmed
    }
}

struct CTinyASRNativeLibrary: TinyASRNativeLibrary {
    static let isLinkedInBuild = true

    var isLinked: Bool { true }

    func apiVersion() -> UInt32 {
        tinyasr_version()
    }

    func loadModels(
        asrPath: String,
        vadPath: String,
        threadCount: UInt32
    ) throws -> any TinyASRNativeModels {
        let actualVersion = tinyasr_version()
        guard actualVersion == TinyASRContractVersion.expectedAPIVersion else {
            throw STTProviderError.initializationFailed(
                reason: "tinyASR ABI version mismatch: expected \(TinyASRContractVersion.expectedAPIVersion), got \(actualVersion)."
            )
        }

        var errBuffer = [CChar](repeating: 0, count: 512)
        let modelsPointer: OpaquePointer? = asrPath.withCString { cASR in
            vadPath.withCString { cVAD in
                errBuffer.withUnsafeMutableBufferPointer { errPtr in
                    tinyasr_load_file(cASR, cVAD, errPtr.baseAddress, errPtr.count)
                }
            }
        }
        guard let modelsPointer else {
            let reason = CTinyASRModelsHandle.extractErrorMessage(
                from: errBuffer,
                fallback: "tinyasr_load_file failed."
            )
            throw STTProviderError.assetsInvalid(reason: reason)
        }

        tinyasr_set_threads(modelsPointer, max(1, threadCount))
        return CTinyASRModelsHandle(pointer: modelsPointer)
    }
}
#else
struct CTinyASRNativeLibrary: TinyASRNativeLibrary {
    static let isLinkedInBuild = false

    var isLinked: Bool { false }

    func apiVersion() -> UInt32 { 0 }

    func loadModels(
        asrPath: String,
        vadPath: String,
        threadCount: UInt32
    ) throws -> any TinyASRNativeModels {
        throw STTProviderError.initializationFailed(
            reason: "CTinyASR native XCFramework is not linked in this build."
        )
    }
}
#endif
