import Foundation

public enum TinyASRModelAssetRole: String, Sendable, Equatable, Codable {
    case modelPack = "model_pack"
    case vad = "vad"
}

public struct TinyASRExpectedFile: Sendable, Equatable, Codable {
    public let relativePath: String
    public let exactBytes: Int64
    public let sha256: String

    public init(relativePath: String, exactBytes: Int64, sha256: String) {
        self.relativePath = relativePath
        self.exactBytes = exactBytes
        self.sha256 = sha256
    }
}

public struct TinyASRModelAsset: Sendable, Equatable, Codable, Identifiable {
    public let id: String
    public let role: TinyASRModelAssetRole
    public let providerCompatibilityRevision: String
    public let upstreamRevision: String
    public let locale: String
    public let url: URL
    public let downloadBytes: Int64
    public let sha256: String
    public let maxExtractedBytes: Int64
    public let expectedFiles: [TinyASRExpectedFile]

    public init(
        id: String,
        role: TinyASRModelAssetRole,
        providerCompatibilityRevision: String,
        upstreamRevision: String,
        locale: String,
        url: URL,
        downloadBytes: Int64,
        sha256: String,
        maxExtractedBytes: Int64,
        expectedFiles: [TinyASRExpectedFile]
    ) {
        self.id = id
        self.role = role
        self.providerCompatibilityRevision = providerCompatibilityRevision
        self.upstreamRevision = upstreamRevision
        self.locale = locale
        self.url = url
        self.downloadBytes = downloadBytes
        self.sha256 = sha256
        self.maxExtractedBytes = maxExtractedBytes
        self.expectedFiles = expectedFiles
    }
}

public enum TinyASRManifestError: Error, Sendable, Equatable {
    case unsupportedSchemaVersion(Int)
    case invalidManifestVersion(String)
    case emptyManifest
    case duplicateAssetID(String)
    case invalidAssetID(String)
    case emptyMetadataField(assetID: String, field: String)
    case insecureURL(assetID: String, url: String)
    case invalidHashFormat(assetID: String, hash: String)
    case invalidByteCount(assetID: String, field: String, value: Int64)
    case emptyExpectedFiles(assetID: String)
    case unsafeExpectedPath(assetID: String, path: String)
    case duplicateExpectedPath(assetID: String, path: String)
    case expectedFilesExceedLimit(assetID: String, totalBytes: Int64, maxExtractedBytes: Int64)
    case decodingFailed(String)
}

