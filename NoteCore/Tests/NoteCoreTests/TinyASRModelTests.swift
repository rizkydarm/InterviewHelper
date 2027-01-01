import Foundation
import XCTest
@testable import NoteCore

final class TinyASRModelTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tinyasr-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeValidManifest(
        manifestVersion: String = "v1",
        modelData: Data = Data("model-payload".utf8),
        vadData: Data = Data("vad-payload".utf8),
        modelRelativePath: String = "models/ja.tzf",
        vadRelativePath: String = "vad/silero.bin",
        maxExtractedPadding: Int64 = 1024
    ) -> TinyASRModelManifest {
        let modelHash = TinyASRSHA256.hex(of: modelData)
        let vadHash = TinyASRSHA256.hex(of: vadData)
        let modelAsset = TinyASRModelAsset(
            id: "ja-model",
            role: .modelPack,
            providerCompatibilityRevision: "compat-1",
            upstreamRevision: "rev-abc123",
            locale: "ja-JP",
            url: URL(string: "https://example.com/models/ja-\(manifestVersion).tzf")!,
            downloadBytes: Int64(modelData.count),
            sha256: modelHash,
            maxExtractedBytes: Int64(modelData.count) + maxExtractedPadding,
            expectedFiles: [
                TinyASRExpectedFile(
                    relativePath: modelRelativePath,
                    exactBytes: Int64(modelData.count),
                    sha256: modelHash
                )
            ]
        )
        let vadAsset = TinyASRModelAsset(
            id: "vad-asset",
            role: .vad,
            providerCompatibilityRevision: "compat-1",
            upstreamRevision: "rev-abc123",
            locale: "ja-JP",
            url: URL(string: "https://example.com/vad/silero-\(manifestVersion).bin")!,
            downloadBytes: Int64(vadData.count),
            sha256: vadHash,
            maxExtractedBytes: Int64(vadData.count) + maxExtractedPadding,
            expectedFiles: [
                TinyASRExpectedFile(
                    relativePath: vadRelativePath,
                    exactBytes: Int64(vadData.count),
                    sha256: vadHash
                )
            ]
        )
        return TinyASRModelManifest(
            schemaVersion: TinyASRModelManifest.currentSchemaVersion,
            manifestVersion: manifestVersion,
            assets: [modelAsset, vadAsset]
        )
    }

    // MARK: - SHA-256 Tests

    func testSHA256MatchesStandardVectors() throws {
        XCTAssertEqual(
            TinyASRSHA256.hex(of: Data()),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
        XCTAssertEqual(
            TinyASRSHA256.hex(of: Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
        let longText = "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"
        XCTAssertEqual(
            TinyASRSHA256.hex(of: Data(longText.utf8)),
            "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
        )

        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("sample.bin")
        let payload = Data(repeating: 0x42, count: 150_000)
        try payload.write(to: fileURL)
        XCTAssertEqual(
            try TinyASRSHA256.hex(ofFileAt: fileURL),
            TinyASRSHA256.hex(of: payload)
        )
    }

    // MARK: - Manifest Validation Tests

    func testValidManifestRoundTripsJSON() throws {
        let manifest = makeValidManifest()
        let encoded = try JSONEncoder().encode(manifest)
        let decoded = try TinyASRModelManifest.decodeValidated(from: encoded)
        XCTAssertEqual(decoded, manifest)
        XCTAssertEqual(decoded.totalDownloadBytes, Int64("model-payload".utf8.count + "vad-payload".utf8.count))
    }

    func testManifestRejectsUnsupportedSchemaAndEmptyAssets() {
        let badSchema = TinyASRModelManifest(schemaVersion: 99, manifestVersion: "v1", assets: [])
        XCTAssertThrowsError(try badSchema.validate()) { error in
            XCTAssertEqual(error as? TinyASRManifestError, .unsupportedSchemaVersion(99))
        }

        let emptyAssets = TinyASRModelManifest(schemaVersion: 1, manifestVersion: "v1", assets: [])
        XCTAssertThrowsError(try emptyAssets.validate()) { error in
            XCTAssertEqual(error as? TinyASRManifestError, .emptyManifest)
        }
    }

    func testManifestRejectsInsecureURLAndInvalidHash() {
        let validHash = String(repeating: "a", count: 64)
        let httpAsset = TinyASRModelAsset(
            id: "ja",
            role: .modelPack,
            providerCompatibilityRevision: "c1",
            upstreamRevision: "u1",
            locale: "ja-JP",
            url: URL(string: "http://example.com/model.tzf")!,
            downloadBytes: 10,
            sha256: validHash,
            maxExtractedBytes: 10,
            expectedFiles: [TinyASRExpectedFile(relativePath: "ja.tzf", exactBytes: 10, sha256: validHash)]
        )
        XCTAssertThrowsError(try TinyASRModelManifest(manifestVersion: "v1", assets: [httpAsset]).validate()) { error in
            XCTAssertEqual(error as? TinyASRManifestError, .insecureURL(assetID: "ja", url: "http://example.com/model.tzf"))
        }

        let uppercaseHash = String(repeating: "A", count: 64)
        let badHashAsset = TinyASRModelAsset(
            id: "ja",
            role: .modelPack,
            providerCompatibilityRevision: "c1",
            upstreamRevision: "u1",
            locale: "ja-JP",
            url: URL(string: "https://example.com/model.tzf")!,
            downloadBytes: 10,
            sha256: uppercaseHash,
            maxExtractedBytes: 10,
            expectedFiles: [TinyASRExpectedFile(relativePath: "ja.tzf", exactBytes: 10, sha256: validHash)]
        )
        XCTAssertThrowsError(try TinyASRModelManifest(manifestVersion: "v1", assets: [badHashAsset]).validate()) { error in
            XCTAssertEqual(error as? TinyASRManifestError, .invalidHashFormat(assetID: "ja", hash: uppercaseHash))
        }
    }

    func testManifestRejectsUnsafePathsDuplicatesAndExpansionOverflow() {
        let validHash = String(repeating: "0", count: 64)
        let unsafePaths = ["../escape.tzf", "/etc/passwd", "dir\\file.tzf", "C:file.tzf", "dir/sub/", "a\0b.tzf"]
        for path in unsafePaths {
            let asset = TinyASRModelAsset(
                id: "ja",
                role: .modelPack,
                providerCompatibilityRevision: "c1",
                upstreamRevision: "u1",
                locale: "ja-JP",
                url: URL(string: "https://example.com/model.tzf")!,
                downloadBytes: 10,
                sha256: validHash,
                maxExtractedBytes: 100,
                expectedFiles: [TinyASRExpectedFile(relativePath: path, exactBytes: 10, sha256: validHash)]
            )
            XCTAssertThrowsError(try TinyASRModelManifest(manifestVersion: "v1", assets: [asset]).validate(), "Expected reject for \(path)") { error in
                XCTAssertEqual(error as? TinyASRManifestError, .unsafeExpectedPath(assetID: "ja", path: path))
            }
        }

        let dupManifest = makeValidManifest(modelRelativePath: "same.bin", vadRelativePath: "same.bin")
        XCTAssertThrowsError(try dupManifest.validate()) { error in
            XCTAssertEqual(error as? TinyASRManifestError, .duplicateExpectedPath(assetID: "vad-asset", path: "same.bin"))
        }

        let overflowAsset = TinyASRModelAsset(
            id: "ja",
            role: .modelPack,
            providerCompatibilityRevision: "c1",
            upstreamRevision: "u1",
            locale: "ja-JP",
            url: URL(string: "https://example.com/model.tzf")!,
            downloadBytes: 10,
            sha256: validHash,
            maxExtractedBytes: 9,
            expectedFiles: [TinyASRExpectedFile(relativePath: "ja.tzf", exactBytes: 10, sha256: validHash)]
        )
        XCTAssertThrowsError(try TinyASRModelManifest(manifestVersion: "v1", assets: [overflowAsset]).validate()) { error in
            XCTAssertEqual(error as? TinyASRManifestError, .expectedFilesExceedLimit(assetID: "ja", totalBytes: 10, maxExtractedBytes: 9))
        }
    }

    // MARK: - Path Safety Tests

    func testPathSafetyRejectsLinksUnexpectedFilesAndLimitOverrun() throws {
        let allowed: Set<String> = ["models/ja.tzf"]

        XCTAssertThrowsError(
            try TinyASRPathSafety.validateExtractionEntry(
                relativePath: "models/ja.tzf",
                entryType: .symlink,
                declaredBytes: 10,
                runningTotalBytes: 0,
                maxBytes: 100,
                allowedPaths: allowed
            )
        ) { error in
            XCTAssertEqual(error as? TinyASRPathSafetyError, .symlinkRejected("models/ja.tzf"))
        }

        XCTAssertThrowsError(
            try TinyASRPathSafety.validateExtractionEntry(
                relativePath: "models/unexpected.tzf",
                entryType: .regularFile,
                declaredBytes: 10,
                runningTotalBytes: 0,
                maxBytes: 100,
                allowedPaths: allowed
            )
        ) { error in
            XCTAssertEqual(error as? TinyASRPathSafetyError, .unexpectedFile("models/unexpected.tzf"))
        }

        XCTAssertThrowsError(
            try TinyASRPathSafety.validateExtractionEntry(
                relativePath: "models/ja.tzf",
                entryType: .regularFile,
                declaredBytes: 60,
                runningTotalBytes: 50,
                maxBytes: 100,
                allowedPaths: allowed
            )
        ) { error in
            XCTAssertEqual(error as? TinyASRPathSafetyError, .expansionLimitExceeded(maxBytes: 100, actualBytes: 110))
        }

        // Real filesystem symlink rejection
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("real.bin")
        try Data("ok".utf8).write(to: target)
        let link = root.appendingPathComponent("link.bin")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertThrowsError(try TinyASRPathSafety.verifyNoSymlinksInDirectory(root: root)) { error in
            XCTAssertEqual(error as? TinyASRPathSafetyError, .symlinkRejected(link.path))
        }
    }

    // MARK: - Installer Tests

    func testInstallerHappyPathUpdateAndDelete() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let v1Model = Data("model-v1".utf8)
        let v1VAD = Data("vad-v1".utf8)
        let v1 = makeValidManifest(manifestVersion: "v1", modelData: v1Model, vadData: v1VAD)

        let downloader = StubDownloader(payloads: [
            v1.assets[0].url: v1Model,
            v1.assets[1].url: v1VAD,
        ])
        let installer = TinyASRModelInstaller(
            rootURL: root,
            downloader: downloader,
            diskSpace: StubDiskSpace(available: 100 * 1024 * 1024)
        )

        let ptr1 = try await installer.install(manifest: v1)
        XCTAssertEqual(ptr1.manifestVersion, "v1")
        let dir1 = try await installer.validateActiveVersion(against: v1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir1.appendingPathComponent("models/ja.tzf").path))

        // Model in use blocks update and delete
        await installer.setModelInUse(true)
        do {
            try await installer.deleteActiveModel()
            XCTFail("Expected modelInUse")
        } catch let error as TinyASRModelInstallerError {
            XCTAssertEqual(error, .modelInUse)
        }
        await installer.setModelInUse(false)

        // Update atomically to v2
        let v2Model = Data("model-v2-longer".utf8)
        let v2VAD = Data("vad-v2".utf8)
        let v2 = makeValidManifest(manifestVersion: "v2", modelData: v2Model, vadData: v2VAD)
        await downloader.setPayloads([
            v2.assets[0].url: v2Model,
            v2.assets[1].url: v2VAD,
        ])

        let ptr2 = try await installer.install(manifest: v2)
        XCTAssertEqual(ptr2.manifestVersion, "v2")
        _ = try await installer.validateActiveVersion(against: v2)

        // Delete active model
        try await installer.deleteActiveModel()
        let activeAfterDelete = await installer.activePointer()
        XCTAssertNil(activeAfterDelete)
    }

    func testInstallerPreservesPreviousVersionOnFailuresAndCleansStaging() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let v1Model = Data("model-v1".utf8)
        let v1VAD = Data("vad-v1".utf8)
        let v1 = makeValidManifest(manifestVersion: "v1", modelData: v1Model, vadData: v1VAD)

        let v2Model = Data("model-v2".utf8)
        let v2VAD = Data("vad-v2".utf8)
        let v2 = makeValidManifest(manifestVersion: "v2", modelData: v2Model, vadData: v2VAD)

        // Install v1 first
        let goodDownloader = StubDownloader(payloads: [
            v1.assets[0].url: v1Model,
            v1.assets[1].url: v1VAD,
        ])
        let installer = TinyASRModelInstaller(
            rootURL: root,
            downloader: goodDownloader,
            diskSpace: StubDiskSpace(available: 100 * 1024 * 1024)
        )
        _ = try await installer.install(manifest: v1)

        // 1) Wrong hash preserves v1
        await goodDownloader.setPayloads([
            v2.assets[0].url: Data("CORRUPT!".utf8),
            v2.assets[1].url: v2VAD,
        ])
        do {
            _ = try await installer.install(manifest: v2)
            XCTFail("Expected hashMismatch")
        } catch let error as TinyASRModelInstallerError {
            guard case .hashMismatch = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
        }
        let active1 = await installer.activePointer()
        XCTAssertEqual(active1?.manifestVersion, "v1")

        // 2) Insufficient disk space preserves v1
        let lowDiskInstaller = TinyASRModelInstaller(
            rootURL: root,
            downloader: goodDownloader,
            diskSpace: StubDiskSpace(available: 1024)
        )
        do {
            _ = try await lowDiskInstaller.install(manifest: v2)
            XCTFail("Expected insufficientDiskSpace")
        } catch let error as TinyASRModelInstallerError {
            guard case .insufficientDiskSpace = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
        }
        let active2 = await lowDiskInstaller.activePointer()
        XCTAssertEqual(active2?.manifestVersion, "v1")

        // 3) Unexpected extracted file preserves v1
        await goodDownloader.setPayloads([
            v2.assets[0].url: v2Model,
            v2.assets[1].url: v2VAD,
        ])
        let sneakyUnpacker = SneakyExtraFileUnpacker()
        let sneakyInstaller = TinyASRModelInstaller(
            rootURL: root,
            downloader: goodDownloader,
            diskSpace: StubDiskSpace(available: 100 * 1024 * 1024),
            unpacker: sneakyUnpacker
        )
        do {
            _ = try await sneakyInstaller.install(manifest: v2)
            XCTFail("Expected unexpectedFile")
        } catch let error as TinyASRModelInstallerError {
            XCTAssertEqual(error, .pathSafety(.unexpectedFile("extra.txt")))
        }
        let active3 = await sneakyInstaller.activePointer()
        XCTAssertEqual(active3?.manifestVersion, "v1")

        // 4) Loadability failure preserves v1
        let failingLoadability = FailingLoadabilityChecker()
        let loadFailInstaller = TinyASRModelInstaller(
            rootURL: root,
            downloader: goodDownloader,
            diskSpace: StubDiskSpace(available: 100 * 1024 * 1024),
            loadability: failingLoadability
        )
        do {
            _ = try await loadFailInstaller.install(manifest: v2)
            XCTFail("Expected loadabilityCheckFailed")
        } catch let error as TinyASRModelInstallerError {
            guard case .loadabilityCheckFailed = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
        }
        let active4 = await loadFailInstaller.activePointer()
        XCTAssertEqual(active4?.manifestVersion, "v1")

        // 5) Staging directory recovery removes abandoned staging entries
        let abandoned = root.appendingPathComponent("staging/abandoned-uuid", isDirectory: true)
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
        try await installer.recoverAbandonedStaging()
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
    }

    // MARK: - Fallback Policy Tests

    func testFallbackPolicyRules() {
        // System audio denied blocks both providers
        let blocked = TranscriptionFallbackPolicy.resolveStart(
            preferred: .tinyASR,
            systemAudioPermissionGranted: false,
            appleReadiness: .ready,
            tinyASRReadiness: .ready
        )
        guard case .blockedSystemAudio(let pref, _) = blocked else {
            XCTFail("Expected blockedSystemAudio")
            return
        }
        XCTAssertEqual(pref, .tinyASR)

        // tinyASR unready + Apple ready -> fallback to Apple, keeps preference tinyASR
        let fallback = TranscriptionFallbackPolicy.resolveStart(
            preferred: .tinyASR,
            systemAudioPermissionGranted: true,
            appleReadiness: .ready,
            tinyASRReadiness: .assetsMissing
        )
        guard case .useProvider(let active, let preferred, let isFallback, let reason) = fallback else {
            XCTFail("Expected useProvider fallback")
            return
        }
        XCTAssertEqual(active, .apple)
        XCTAssertEqual(preferred, .tinyASR)
        XCTAssertTrue(isFallback)
        XCTAssertNotNil(reason)

        // Neither ready -> manualOnly, keeps preference tinyASR
        let manualOnly = TranscriptionFallbackPolicy.resolveStart(
            preferred: .tinyASR,
            systemAudioPermissionGranted: true,
            appleReadiness: .assetsMissing,
            tinyASRReadiness: .assetsMissing
        )
        guard case .manualOnly(let manualPref, _) = manualOnly else {
            XCTFail("Expected manualOnly")
            return
        }
        XCTAssertEqual(manualPref, .tinyASR)

        // Runtime failure on tinyASR offers Apple retry and clears preview
        let runtimeFail = TranscriptionFallbackPolicy.resolveRuntimeFailure(
            preferred: .tinyASR,
            active: .tinyASR,
            reason: "decoder crashed"
        )
        XCTAssertTrue(runtimeFail.shouldEndGeneration)
        XCTAssertTrue(runtimeFail.shouldClearPreview)
        XCTAssertTrue(runtimeFail.manualSearchAvailable)
        XCTAssertTrue(runtimeFail.offersAppleRetry)
        XCTAssertEqual(runtimeFail.preferredProvider, .tinyASR)
    }

    func testInstallerCancellationSizeMismatchRetryAndReadiness() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }

        let v1Model = Data("model-v1".utf8)
        let v1VAD = Data("vad-v1".utf8)
        let v1 = makeValidManifest(manifestVersion: "v1", modelData: v1Model, vadData: v1VAD)

        let v2Model = Data("model-v2-bytes".utf8)
        let v2VAD = Data("vad-v2".utf8)
        let v2 = makeValidManifest(manifestVersion: "v2", modelData: v2Model, vadData: v2VAD)

        let downloader = StubDownloader(payloads: [
            v1.assets[0].url: v1Model,
            v1.assets[1].url: v1VAD,
        ])
        let installer = TinyASRModelInstaller(
            rootURL: root,
            downloader: downloader,
            diskSpace: StubDiskSpace(available: 100 * 1024 * 1024)
        )

        // Initially assets are missing
        let initialReadiness = await installer.readiness(for: v1)
        XCTAssertEqual(initialReadiness, .assetsMissing)

        // Install v1 and record progress events
        let progressLog = ProgressRecorder()
        _ = try await installer.install(manifest: v1) { event in
            progressLog.record(event)
        }
        let v1Readiness = await installer.readiness(for: v1)
        XCTAssertEqual(v1Readiness, .ready)
        let events = progressLog.snapshot()
        XCTAssertTrue(events.contains(.checkingDiskSpace))
        XCTAssertTrue(events.contains(.checkingLoadability))
        XCTAssertTrue(events.contains(.committing))
        XCTAssertTrue(events.contains { if case .completed("v1", _) = $0 { return true }; return false })

        // Cancellation during v2 download preserves v1 and cleans staging
        let cancellingDownloader = CancellingDownloader()
        let cancelInstaller = TinyASRModelInstaller(
            rootURL: root,
            downloader: cancellingDownloader,
            diskSpace: StubDiskSpace(available: 100 * 1024 * 1024)
        )
        do {
            _ = try await cancelInstaller.install(manifest: v2)
            XCTFail("Expected cancelled")
        } catch let error as TinyASRModelInstallerError {
            XCTAssertEqual(error, .cancelled)
            XCTAssertFalse(error.userFacingMessage.isEmpty)
        }
        let activeAfterCancel = await installer.activePointer()
        XCTAssertEqual(activeAfterCancel?.manifestVersion, "v1")
        let stagingDir = root.appendingPathComponent("staging", isDirectory: true)
        let stagingEntries = (try? FileManager.default.contentsOfDirectory(atPath: stagingDir.path)) ?? []
        XCTAssertTrue(stagingEntries.isEmpty)

        // Size mismatch preserves v1
        await downloader.setPayloads([
            v2.assets[0].url: Data("short".utf8),
            v2.assets[1].url: v2VAD,
        ])
        do {
            _ = try await installer.install(manifest: v2)
            XCTFail("Expected sizeMismatch")
        } catch let error as TinyASRModelInstallerError {
            guard case .sizeMismatch = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
            XCTAssertFalse(error.userFacingMessage.isEmpty)
        }
        let activeAfterSizeMismatch = await installer.activePointer()
        XCTAssertEqual(activeAfterSizeMismatch?.manifestVersion, "v1")

        // Retry with valid v2 succeeds
        await downloader.setPayloads([
            v2.assets[0].url: v2Model,
            v2.assets[1].url: v2VAD,
        ])
        let ptr2 = try await installer.install(manifest: v2)
        XCTAssertEqual(ptr2.manifestVersion, "v2")
        let v2Readiness = await installer.readiness(for: v2)
        XCTAssertEqual(v2Readiness, .ready)

        // Corrupt an installed file and confirm readiness reports assetsInvalid
        let modelURL = root.appendingPathComponent("versions/v2/models/ja.tzf")
        try Data("corrupted-after-install".utf8).write(to: modelURL)
        let corruptedReadiness = await installer.readiness(for: v2)
        guard case .assetsInvalid(let reason) = corruptedReadiness else {
            XCTFail("Expected assetsInvalid, got \(corruptedReadiness)")
            return
        }
        XCTAssertFalse(reason.isEmpty)
    }
}

