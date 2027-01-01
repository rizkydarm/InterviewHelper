import CTinyASRSystem
import Foundation

/// Unpacks single-member gzip assets and copies direct-file assets.
public struct DefaultTinyASRAssetUnpacker: TinyASRAssetUnpacker {
    private static let chunkSize = 64 * 1024

    public init() {}

    public func unpack(archiveURL: URL, into destination: URL, asset: TinyASRModelAsset) throws {
        guard asset.url.pathExtension.lowercased() == "gz" else {
            try DirectFileTinyASRAssetUnpacker().unpack(archiveURL: archiveURL, into: destination, asset: asset)
            return
        }
        guard asset.expectedFiles.count == 1, let expected = asset.expectedFiles.first else {
            throw TinyASRModelInstallerError.invalidGzip(asset.id)
        }

        let target = try TinyASRPathSafety.resolveChildURL(relativePath: expected.relativePath, within: destination)
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Exclusive creation also rejects collisions with files from other staged assets.
        try Data().write(to: target, options: [.withoutOverwriting])
        var complete = false
        defer {
            if !complete {
                try? fileManager.removeItem(at: target)
            }
        }

        let input = try FileHandle(forReadingFrom: archiveURL)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }

        var stream = z_stream()
        // The extra window bits require a gzip header and enable CRC and size checks.
        guard inflateInit2_(&stream, MAX_WBITS + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw TinyASRModelInstallerError.invalidGzip(asset.id)
        }
        defer { inflateEnd(&stream) }

        let limit = min(expected.exactBytes, asset.maxExtractedBytes)
        var written: Int64 = 0
        var buffer = Data(count: Self.chunkSize)
        while let chunk = try input.read(upToCount: Self.chunkSize), !chunk.isEmpty {
            let finished = try chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                stream.next_in = UnsafeMutablePointer(mutating: bytes.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = UInt32(bytes.count)
                defer { stream.next_in = nil }

                repeat {
                    guard !Task.isCancelled else { throw TinyASRModelInstallerError.cancelled }
                    let status = buffer.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                        stream.next_out = bytes.bindMemory(to: UInt8.self).baseAddress
                        stream.avail_out = UInt32(bytes.count)
                        defer { stream.next_out = nil }
                        return inflate(&stream, Z_NO_FLUSH)
                    }
                    // With empty input and no pending output, refill on the next read.
                    if status == Z_BUF_ERROR && stream.avail_in == 0 { return false }
                    guard status == Z_OK || status == Z_STREAM_END else {
                        throw TinyASRModelInstallerError.invalidGzip(asset.id)
                    }

                    let count = Self.chunkSize - Int(stream.avail_out)
                    let (total, overflow) = written.addingReportingOverflow(Int64(count))
                    guard !overflow, total <= limit else {
                        throw TinyASRPathSafetyError.expansionLimitExceeded(
                            maxBytes: limit, actualBytes: overflow ? Int64.max : total
                        )
                    }
                    if count > 0 {
                        try output.write(contentsOf: buffer.prefix(count))
                        written = total
                    }
                    if status == Z_STREAM_END {
                        guard stream.avail_in == 0 else {
                            throw TinyASRModelInstallerError.invalidGzip(asset.id)
                        }
                        return true
                    }
                } while stream.avail_in > 0 || stream.avail_out == 0
                return false
            }

            if finished {
                guard try input.read(upToCount: 1)?.isEmpty ?? true else {
                    throw TinyASRModelInstallerError.invalidGzip(asset.id)
                }
                guard written == expected.exactBytes else {
                    throw TinyASRModelInstallerError.sizeMismatch(expected: expected.exactBytes, actual: written)
                }
                try output.close()
                complete = true
                return
            }
        }
        throw TinyASRModelInstallerError.invalidGzip(asset.id)
    }
}
