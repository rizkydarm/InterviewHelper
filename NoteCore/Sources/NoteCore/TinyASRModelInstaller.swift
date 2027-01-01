import CTinyASRSystem
import Foundation

public struct TinyASRActivePointer: Sendable, Equatable, Codable {
    public let manifestVersion: String
    public let installedAtISO8601: String
    public let totalBytes: Int64

    public init(manifestVersion: String, installedAtISO8601: String, totalBytes: Int64) {
        self.manifestVersion = manifestVersion
        self.installedAtISO8601 = installedAtISO8601
        self.totalBytes = totalBytes
    }
}

public enum TinyASRInstallProgress: Sendable, Equatable {
    case checkingDiskSpace
    case downloading(assetID: String, receivedBytes: Int64, totalBytes: Int64)
    case verifying(assetID: String)
    case unpacking(assetID: String)
    case checkingLoadability
    case committing
    case completed(manifestVersion: String, totalBytes: Int64)

    public var fraction: Double? {
        switch self {
        case .checkingDiskSpace:
            return 0.0
        case .downloading(_, let received, let total):
            guard total > 0 else { return nil }
            return min(max(Double(received) / Double(total), 0.0), 1.0)
        case .verifying, .unpacking, .checkingLoadability, .committing:
            return 1.0
        case .completed:
            return 1.0
        }
    }
}

public enum TinyASRModelInstallerError: Error, Sendable, Equatable {
    case alreadyInProgress
    case modelInUse
    case invalidManifest(TinyASRManifestError)
    case insufficientDiskSpace(requiredBytes: Int64, availableBytes: Int64)
    case downloadFailed(String)
    case cancelled
    case sizeMismatch(expected: Int64, actual: Int64)
    case hashMismatch(expected: String, actual: String)
    case pathSafety(TinyASRPathSafetyError)
    case invalidGzip(String)
    case missingExpectedFile(String)
    case loadabilityCheckFailed(String)
    case ioError(String)

    public var userFacingMessage: String {
        switch self {
        case .alreadyInProgress:
            return "Another model operation is already in progress. Wait for it to finish and try again."
        case .modelInUse:
            return "Stop Interview Mode before updating or removing the tinyASR model."
        case .invalidManifest:
            return "The bundled tinyASR model manifest is invalid. Reinstall the app or check for an update."
        case .insufficientDiskSpace(let requiredBytes, let availableBytes):
            return "Not enough disk space for the tinyASR model (required: \(requiredBytes) bytes, available: \(availableBytes) bytes). Free up space and retry."
        case .downloadFailed:
            return "Model download failed. Check your connection and retry."
        case .cancelled:
            return "Model download was cancelled. Any previously installed version was preserved."
        case .sizeMismatch:
            return "Downloaded model size did not match the manifest. Retry the download."
        case .hashMismatch:
            return "Downloaded model integrity check failed. Retry the download."
        case .pathSafety:
            return "Model package failed safety verification and was rejected. Retry or check for an app update."
        case .invalidGzip:
            return "The compressed model package is invalid or incomplete. Retry or check for an app update."
        case .missingExpectedFile(let path):
            return "Required model file is missing (\(path)). Download or repair the model in Settings."
        case .loadabilityCheckFailed:
            return "Downloaded model failed validation. Any previously installed version was preserved; retry the download."
        case .ioError:
            return "Could not access local model storage. Check disk permissions and retry."
        }
    }
}

public protocol TinyASRAssetDownloader: Sendable {
    func download(
        url: URL,
        to destination: URL,
        expectedBytes: Int64,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws
}

public protocol TinyASRDiskSpaceProvider: Sendable {
    func availableBytes(at directory: URL) throws -> Int64
}

public protocol TinyASRAssetUnpacker: Sendable {
    func unpack(
        archiveURL: URL,
        into destination: URL,
        asset: TinyASRModelAsset
    ) throws
}

public protocol TinyASRLoadabilityChecker: Sendable {
    func verifyLoadable(
        versionDirectory: URL,
        manifest: TinyASRModelManifest
    ) throws
}

/// Default disk space query using Foundation volume attributes.
public struct SystemTinyASRDiskSpaceProvider: TinyASRDiskSpaceProvider {
    public init() {}

