import Darwin
import Foundation

/// Only the RAM workspace is budgeted here. 7zz has its own dictionary and thread limits.
enum WorkspaceBudget {
    static let mib: Int64 = 1 << 20
    static let custom = -2
    static let choices = [-1, 0, 128, 256, 512, 1024, 2048, 4096, 8192, 16384, custom]

    static func parseGiB(_ input: String, physical: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= 32, text.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }),
              let gib = Double(text), gib.isFinite, gib >= 0.125,
              gib * 1024 <= Double(physical >> 20) else { return nil }
        return Int(gib * 1024)
    }

    static func resolvedLimit(_ selection: Int, customMiB: Int,
                              physical: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
        guard choices.contains(selection) else { return -1 }
        guard selection == custom else { return selection }
        if customMiB < 128 || customMiB > Int(physical >> 20) { return -1 }
        return customMiB
    }

    static func automaticLimit(physical: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int64 {
        // Scale with the machine. Preset sizes do not cap automatic mode.
        Int64(physical / 6) / mib * mib
    }

    // This is an estimate, not a guarantee of immediately reclaimable memory.
    // free_count includes speculative pages. Bound the cache allowance by both
    // inactive and non-speculative file-backed pages, without adding purgeable pages again.
    static func estimatedPages(free: Int64, inactive: Int64, fileBacked: Int64, speculative: Int64) -> Int64 {
        free + min(inactive, max(0, fileBacked - speculative))
    }

    static func estimatedAvailableBytes() -> Int64? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let result = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let pages = estimatedPages(free: Int64(stats.free_count), inactive: Int64(stats.inactive_count),
                                   fileBacked: Int64(stats.external_page_count), speculative: Int64(stats.speculative_count))
        return pages * Int64(vm_kernel_page_size)
    }

    static func capacity(limitMiB: Int, free: Int64?, reserved: Int64,
                         physical: UInt64 = ProcessInfo.processInfo.physicalMemory,
                         pressure: Bool) -> Int64 {
        let headroom = min(4096 * mib, max(1024 * mib, Int64(physical / 12)))
        guard !pressure, let free, free > headroom,
              limitMiB == -1 || (limitMiB >= 128 && limitMiB <= Int(physical >> 20)) else { return 0 }
        let ceiling = limitMiB == -1 ? automaticLimit(physical: physical) : Int64(limitMiB) * mib
        // At most 40% of estimated availability, shared across all reservations.
        return max(0, min(ceiling, free / 5 * 2, free - headroom) - reserved)
    }

    struct Plan {
        let bytes: Int64
        let stageInRAM: Bool
        let archiveInRAM: Bool
    }

    /// The streamed check only needs a bounded comparison buffer. For large
    /// inputs prefer a same-volume copy-on-write snapshot and keep the RAM
    /// filesystem for the archive. An archive near the limit may still fit
    /// after compression, so allow one bounded attempt at the ceiling.
    static func plan(bytes: Int64, entries: Int, capacity: Int64,
                     canClone: Bool, fullReadback: Bool) -> Plan? {
        let room = max(0, capacity) / mib * mib
        guard room >= 64 * mib, bytes >= 0, bytes <= room, bytes <= Int64.max / 4,
              entries > 0, entries <= 100_000 else { return nil }
        func rounded(_ n: Int64) -> Int64 { max(64 * mib, (n + mib - 1) / mib * mib) }
        let tree = bytes + Int64(entries) * 8192
        let archive = bytes + bytes / 100 + Int64(entries) * 4096 + 32 * mib
        let restore = fullReadback ? tree + bytes / 100 + 64 * mib : 0
        let complete = rounded(tree + archive + restore)
        if complete <= room && (!canClone || bytes <= 64 * mib) {
            return Plan(bytes: complete, stageInRAM: true, archiveInRAM: true)
        }
        if !canClone {
            // Avoid a full staging write on filesystems without copy-on-write.
            // The checked pending archive is renamed in place on the output disk.
            let input = rounded(tree + 24 * mib)
            if input <= room {
                return Plan(bytes: input, stageInRAM: true, archiveInRAM: false)
            }
        }
        let withRestore = rounded(archive + restore)
        let request = withRestore <= room ? withRestore : min(room, rounded(archive))
        return Plan(bytes: request, stageInRAM: false, archiveInRAM: true)
    }
}

/// Managed RAM images give the official 7zz a seekable filesystem. Neither a device
/// argument nor a mount point is taken from an archive or user preference.
final class MemoryWorkspace {
    private final class Pool: @unchecked Sendable {
        private var reserved: Int64 = 0
        private let lock = NSLock()
        func available(limit: Int, free: Int64?) -> Int64 {
            lock.withLock {
                WorkspaceBudget.capacity(limitMiB: limit, free: free, reserved: reserved,
                                         pressure: MemoryPressure.shared.constrained)
            }
        }
        func acquire(_ bytes: Int64, limit: Int) -> Bool {
            lock.withLock {
                let room = WorkspaceBudget.capacity(limitMiB: limit, free: WorkspaceBudget.estimatedAvailableBytes(),
                                                    reserved: reserved, pressure: MemoryPressure.shared.constrained)
                guard bytes <= room else { return false }
                reserved += bytes
                return true
            }
        }
        func release(_ bytes: Int64) { lock.withLock { reserved -= bytes } }
    }
    private static let pool = Pool()
    private static let hdi = "/usr/bin/hdiutil"
    private static let mountName = ".memory-7z"
    private let disk: String
    private let image: String
    private let bytes: Int64
    let url: URL
    private var released = false

