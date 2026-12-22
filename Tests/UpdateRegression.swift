import Foundation

// Hand-written HTML only. No requests, installation, or changes to user preferences.
@main
enum UpdateRegression {
    static let root = "https://github.com/ip7z/7zip/releases/download/"
    static let arm = root + "26.06/7z2606-mac.tar.xz"
    static let intel = root + "26.06/7z2606-mac-x64.tar.xz"
    static let apple = "macOS arm64 (Apple)"
    static let x64 = "macOS x86-64 (Intel)"

    static func row(_ link: String, _ system: String) -> String {
        """
        <TR>
          <TD class="Item"><A href="\(link)">Download</A></TD>
          <TD class="Item">.tar.xz</TD><TD class="Item">\(system)</TD>
        </TR>
        """
    }

    static func section(_ version: String, _ rows: String) -> String {
        """
        <P><B>Download 7-Zip \(version) (2026-11-06) for Windows</B>:</P>
        <TABLE cellspacing="1"><TR><TH>Link</TH><TH>Type</TH><TH>System</TH></TR>
        \(rows)
        </TABLE>
        """
    }

    static func check(_ condition: Bool, _ label: String) {
        guard condition else {
            FileHandle.standardError.write(Data("FAIL \(label)\n".utf8))
            exit(1)
        }
        print("PASS \(label)")
    }

    static func main() throws {
        let current = section("26.06",
            row(root + "26.06/7z2606-linux-arm64.tar.xz", "64-bit Linux arm64") +
            row(arm, apple) + row(intel, x64))
        let old = section("26.05", row(root + "26.05/7z2605-mac.tar.xz", apple))
        let preview = section("27.00 beta", row(root + "27.00/7z2700-mac.tar.xz", apple))
        let a = try OfficialUpdate.parse(current, arch: "arm64")
        let b = try OfficialUpdate.parse(current, arch: "x86_64")
        check(a.version == "26.06" && a.url.absoluteString == arm, "macOS Apple Silicon package")
        check(b.version == "26.06" && b.url.absoluteString == intel, "macOS Intel package")
        let stable = try OfficialUpdate.parse(preview + old + current, arch: "arm64")
        check(stable.version == "26.06" && stable.url.absoluteString == arm, "newest stable regardless of order")
        let renamed = "7zip-macOS_arm64-v27.12-release.tar.xz"
        let future = try OfficialUpdate.parse(section("27.12", row(root + "27.12/" + renamed, apple)) + current, arch: "arm64")
        check(future.version == "27.12" && future.url.lastPathComponent == renamed, "release link supplies the filename")
        let custom = OfficialUpdate.destination(selectedPath: "/tmp/自选目录/我的本地名字.xz")
        check(future.target(replacing: custom).path == "/tmp/自选目录/" + renamed, "use official name in chosen directory")
        let auto = future.target(replacing: OfficialUpdate.destination(selectedPath: ""))
        check(auto.lastPathComponent == renamed && auto.deletingLastPathComponent().lastPathComponent == "7z引擎",
              "use official name in default directory")
        let missing = section("26.06", row(intel, x64)) + old
        check((try? OfficialUpdate.parse(missing, arch: "arm64")) == nil, "no fallback to stale package")
        check((try? OfficialUpdate.parse("<html>Unavailable</html>", arch: "arm64")) == nil, "unexpected page")
        for (label, link) in [
            ("plain HTTP", arm.replacingOccurrences(of: "https:", with: "http:")),
            ("unrelated repository", arm.replacingOccurrences(of: "/ip7z/", with: "/other/")),
            ("different origin", arm.replacingOccurrences(of: "github.com", with: "github.com.example.invalid")),
            ("mismatched release", root + "26.04/7z2604-mac.tar.xz")
        ] {
            let page = section("26.06", row(link, apple))
            check((try? OfficialUpdate.parse(page, arch: "arm64")) == nil, "reject \(label)")
        }

        check(OfficialUpdate.compare(installed: "7-Zip (z) 26.06 (arm64)", latest: "26.06") == .orderedSame,
              "ignore banner and architecture")
        check(OfficialUpdate.compare(installed: "7-Zip (z) 26.09", latest: "26.10") == .orderedAscending,
              "numeric minor version")
        check(OfficialUpdate.compare(installed: "7-Zip (z) 27.00", latest: "26.99") == .orderedDescending,
              "prevent downgrade")
        check(OfficialUpdate.compare(installed: "", latest: "26.06") == nil, "missing installed version")
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let target = documents.appendingPathComponent("7z引擎", isDirectory: true)
        check(OfficialUpdate.destination(selectedPath: "").path == target.path, "Documents fallback")
        for path in ["/tmp/中文 目录/自选名 26.06.tar.xz", "/tmp/工具/7zz"] {
            check(OfficialUpdate.destination(selectedPath: path).path == path, "preserve exact path \(path)")
        }

        let official = URL(string: "https://www.7-zip.org/download.html")!
        let package = URL(string: arm)!
        let asset = URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/466446150/0ca83e0d-07c1-44cd-bc55-23ba0feca28d?sp=r")!
        check(!OfficialUpdate.allowsRedirect(from: official, to: package), "version lookup cannot leave official site")
        check(OfficialUpdate.allowsRedirect(from: package, to: asset), "official package asset redirect")
        for link in [
            "http://release-assets.githubusercontent.com/github-production-release-asset/466446150/0ca83e0d-07c1-44cd-bc55-23ba0feca28d",
            "https://release-assets.githubusercontent.com.example.invalid/github-production-release-asset/466446150/0ca83e0d-07c1-44cd-bc55-23ba0feca28d",
            "https://release-assets.githubusercontent.com/github-production-release-asset/123/0ca83e0d-07c1-44cd-bc55-23ba0feca28d",
            "https://example.invalid/file.tar.xz"
        ] {
            check(!OfficialUpdate.allowsRedirect(from: package, to: URL(string: link)!), "reject redirect to \(link)")
        }
    }
}
