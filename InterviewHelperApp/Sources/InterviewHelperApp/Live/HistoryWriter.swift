import Darwin
import Foundation
import NoteCore

/// Serializes disk access and keeps the writer lock for the app's lifetime.
actor HistoryWriter {
    enum Failure: Error { case unsafeDirectory, locked }

    private let store: HistoryDatabase
    private var lockDescriptor: Int32 = -1
    private var recovered = false

    init(store: HistoryDatabase) {
        self.store = store
    }

    deinit {
        if lockDescriptor >= 0 { close(lockDescriptor) }
    }

    func perform<Value: Sendable>(
        _ operation: @Sendable (HistoryDatabase) throws -> Value
    ) throws -> Value {
        try prepare()
        return try operation(store)
    }

    private func prepare() throws {
        if lockDescriptor < 0 {
            let path = store.root.path
            try FileManager.default.createDirectory(
                at: store.root, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
                  info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
                throw Failure.unsafeDirectory
            }
            let descriptor = open(path + "/.writer-lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw Failure.unsafeDirectory }
            guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_nlink == 1,
                  flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                close(descriptor)
                throw Failure.locked
            }
            var root = store.root
            do {
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try root.setResourceValues(values)
            } catch {
                close(descriptor)
                throw error
            }
            lockDescriptor = descriptor
        }
        if !recovered {
            try store.validate()
            try store.purgePending()
            for var session in try store.sessions() where session.endedAt == nil && session.interrupted != true {
                session.interrupted = true
                try store.update(session)
            }
            recovered = true
        }
    }
}
