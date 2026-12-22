import Foundation

struct OfficialRelease: Sendable {
    let version: String
    let url: URL
    fileprivate init(version: String, url: URL) {
        self.version = version
        self.url = url
    }

    func target(replacing previous: URL) -> URL {
        let folder = previous.hasDirectoryPath ? previous : previous.deletingLastPathComponent()
        return folder.appendingPathComponent(url.lastPathComponent, isDirectory: false)
    }
}

enum OfficialUpdate {
    static let page = URL(string: "https://www.7-zip.org/download.html")!
    #if arch(arm64)
    static let architecture = "arm64"
    #else
    static let architecture = "x86_64"
    #endif

    enum Failure: LocalizedError {
        case invalidPage, missingPackage, forbidden, tooLarge, invalidArchive, http(Int)
        var errorDescription: String? {
            switch self {
            case .invalidPage: return "无法从 7-Zip 官网识别最新正式版，请稍后再试。"
            case .missingPackage: return "官网最新正式版未提供匹配本机的 macOS 包，已停止更新。"
            case .forbidden: return "下载地址不在官网允许的范围内，已停止。"
            case .tooLarge: return "官网返回的文件过大，已停止。"
            case .invalidArchive: return "下载的文件不是有效的 XZ 压缩包。"
            case .http(let code): return "官网请求失败（HTTP \(code)），请稍后重试。"
            }
        }
    }

    static func destination(selectedPath: String) -> URL {
        selectedPath.isEmpty ? AppConstants.defaultSevenZipDirectory : URL(fileURLWithPath: selectedPath, isDirectory: false)
    }

    private static func matches(_ pattern: String, in text: String) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    private static func number(_ text: String) -> [Int]? {
        let pattern = #"^\s*(?:7-Zip\s+(?:\([^)]{1,30}\)\s+)?)?(\d{1,3}\.\d{1,3}(?:\.\d{1,3})?)(?=\s|:|$)"#
        guard let m = matches(pattern, in: text).first, let r = Range(m.range(at: 1), in: text) else { return nil }
        var values = text[r].split(separator: ".").compactMap { Int($0) }
        guard values.count >= 2 else { return nil }
        if values.count == 2 { values.append(0) }
        return values
    }

    static func compare(installed: String, latest: String) -> ComparisonResult? {
        guard let lhs = number(installed), let rhs = number(latest) else { return nil }
        if lhs == rhs { return .orderedSame }
        return lhs.lexicographicallyPrecedes(rhs) ? .orderedAscending : .orderedDescending
    }

