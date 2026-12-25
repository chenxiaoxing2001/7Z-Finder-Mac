import Foundation

/// Resource policy for compressing very large files reliably.
///
/// 7-Zip level 5 uses LZMA2 with a 32 MiB dictionary. Each compression thread can reserve
/// several hundred MiB, and the console tool scales its thread count with the input size.
/// On machines with less RAM the default can exhaust memory when large jobs run at the same
/// time. Large jobs are therefore scheduled alone and the thread count is capped to a budget.
enum CompressionPolicy {
    /// Inputs at or above this size run exclusively in the scheduler.
    static let exclusiveJobBytes: Int64 = 4 * 1024 * 1024 * 1024
    /// Conservative peak memory attributable to one level-5 LZMA2 compression thread.
    static let bytesPerThread: UInt64 = 384 * 1024 * 1024
    /// Fixed headroom added to readback space estimates.
    static let readbackFixedOverhead: Int64 = 64 * 1024 * 1024

    /// Compression tasks at or above the threshold do not share worker slots with other
    /// jobs. This bounds peak memory and temporary archive usage while a huge job runs.
    static func isExclusive(mode: CompressionMode, totalBytes: Int64) -> Bool {
        if mode == .extract { return false }
        return mode == .trashSource || totalBytes >= exclusiveJobBytes
    }

    /// Number of `-mmt` threads for a level-5 7zz compression.
    ///
    /// Uses the same upper bound as before (half the cores, at most 8) but also keeps one
    /// job inside roughly a fifth of physical memory. On 8 GiB Macs this reduces a huge
    /// job from 8 to 4 threads; on 16 GiB and larger machines the existing limit applies.
    static func threadCount(totalBytes: Int64,
                            cores: Int = ProcessInfo.processInfo.activeProcessorCount,
                            memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Int {
        let hardwareLimit = max(1, min(8, cores / 2))
        let perJobBudget = memory / 5
        let memoryLimit = max(1, Int(perJobBudget / bytesPerThread))
        return max(1, min(hardwareLimit, memoryLimit))
    }

    /// Per-job ceiling for the staged-file comparison buffer. The archive byte
    /// stream is consumed directly from the process pipe and never accumulated.
    static func readbackBufferBytes(memory: UInt64 = ProcessInfo.processInfo.physicalMemory,
                                    constrained: Bool = false) -> Int {
        if constrained { return 256 * 1024 }
        let gib = memory >> 30
        let mib = gib >= 64 ? 8 : gib >= 32 ? 4 : gib >= 16 ? 2 : 1
        return mib * 1024 * 1024
    }

    /// Worst-case temporary space needed to extract a readback copy for verification.
    /// The archive itself may be incompressible, so the full logical input size plus a
    /// small safety margin is reserved instead of assuming a compression ratio.
    static func readbackRequiredBytes(for totalBytes: Int64) -> Int64 {
        let (base, overflow) = totalBytes.addingReportingOverflow(readbackFixedOverhead)
        if overflow { return Int64.max }
        let (withMargin, marginOverflow) = base.addingReportingOverflow(totalBytes / 100)
        return marginOverflow ? Int64.max : withMargin
    }

    /// Clamped addition used when summing source sizes for scheduling and space estimates.
    static func saturatedSum(_ values: [Int64]) -> Int64 {
        var total: Int64 = 0
        for value in values {
            let (sum, overflow) = total.addingReportingOverflow(max(0, value))
            if overflow { return Int64.max }
            total = sum
        }
        return total
    }
}
