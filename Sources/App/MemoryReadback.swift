import Darwin
import Foundation

/// For newly created 7z archives only. Verify the directory records first, then
/// split the raw stdout stream at the verified file boundaries. All paths used
/// for local reads originate in the private staging manifest.
final class MemoryReadback {
    struct Unsupported: Error {}
    private struct Item {
        let path: String
        let size: Int64
        let folder: Bool
    }
    private let input: URL
    private var expected = [String: Item]()
    private var ordered = [Item]()
    private var pathBudget = 16 * 1024 * 1024
    private var line = Data()
    private var path: String?
    private var size: Int64?
    private var folder: Bool?
    private var index = 0
    private var fd: Int32 = -1
    private var remaining: Int64 = 0
    private var buffer = [UInt8]()
    private var offset = 0
    private var valid = 0
    private(set) var processed: Int64 = 0
    private(set) var total: Int64 = 0
    private let mismatch = CompressionEngineError.verificationFailed("归档清单或回读数据与暂存内容不一致。")

    init(input: URL) { self.input = input }
    deinit { if fd >= 0 { close(fd) } }

    /// Fall back before streaming for names the line-oriented listing cannot
    /// represent, links, or very large indexes. Never fall back on a byte mismatch.
    func include(_ name: String, folder: Bool, size: Int64) -> Bool {
        pathBudget -= name.utf8.count
        guard expected.count < 100_000, pathBudget >= 0, !name.isEmpty,
              !name.contains(where: { $0.isNewline }), !name.contains("\\"),
              expected[name] == nil else { return false }
        expected[name] = Item(path: name, size: folder ? 0 : size, folder: folder)
        return true
    }

    func listing(_ bytes: UnsafeRawBufferPointer) throws {
        var start = 0
        for i in bytes.indices where bytes[i] == 10 {
            line.append(contentsOf: bytes[start..<i])
            try parseLine()
            start = i + 1
        }
        line.append(contentsOf: bytes[start...])
        if line.count > 65536 { throw Unsupported() }
    }

    private func parseLine() throws {
        defer { line.removeAll(keepingCapacity: true) }
        if line.last == 13 { line.removeLast() }
        guard let text = String(data: line, encoding: .utf8) else { throw Unsupported() }
        if text.isEmpty {
            try finishRecord()
        } else if text.hasPrefix("Path = ") {
            guard path == nil else { throw mismatch }
            path = String(text.dropFirst(7))
        } else if text.hasPrefix("Size = ") {
            guard size == nil, let n = Int64(text.dropFirst(7)), n >= 0 else { throw mismatch }
            size = n
        } else if text.hasPrefix("Attributes = ") {
            guard folder == nil else { throw mismatch }
            let flags = text.dropFirst(13).split(separator: " ")
            guard let mode = flags.last?.first, mode == "-" || mode == "d" else { throw Unsupported() }
            folder = mode == "d"
        }
    }

    private func finishRecord() throws {
        if path == nil && size == nil && folder == nil { return }
        guard let path, let size, let folder else { throw Unsupported() }
        guard let item = expected.removeValue(forKey: path),
              item.size == size, item.folder == folder else { throw mismatch }
        if size > 0 {
            let (sum, overflow) = total.addingReportingOverflow(size)
            guard !overflow else { throw mismatch }
            total = sum
            ordered.append(item)
        }
        self.path = nil
        self.size = nil
        self.folder = nil
    }

    func finishListing() throws {
        if !line.isEmpty { try parseLine() }
        try finishRecord()
        guard expected.isEmpty else { throw mismatch }
        expected.removeAll(keepingCapacity: false)
    }

    private func refill() throws {
        if fd < 0 {
            guard index < ordered.count else { throw mismatch }
            let item = ordered[index]
            let file = input.appendingPathComponent(item.path, isDirectory: false)
            fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            var st = stat()
            guard fd >= 0, fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
                  st.st_size == item.size else { throw mismatch }
            remaining = item.size
            index += 1
        }
        let cap = CompressionPolicy.readbackBufferBytes(constrained: MemoryPressure.shared.constrained)
        let count = Int(min(remaining, Int64(cap)))
        if buffer.count > cap || buffer.count < count {
            buffer = [UInt8](repeating: 0, count: cap)
        }
        repeat {
            valid = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, count) }
        } while valid < 0 && errno == EINTR
        guard valid > 0 else { throw mismatch }
        offset = 0
        remaining -= Int64(valid)
        if remaining == 0 { close(fd); fd = -1 }
    }

    func compare(_ bytes: UnsafeRawBufferPointer) throws {
        var cursor = 0
        while cursor < bytes.count {
            if offset == valid { try refill() }
            let length = min(bytes.count - cursor, valid - offset)
            let equal = buffer.withUnsafeBytes {
                memcmp($0.baseAddress!.advanced(by: offset), bytes.baseAddress!.advanced(by: cursor), length) == 0
            }
            guard equal else { throw mismatch }
            cursor += length
            offset += length
            processed += Int64(length)
        }
    }

    func finish() throws {
        guard processed == total, index == ordered.count, offset == valid, remaining == 0 else { throw mismatch }
    }
}