    private init(disk: String, image: String, bytes: Int64, url: URL) {
        self.disk = disk
        self.image = image
        self.bytes = bytes
        self.url = url
    }

    private static func run(_ path: String, _ args: [String]) -> Data? {
        let proc = Process(), pipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        proc.standardInput = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return proc.terminationReason == .exit && proc.terminationStatus == 0 ? data : nil
    }

    private static func plist(_ args: [String]) -> [String: Any]? {
        guard let data = run(hdi, args) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
    }

    private static func matches(_ disk: String, image: String) -> Bool {
        guard let images = plist(["info", "-plist"])?["images"] as? [[String: Any]] else { return false }
        return images.contains { item in
            guard item["image-path"] as? String == image,
                  let entities = item["system-entities"] as? [[String: Any]], entities.count == 1 else { return false }
            return entities[0]["dev-entry"] as? String == disk
        }
    }

    private static func volumeName(for root: URL) -> String {
        "7Z-" + root.lastPathComponent.dropFirst(4).prefix(16)
    }

    static func available(limit: Int, free: Int64?) -> Int64 {
        pool.available(limit: limit, free: free)
    }

    static func create(in root: URL, bytes: Int64, limit: Int) -> MemoryWorkspace? {
        let mount = root.appendingPathComponent(mountName, isDirectory: true)
        var parent = stat()
        guard root.lastPathComponent.hasPrefix(".7z_"),
              UUID(uuidString: String(root.lastPathComponent.dropFirst(4))) != nil,
              bytes > 0, lstat(root.path, &parent) == 0, parent.st_uid == geteuid(),
              parent.st_mode & S_IFMT == S_IFDIR, parent.st_mode & 0o077 == 0,
              pool.acquire(bytes, limit: limit) else { return nil }
        let image = "ram://\(bytes / 512)"
        guard mkdir(mount.path, 0o700) == 0,
              let entities = plist(["attach", "-nomount", "-nobrowse", "-nokernel", "-plist", image])?["system-entities"] as? [[String: Any]],
              entities.count == 1, let disk = entities[0]["dev-entry"] as? String,
              disk.range(of: #"^/dev/disk[1-9][0-9]*$"#, options: .regularExpression) != nil else {
            pool.release(bytes)
            return nil
        }
        let workspace = MemoryWorkspace(disk: disk, image: image, bytes: bytes, url: mount)
        // Pin the just-created device while checking the OS image registry and formatting.
        // Only accept the single whole device returned for this exact ram:// allocation.
        let pin = open(disk, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard pin >= 0 else { workspace.closeVolume(); return nil }
        let formatted = matches(disk, image: image) &&
            run("/sbin/newfs_hfs", ["-s", "-v", volumeName(for: root), "-M", "700", disk]) != nil
        close(pin)
        var mounted = stat()
        guard formatted, matches(disk, image: image),
              run("/usr/sbin/diskutil", ["mount", "nobrowse", "-mountOptions", "owners,nosuid,nodev,noexec",
                                        "-mountPoint", mount.path, disk]) != nil,
              lstat(mount.path, &mounted) == 0, mounted.st_dev != parent.st_dev,
              mounted.st_uid == geteuid(), mounted.st_mode & 0o077 == 0 else {
            workspace.closeVolume()
            return nil
        }
        return workspace
    }

    func closeVolume() {
        guard !released else { return }
        released = true
        defer {
            // A busy mount still consumes the budget. Never force-unmount it.
            if Self.safeToRemove(url.deletingLastPathComponent()) { Self.pool.release(bytes) }
        }
        for _ in 0..<3 {
            guard Self.matches(disk, image: image) else { return }
            if Self.run(Self.hdi, ["detach", disk]) != nil { return }
            Thread.sleep(forTimeInterval: 0.15)
        }
    }

    /// Called only after the original process has exited and WorkspaceLease has
    /// authenticated the private parent. Never detach an unrelated mount.
    static func recover(_ root: URL) -> Bool {
        if safeToRemove(root) { return true }
        let mount = root.appendingPathComponent(mountName, isDirectory: true)
        guard let values = try? mount.resourceValues(forKeys: [.volumeNameKey]),
              values.volumeName == volumeName(for: root),
              let images = plist(["info", "-plist"])?["images"] as? [[String: Any]] else { return false }
        for item in images {
            guard let image = item["image-path"] as? String, image.hasPrefix("ram://"),
                  let entities = item["system-entities"] as? [[String: Any]], entities.count == 1,
                  let path = entities[0]["mount-point"] as? String,
                  URL(fileURLWithPath: path).resolvingSymlinksInPath().path == mount.resolvingSymlinksInPath().path,
                  let disk = entities[0]["dev-entry"] as? String, matches(disk, image: image) else { continue }
            return run(hdi, ["detach", disk]) != nil && safeToRemove(root)
        }
        return false
    }

    /// Do not recursively remove a workspace while it contains a mounted volume.
    static func safeToRemove(_ root: URL) -> Bool {
        let mount = root.appendingPathComponent(mountName, isDirectory: true)
        var parent = stat(), child = stat()
        guard lstat(root.path, &parent) == 0 else { return false }
        guard lstat(mount.path, &child) == 0 else { return errno == ENOENT }
        return parent.st_dev == child.st_dev
    }
}