// MARK: - Test Doubles

private actor StubDownloader: TinyASRAssetDownloader {
    private var payloads: [URL: Data]

    init(payloads: [URL: Data]) {
        self.payloads = payloads
    }

    func setPayloads(_ payloads: [URL: Data]) {
        self.payloads = payloads
    }

    func download(
        url: URL,
        to destination: URL,
        expectedBytes: Int64,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        guard let data = payloads[url] else {
            throw TinyASRModelInstallerError.downloadFailed("No stub payload for \(url)")
        }
        try data.write(to: destination)
        onProgress(Int64(data.count), expectedBytes)
    }
}

private struct StubDiskSpace: TinyASRDiskSpaceProvider {
    let available: Int64

    func availableBytes(at directory: URL) throws -> Int64 {
        available
    }
}

private struct SneakyExtraFileUnpacker: TinyASRAssetUnpacker {
    private let base = DirectFileTinyASRAssetUnpacker()

    func unpack(archiveURL: URL, into destination: URL, asset: TinyASRModelAsset) throws {
        try base.unpack(archiveURL: archiveURL, into: destination, asset: asset)
        let extra = destination.appendingPathComponent("extra.txt")
        try Data("sneaky".utf8).write(to: extra)
    }
}

private struct FailingLoadabilityChecker: TinyASRLoadabilityChecker {
    func verifyLoadable(versionDirectory: URL, manifest: TinyASRModelManifest) throws {
        throw TinyASRModelInstallerError.loadabilityCheckFailed("model header invalid")
    }
}

private struct CancellingDownloader: TinyASRAssetDownloader {
    func download(
        url: URL,
        to destination: URL,
        expectedBytes: Int64,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        throw CancellationError()
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [TinyASRInstallProgress] = []

    func record(_ event: TinyASRInstallProgress) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func snapshot() -> [TinyASRInstallProgress] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}
