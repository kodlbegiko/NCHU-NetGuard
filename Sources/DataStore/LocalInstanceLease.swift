import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum LocalInstanceLeaseError: Error, Equatable {
    case alreadyRunning
    case invalidFile
    case unavailable(Int32)
}

/// A per-user, process-held guard for cooperating native App copies that share one ledger.
/// The empty file stays in place; the kernel releases the lock when the owner exits.
public final class LocalInstanceLease {
    private let descriptor: Int32

    public static func fileURL(in home: URL) -> URL {
        home.appendingPathComponent(".nchu_netguard_instance.lock", isDirectory: false)
    }

    public init(fileURL: URL) throws {
        guard fileURL.isFileURL else { throw LocalInstanceLeaseError.invalidFile }
        let fd = open(fileURL.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, mode_t(0o600))
        guard fd >= 0 else { throw LocalInstanceLeaseError.unavailable(errno) }
        var held = false
        defer { if !held { _ = close(fd) } }

        var metadata = stat()
        guard fstat(fd, &metadata) == 0 else { throw LocalInstanceLeaseError.unavailable(errno) }
        guard (metadata.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG), metadata.st_uid == geteuid() else {
            throw LocalInstanceLeaseError.invalidFile
        }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let error = errno
            if error == EWOULDBLOCK || error == EAGAIN { throw LocalInstanceLeaseError.alreadyRunning }
            throw LocalInstanceLeaseError.unavailable(error)
        }
        descriptor = fd
        held = true
    }

    deinit {
        // Never unlink: new launchers must all open the same inode.
        _ = close(descriptor)
    }
}