    public func availableBytes(at directory: URL) throws -> Int64 {
        #if os(macOS)
        let values = try directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values.volumeAvailableCapacityForImportantUsage {
            return important
        }
        if let standard = values.volumeAvailableCapacity {
            return Int64(standard)
        }
        #endif
        let attrs = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        if let free = attrs[.systemFreeSize] as? NSNumber {
            return free.int64Value
        }
        return Int64.max
    }
}

/// Unpacker for single direct-file assets (copies verified download to the single expected relative path).
/// Archive formats (.tar/.zip) should supply a verified streaming unpacker that validates entries through `TinyASRPathSafety`.
public struct DirectFileTinyASRAssetUnpacker: TinyASRAssetUnpacker {
    public init() {}

    public func unpack(
        archiveURL: URL,
        into destination: URL,
        asset: TinyASRModelAsset
    ) throws {
        guard asset.expectedFiles.count == 1, let expected = asset.expectedFiles.first else {
            throw TinyASRModelInstallerError.ioError("DirectFileTinyASRAssetUnpacker supports single-file assets only.")
        }
        let targetURL = try TinyASRPathSafety.resolveChildURL(relativePath: expected.relativePath, within: destination)
        let fm = FileManager.default
        try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: targetURL.path) {
            try fm.removeItem(at: targetURL)
        }
        try fm.copyItem(at: archiveURL, to: targetURL)
    }
}

/// Default loadability checker validating every expected file is present and non-symlinked.
public struct FileExistenceTinyASRLoadabilityChecker: TinyASRLoadabilityChecker {
    public init() {}

    public func verifyLoadable(
        versionDirectory: URL,
        manifest: TinyASRModelManifest
    ) throws {
        try TinyASRPathSafety.verifyNoSymlinksInDirectory(root: versionDirectory)
        let fm = FileManager.default
        for expected in manifest.allExpectedFiles {
            let fileURL = try TinyASRPathSafety.resolveChildURL(relativePath: expected.relativePath, within: versionDirectory)
            guard fm.fileExists(atPath: fileURL.path) else {
                throw TinyASRModelInstallerError.missingExpectedFile(expected.relativePath)
            }
        }
    }
}