/// Reviewed, versioned manifest describing pinned tinyASR model and VAD assets.
public struct TinyASRModelManifest: Sendable, Equatable, Codable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let manifestVersion: String
    public let assets: [TinyASRModelAsset]

    public init(
        schemaVersion: Int = TinyASRModelManifest.currentSchemaVersion,
        manifestVersion: String,
        assets: [TinyASRModelAsset]
    ) {
        self.schemaVersion = schemaVersion
        self.manifestVersion = manifestVersion
        self.assets = assets
    }

    public var totalDownloadBytes: Int64 {
        assets.reduce(0) { $0 + $1.downloadBytes }
    }

    public var totalMaxExtractedBytes: Int64 {
        assets.reduce(0) { $0 + $1.maxExtractedBytes }
    }

    public var allExpectedFiles: [TinyASRExpectedFile] {
        assets.flatMap(\.expectedFiles)
    }

    /// Decodes JSON data and runs full manifest validation before returning.
    public static func decodeValidated(from data: Data) throws -> TinyASRModelManifest {
        let decoder = JSONDecoder()
        let manifest: TinyASRModelManifest
        do {
            manifest = try decoder.decode(TinyASRModelManifest.self, from: data)
        } catch {
            throw TinyASRManifestError.decodingFailed(String(describing: error))
        }
        try manifest.validate()
        return manifest
    }

    /// Validates schema version, asset identity, HTTPS URLs, SHA-256 format, byte limits, and path safety.
    public func validate() throws {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw TinyASRManifestError.unsupportedSchemaVersion(schemaVersion)
        }

        do {
            _ = try TinyASRPathSafety.validateIdentifier(manifestVersion)
        } catch {
            throw TinyASRManifestError.invalidManifestVersion(manifestVersion)
        }

        guard !assets.isEmpty else {
            throw TinyASRManifestError.emptyManifest
        }

        var seenAssetIDs = Set<String>()
        var seenGlobalPaths = Set<String>()

        for asset in assets {
            do {
                _ = try TinyASRPathSafety.validateIdentifier(asset.id)
            } catch {
                throw TinyASRManifestError.invalidAssetID(asset.id)
            }

            if !seenAssetIDs.insert(asset.id).inserted {
                throw TinyASRManifestError.duplicateAssetID(asset.id)
            }

            if asset.providerCompatibilityRevision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw TinyASRManifestError.emptyMetadataField(assetID: asset.id, field: "providerCompatibilityRevision")
            }
            if asset.upstreamRevision.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw TinyASRManifestError.emptyMetadataField(assetID: asset.id, field: "upstreamRevision")
            }
            if asset.locale.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw TinyASRManifestError.emptyMetadataField(assetID: asset.id, field: "locale")
            }

            guard asset.url.scheme?.lowercased() == "https",
                  let host = asset.url.host,
                  !host.isEmpty else {
                throw TinyASRManifestError.insecureURL(assetID: asset.id, url: asset.url.absoluteString)
            }

            guard Self.isValidSHA256Hex(asset.sha256) else {
                throw TinyASRManifestError.invalidHashFormat(assetID: asset.id, hash: asset.sha256)
            }

            guard asset.downloadBytes > 0 else {
                throw TinyASRManifestError.invalidByteCount(assetID: asset.id, field: "downloadBytes", value: asset.downloadBytes)
            }

            guard asset.maxExtractedBytes > 0 else {
                throw TinyASRManifestError.invalidByteCount(assetID: asset.id, field: "maxExtractedBytes", value: asset.maxExtractedBytes)
            }

            guard !asset.expectedFiles.isEmpty else {
                throw TinyASRManifestError.emptyExpectedFiles(assetID: asset.id)
            }

            var totalExpectedBytes: Int64 = 0
            for expected in asset.expectedFiles {
                let normalizedPath: String
                do {
                    normalizedPath = try TinyASRPathSafety.validateRelativePath(expected.relativePath)
                } catch {
                    throw TinyASRManifestError.unsafeExpectedPath(assetID: asset.id, path: expected.relativePath)
                }

                if !seenGlobalPaths.insert(normalizedPath).inserted {
                    throw TinyASRManifestError.duplicateExpectedPath(assetID: asset.id, path: normalizedPath)
                }

                guard expected.exactBytes >= 0 else {
                    throw TinyASRManifestError.invalidByteCount(assetID: asset.id, field: "expectedFiles.exactBytes", value: expected.exactBytes)
                }

                guard Self.isValidSHA256Hex(expected.sha256) else {
                    throw TinyASRManifestError.invalidHashFormat(assetID: asset.id, hash: expected.sha256)
                }

                let (sum, overflow) = totalExpectedBytes.addingReportingOverflow(expected.exactBytes)
                if overflow || sum > asset.maxExtractedBytes {
                    throw TinyASRManifestError.expectedFilesExceedLimit(
                        assetID: asset.id,
                        totalBytes: overflow ? Int64.max : sum,
                        maxExtractedBytes: asset.maxExtractedBytes
                    )
                }
                totalExpectedBytes = sum
            }
        }
    }

    public static func isValidSHA256Hex(_ candidate: String) -> Bool {
        guard candidate.count == 64 else {
            return false
        }
        return candidate.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) || // 0-9
            (scalar.value >= 0x61 && scalar.value <= 0x66)    // a-f (lowercase only)
        }
    }
}
