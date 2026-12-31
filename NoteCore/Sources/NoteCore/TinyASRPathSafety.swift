import Foundation

public enum TinyASRExtractionEntryType: Sendable, Equatable {
    case regularFile
    case directory
    case symlink
    case hardlink
    case special
}

public enum TinyASRPathSafetyError: Error, Sendable, Equatable {
    case emptyPath
    case controlCharacter(String)
    case absolutePath(String)
    case backslashNotAllowed(String)
    case drivePrefixNotAllowed(String)
    case dotSegmentNotAllowed(String)
    case trailingSlashNotAllowed(String)
    case escapesRoot(String)
    case symlinkRejected(String)
    case specialFileRejected(String)
    case unexpectedFile(String)
    case negativeByteCount(String)
    case expansionLimitExceeded(maxBytes: Int64, actualBytes: Int64)
}

/// Validates manifest asset IDs, relative archive paths, symlink absence, and extraction limits.
public enum TinyASRPathSafety {
    /// Validates a single identifier component (e.g., asset ID or manifest version directory name).
    public static func validateIdentifier(_ raw: String) throws -> String {
        guard !raw.isEmpty else {
            throw TinyASRPathSafetyError.emptyPath
        }
        guard raw == raw.trimmingCharacters(in: .whitespacesAndNewlines) else {
            throw TinyASRPathSafetyError.controlCharacter(raw)
        }
        if raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            throw TinyASRPathSafetyError.controlCharacter(raw)
        }
        if raw == "." || raw == ".." {
            throw TinyASRPathSafetyError.dotSegmentNotAllowed(raw)
        }
        if raw.contains("/") {
            throw TinyASRPathSafetyError.absolutePath(raw)
        }
        if raw.contains("\\") {
            throw TinyASRPathSafetyError.backslashNotAllowed(raw)
        }
        if raw.contains(":") {
            throw TinyASRPathSafetyError.drivePrefixNotAllowed(raw)
        }
        if raw.contains("..") {
            throw TinyASRPathSafetyError.dotSegmentNotAllowed(raw)
        }
        return raw
    }

    /// Validates a relative forward-slash path for an extracted model file.
    /// Rejects absolute paths, backslashes, drive letters, NUL/control bytes, `.`/`..`, and trailing slashes.
    public static func validateRelativePath(_ raw: String) throws -> String {
        guard !raw.isEmpty else {
            throw TinyASRPathSafetyError.emptyPath
        }
        if raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            throw TinyASRPathSafetyError.controlCharacter(raw)
        }
        if raw.hasPrefix("/") {
            throw TinyASRPathSafetyError.absolutePath(raw)
        }
        if raw.contains("\\") {
            throw TinyASRPathSafetyError.backslashNotAllowed(raw)
        }
        if raw.hasSuffix("/") {
            throw TinyASRPathSafetyError.trailingSlashNotAllowed(raw)
        }
        if hasDrivePrefix(raw) {
            throw TinyASRPathSafetyError.drivePrefixNotAllowed(raw)
        }

        let segments = raw.split(separator: "/", omittingEmptySubsequences: false)
        for segment in segments {
            if segment.isEmpty {
                throw TinyASRPathSafetyError.dotSegmentNotAllowed(raw)
            }
            if segment == "." || segment == ".." {
                throw TinyASRPathSafetyError.dotSegmentNotAllowed(raw)
            }
            if segment.contains(":") {
                throw TinyASRPathSafetyError.drivePrefixNotAllowed(raw)
            }
        }
        return segments.joined(separator: "/")
    }

    /// Resolves `relativePath` strictly inside `root`, rejecting any escape outside `root`.
    public static func resolveChildURL(relativePath: String, within root: URL) throws -> URL {
        let normalized = try validateRelativePath(relativePath)
        let rootURL = root.standardizedFileURL
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        let candidate = rootURL.appendingPathComponent(normalized, isDirectory: false).standardizedFileURL
        guard candidate.path.hasPrefix(rootPrefix) else {
            throw TinyASRPathSafetyError.escapesRoot(relativePath)
        }
        return candidate
    }

    /// Validates an archive extraction entry before writing it to disk.
    public static func validateExtractionEntry(
        relativePath: String,
        entryType: TinyASRExtractionEntryType,
        declaredBytes: Int64,
        runningTotalBytes: Int64,
        maxBytes: Int64,
        allowedPaths: Set<String>
    ) throws -> Int64 {
        let normalized = try validateRelativePath(relativePath)

        switch entryType {
        case .regularFile:
            break
        case .directory:
            return runningTotalBytes
        case .symlink, .hardlink:
            throw TinyASRPathSafetyError.symlinkRejected(normalized)
        case .special:
            throw TinyASRPathSafetyError.specialFileRejected(normalized)
        }

        guard allowedPaths.contains(normalized) else {
            throw TinyASRPathSafetyError.unexpectedFile(normalized)
        }

        guard declaredBytes >= 0 else {
            throw TinyASRPathSafetyError.negativeByteCount(normalized)
        }

        let (nextTotal, overflow) = runningTotalBytes.addingReportingOverflow(declaredBytes)
        if overflow || nextTotal > maxBytes {
            throw TinyASRPathSafetyError.expansionLimitExceeded(
                maxBytes: maxBytes,
                actualBytes: overflow ? Int64.max : nextTotal
            )
        }
        return nextTotal
    }

    /// Rejects symlinks and special (non-regular/non-directory) files at `url`.
    public static func rejectSymlinkOrSpecialFile(
        at url: URL,
        fileManager: FileManager = .default
    ) throws {
        let attrs = try fileManager.attributesOfItem(atPath: url.path)
        guard let fileType = attrs[.type] as? FileAttributeType else {
            throw TinyASRPathSafetyError.specialFileRejected(url.path)
        }
        switch fileType {
        case .typeRegular, .typeDirectory:
            return
        case .typeSymbolicLink:
            throw TinyASRPathSafetyError.symlinkRejected(url.path)
        default:
            throw TinyASRPathSafetyError.specialFileRejected(url.path)
        }
    }

    /// Recursively ensures no symlinks or special files exist anywhere inside `root`.
    public static func verifyNoSymlinksInDirectory(
        root: URL,
        fileManager: FileManager = .default
    ) throws {
        try rejectSymlinkOrSpecialFile(at: root, fileManager: fileManager)
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey],
            options: []
        ) else {
            return
        }

        for case let itemURL as URL in enumerator {
            try rejectSymlinkOrSpecialFile(at: itemURL, fileManager: fileManager)
        }
    }

    private static func hasDrivePrefix(_ path: String) -> Bool {
        let chars = Array(path)
        guard chars.count >= 2 else {
            return false
        }
        return chars[0].isLetter && chars[1] == ":"
    }
}