    // Use the newest stable heading, then only the macOS row in that section.
    // Never use an older table's package when the latest table is incomplete.
    static func parse(_ html: String, arch: String) throws -> OfficialRelease {
        guard ["arm64", "x86_64"].contains(arch) else { throw Failure.missingPackage }
        let headings = matches(#"\bDownload\s+7-Zip\s+([0-9]{1,3}\.[0-9]{2})(?![.\d])([^<\r\n]{0,180})"#, in: html)
        let source = html as NSString
        var best: (version: String, index: Int)?
        for (index, match) in headings.enumerated() {
            let rest = source.substring(with: match.range(at: 2))
            guard matches(#"\b(alpha|beta|rc\d*|preview|test|development|experimental)\b"#, in: rest).isEmpty else { continue }
            let version = source.substring(with: match.range(at: 1))
            if let previous = best, compare(installed: previous.version, latest: version) != .orderedAscending { continue }
            best = (version, index)
        }
        guard let best else { throw Failure.invalidPage }
        let start = NSMaxRange(headings[best.index].range)
        let end = best.index + 1 < headings.count ? headings[best.index + 1].range.location : source.length
        let section = source.substring(with: NSRange(location: start, length: end - start))
        let version = best.version
        let rows = matches(#"<tr\b[^>]*>(.*?)</tr\s*>"#, in: section)
        for row in rows {
            let raw = (section as NSString).substring(with: row.range(at: 1))
            let label = raw.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
                .replacingOccurrences(of: "&nbsp;", with: " ").lowercased()
            guard label.contains("macos") else { continue }
            let arm = label.contains("arm64")
            let intel = label.contains("x86-64") || label.contains("x86_64") || label.contains("x64")
            guard arch == "arm64" ? arm : intel else { continue }
            guard let href = matches(#"<a\b[^>]*?\shref\s*=\s*["']([^"']+)["']"#, in: raw).first else { continue }
            let link = (raw as NSString).substring(with: href.range(at: 1))
            guard let url = URL(string: link, relativeTo: page)?.absoluteURL else { continue }
            let filename = url.lastPathComponent
            guard isPackageName(filename) else { continue }
            // The actual basename comes from the architecture row, not the local filename
            // or a numeric version template. Cross-check the release tag when present.
            let github = "https://github.com/ip7z/7zip/releases/download/"
            let approved = [
                github + version + "/" + filename, github + "v" + version + "/" + filename,
                "https://www.7-zip.org/a/" + filename, "https://7-zip.org/a/" + filename
            ]
            guard approved.contains(url.absoluteString) else { continue }
            if let tag = matches(#"^7z([0-9]{3,5})-mac(?:-x64)?\.tar\.xz$"#, in: filename).first,
               (filename as NSString).substring(with: tag.range(at: 1)) != version.replacingOccurrences(of: ".", with: "") { continue }
            return OfficialRelease(version: version, url: url)
        }
        throw Failure.missingPackage
    }

    private static func isPackageName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._+-]{0,155}\.(xz|txz)$"#, options: .regularExpression) != nil
    }

    static func allowsRedirect(from: URL, to: URL) -> Bool {
        guard to.scheme == "https", to.user == nil, to.password == nil, to.port == nil, to.fragment == nil else { return false }
        let pages = [page.absoluteString, "https://7-zip.org/download.html"]
        if pages.contains(from.absoluteString) { return pages.contains(to.absoluteString) }
        // The official release assets have a time-limited, signed CDN URL.
        guard isPackageName(from.lastPathComponent),
              from.absoluteString.range(of: #"^https://github\.com/ip7z/7zip/releases/download/v?[0-9]{1,3}\.[0-9]{2}/[A-Za-z0-9._+-]+$"#, options: .regularExpression) != nil,
              to.host == "release-assets.githubusercontent.com",
              to.path.hasPrefix("/github-production-release-asset/466446150/"),
              UUID(uuidString: to.lastPathComponent) != nil,
              to.path == "/github-production-release-asset/466446150/" + to.lastPathComponent else { return false }
        return true
    }

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            guard let from = response.url, let to = request.url, allowsRedirect(from: from, to: to)
            else { completionHandler(nil); return }
            completionHandler(request)
        }
    }

    private static func fetch(_ url: URL, limit: Int, progress: (@Sendable (Int, Int?) -> Void)? = nil) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 120
        let session = URLSession(configuration: config, delegate: RedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, let final = http.url,
              final == url || allowsRedirect(from: url, to: final) else { throw Failure.forbidden }
        if (300..<400).contains(http.statusCode) { throw Failure.forbidden }
        guard http.statusCode == 200 else { throw Failure.http(http.statusCode) }
        let length = http.expectedContentLength
        guard length <= limit else { throw Failure.tooLarge }
        let total = length > 0 ? Int(length) : nil
        var data = Data()
        data.reserveCapacity(total ?? 32768)
        for try await byte in bytes {
            guard data.count < limit else { throw Failure.tooLarge }
            data.append(byte)
            if data.count % 65536 == 0 {
                try Task.checkCancellation()
                progress?(data.count, total)
            }
        }
        try Task.checkCancellation()
        progress?(data.count, total)
        return data
    }

    static func check() async throws -> OfficialRelease {
        let data = try await fetch(page, limit: 1024 * 1024)
        guard let html = String(data: data, encoding: .utf8) else { throw Failure.invalidPage }
        return try parse(html, arch: architecture)
    }

    static func download(_ release: OfficialRelease, progress: @escaping @Sendable (Int, Int?) -> Void) async throws -> Data {
        let data = try await fetch(release.url, limit: 64 * 1024 * 1024, progress: progress)
        guard data.starts(with: [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00]) else { throw Failure.invalidArchive }
        return data
    }
}