/// Manages verified download, staging, atomic publish, rollback preservation,
/// staging recovery, and removal of tinyASR model packs under Application Support.
public actor TinyASRModelInstaller {
    public static let stagingDirectoryName = "staging"
    private static let stagingOwnerMarker = ".interview-note-helper-tinyasr"
    private static let stagingPrefix = "tinyasr-install-"
    public static let versionsDirectoryName = "versions"
    public static let activePointerFileName = "active.json"
    private static let safetyMarginBytes: Int64 = 16 * 1024 * 1024

    public let rootURL: URL

    private let downloader: any TinyASRAssetDownloader
    private let diskSpace: any TinyASRDiskSpaceProvider
    private let unpacker: any TinyASRAssetUnpacker
    private let loadability: any TinyASRLoadabilityChecker
    private let fileManager: FileManager

    private var isOperationInProgress = false
    private var isModelInUse = false

    public init(
        rootURL: URL,
        downloader: any TinyASRAssetDownloader,
        diskSpace: any TinyASRDiskSpaceProvider = SystemTinyASRDiskSpaceProvider(),
        unpacker: any TinyASRAssetUnpacker = DefaultTinyASRAssetUnpacker(),
        loadability: any TinyASRLoadabilityChecker = FileExistenceTinyASRLoadabilityChecker()
    ) {
        self.rootURL = rootURL.standardizedFileURL
        self.downloader = downloader
        self.diskSpace = diskSpace
        self.unpacker = unpacker
        self.loadability = loadability
        self.fileManager = .default
    }

    public var stagingRootURL: URL {
        rootURL.appendingPathComponent(Self.stagingDirectoryName, isDirectory: true)
    }

    public var versionsRootURL: URL {
        rootURL.appendingPathComponent(Self.versionsDirectoryName, isDirectory: true)
    }

    public var activePointerURL: URL {
        rootURL.appendingPathComponent(Self.activePointerFileName, isDirectory: false)
    }

    /// Marks whether a live session is currently using the active model.
    /// Changes affecting the active model are deferred/rejected while in use.
    public func setModelInUse(_ inUse: Bool) {
        isModelInUse = inUse
    }

    /// Removes abandoned staging directories left behind by crashes or interrupted updates.
    public func recoverAbandonedStaging() throws {
        guard !isOperationInProgress else {
            return
        }
        guard try existingStorageDirectory(rootURL),
              try existingStorageDirectory(stagingRootURL)
        else { return }
        let entries = try fileManager.contentsOfDirectory(
            at: stagingRootURL,
            includingPropertiesForKeys: nil
        )
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix(Self.stagingPrefix),
                  UUID(uuidString: String(name.dropFirst(Self.stagingPrefix.count))) != nil,
                  (try? existingStorageDirectory(entry)) == true
            else { continue }
            let marker = entry.appendingPathComponent(Self.stagingOwnerMarker)
            let attributes = try? fileManager.attributesOfItem(atPath: marker.path)
            guard attributes?[.type] as? FileAttributeType == .typeRegular,
                  attributes?[.size] as? NSNumber == 0
            else { continue }
            try fileManager.removeItem(at: entry)
        }
    }

    private func existingStorageDirectory(_ url: URL) throws -> Bool {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fileManager.attributesOfItem(atPath: url.path)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
        guard attributes[.type] as? FileAttributeType == .typeDirectory else {
            throw TinyASRModelInstallerError.ioError("Unsafe model storage directory: \(url.path)")
        }
        return true
    }

    public var isManagingModel: Bool { isOperationInProgress }

    /// Returns the currently active pointer if valid and its version directory still exists.
    public func activePointer() -> TinyASRActivePointer? {
        guard let data = try? Data(contentsOf: activePointerURL),
              let pointer = try? JSONDecoder().decode(TinyASRActivePointer.self, from: data) else {
            return nil
        }
        guard (try? TinyASRPathSafety.validateIdentifier(pointer.manifestVersion)) != nil else {
            return nil
        }
        let versionDir = versionsRootURL.appendingPathComponent(pointer.manifestVersion, isDirectory: true)
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: versionDir.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return pointer
    }

    /// Returns the directory URL for the currently active model version, if ready.
    public func activeVersionDirectory() -> URL? {
        guard let pointer = activePointer() else {
            return nil
        }
        return versionsRootURL.appendingPathComponent(pointer.manifestVersion, isDirectory: true)
    }

    /// Validates that the active version matches `manifest` (expected files, no symlinks, sizes & SHA-256).
    public func validateActiveVersion(
        against manifest: TinyASRModelManifest,
        checkLoadability: Bool = true
    ) throws -> URL {
        try validateManifestOrThrow(manifest)
        guard let pointer = activePointer(),
              pointer.manifestVersion == manifest.manifestVersion else {
            throw TinyASRModelInstallerError.missingExpectedFile(manifest.manifestVersion)
        }
        let versionDir = versionsRootURL.appendingPathComponent(pointer.manifestVersion, isDirectory: true)
        do {
            try TinyASRPathSafety.verifyNoSymlinksInDirectory(root: versionDir, fileManager: fileManager)
            try verifyExtractedFiles(manifest: manifest, in: versionDir)
            if checkLoadability {
                try loadability.verifyLoadable(versionDirectory: versionDir, manifest: manifest)
            }
        } catch let error as TinyASRModelInstallerError {
            throw error
        } catch let error as TinyASRPathSafetyError {
            throw TinyASRModelInstallerError.pathSafety(error)
        } catch {
            throw TinyASRModelInstallerError.loadabilityCheckFailed(String(describing: error))
        }
        return versionDir
    }

    /// Maps the current on-disk installation state to the shared `TranscriptionProviderReadiness` contract.
    public func readiness(for manifest: TinyASRModelManifest) -> TranscriptionProviderReadiness {
        guard let pointer = activePointer(),
              pointer.manifestVersion == manifest.manifestVersion else {
            return .assetsMissing
        }
        do {
            _ = try validateActiveVersion(against: manifest)
            return .ready
        } catch let error as TinyASRModelInstallerError {
            if case .missingExpectedFile = error {
                return .assetsMissing
            }
            return .assetsInvalid(reason: error.userFacingMessage)
        } catch {
            return .assetsInvalid(reason: String(describing: error))
        }
    }

    /// Installs a validated manifest into `versions/<manifestVersion>` and atomically updates `active.json`.
    /// Preserves the previous ready version on cancellation, corruption, disk exhaustion, or load failure.
    public func install(
        manifest: TinyASRModelManifest,
        onProgress: @escaping @Sendable (TinyASRInstallProgress) -> Void = { _ in }
    ) async throws -> TinyASRActivePointer {
        guard !isOperationInProgress else {
            throw TinyASRModelInstallerError.alreadyInProgress
        }
        guard !isModelInUse else {
            throw TinyASRModelInstallerError.modelInUse
        }

        isOperationInProgress = true
        defer { isOperationInProgress = false }

        try validateManifestOrThrow(manifest)
        try ensureBaseDirectories()

        onProgress(.checkingDiskSpace)
        let requiredBytes = requiredDiskBytes(for: manifest)
        let availableBytes: Int64
        do {
            availableBytes = try diskSpace.availableBytes(at: rootURL)
        } catch {
            throw TinyASRModelInstallerError.ioError(String(describing: error))
        }
        guard availableBytes >= requiredBytes else {
            throw TinyASRModelInstallerError.insufficientDiskSpace(
                requiredBytes: requiredBytes,
                availableBytes: availableBytes
            )
        }

        let stagingID = Self.stagingPrefix + UUID().uuidString
        let stagingDir = stagingRootURL.appendingPathComponent(stagingID, isDirectory: true)
        let downloadsDir = stagingDir.appendingPathComponent("downloads", isDirectory: true)
        let unpackedDir = stagingDir.appendingPathComponent("unpacked", isDirectory: true)

        do {
            try fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: false)
        } catch {
            throw TinyASRModelInstallerError.ioError(String(describing: error))
        }
        defer {
            try? fileManager.removeItem(at: stagingDir)
        }
        do {
            try Data().write(to: stagingDir.appendingPathComponent(Self.stagingOwnerMarker), options: .withoutOverwriting)
            try fileManager.createDirectory(at: downloadsDir, withIntermediateDirectories: false)
            try fileManager.createDirectory(at: unpackedDir, withIntermediateDirectories: true)
        } catch {
            throw TinyASRModelInstallerError.ioError(String(describing: error))
        }

        // Verify each download before unpacking it into staging.
        for asset in manifest.assets {
            if Task.isCancelled {
                throw TinyASRModelInstallerError.cancelled
            }
            let downloadURL = downloadsDir.appendingPathComponent("\(asset.id).download", isDirectory: false)
            do {
                try await downloader.download(
                    url: asset.url,
                    to: downloadURL,
                    expectedBytes: asset.downloadBytes
                ) { received, total in
                    onProgress(.downloading(assetID: asset.id, receivedBytes: received, totalBytes: total))
                }
            } catch is CancellationError {
                throw TinyASRModelInstallerError.cancelled
            } catch let error as TinyASRModelInstallerError {
                throw error
            } catch {
                if Task.isCancelled {
                    throw TinyASRModelInstallerError.cancelled
                }
                throw TinyASRModelInstallerError.downloadFailed(String(describing: error))
            }

            if Task.isCancelled {
                throw TinyASRModelInstallerError.cancelled
            }

            onProgress(.verifying(assetID: asset.id))
            try verifyFile(at: downloadURL, expectedBytes: asset.downloadBytes, expectedSHA256: asset.sha256)

            onProgress(.unpacking(assetID: asset.id))
            do {
                try unpacker.unpack(archiveURL: downloadURL, into: unpackedDir, asset: asset)
            } catch let error as TinyASRPathSafetyError {
                throw TinyASRModelInstallerError.pathSafety(error)
            } catch let error as TinyASRModelInstallerError {
                throw error
            } catch {
                throw TinyASRModelInstallerError.ioError(String(describing: error))
            }

            if Task.isCancelled {
                throw TinyASRModelInstallerError.cancelled
            }
        }

        // Reject any symlinks, special files, unexpected files, or expansion overflow.
        do {
            try TinyASRPathSafety.verifyNoSymlinksInDirectory(root: unpackedDir, fileManager: fileManager)
            try verifyNoUnexpectedFiles(manifest: manifest, in: unpackedDir)
            try verifyExtractedFiles(manifest: manifest, in: unpackedDir)
        } catch let error as TinyASRPathSafetyError {
            throw TinyASRModelInstallerError.pathSafety(error)
        } catch let error as TinyASRModelInstallerError {
            throw error
        } catch {
            throw TinyASRModelInstallerError.ioError(String(describing: error))
        }

        onProgress(.checkingLoadability)
        do {
            try loadability.verifyLoadable(versionDirectory: unpackedDir, manifest: manifest)
        } catch let error as TinyASRModelInstallerError {
            throw error
        } catch {
            throw TinyASRModelInstallerError.loadabilityCheckFailed(String(describing: error))
        }

        if Task.isCancelled {
            throw TinyASRModelInstallerError.cancelled
        }

        onProgress(.committing)
        let targetVersionDir = versionsRootURL.appendingPathComponent(manifest.manifestVersion, isDirectory: true)
        let hadExistingSameVersion = fileManager.fileExists(atPath: targetVersionDir.path)

        var published = false
        do {
            if hadExistingSameVersion {
                try swapVersionDirectories(unpackedDir, targetVersionDir)
            } else {
                try fileManager.moveItem(at: unpackedDir, to: targetVersionDir)
            }
            published = true

            let totalInstalledBytes = manifest.allExpectedFiles.reduce(Int64(0)) { $0 + $1.exactBytes }
            let pointer = TinyASRActivePointer(
                manifestVersion: manifest.manifestVersion,
                installedAtISO8601: Self.iso8601Now(),
                totalBytes: totalInstalledBytes
            )
            try writeActivePointerAtomically(pointer)

            onProgress(.completed(manifestVersion: pointer.manifestVersion, totalBytes: pointer.totalBytes))
            return pointer
        } catch {
            if published {
                if hadExistingSameVersion {
                    try? swapVersionDirectories(unpackedDir, targetVersionDir)
                } else {
                    try? fileManager.removeItem(at: targetVersionDir)
                }
            }
            throw TinyASRModelInstallerError.ioError(String(describing: error))
        }
    }

    /// Removes the active model version and pointer. Refuses while a session is using it.
    public func deleteActiveModel() throws {
        guard !isOperationInProgress else {
            throw TinyASRModelInstallerError.alreadyInProgress
        }
        guard !isModelInUse else {
            throw TinyASRModelInstallerError.modelInUse
        }

        isOperationInProgress = true
        defer { isOperationInProgress = false }

        let currentPointer = activePointer()
        if fileManager.fileExists(atPath: activePointerURL.path) {
            do {
                try fileManager.removeItem(at: activePointerURL)
            } catch {
                throw TinyASRModelInstallerError.ioError(String(describing: error))
            }
        }
        if let currentPointer {
            let versionDir = versionsRootURL.appendingPathComponent(currentPointer.manifestVersion, isDirectory: true)
            if fileManager.fileExists(atPath: versionDir.path) {
                try? fileManager.removeItem(at: versionDir)
            }
        }
    }

    // MARK: - Private helpers

    private func validateManifestOrThrow(_ manifest: TinyASRModelManifest) throws {
        do {
            try manifest.validate()
        } catch let error as TinyASRManifestError {
            throw TinyASRModelInstallerError.invalidManifest(error)
        }
    }

    private func ensureBaseDirectories() throws {
        do {
            for directory in [rootURL, stagingRootURL, versionsRootURL] {
                if try !existingStorageDirectory(directory) {
                    try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                }
            }
        } catch {
            throw TinyASRModelInstallerError.ioError(String(describing: error))
        }
    }

    private func requiredDiskBytes(for manifest: TinyASRModelManifest) -> Int64 {
        let base = manifest.totalDownloadBytes + manifest.totalMaxExtractedBytes
        let (total, overflow) = base.addingReportingOverflow(Self.safetyMarginBytes)
        return overflow ? Int64.max : total
    }

    private func verifyFile(at url: URL, expectedBytes: Int64, expectedSHA256: String) throws {
        do {
            try TinyASRPathSafety.rejectSymlinkOrSpecialFile(at: url, fileManager: fileManager)
        } catch let error as TinyASRPathSafetyError {
            throw TinyASRModelInstallerError.pathSafety(error)
        } catch {
            throw TinyASRModelInstallerError.ioError(String(describing: error))
        }

        let attrs: [FileAttributeKey: Any]
        do {
            attrs = try fileManager.attributesOfItem(atPath: url.path)
        } catch {
            throw TinyASRModelInstallerError.ioError(String(describing: error))
        }
        let actualBytes = (attrs[.size] as? NSNumber)?.int64Value ?? -1
        guard actualBytes == expectedBytes else {
            throw TinyASRModelInstallerError.sizeMismatch(expected: expectedBytes, actual: actualBytes)
        }

        let actualHash: String
        do {
            actualHash = try TinyASRSHA256.hex(ofFileAt: url)
        } catch {
            throw TinyASRModelInstallerError.ioError(String(describing: error))
        }
        guard actualHash == expectedSHA256 else {
            throw TinyASRModelInstallerError.hashMismatch(expected: expectedSHA256, actual: actualHash)
        }
    }

    private func verifyNoUnexpectedFiles(manifest: TinyASRModelManifest, in directory: URL) throws {
        let allowedPaths = Set(manifest.allExpectedFiles.map(\.relativePath))
        let maxBytes = manifest.totalMaxExtractedBytes
        let rootPath = directory.standardizedFileURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey],
            options: []
        ) else {
            return
        }

        var runningTotal: Int64 = 0
        for case let itemURL as URL in enumerator {
            let itemPath = itemURL.standardizedFileURL.path
            guard itemPath.hasPrefix(rootPrefix) else {
                throw TinyASRPathSafetyError.escapesRoot(itemPath)
            }
            let relative = String(itemPath.dropFirst(rootPrefix.count))
            let values = try itemURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey])
            if values.isDirectory == true {
                continue
            }
            guard values.isRegularFile == true else {
                throw TinyASRPathSafetyError.specialFileRejected(relative)
            }
            let size = Int64(values.fileSize ?? 0)
            runningTotal = try TinyASRPathSafety.validateExtractionEntry(
                relativePath: relative,
                entryType: .regularFile,
                declaredBytes: size,
                runningTotalBytes: runningTotal,
                maxBytes: maxBytes,
                allowedPaths: allowedPaths
            )
        }
    }

    private func verifyExtractedFiles(manifest: TinyASRModelManifest, in directory: URL) throws {
        for expected in manifest.allExpectedFiles {
            let fileURL = try TinyASRPathSafety.resolveChildURL(relativePath: expected.relativePath, within: directory)
            guard fileManager.fileExists(atPath: fileURL.path) else {
                throw TinyASRModelInstallerError.missingExpectedFile(expected.relativePath)
            }
            try verifyFile(at: fileURL, expectedBytes: expected.exactBytes, expectedSHA256: expected.sha256)
        }
    }

    private func swapVersionDirectories(_ staged: URL, _ published: URL) throws {
        let result = tinyasr_swap_directories(staged.path, published.path)
        guard result == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(result))
        }
    }

    private func writeActivePointerAtomically(_ pointer: TinyASRActivePointer) throws {
        let data = try JSONEncoder().encode(pointer)
        try data.write(to: activePointerURL, options: [.atomic])
    }

    private static func iso8601Now() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}
