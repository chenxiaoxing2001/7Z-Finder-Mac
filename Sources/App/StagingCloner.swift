import Darwin
import Foundation

/// Materializes a source file or directory into the private staging workspace.
///
/// Uses `copyfile(3)` with `COPYFILE_CLONE`: on APFS the staged tree is a copy-on-write
/// clone, so even a multi-hundred-gigabyte input is snapshotted almost instantly without
/// needing a second full-size allocation. The clone is still a faithful snapshot: later
/// writes to the original do not change the staged copy. Filesystems without cloning
/// support transparently fall back to a regular recursive copy, and unusual file providers
/// can still use `FileManager.copyItem` as a last resort.
enum StagingCloner {
    // Public ABI values from <copyfile.h>. Swift does not import these C macros directly.
    private static let copyAll: UInt32 = 0x0F
    private static let recursive: UInt32 = 1 << 15
    private static let clone: UInt32 = 1 << 24
    private static let noFollow: UInt32 = (1 << 18) | (1 << 19)

    /// - Throws: A POSIX error for insufficient space, otherwise the fallback copy error.
    ///   The destination is never overwritten, even if it exists as a directory or symlink.
    static func materialize(from source: URL, to destination: URL) throws {
        let fileManager = FileManager.default
        // copyfile() can replace an existing destination, and it follows the destination
        // when checking EXCL in some situations. Guard explicitly; the caller only picks
        // fresh names inside a private 0700 workspace.
        if (try? fileManager.attributesOfItem(atPath: destination.path)) != nil {
            throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: destination.path])
        }

        let state = copyfile_state_alloc()
        defer { if let state { copyfile_state_free(state) } }

        let flags = copyfile_flags_t(copyAll | recursive | clone | noFollow)
        if copyfile(source.path, destination.path, state, flags) == 0 {
            return
        }

        let code = errno
        // Remove any partial destination left by a failed copyfile() before falling back.
        try? fileManager.removeItem(at: destination)
        if code == ENOSPC || code == EDQUOT {
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(code),
                userInfo: [NSFilePathErrorKey: source.path]
            )
        }
        // Last resort for filesystems/file providers that reject copyfile flags.
        // FileManager copying is exclusive and preserves symbolic links.
        try fileManager.copyItem(at: source, to: destination)
    }
}
