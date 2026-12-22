import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let outputPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/AppIcon.icns"
let masterPath: String = {
    if CommandLine.arguments.count > 2 {
        return CommandLine.arguments[2]
    }
    let outputURL = URL(fileURLWithPath: outputPath)
    return outputURL.deletingLastPathComponent().appendingPathComponent("AppIconMaster.png").path
}()

guard let sourceImage = NSImage(contentsOfFile: masterPath) else {
    fputs("Error: Failed to load master icon image at \(masterPath)\n", stderr)
    exit(1)
}

func renderPNGData(from image: NSImage, size: Int) throws -> Data {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "GenIcon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGContext"])
    }

    ctx.interpolationQuality = .high
    let targetRect = CGRect(x: 0, y: 0, width: size, height: size)

    guard let cgSrc = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        throw NSError(domain: "GenIcon", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to extract CGImage"])
    }
    ctx.draw(cgSrc, in: targetRect)

    guard let outCG = ctx.makeImage() else {
        throw NSError(domain: "GenIcon", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to create output CGImage"])
    }

    let mutableData = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "GenIcon", code: 4, userInfo: [NSLocalizedDescriptionKey: "Failed to create PNG destination"])
    }
    CGImageDestinationAddImage(dest, outCG, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "GenIcon", code: 5, userInfo: [NSLocalizedDescriptionKey: "Failed to finalize PNG"])
    }
    return mutableData as Data
}

// Direct ICNS container writer (zero dependency on iconutil)
let icnsEntries: [(String, Int)] = [
    ("icp4", 16),
    ("icp5", 32),
    ("icp6", 64),
    ("ic07", 128),
    ("ic08", 256),
    ("ic09", 512),
    ("ic10", 1024),
    ("ic11", 32),
    ("ic12", 64),
    ("ic13", 256),
    ("ic14", 512)
]

func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

var body = Data()
var pngCache: [Int: Data] = [:]

for (tag, size) in icnsEntries {
    let pngData: Data
    if let cached = pngCache[size] {
        pngData = cached
    } else {
        pngData = try renderPNGData(from: sourceImage, size: size)
        pngCache[size] = pngData
    }
    body.append(contentsOf: tag.utf8)
    appendUInt32BE(&body, UInt32(8 + pngData.count))
    body.append(pngData)
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
appendUInt32BE(&icns, UInt32(8 + body.count))
icns.append(body)

let outURL = URL(fileURLWithPath: outputPath)
try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try icns.write(to: outURL, options: .atomic)
print("Generated icon from \(masterPath): \(outputPath) (\(icns.count) bytes)")
