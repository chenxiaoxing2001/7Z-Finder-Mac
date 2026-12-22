import Foundation
import CoreGraphics

extension CompressionJob {
    // Each archive extracts independently. Multiple inputs to compression form one archive.
    var independentTasks: [CompressionJob] {
        guard mode == .extract, itemPaths.count > 1 else { return [self] }
        var seen = Set<String>()
        return itemPaths.filter { seen.insert($0).inserted }.map {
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

    init(_ job: CompressionJob) {
        id = job.id
        mode = job.mode
        source = job.itemPaths.first ?? ""
        name = job.itemPaths.count > 1 ? "归档.7z · \(job.itemPaths.count) 项" : (source as NSString).lastPathComponent
    }

    var finished: Bool {
        switch phase {
        case .completed, .failed, .skipped: return true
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
        case .waitingForPassword: return "等待密码"
        case .skipped: return "已跳过"
        case .preparing: return "准备中"
        case .staging: return "整理中"
        case .compressing: return "压缩中"
        case .extracting: return "解压中"
        case .verifying(_, let detail): return detail.contains("回读") ? "回读中" : "校验中"
        case .trashing: return "移至废纸篓"
        case .completed(_, let count, let extract): return count > 0 ? "已清理 \(count) 项" : (extract ? "解压完成" : "压缩完成")
        case .failed: return "处理失败"
        }
    }

    var progress: Double? {
        switch phase {
        case .idle, .waitingForPassword, .skipped: return 0
        case .compressing(let value, _), .extracting(let value, _), .verifying(let value, _):
            return value > 0 ? min(value, 1) : nil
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
