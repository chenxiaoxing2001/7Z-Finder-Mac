import Foundation
import CoreGraphics

extension CompressionJob {
    // Each archive extracts independently. Multiple inputs to compression form one archive.
    var independentTasks: [CompressionJob] {
        guard mode == .extract else { return [self] }
        if itemPaths.count == 1, ArchiveName.firstPath(itemPaths[0]) == itemPaths[0] { return [self] }
        var seen = Set<String>()
        return itemPaths.map(ArchiveName.firstPath).filter { seen.insert($0).inserted }.map {
            CompressionJob(mode: .extract, itemPaths: [$0], clickPoint: clickPoint)
        }
    }
}

struct ProgressEntry: Identifiable, Equatable {
    let id: String
    let name: String
    let source: String
    let mode: CompressionMode
    var phase: CompressionHUDPhase = .idle

    var total: Int64 = 0
    var readback = false
    var outputs = [String]()
    var lastUpdate = Date()
    var started: Date?
    var speed: Double?
    var stopping = false
    private var sample: (Date, Double)? {
        get { sampleDate.map { ($0, sampleValue) } }
        set { sampleDate = newValue?.0; sampleValue = newValue?.1 ?? 0 }
    }
    private var sampleDate: Date?
    private var sampleValue = 0.0

    mutating func receive(_ event: CompressionHUDPhase) {
        switch event {
        case .plan(let bytes, let verify): total = bytes; readback = verify; return
        case .outputs(let paths, _): outputs = paths; return
        default: break
        }
        let now = Date()
        let old = stage
        phase = event
        lastUpdate = now
        if old != stage { sample = nil; speed = nil }
        if case .preparing = event, started == nil { started = now }
        if let fraction = dataFraction, total > 0 {
            if let (time, previous) = sample {
                let duration = now.timeIntervalSince(time)
                if duration > 0.25 && fraction > previous {
                    let current = (fraction - previous) * Double(total) / duration
                    speed = speed.map { 0.6 * $0 + 0.4 * current } ?? current
                    sample = (now, fraction)
                }
            } else { sample = (now, fraction) }
        }
    }

    var cancellable: Bool {
        if stopping || finished || phase == .waitingForPassword || phase == .finishing { return false }
        if case .trashing = phase { return false }
        return true
    }

    private var dataFraction: Double? {
        switch phase {
        case .compressing(let f, _), .extracting(let f, _): return min(1, max(0, f))
        default: return nil
        }
    }

    func status(at now: Date) -> String? {
        if stopping && !finished { return "正在安全停止…" }
        if !finished && !waiting && now.timeIntervalSince(lastUpdate) > 90 {
            return "仍在\(stage) · 暂无新进度，请检查磁盘或网络"
        }
        guard let fraction = dataFraction, total > 0 else { return nil }
        func size(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        var parts = ["约 \(size(fraction >= 1 ? total : Int64(Double(total) * fraction))) / \(size(total))"]
        if let speed, speed > 0, speed < Double(Int64.max), now.timeIntervalSince(lastUpdate) < 10 {
            parts.append(size(Int64(speed)) + "/s")
            let seconds = Double(total) * (1 - fraction) / speed
            if seconds < 864000 {
                let time = Int(ceil(seconds))
                parts.append(time < 60 ? "本阶段约 \(time) 秒" : "本阶段约 \(time / 60) 分 \(time % 60) 秒")
            }
        }
        return parts.joined(separator: " · ")
    }

    init(_ job: CompressionJob) {
        id = job.id
        mode = job.mode
        source = job.itemPaths.first ?? ""
        name = job.itemPaths.count > 1 ? "归档.7z · \(job.itemPaths.count) 项" : (source as NSString).lastPathComponent
    }

    var finished: Bool {
        switch phase {
        case .completed, .failed, .skipped, .cancelled: return true
        default: return false
        }
    }
    var waiting: Bool { phase == .idle || phase == .waitingForPassword }
    var label: String {
        if case .completed(let output, _, _) = phase { return output }
        return name
    }
    var stage: String {
        switch phase {
        case .idle: return mode == .extract ? "等待解压" : "等待压缩"
        case .cancelled: return "已取消"
        case .scanning: return "检查文件"
        case .finishing, .outputs: return "正在保存"
        case .plan: return "读取信息"
        case .waitingForPassword: return "等待密码"
        case .skipped: return "已跳过"
        case .preparing: return "准备中"
        case .staging: return "整理中"
        case .compressing(_, let detail):
            if detail.hasPrefix("内存压缩：") { return "内存压缩" }
            return detail.hasPrefix("磁盘写入：") ? "磁盘写入" : "压缩中"
        case .extracting: return "解压中"
        case .verifying(_, let detail):
            if detail.contains("内存") { return "内存回读" }
            return detail.contains("回读") ? "回读中" : "校验中"
        case .trashing: return "移至废纸篓"
        case .completed(_, let count, let extract): return count > 0 ? "已清理 \(count) 项" : (extract ? "解压完成" : "压缩完成")
        case .failed: return "处理失败"
        }
    }

    var progress: Double? {
        switch phase {
        case .idle, .waitingForPassword, .skipped, .cancelled: return 0
        case .compressing(let f, _): return f > 0 ? f * (readback ? 0.55 : 0.80) : nil
        case .extracting(let f, _): return f > 0 ? 0.98 * f : nil
        case .verifying(let f, _):
            let base = readback ? 0.55 : 0.80
            return base + f * (0.98 - base)
        case .finishing: return 0.98
        case .trashing: return 0.99
        case .completed, .failed: return 1
        default: return nil
        }
    }
}

struct ProgressLayout {
    static let rowHeight: CGFloat = 56
    static let chrome: CGFloat = 52
    let frame: CGRect
    let scrolls: Bool

    init(count: Int, titleWidth: CGFloat, available: CGRect, center: CGPoint? = nil) {
        let space = available.insetBy(dx: min(16, available.width / 12), dy: min(16, available.height / 12))
        let width = min(space.width, min(600, max(count > 1 ? 438 : 390, ceil(titleWidth) + 230)))
        let ideal = count <= 1 ? 64 : Self.chrome + CGFloat(count) * Self.rowHeight
        let rows = min(8, max(1, floor((space.height * 0.72 - Self.chrome) / Self.rowHeight)))
        let height = min(space.height, ideal, Self.chrome + rows * Self.rowHeight)
        let x = min(space.maxX - width, max(space.minX, round((center?.x ?? space.midX) - width / 2)))
        let y = min(space.maxY - height, max(space.minY, round((center?.y ?? space.midY) - height / 2)))
        frame = CGRect(x: x, y: y, width: width, height: height)
        scrolls = count > 1 && ideal > height
    }
}
