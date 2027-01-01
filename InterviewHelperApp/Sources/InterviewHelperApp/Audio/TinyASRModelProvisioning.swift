import Foundation
import NoteCore

struct TinyASRModelProvisioning: TinyASRAssetLocator {
    static let localeIdentifier = "ja-JP"
    static let unavailableMessage = "Model manifest is unavailable. Check for an app update."

    let installer: TinyASRModelInstaller
    let manifest: TinyASRModelManifest

    static func bundled() -> TinyASRModelProvisioning? {
        guard let manifestURL = Bundle.main.url(forResource: "TinyASRModelManifest", withExtension: "json"),
              let data = try? Data(contentsOf: manifestURL),
              let manifest = try? TinyASRModelManifest.decodeValidated(from: data) else {
            return nil
        }
        let files = FileManager.default
        let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? files.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        let root = support
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "InterviewNoteHelper", isDirectory: true)
            .appendingPathComponent("TinyASR", isDirectory: true)
        return Self(
            installer: TinyASRModelInstaller(
                rootURL: root,
                downloader: TinyASRURLDownloader(),
                loadability: TinyASRNativeLoadabilityChecker()
            ),
            manifest: manifest
        )
    }

    func availability(for localeIdentifier: String) async -> TinyASRAssetAvailability {
        if await installer.isManagingModel {
            return .downloading(fraction: nil)
        }
        guard TinyASRLocaleNormalizer.japaneseLanguageCode(for: localeIdentifier) != nil,
              await installer.activePointer()?.manifestVersion == manifest.manifestVersion else {
            return .missing
        }
        do {
            let directory = try await installer.validateActiveVersion(against: manifest, checkLoadability: false)
            return .ready(try Self.paths(in: directory, manifest: manifest))
        } catch let error as TinyASRModelInstallerError {
            return .invalid(reason: error.userFacingMessage)
        } catch {
            return .invalid(reason: "Repair the tinyASR model in Transcription settings.")
        }
    }

    func installAssets(
        for localeIdentifier: String,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws {
        guard TinyASRLocaleNormalizer.japaneseLanguageCode(for: localeIdentifier) != nil else {
            throw STTProviderError.unsupportedLocale
        }
        let offsets = Dictionary(uniqueKeysWithValues: manifest.assets.indices.map { index in
            (manifest.assets[index].id, manifest.assets.prefix(index).reduce(Int64(0)) { $0 + $1.downloadBytes })
        })
        let total = Double(manifest.totalDownloadBytes)
        _ = try await installer.install(manifest: manifest) { progress in
            switch progress {
            case .downloading(let assetID, let received, _):
                onProgress(Double((offsets[assetID] ?? 0) + received) / total)
            case .checkingDiskSpace:
                onProgress(0)
            case .checkingLoadability, .committing, .completed:
                onProgress(1)
            case .verifying, .unpacking:
                break
            }
        }
    }

    fileprivate static func paths(in directory: URL, manifest: TinyASRModelManifest) throws -> TinyASRAssetPaths {
        let model = manifest.assets.first { $0.role == .modelPack }?.expectedFiles
            .first { $0.relativePath.hasSuffix(".tzf") }
        let vad = manifest.assets.first { $0.role == .vad }?.expectedFiles
            .first { $0.relativePath.hasSuffix(".onnx") }
        guard let model, let vad else {
            throw TinyASRModelInstallerError.loadabilityCheckFailed("Expected a Japanese model and ONNX VAD.")
        }
        return TinyASRAssetPaths(
            asrModelURL: directory.appendingPathComponent(model.relativePath),
            vadModelURL: directory.appendingPathComponent(vad.relativePath)
        )
    }
}

private struct TinyASRNativeLoadabilityChecker: TinyASRLoadabilityChecker {
    func verifyLoadable(versionDirectory: URL, manifest: TinyASRModelManifest) throws {
        let paths = try TinyASRModelProvisioning.paths(in: versionDirectory, manifest: manifest)
        let models = try CTinyASRNativeLibrary().loadModels(
            asrPath: paths.asrModelURL.path, vadPath: paths.vadModelURL.path, threadCount: 2
        )
        defer { models.destroy() }
        let session = try models.createSession(languageCode: "ja", beamWidth: 0, lowCPU: false)
        session.destroy()
    }
}

private struct TinyASRURLDownloader: TinyASRAssetDownloader {
    func download(
        url: URL,
        to destination: URL,
        expectedBytes: Int64,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        let delegate = ProgressDelegate(expectedBytes: expectedBytes, onProgress: onProgress)
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (file, response) = try await session.download(from: url, delegate: delegate)
        guard let response = response as? HTTPURLResponse,
              (200..<300).contains(response.statusCode), response.url?.scheme == "https" else {
            throw TinyASRModelInstallerError.downloadFailed("Invalid HTTPS asset response.")
        }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: file, to: destination)
        onProgress(expectedBytes, expectedBytes)
    }

    private final class ProgressDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
        let expectedBytes: Int64
        let onProgress: @Sendable (Int64, Int64) -> Void

        init(expectedBytes: Int64, onProgress: @escaping @Sendable (Int64, Int64) -> Void) {
            self.expectedBytes = expectedBytes
            self.onProgress = onProgress
        }

        func urlSession(
            _ session: URLSession, downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {}

        func urlSession(
            _ session: URLSession, downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
        ) {
            if totalBytesWritten > expectedBytes {
                downloadTask.cancel()
                return
            }
            onProgress(totalBytesWritten, expectedBytes)
        }
    }
}
