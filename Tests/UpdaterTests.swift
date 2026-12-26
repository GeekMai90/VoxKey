/**
 * [INPUT]: Sources/VoxKey/Services/Updater.swift 与临时目录内构建的模拟二进制、DMG 与 URLProtocol 响应
 * [OUTPUT]: 覆盖 8 项安全、回滚、helper 边界、分架构安装包、独立摘要、Mach-O 部署目标与生产路径回归场景的自动化断言结果
 * [POS]: 定时器测试以注入时钟与真实回调核对重调度；在隔离临时目录与独立 UserDefaults suite 中运行，不触碰已安装应用与用户目录
 * [PROTOCOL]: 变更时更新此头部，然后检查 AGENTS.md
 */
import CryptoKit
import Darwin
import Foundation
import Security

private final class MockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    static var redirectTo: URL?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if let target = Self.redirectTo {
            Self.redirectTo = nil
            let resp = HTTPURLResponse(
                url: request.url!,
                statusCode: 302,
                httpVersion: nil,
                headerFields: ["Location": target.absoluteString]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: resp)
            return
        }
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private var passedCount = 0
private var failedMessages = [String]()

private func expect(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #file, line: UInt = #line) {
    if condition() {
        passedCount += 1
    } else {
        let entry = "FAIL [\(file):\(line)] \(message)"
        failedMessages.append(entry)
        fputs(entry + "\n", stderr)
    }
}

private func runCmd(_ path: String, _ args: [String]) -> Int32 {
    Updater.runProcess(path, args).status
}

private func makeIsolatedDefaults() -> (UserDefaults, String) {
    let suite = "com.geekmai.VoxKey.test.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return (defaults, suite)
}

private func makeMockSessionConfig() -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockURLProtocol.self]
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.urlCache = nil
    return config
}

private func makeTinyExecutable(at url: URL, target: String) throws {
    let srcURL = url.deletingLastPathComponent().appendingPathComponent("tiny-\(UUID().uuidString).c")
    let code = "int main(void) { return 0; }\n"
    try code.write(to: srcURL, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: srcURL) }
    let rc = runCmd("/usr/bin/clang", ["-target", target, srcURL.path, "-o", url.path])
    guard rc == 0 else {
        throw NSError(domain: "TestBuild", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "clang failed for \(target)"])
    }
}

private func makeSignedTestApp(
    at appURL: URL,
    bundleID: String = "com.geekmai.VoxKey",
    version: String = "0.8.0",
    minOS: String = "14.0",
    minOSByArch: [String: String]? = nil,
    machOMinOS: String? = nil,
    archs: [HostArchitecture] = [.arm64, .x86_64],
    signIdentity: String? = "-",
    cBody: String = "int main(void) { return 0; }\n"
) throws {
    let fm = FileManager.default
    let macosDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
    try fm.createDirectory(at: macosDir, withIntermediateDirectories: true)
    var archDictXML = ""
    if let minOSByArch, !minOSByArch.isEmpty {
        let entries = minOSByArch.keys.sorted().map { "<key>\($0)</key><string>\(minOSByArch[$0]!)</string>" }.joined()
        archDictXML = "<key>LSMinimumSystemVersionByArchitecture</key><dict>\(entries)</dict>"
    }
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict>
    <key>CFBundleExecutable</key><string>VoxKey</string>
    <key>CFBundleIdentifier</key><string>\(bundleID)</string>
    <key>CFBundleName</key><string>VoxKey</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>\(version)</string>
    <key>CFBundleVersion</key><string>11</string>
    <key>LSMinimumSystemVersion</key><string>\(minOS)</string>
    \(archDictXML)
    </dict></plist>
    """
    try plist.write(to: appURL.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)

    func buildTiny(_ url: URL, _ target: String) throws {
        let srcURL = url.deletingLastPathComponent().appendingPathComponent("tiny-\(UUID().uuidString).c")
        try cBody.write(to: srcURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: srcURL) }
        let rc = runCmd("/usr/bin/clang", ["-target", target, srcURL.path, "-o", url.path])
        guard rc == 0 else {
            throw NSError(domain: "TestBuild", code: Int(rc), userInfo: [NSLocalizedDescriptionKey: "clang failed for \(target)"])
        }
    }

    let deployOS = machOMinOS ?? "14.0"
    let execURL = macosDir.appendingPathComponent("VoxKey")
    if archs.count == 1 {
        let target = archs[0] == .arm64 ? "arm64-apple-macos\(deployOS)" : "x86_64-apple-macos\(deployOS)"
        try buildTiny(execURL, target)
    } else {
        let armURL = macosDir.appendingPathComponent("VoxKey.arm64")
        let x64URL = macosDir.appendingPathComponent("VoxKey.x86_64")
        try buildTiny(armURL, "arm64-apple-macos\(deployOS)")
        try buildTiny(x64URL, "x86_64-apple-macos\(deployOS)")
        let lipoRC = runCmd("/usr/bin/lipo", ["-create", armURL.path, x64URL.path, "-output", execURL.path])
        try? fm.removeItem(at: armURL)
        try? fm.removeItem(at: x64URL)
        guard lipoRC == 0 else { throw NSError(domain: "TestBuild", code: Int(lipoRC)) }
    }

    if let signIdentity {
        let rc = runCmd("/usr/bin/codesign", ["--force", "--sign", signIdentity, appURL.path])
        guard rc == 0 else { throw NSError(domain: "TestBuild", code: Int(rc)) }
    }
}

private func makeDMG(containing appURL: URL, at dmgURL: URL, appNameInDMG: String? = nil) throws {
    let staging = dmgURL.deletingLastPathComponent().appendingPathComponent("dmg-src-\(UUID().uuidString)", isDirectory: true)
    let fm = FileManager.default
    try fm.createDirectory(at: staging, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: staging) }
    let destName = appNameInDMG ?? appURL.lastPathComponent
    guard runCmd("/usr/bin/ditto", [appURL.path, staging.appendingPathComponent(destName).path]) == 0 else {
        throw NSError(domain: "TestBuild", code: 10)
    }
    let volName = "VoxKeyTest-\(UUID().uuidString.prefix(8))"
    guard runCmd("/usr/bin/hdiutil", ["create", "-volname", volName, "-srcfolder", staging.path, "-ov", "-format", "UDZO", dmgURL.path]) == 0 else {
        throw NSError(domain: "TestBuild", code: 11)
    }
}

private func makeSignedManifest(
    privateKey: Curve25519.Signing.PrivateKey,
    version: String,
    assetName: String,
    sha256: String,
    architectures: [String],
    minSystemVersion: String?,
    appCDHash: String? = nil
) throws -> SignedReleaseManifest {
    let unsigned = SignedReleaseManifest(
        version: version,
        assetName: assetName,
        sha256: sha256,
        architectures: architectures,
        minSystemVersion: minSystemVersion,
        signature: "",
        appCDHash: appCDHash
    )
    let sig = try privateKey.signature(for: unsigned.canonicalPayload)
    return SignedReleaseManifest(
        version: version,
        assetName: assetName,
        sha256: sha256,
        architectures: architectures,
        minSystemVersion: minSystemVersion,
        signature: sig.base64EncodedString(),
        appCDHash: appCDHash
    )
}

@main
struct UpdaterTestRunner {
    static func main() async {
        let rootTemp = FileManager.default.temporaryDirectory
            .appendingPathComponent("VoxKey-Tests-\(UUID().uuidString)", isDirectory: true)
        try! FileManager.default.createDirectory(at: rootTemp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootTemp) }

        testIssue5_StrictVersionParsing()
        await testIssue5_LastCheckAndRedirectBlocking()
        testIssue7_OfficialReleaseURLRestrictions()
        testIssue4_AssetSelectionAndMachOAndMinOS(rootTemp: rootTemp)
        testIssue3_SafeFilenamesUniqueDownloadsAndVerifiedAppFolder(rootTemp: rootTemp)
        await testIssue1_PublisherTrustStagedVerificationAndInstallCapability(rootTemp: rootTemp)
        testIssue2_AtomicSwapProbeScenariosAndUnsupportedFS(rootTemp: rootTemp)
        testIssue8_ProcessIdentityAndHelperBoundaries(rootTemp: rootTemp)

        print("UpdaterTests finished: \(passedCount) passed, \(failedMessages.count) failed")
        if !failedMessages.isEmpty {
            exit(1)
        }
    }

    // --- 问题 5：严格版本解析（含前导零与段数上限） ---
    static func testIssue5_StrictVersionParsing() {
        let invalid = [
            "", " ", "v", "V", "v0..8.0", ".1.0", "1.0.", "1..2", "0.8.0.",
            "vv0.8.0", "+1.0.0", "-1.0.0", "1.a.0", "1. 0.0",
            "1.0.0-", "1.0.0-alpha..1", "1.0.0+", "1.0.0+build..1", "1.0.0-beta+",
            "01.2.3", "1.02.3", "1.2.3.4.5"
        ]
        for text in invalid {
            expect(AppVersion(text) == nil, "Malformed version must be rejected: '\(text)'")
        }

        expect(AppVersion("0.7.0") != nil, "0.7.0 valid")
        expect(AppVersion("v0.8.0") == AppVersion("0.8.0"), "v prefix stripped")
        expect(AppVersion("0.10.0")! > AppVersion("0.7.0")!, "0.10.0 > 0.7.0")
        expect(AppVersion("0.8.0-beta.1")! < AppVersion("0.8.0")!, "prerelease < stable")
        expect(AppVersion("0.8.0-beta.2")! < AppVersion("0.8.0-beta.10")!, "numeric prerelease compare")
        expect(AppVersion("14.0") == AppVersion("14.0.0"), "trailing zero equality")
    }

    // --- 问题 5 & 7：有效检查时间与请求阶段拦截非法重定向 ---
    static func testIssue5_LastCheckAndRedirectBlocking() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        var fakeNow: TimeInterval = 1_700_000_000
        var env = Updater.Environment.live
        env.defaults = defaults
        env.currentVersion = { AppVersion("0.7.0")! }
        env.sessionConfiguration = makeMockSessionConfig
        env.postDistributedNotifications = false
        env.now = { fakeNow }

        func mockJSON(_ json: String, status: Int = 200) {
            MockURLProtocol.handler = { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
                return (resp, Data(json.utf8))
            }
        }

        // 1) prerelease = true -> 拒绝且不写 lastCheck
        mockJSON("""
        {"tag_name":"v0.8.0","name":"v0.8.0","html_url":"https://github.com/GeekMai90/VoxKey/releases/tag/v0.8.0","body":"","draft":false,"prerelease":true,"assets":[]}
        """)
        do {
            _ = try await Updater.checkForUpdates(env: env)
            expect(false, "prerelease should throw")
        } catch {
            expect(defaults.double(forKey: Updater.lastCheckKey) == 0, "prerelease must NOT update lastCheck")
        }

        // 2) 畸形版本 v0..8.0 -> 拒绝且不写 lastCheck
        mockJSON("""
        {"tag_name":"v0..8.0","name":"bad","html_url":"https://github.com/GeekMai90/VoxKey/releases/tag/v0..8.0","body":"","draft":false,"prerelease":false,"assets":[]}
        """)
        do {
            _ = try await Updater.checkForUpdates(env: env)
            expect(false, "v0..8.0 should throw")
        } catch {
            expect(defaults.double(forKey: Updater.lastCheckKey) == 0, "v0..8.0 must NOT update lastCheck")
        }

        // 3) 非官方 html_url -> 拒绝且不写 lastCheck
        mockJSON("""
        {"tag_name":"v0.8.0","name":"phish","html_url":"https://evil.example/VoxKey/releases/tag/v0.8.0","body":"","draft":false,"prerelease":false,"assets":[]}
        """)
        do {
            _ = try await Updater.checkForUpdates(env: env)
            expect(false, "non-official html_url should throw")
        } catch {
            expect(defaults.double(forKey: Updater.lastCheckKey) == 0, "non-official html_url must NOT update lastCheck")
        }

        // 4) 302 跳转至非白名单目标 -> 在跟随前拦截且不写 lastCheck
        MockURLProtocol.redirectTo = URL(string: "https://evil.example/redirected")!
        MockURLProtocol.handler = { _ in
            expect(false, "Should NOT follow untrusted 302 redirect")
            return (HTTPURLResponse(url: URL(string: "https://evil.example/redirected")!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }
        do {
            _ = try await Updater.checkForUpdates(env: env)
            expect(false, "302 redirect to untrusted URL should throw")
        } catch UpdateError.untrustedURL {
            expect(defaults.double(forKey: Updater.lastCheckKey) == 0, "blocked 302 redirect must NOT update lastCheck")
        } catch {
            expect(false, "expected untrustedURL for 302, got \(error)")
        }

        // 5) 响应返回非白名单最终 URL -> 立即拦截且不写 lastCheck
        MockURLProtocol.handler = { _ in
            let evilURL = URL(string: "https://evil.example/latest")!
            let resp = HTTPURLResponse(url: evilURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data("{}".utf8))
        }
        do {
            _ = try await Updater.checkForUpdates(env: env)
            expect(false, "untrusted response URL should throw")
        } catch UpdateError.untrustedURL {
            expect(defaults.double(forKey: Updater.lastCheckKey) == 0, "untrusted response URL must NOT update lastCheck")
        } catch {
            expect(false, "expected untrustedURL, got \(error)")
        }

        // 5) 合法有效响应 -> 成功且写入 lastCheck
        fakeNow = 1_700_000_123
        mockJSON("""
        {"tag_name":"v0.8.0","name":"VoxKey 0.8.0","html_url":"https://github.com/GeekMai90/VoxKey/releases/tag/v0.8.0","body":"notes","draft":false,"prerelease":false,"assets":[]}
        """)
        do {
            let outcome = try await Updater.checkForUpdates(env: env)
            if case let .available(rel) = outcome {
                expect(rel.version == AppVersion("0.8.0")!, "valid release parsed")
            } else {
                expect(false, "expected available release")
            }
            expect(defaults.double(forKey: Updater.lastCheckKey) == 1_700_000_123, "valid check must update lastCheck")
        } catch {
            expect(false, "valid release should not throw: \(error)")
        }
    }

    // --- 问题 7：官方发布页链接与下载链接限制 ---
    static func testIssue7_OfficialReleaseURLRestrictions() {
        let validURLs = [
            "https://github.com/GeekMai90/VoxKey/releases",
            "https://github.com/GeekMai90/VoxKey/releases/tag/v0.8.0",
            "https://GITHUB.COM/geekmai90/voxkey/releases/tag/v0.8.0"
        ]
        for s in validURLs {
            let u = URL(string: s)!
            expect(Updater.isOfficialReleasePageURL(u), "Should accept official release URL: \(s)")
            expect(Updater.safeReleasePageURL(u) == u, "safeReleasePageURL preserves official URL")
        }

        let invalidURLs = [
            "http://github.com/GeekMai90/VoxKey/releases",
            "https://evil.com/GeekMai90/VoxKey/releases",
            "https://github.com/OtherOwner/VoxKey/releases",
            "https://github.com/GeekMai90/OtherRepo/releases/tag/v1.0.0",
            "https://github.com/GeekMai90/VoxKey/releases/tag/../../OtherOwner/Repo",
            "https://github.com/GeekMai90/VoxKey/releases/tag/v1%2f..%2f..",
            "https://user@github.com/GeekMai90/VoxKey/releases",
            "https://github.com:8443/GeekMai90/VoxKey/releases",
            "file:///etc/passwd",
            "javascript:alert(1)"
        ]
        for s in invalidURLs {
            let u = URL(string: s)
            expect(!Updater.isOfficialReleasePageURL(u), "Should reject untrusted release URL: \(s)")
            expect(Updater.safeReleasePageURL(u) == Updater.releasesPage, "safeReleasePageURL must fallback to releasesPage for \(s)")
        }

        expect(Updater.isAllowedDownloadURL(URL(string: "https://github.com/GeekMai90/VoxKey/releases/download/v0.8.0/VoxKey-0.8.0-universal.dmg")), "valid github download URL")
        expect(Updater.isAllowedDownloadURL(URL(string: "https://objects.githubusercontent.com/github-production-release-asset/123")), "valid github CDN URL")
        expect(!Updater.isAllowedDownloadURL(URL(string: "https://github.com/OtherOwner/VoxKey/releases/download/v0.8.0/a.dmg")), "reject other repo download URL")
        expect(!Updater.isAllowedDownloadURL(URL(string: "http://github.com/GeekMai90/VoxKey/releases/download/v0.8.0/a.dmg")), "reject http download URL")
        expect(!Updater.isAllowedDownloadURL(URL(string: "https://user@objects.githubusercontent.com/a.dmg")), "reject userinfo download URL")
        expect(!Updater.isAllowedDownloadURL(URL(string: "https://objects.githubusercontent.com:8443/a.dmg")), "reject non-443 port download URL")
    }

    // --- 问题 4：架构筛选（含 arm64e/x86/i386）、Mach-O 切片与分架构部署目标 ---
    static func testIssue4_AssetSelectionAndMachOAndMinOS(rootTemp: URL) {
        let baseURL = "https://github.com/GeekMai90/VoxKey/releases/download/v0.8.0/"
        func asset(_ name: String) -> [Updater.GitHubReleaseDTO.Asset] {
            [Updater.GitHubReleaseDTO.Asset(name: name, size: 100, digest: nil, browserDownloadURL: baseURL + name)]
        }

        let hashes = ["arm64": String(repeating: "a", count: 64), "x86_64": String(repeating: "b", count: 64)]
        let splitAssets = HostArchitecture.allCases.flatMap { arch in
            ["dmg", "manifest.json", "dmg.sha256"].flatMap { asset("VoxKey-0.8.0-\(arch.rawValue).\($0)") }
        }
        let notes = hashes.map { "- `VoxKey-0.8.0-\($0.key).dmg` SHA-256 `\($0.value)`" }.joined(separator: "\n")
        for arch in HostArchitecture.allCases {
            let stem = "VoxKey-0.8.0-\(arch.rawValue)"
            let selected = Updater.selectAsset(from: splitAssets, for: arch)
            expect(selected?.name == stem + ".dmg", "select native DMG for \(arch)")
            let manifest = Updater.selectManifestAsset(from: splitAssets, matchingAssetName: selected?.name, version: AppVersion("0.8.0")!)
            expect(manifest?.name == stem + ".manifest.json", "match native manifest for \(arch)")
            expect(Updater.extractSHA256(digest: nil, body: notes, assetName: stem + ".dmg") == hashes[arch.rawValue], "native checksum for \(arch)")
        }
        expect(Updater.extractSHA256(digest: nil, body: notes, assetName: "other.dmg") == nil, "never borrow another DMG checksum")
        let legacySHA = String(repeating: "f", count: 64)
        expect(Updater.extractSHA256(digest: nil, body: "SHA-256: \(legacySHA)", assetName: "legacy.dmg") == legacySHA, "single DMG fallback")
        expect(Updater.extractSHA256(digest: "sha256:" + legacySHA, body: notes, assetName: "other.dmg") == legacySHA, "GitHub digest takes priority")

        expect(Updater.selectAsset(from: asset("VoxKey-0.8.0-intel.dmg"), for: .arm64) == nil, "arm64 rejects intel")
        expect(Updater.selectAsset(from: asset("VoxKey-0.8.0-x86.dmg"), for: .arm64) == nil, "arm64 rejects x86")
        expect(Updater.selectAsset(from: asset("VoxKey-0.8.0-x86.dmg"), for: .x86_64) != nil, "x86_64 accepts x86")
        expect(Updater.selectAsset(from: asset("VoxKey-0.8.0-arm64.dmg"), for: .x86_64) == nil, "x86_64 rejects arm64")
        expect(Updater.selectAsset(from: asset("VoxKey-0.8.0-arm64e.dmg"), for: .x86_64) == nil, "x86_64 rejects arm64e")
        expect(Updater.selectAsset(from: asset("VoxKey-0.8.0-i386.dmg"), for: .arm64) == nil, "arm64 rejects i386")
        expect(Updater.selectAsset(from: asset("VoxKey-0.8.0-i386.dmg"), for: .x86_64) == nil, "x86_64 rejects i386")
        expect(Updater.selectAsset(from: asset("VoxKey-0.8.0-universal.dmg"), for: .arm64) != nil, "arm64 selects universal")
        expect(Updater.selectAsset(from: asset("VoxKey-0.8.0-universal.dmg"), for: .x86_64) != nil, "x86_64 selects universal")
        expect(Updater.selectAsset(from: asset("VoxKey-0.8.0.dmg"), for: .arm64) != nil, "unmarked allowed for Mach-O verification")
        expect(Updater.selectAsset(from: asset("../VoxKey-0.8.0-universal.dmg"), for: .arm64) == nil, "path traversal asset rejected")

        let key = Curve25519.Signing.PrivateKey()
        let edAnchor = ResolvedTrustAnchor.ed25519(publicKeyData: key.publicKey.rawRepresentation, developerIDTeamID: nil)
        let dummySHA = String(repeating: "a", count: 64)

        do {
            // 1) 缺少清单时，单独调用 verifyStagedApp(..., trustAnchor: .ed25519, manifest: nil) 必须拒绝！
            let uniOK = rootTemp.appendingPathComponent("uni-ok.app", isDirectory: true)
            try makeSignedTestApp(at: uniOK, version: "0.8.0", minOS: "14.0", machOMinOS: "14.0", archs: [.arm64, .x86_64], signIdentity: "-")
            do {
                try Updater.verifyStagedApp(
                    at: uniOK, expectedVersion: AppVersion("0.8.0")!, currentVersion: AppVersion("0.7.0")!,
                    expectedBundleID: "com.geekmai.VoxKey", trustAnchor: edAnchor,
                    hostArch: .arm64, currentOSVersion: AppVersion("14.5")!, manifest: nil
                )
                expect(false, "verifyStagedApp with .ed25519 and nil manifest MUST fail")
            } catch UpdateError.manifestInvalid {
                expect(true, "verifyStagedApp enforces Ed25519 manifest presence")
            }

            // 2) 薄 x86_64 包在 arm64 下拒绝
            let x64App = rootTemp.appendingPathComponent("x64-only.app", isDirectory: true)
            try makeSignedTestApp(at: x64App, version: "0.8.0", minOS: "14.0", machOMinOS: "14.0", archs: [.x86_64], signIdentity: "-")
            let x64Archs = try MachOInspector.architectures(at: x64App.appendingPathComponent("Contents/MacOS/VoxKey"))
            expect(x64Archs == [.x86_64], "MachOInspector detects thin x86_64")

            let validManifest = try makeSignedManifest(
                privateKey: key, version: "0.8.0", assetName: "VoxKey-0.8.0.dmg",
                sha256: dummySHA, architectures: ["arm64", "x86_64"], minSystemVersion: "14.0"
            )
            do {
                try Updater.verifyStagedApp(
                    at: x64App, expectedVersion: AppVersion("0.8.0")!, currentVersion: AppVersion("0.7.0")!,
                    expectedBundleID: "com.geekmai.VoxKey", trustAnchor: edAnchor,
                    hostArch: .arm64, currentOSVersion: AppVersion("14.5")!, manifest: validManifest
                )
                expect(false, "x86_64-only bundle must be rejected on arm64")
            } catch UpdateError.incompatibleArchitecture(.arm64) {
                expect(true, "x86_64-only bundle rejected on arm64")
            }

            // 3) Info.plist 谎称 14.0，但实际 Mach-O LC_BUILD_VERSION 部署目标为 15.0 -> 在模拟 macOS 14.5 上必须拒绝！
            let machO15App = rootTemp.appendingPathComponent("macho-15.app", isDirectory: true)
            try makeSignedTestApp(at: machO15App, version: "0.8.0", minOS: "14.0", machOMinOS: "15.0", archs: [.arm64, .x86_64], signIdentity: "-")
            let slices15 = try MachOInspector.slices(at: machO15App.appendingPathComponent("Contents/MacOS/VoxKey"))
            expect(slices15.count == 2, "Universal binary has 2 valid slices")
            expect(slices15.allSatisfy { $0.minOSVersion == AppVersion("15.0") }, "MachOInspector extracts LC_BUILD_VERSION 15.0")

            do {
                try Updater.verifyStagedApp(
                    at: machO15App, expectedVersion: AppVersion("0.8.0")!, currentVersion: AppVersion("0.7.0")!,
                    expectedBundleID: "com.geekmai.VoxKey", trustAnchor: edAnchor,
                    hostArch: .arm64, currentOSVersion: AppVersion("14.5")!, manifest: validManifest
                )
                expect(false, "Mach-O deployment target 15.0 must be rejected on macOS 14.5 even when plist says 14.0")
            } catch let UpdateError.incompatibleSystem(req, _) {
                expect(req == "15.0.0" || req == "15.0", "incompatibleSystem reports Mach-O minOS 15.0 (got \(req))")
            }

            // 在 macOS 15.0 下通过校验
            try Updater.verifyStagedApp(
                at: machO15App, expectedVersion: AppVersion("0.8.0")!, currentVersion: AppVersion("0.7.0")!,
                expectedBundleID: "com.geekmai.VoxKey", trustAnchor: edAnchor,
                hostArch: .arm64, currentOSVersion: AppVersion("15.0")!, manifest: validManifest
            )
            expect(true, "Mach-O 15.0 bundle accepted on macOS 15.0")

            // 4) plist LSMinimumSystemVersion = 99.0 同样被拒绝
            let plist99App = rootTemp.appendingPathComponent("plist-99.app", isDirectory: true)
            try makeSignedTestApp(at: plist99App, version: "0.8.0", minOS: "99.0", machOMinOS: "14.0", archs: [.arm64, .x86_64], signIdentity: "-")
            do {
                try Updater.verifyStagedApp(
                    at: plist99App, expectedVersion: AppVersion("0.8.0")!, currentVersion: AppVersion("0.7.0")!,
                    expectedBundleID: "com.geekmai.VoxKey", trustAnchor: edAnchor,
                    hostArch: .arm64, currentOSVersion: AppVersion("15.0")!, manifest: validManifest
                )
                expect(false, "LSMinimumSystemVersion 99.0 must be rejected on macOS 15.0")
            } catch let UpdateError.incompatibleSystem(req, _) {
                expect(req == "99.0", "incompatibleSystem reports plist minOS 99.0")
            }

            // 5) LSMinimumSystemVersionByArchitecture 分架构最低系统版本校验
            let byArchApp = rootTemp.appendingPathComponent("by-arch-minos.app", isDirectory: true)
            try makeSignedTestApp(
                at: byArchApp, version: "0.8.0", minOS: "14.0",
                minOSByArch: ["arm64": "15.0", "x86_64": "14.0"],
                machOMinOS: "14.0", archs: [.arm64, .x86_64], signIdentity: "-"
            )
            do {
                try Updater.verifyStagedApp(
                    at: byArchApp, expectedVersion: AppVersion("0.8.0")!, currentVersion: AppVersion("0.7.0")!,
                    expectedBundleID: "com.geekmai.VoxKey", trustAnchor: edAnchor,
                    hostArch: .arm64, currentOSVersion: AppVersion("14.5")!, manifest: validManifest
                )
                expect(false, "LSMinimumSystemVersionByArchitecture arm64=15.0 must fail on arm64 14.5")
            } catch let UpdateError.incompatibleSystem(req, _) {
                expect(req == "15.0", "by-arch minOS reports 15.0")
            }
            try Updater.verifyStagedApp(
                at: byArchApp, expectedVersion: AppVersion("0.8.0")!, currentVersion: AppVersion("0.7.0")!,
                expectedBundleID: "com.geekmai.VoxKey", trustAnchor: edAnchor,
                hostArch: .x86_64, currentOSVersion: AppVersion("14.5")!, manifest: validManifest
            )
            expect(true, "LSMinimumSystemVersionByArchitecture x86_64=14.0 passes on x86_64 14.5")

            // 6) 畸形 FAT64（sliceSize = UInt64.max）绝不触发无符号减法下溢崩溃
            let badFat64 = rootTemp.appendingPathComponent("malformed-fat64.bin")
            var bytes = Data()
            bytes.append(contentsOf: [0xca, 0xfe, 0xba, 0xbf]) // FAT_MAGIC_64
            bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x01]) // nfat_arch = 1
            bytes.append(contentsOf: [0x01, 0x00, 0x00, 0x0c]) // CPU_TYPE_ARM64
            bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x00]) // subtype
            bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0a]) // offset = 10
            bytes.append(contentsOf: [0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]) // size = UInt64.max
            bytes.append(contentsOf: [0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]) // align + reserved
            try bytes.write(to: badFat64)
            let badSlices = try MachOInspector.slices(at: badFat64)
            expect(badSlices.isEmpty, "Malformed FAT64 with UInt64.max sliceSize safely returns empty without underflow crash")
        } catch {
            expect(false, "Mach-O / minOS test unexpected error: \(error)")
        }
    }

    // --- 问题 3 & 1：安全文件名、不覆盖用户文件、以及只交付已验 VoxKey.app 的唯一文件夹 ---
    static func testIssue3_SafeFilenamesUniqueDownloadsAndVerifiedAppFolder(rootTemp: URL) {
        expect(!Updater.isSafeFilename("../evil.dmg", requiredExtension: ".dmg"), "reject ../")
        expect(!Updater.isSafeFilename("dir/evil.dmg", requiredExtension: ".dmg"), "reject slash")
        expect(!Updater.isSafeFilename(".hidden.dmg", requiredExtension: ".dmg"), "reject hidden")
        expect(!Updater.isSafeFilename("..", requiredExtension: ".dmg"), "reject ..")
        expect(!Updater.isSafeFilename("foo:bar.dmg", requiredExtension: ".dmg"), "reject colon")
        expect(Updater.isSafeFilename("VoxKey-0.8.0-universal.dmg", requiredExtension: ".dmg"), "accept normal dmg")

        let safeFallback = Updater.safeDMGFilename(assetName: "../../etc/passwd", version: AppVersion("0.8.0")!)
        expect(safeFallback == "VoxKey-0.8.0.dmg", "unsafe asset name falls back to safe single component")

        let fakeDownloads = rootTemp.appendingPathComponent("FakeDownloads", isDirectory: true)
        try! FileManager.default.createDirectory(at: fakeDownloads, withIntermediateDirectories: true)

        let existingDir = fakeDownloads.appendingPathComponent("VoxKey-0.8.0.dmg", isDirectory: true)
        try! FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)
        let userSecret = existingDir.appendingPathComponent("important.txt")
        try! "keep-me".write(to: userSecret, atomically: true, encoding: .utf8)

        let existingFile1 = fakeDownloads.appendingPathComponent("VoxKey-0.8.0 (1).dmg")
        try! "existing-1".write(to: existingFile1, atomically: true, encoding: .utf8)

        let srcDMG = rootTemp.appendingPathComponent("src.dmg")
        try! "new-dmg-bytes".write(to: srcDMG, atomically: true, encoding: .utf8)

        do {
            let dest = try Updater.moveToUniqueDestination(from: srcDMG, in: fakeDownloads, preferredFilename: "VoxKey-0.8.0.dmg")
            expect(dest.lastPathComponent == "VoxKey-0.8.0 (2).dmg", "unique suffix generated: \(dest.lastPathComponent)")
            expect((try? String(contentsOf: userSecret, encoding: .utf8)) == "keep-me", "existing directory preserved intact")
            expect((try? String(contentsOf: existingFile1, encoding: .utf8)) == "existing-1", "existing (1) file preserved intact")
            expect((try? String(contentsOf: dest, encoding: .utf8)) == "new-dmg-bytes", "new DMG moved intact")

            // 测试 saveVerifiedAppToUniqueFolder 绝不覆盖同名目录
            let existingAppFolder = fakeDownloads.appendingPathComponent("VoxKey-0.8.0", isDirectory: true)
            try FileManager.default.createDirectory(at: existingAppFolder, withIntermediateDirectories: true)
            try "keep-folder".write(to: existingAppFolder.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

            let verifiedAppSrc = rootTemp.appendingPathComponent("VerifiedSrc.app", isDirectory: true)
            try FileManager.default.createDirectory(at: verifiedAppSrc, withIntermediateDirectories: true)
            try "app-ok".write(to: verifiedAppSrc.appendingPathComponent("flag"), atomically: true, encoding: .utf8)

            let savedApp = try Updater.saveVerifiedAppToUniqueFolder(from: verifiedAppSrc, in: fakeDownloads, version: AppVersion("0.8.0")!)
            expect(savedApp.lastPathComponent == "VoxKey.app", "saved app named VoxKey.app")
            expect(savedApp.deletingLastPathComponent().lastPathComponent == "VoxKey-0.8.0 (1)", "unique folder created without overwriting")
            expect((try? String(contentsOf: existingAppFolder.appendingPathComponent("note.txt"), encoding: .utf8)) == "keep-folder", "pre-existing folder preserved")
        } catch {
            expect(false, "safe destination test failed: \(error)")
        }
    }

    // --- 问题 1 & 3 & UI 能力：发布者信任、DMG 仅接受 VoxKey.app、安装能力分级 ---
    static func testIssue1_PublisherTrustStagedVerificationAndInstallCapability(rootTemp: URL) async {
        do {
            let adHocCurrent = rootTemp.appendingPathComponent("CurrentAdHoc.app", isDirectory: true)
            try makeSignedTestApp(at: adHocCurrent, version: "0.7.0", minOS: "14.0", archs: [HostArchitecture.current], signIdentity: "-")

            let adHocNew = rootTemp.appendingPathComponent("VoxKey.app", isDirectory: true)
            try makeSignedTestApp(at: adHocNew, version: "0.8.0", minOS: "14.0", archs: [.arm64, .x86_64], signIdentity: "-")

            // 无配置锚点时临时签名应用必须解析为 .none（安全降级）
            let unconfiguredPolicy = PublisherTrustPolicy(
                expectedBundleID: "com.geekmai.VoxKey",
                pinnedDeveloperIDTeamID: nil,
                releasePublicKeyBase64: nil,
                allowCurrentAppDeveloperIDBinding: true
            )
            expect(Updater.resolveTrustAnchor(policy: unconfiguredPolicy, currentAppURL: adHocCurrent) == .none, "Unconfigured policy on ad-hoc resolves to .none")

            // 正式默认策略已内嵌 32 字节 Ed25519 公钥，可在非 Developer ID（如本机 Apple Development / 临时签名）上建立纯 Ed25519 锚点
            let defaultAnchor = Updater.resolveTrustAnchor(policy: .default, currentAppURL: adHocCurrent)
            if case let .ed25519(pubData, devTeam) = defaultAnchor {
                expect(pubData.count == 32 && devTeam == nil, "Default policy resolves to 32-byte pure Ed25519 anchor on non-Developer-ID app")
            } else {
                expect(false, "Default policy must resolve to embedded Ed25519 anchor, got \(defaultAnchor)")
            }

            // Developer ID 锚点必须拒绝临时签名包与容器
            expect(runCmd("/usr/bin/codesign", ["--verify", "--deep", "--strict", adHocNew.path]) == 0, "Sanity: plain codesign accepts ad-hoc")
            let devIDAnchor = ResolvedTrustAnchor.developerID(teamID: "4V573XH4VS")
            do {
                try Updater.verifyStagedApp(
                    at: adHocNew, expectedVersion: AppVersion("0.8.0")!, currentVersion: AppVersion("0.7.0")!,
                    expectedBundleID: "com.geekmai.VoxKey", trustAnchor: devIDAnchor,
                    hostArch: HostArchitecture.current, currentOSVersion: AppVersion("14.5")!
                )
                expect(false, "Developer ID MUST reject ad-hoc staged app")
            } catch UpdateError.signatureInvalid {
                expect(true, "Developer ID rejects ad-hoc staged app")
            }

            // DMG 中若只有非 VoxKey.app 的任意应用包，必须拒绝！
            let privateKey = Curve25519.Signing.PrivateKey()
            let edAnchor = ResolvedTrustAnchor.ed25519(publicKeyData: privateKey.publicKey.rawRepresentation, developerIDTeamID: nil)
            let decoyDMG = rootTemp.appendingPathComponent("Decoy.dmg")
            try makeDMG(containing: adHocNew, at: decoyDMG, appNameInDMG: "SomethingElse.app")
            let decoySHA = try Updater.computeSHA256(of: decoyDMG)
            let decoyManifest = try makeSignedManifest(
                privateKey: privateKey, version: "0.8.0", assetName: "Decoy.dmg",
                sha256: decoySHA, architectures: ["arm64", "x86_64"], minSystemVersion: "14.0"
            )
            let decoyStage = rootTemp.appendingPathComponent("decoy-stage.app", isDirectory: true)
            do {
                try Updater.extractAndVerifyStagedApp(
                    from: decoyDMG, to: decoyStage, expectedVersion: AppVersion("0.8.0")!,
                    currentVersion: AppVersion("0.7.0")!, expectedBundleID: "com.geekmai.VoxKey",
                    trustAnchor: edAnchor, hostArch: HostArchitecture.current,
                    currentOSVersion: AppVersion("14.5")!, manifest: decoyManifest
                )
                expect(false, "DMG without exact VoxKey.app must be rejected")
            } catch UpdateError.invalidAppBundle {
                expect(true, "DMG without exact VoxKey.app rejected")
            }

            // 真实合法 DMG + Ed25519 清单全链路
            let dmgURL = rootTemp.appendingPathComponent("VoxKey-0.8.0-universal.dmg")
            try makeDMG(containing: adHocNew, at: dmgURL)
            let dmgData = try Data(contentsOf: dmgURL)
            let dmgSHA = try Updater.computeSHA256(of: dmgURL)
            expect(!ProcessIdentity.validateDeveloperIDContainerSignature(at: dmgURL, teamID: "4V573XH4VS"), "Unsigned DMG fails Developer ID container check")

            let validManifest = try makeSignedManifest(
                privateKey: privateKey, version: "0.8.0", assetName: "VoxKey-0.8.0-universal.dmg",
                sha256: dmgSHA, architectures: ["arm64", "x86_64"], minSystemVersion: "14.0"
            )
            let assetDL = URL(string: "https://github.com/GeekMai90/VoxKey/releases/download/v0.8.0/VoxKey-0.8.0-universal.dmg")!
            let manifestDL = URL(string: "https://github.com/GeekMai90/VoxKey/releases/download/v0.8.0/VoxKey-0.8.0-manifest.json")!
            let release = UpdateRelease(
                version: AppVersion("0.8.0")!, tagName: "v0.8.0", name: "VoxKey 0.8.0",
                htmlURL: URL(string: "https://github.com/GeekMai90/VoxKey/releases/tag/v0.8.0")!,
                notes: "test", assetName: "VoxKey-0.8.0-universal.dmg", assetURL: assetDL,
                assetSize: Int64(dmgData.count), sha256: dmgSHA,
                manifestName: "VoxKey-0.8.0-manifest.json", manifestURL: manifestDL
            )

            let (defaults, suite) = makeIsolatedDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }
            var env = Updater.Environment.live
            env.defaults = defaults
            env.currentVersion = { AppVersion("0.7.0")! }
            env.currentAppURL = { adHocCurrent }
            env.trustPolicy = unconfiguredPolicy
            env.postDistributedNotifications = false

            // 无信任锚点 -> .manualWebPage
            expect(Updater.installCapability(for: release, parentPID: 0, requiresVerifiedParent: true, env: env) == .manualWebPage, "No anchor -> manualWebPage")
            // 默认策略（内嵌 Ed25519 公钥）面对无 manifestURL 的旧发布 -> 仍降级 .manualWebPage
            let unsignedRelease = UpdateRelease(
                version: release.version, tagName: release.tagName, name: release.name,
                htmlURL: release.htmlURL, notes: release.notes, assetName: release.assetName,
                assetURL: release.assetURL, assetSize: release.assetSize, sha256: release.sha256,
                manifestName: nil, manifestURL: nil
            )
            var defaultProdEnv = env
            defaultProdEnv.trustPolicy = .default
            expect(Updater.installCapability(for: unsignedRelease, parentPID: 0, requiresVerifiedParent: false, env: defaultProdEnv) == .manualWebPage, "Default Ed25519 policy degrades unsigned release without manifest to manualWebPage")

            var edEnv = env
            edEnv.sessionConfiguration = makeMockSessionConfig
            edEnv.trustPolicy = PublisherTrustPolicy(
                expectedBundleID: "com.geekmai.VoxKey",
                pinnedDeveloperIDTeamID: nil,
                releasePublicKeyBase64: privateKey.publicKey.rawRepresentation.base64EncodedString(),
                allowCurrentAppDeveloperIDBinding: false
            )
            // 有信任锚点但父进程未核验 -> .downloadPackageOnly
            expect(Updater.installCapability(for: release, parentPID: 0, requiresVerifiedParent: true, env: edEnv) == .downloadPackageOnly, "Unverified parent -> downloadPackageOnly")
            // 有信任锚点、可写、不需要父进程核验、同卷支持原子交换 -> .autoInstallInPlace
            expect(Updater.installCapability(for: release, parentPID: 0, requiresVerifiedParent: false, env: edEnv) == .autoInstallInPlace, "Writable + atomic swap -> autoInstallInPlace")

            // 模拟下载并保存已背书 DMG（open=false 时准确上报）
            let manifestBytes = try JSONEncoder().encode(validManifest)
            MockURLProtocol.handler = { req in
                if req.url == manifestDL {
                    return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, manifestBytes)
                }
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, dmgData)
            }
            let manualDownloads = rootTemp.appendingPathComponent("ManualDownloads", isDirectory: true)
            try FileManager.default.createDirectory(at: manualDownloads, withIntermediateDirectories: true)
            let preExisting = manualDownloads.appendingPathComponent("VoxKey-0.8.0-universal.dmg")
            try "user-original".write(to: preExisting, atomically: true, encoding: .utf8)
            edEnv.downloadsDirectory = { manualDownloads }
            edEnv.openURL = { _ in false }

            let outcome = try await Updater.downloadAndInstall(
                release, parentPID: 0, requiresVerifiedParent: true, env: edEnv,
                onStatus: { _ in }, onTask: { _ in }
            )
            if case let .savedDMG(savedURL, opened) = outcome {
                expect(!opened, "openURL=false reported accurately")
                expect(savedURL.lastPathComponent == "VoxKey-0.8.0-universal (1).dmg", "Pre-existing DMG preserved")
                expect((try? String(contentsOf: preExisting, encoding: .utf8)) == "user-original", "Original user file untouched")
            } else {
                expect(false, "Expected .savedDMG for Ed25519-attested DMG fallback")
            }

            // 纯 Ed25519 通用包兼容验证：通用包清单 appCDHash == nil，必须在 arm64 与 x86_64 两侧均可被更新器接受，且仍通过 DMG SHA-256 + 挂载切片 CDHash 绑定校验！
            expect(validManifest.appCDHash == nil, "Universal manifest omits single-arch appCDHash")
            for hostArch in HostArchitecture.allCases {
                try Updater.verifyStagedApp(
                    at: adHocNew, expectedVersion: AppVersion("0.8.0")!, currentVersion: AppVersion("0.7.0")!,
                    expectedBundleID: "com.geekmai.VoxKey", trustAnchor: edAnchor,
                    hostArch: hostArch, currentOSVersion: AppVersion("14.5")!, manifest: validManifest
                )
            }
            expect(true, "Universal manifest with appCDHash == nil verifies on both arm64 and x86_64")
            // 篡改通用清单（注入伪造 appCDHash）必须因签名不匹配被拒绝
            let injectedCDManifest = SignedReleaseManifest(
                version: validManifest.version, assetName: validManifest.assetName, sha256: validManifest.sha256,
                architectures: validManifest.architectures, minSystemVersion: validManifest.minSystemVersion,
                signature: validManifest.signature, appCDHash: String(repeating: "a", count: 40)
            )
            expect(!injectedCDManifest.verifySignature(publicKeyData: privateKey.publicKey.rawRepresentation), "Injecting appCDHash into signed universal manifest invalidates Ed25519 signature")

            // 纯 Ed25519 内容绑定：1) 相同包通过 DMG 绑定；2) 替换为另一个不同的 ad-hoc VoxKey.app 必须被拒绝！
            expect(
                Updater.verifyStagedBundleContentBinding(stagedApp: adHocNew, dmgURL: dmgURL, trustAnchor: edAnchor, manifest: validManifest),
                "Pure Ed25519 content binding passes when stagedApp matches VoxKey.app inside signed DMG"
            )
            expect(
                !Updater.verifyStagedBundleContentBinding(stagedApp: adHocNew, dmgURL: nil, trustAnchor: edAnchor, manifest: validManifest),
                "Pure Ed25519 content binding fails when neither appCDHash nor verified DMG is supplied"
            )
            let swappedImpostor = rootTemp.appendingPathComponent("ImpostorVoxKey.app", isDirectory: true)
            try makeSignedTestApp(
                at: swappedImpostor, version: "0.8.0", minOS: "14.0", archs: [.arm64, .x86_64],
                signIdentity: "-", cBody: "int main(void) { return 42; }\n"
            )
            expect(
                !Updater.verifyStagedBundleContentBinding(stagedApp: swappedImpostor, dmgURL: dmgURL, trustAnchor: edAnchor, manifest: validManifest),
                "Pure Ed25519 content binding rejects substituted ad-hoc app whose CDHash differs from signed DMG"
            )
            // 清单含 appCDHash 时直接校验并拒绝替换包
            let realHex = ProcessIdentity.signingInfo(ofBundleAt: adHocNew)!.cdHash!.map { String(format: "%02x", $0) }.joined()
            let cdManifest = try makeSignedManifest(
                privateKey: privateKey, version: "0.8.0", assetName: "VoxKey-0.8.0-universal.dmg",
                sha256: dmgSHA, architectures: ["arm64", "x86_64"], minSystemVersion: "14.0", appCDHash: realHex
            )
            try Updater.verifyStagedApp(
                at: adHocNew, expectedVersion: AppVersion("0.8.0")!, currentVersion: AppVersion("0.7.0")!,
                expectedBundleID: "com.geekmai.VoxKey", trustAnchor: edAnchor,
                hostArch: HostArchitecture.current, currentOSVersion: AppVersion("14.5")!, manifest: cdManifest
            )
            expect(true, "Ed25519 manifest with appCDHash verifies matching stagedApp")
            do {
                try Updater.verifyStagedApp(
                    at: swappedImpostor, expectedVersion: AppVersion("0.8.0")!, currentVersion: AppVersion("0.7.0")!,
                    expectedBundleID: "com.geekmai.VoxKey", trustAnchor: edAnchor,
                    hostArch: HostArchitecture.current, currentOSVersion: AppVersion("14.5")!, manifest: cdManifest
                )
                expect(false, "Ed25519 manifest with appCDHash must reject impostor app")
            } catch UpdateError.manifestInvalid {
                expect(true, "Ed25519 manifest with appCDHash rejects impostor app")
            }

            // 测试 launchSwapHelper 在 process.run() 前注册早退回调，确保极速非零退出无竞态丢失
            let fastExitApp = rootTemp.appendingPathComponent("FastExit.app", isDirectory: true)
            try makeSignedTestApp(
                at: fastExitApp, version: "0.7.0", minOS: "14.0", archs: [HostArchitecture.current],
                signIdentity: "-", cBody: "int main(void) { return 7; }\n"
            )
            var fastEnv = edEnv
            fastEnv.currentAppURL = { fastExitApp }
            var observedEarlyCode: Int32 = 0
            let fastOutcome = try await Updater.downloadAndInstall(
                release, parentPID: 0, requiresVerifiedParent: false, env: fastEnv,
                onStatus: { _ in }, onTask: { _ in },
                onHelperExitedEarly: { code, _ in
                    observedEarlyCode = code
                }
            )
            expect(fastOutcome == .restarting, "Fast-exit helper returns .restarting")
            for _ in 0..<50 where observedEarlyCode == 0 {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            expect(observedEarlyCode == 7, "onHelperExitedEarly reliably captures immediate exit code 7 (got \(observedEarlyCode))")
        } catch {
            expect(false, "Issue 1 test unexpected error: \(error)")
        }
    }

    // --- 问题 2：复现 Probe.swift 全场景（noExit、reverseFailure、timeout、wrongVersion、unsupported RENAME_SWAP） ---
    static func testIssue2_AtomicSwapProbeScenariosAndUnsupportedFS(rootTemp: URL) {
        let fm = FileManager.default

        func makeSwapFixture(name: String) -> (target: URL, staged: URL, stagingDir: URL, workDir: URL) {
            let dir = rootTemp.appendingPathComponent(name, isDirectory: true)
            let target = dir.appendingPathComponent("VoxKey.app", isDirectory: true)
            let stagingDir = dir.appendingPathComponent(".VoxKey-update-\(UUID().uuidString)", isDirectory: true)
            let staged = stagingDir.appendingPathComponent("VoxKey.app", isDirectory: true)
            let workDir = dir.appendingPathComponent("VoxKey-Update-\(UUID().uuidString)", isDirectory: true)
            try! fm.createDirectory(at: target, withIntermediateDirectories: true)
            try! fm.createDirectory(at: staged, withIntermediateDirectories: true)
            try! fm.createDirectory(at: workDir, withIntermediateDirectories: true)
            try! "OLD-0.7.0".write(to: target.appendingPathComponent("marker.txt"), atomically: true, encoding: .utf8)
            try! "NEW-0.8.0".write(to: staged.appendingPathComponent("marker.txt"), atomically: true, encoding: .utf8)
            return (target, staged, stagingDir, workDir)
        }

        func baseTestOps() -> UpdateSwapper.Operations {
            var ops = UpdateSwapper.Operations.live
            ops.verifyStagedBundle = { _, _, _, _, _ in true }
            ops.verifyStagedContentBinding = { _, _, _, _ in true }
            ops.bundleCDHash = { _ in Data([0xAA, 0xBB]) }
            ops.findAppProcesses = { _, _ in [] }
            return ops
        }

        // 1) Probe noExit：新实例拒绝退出 -> 绝不并行重启旧版（launches == 1），提示准确无矛盾
        do {
            let f = makeSwapFixture(name: "probe-noExit")
            let plan = UpdateSwapper.Plan(
                targetAppPath: f.target.path, stagedAppPath: f.staged.path,
                stagingDirPath: f.stagingDir.path, workDirPath: f.workDir.path,
                expectedBundleID: "com.geekmai.VoxKey", expectedOldExecutablePath: "/unused",
                expectedOldCDHashBase64: nil, expectedNewVersion: "0.8.0",
                parentPID: 0, settingsPID: 0, confirmTimeoutSeconds: 0.2, stabilityWindowSeconds: 0.05
            )
            var launches = 0, signals = 0, reason = ""
            let fakeNewPID: pid_t = 99991
            var ops = baseTestOps()
            ops.isProcessAlive = { $0 == fakeNewPID }
            ops.launchApp = { _, args in
                launches += 1
                if launches == 1, let idx = args.firstIndex(of: "--update-confirm"), idx + 1 < args.count {
                    try? "pid=\(fakeNewPID)\nversion=0.9.0\n".write(toFile: args[idx + 1], atomically: true, encoding: .utf8)
                }
                return UpdateSwapper.LaunchResult(status: 0, pid: fakeNewPID)
            }
            ops.verifyLaunchedPID = { pid, _, _ in pid == fakeNewPID }
            ops.terminateAndWait = { _, _ in signals += 1; return false } // 模拟新实例拒绝退出
            ops.recordFailure = { reason = $0 }

            let rc = UpdateSwapper.execute(plan: plan, ops: ops)
            expect(rc == 1, "noExit returns 1")
            expect(signals == 1, "noExit attempted to terminate tracked new PID")
            expect(launches == 1, "noExit MUST NOT launch old app in parallel when new instance fails to exit (launches=\(launches))")
            expect((try? String(contentsOf: f.target.appendingPathComponent("marker.txt"), encoding: .utf8)) == "OLD-0.7.0", "noExit restores old bundle on disk")
            expect(reason.contains("无法确认新版本进程已完全退出") && !reason.contains("已自动恢复旧版本"), "noExit message accurately explains no parallel relaunch: \(reason)")
        }

        // 2) Probe reverseFailure：反向交换失败 -> 保留 staged 旧版备份，不启动 target，错误无自相矛盾
        do {
            let f = makeSwapFixture(name: "probe-reverseFailure")
            let plan = UpdateSwapper.Plan(
                targetAppPath: f.target.path, stagedAppPath: f.staged.path,
                stagingDirPath: f.stagingDir.path, workDirPath: f.workDir.path,
                expectedBundleID: "com.geekmai.VoxKey", expectedOldExecutablePath: "/unused",
                expectedOldCDHashBase64: nil, expectedNewVersion: "0.8.0",
                parentPID: 0, settingsPID: 0, confirmTimeoutSeconds: 0.2, stabilityWindowSeconds: 0.05
            )
            var launches = 0, swaps = 0, reason = ""
            var ops = baseTestOps()
            ops.launchApp = { _, _ in launches += 1; return UpdateSwapper.LaunchResult(status: 1, pid: nil) }
            ops.atomicSwap = { a, b in
                swaps += 1
                if swaps == 2 { throw CocoaError(.fileWriteNoPermission) }
                try UpdateSwapper.performSameVolumeSwap(a, b)
            }
            ops.recordFailure = { reason = $0 }

            let rc = UpdateSwapper.execute(plan: plan, ops: ops)
            expect(rc == 1, "reverseFailure returns 1")
            expect(launches == 1, "reverseFailure must NOT launch target when rollback failed")
            expect((try? String(contentsOf: f.staged.appendingPathComponent("marker.txt"), encoding: .utf8)) == "OLD-0.7.0", "Old backup preserved at staged path")
            expect(!fm.fileExists(atPath: f.workDir.path), "workDir cleaned")
            expect(reason.contains("自动回滚失败") && reason.contains(f.staged.path) && !reason.contains("已自动恢复旧版本"), "reverseFailure message has NO contradiction: \(reason)")
        }

        // 3) Probe timeout 携带被追踪存活 PID：超时后先终止被追踪的新实例，确认退出后再回滚重启旧版
        do {
            let f = makeSwapFixture(name: "probe-timeout-tracked")
            let plan = UpdateSwapper.Plan(
                targetAppPath: f.target.path, stagedAppPath: f.staged.path,
                stagingDirPath: f.stagingDir.path, workDirPath: f.workDir.path,
                expectedBundleID: "com.geekmai.VoxKey", expectedOldExecutablePath: "/unused",
                expectedOldCDHashBase64: nil, expectedNewVersion: "0.8.0",
                parentPID: 0, settingsPID: 0, confirmTimeoutSeconds: 0.2, stabilityWindowSeconds: 0.05
            )
            let trackedPID: pid_t = 99992
            var newAlive = true
            var launches = 0, signals = 0, reason = ""
            var ops = baseTestOps()
            ops.isProcessAlive = { $0 == trackedPID && newAlive }
            ops.launchApp = { _, args in
                launches += 1
                if args.contains("--update-rollback-notice") {
                    expect(!newAlive, "Old app must ONLY be relaunched AFTER tracked new PID has exited")
                    return UpdateSwapper.LaunchResult(status: 0, pid: nil)
                }
                return UpdateSwapper.LaunchResult(status: 0, pid: trackedPID)
            }
            ops.verifyLaunchedPID = { pid, _, _ in pid == trackedPID && newAlive }
            ops.terminateAndWait = { pid, _ in
                if pid == trackedPID { signals += 1; newAlive = false; return true }
                return true
            }
            ops.recordFailure = { reason = $0 }

            let rc = UpdateSwapper.execute(plan: plan, ops: ops)
            expect(rc == 1, "timeout returns 1")
            expect(signals == 1, "timeout stopped tracked silent new PID before rollback")
            expect(launches == 2, "old app relaunched cleanly after tracked PID exited")
            expect((try? String(contentsOf: f.target.appendingPathComponent("marker.txt"), encoding: .utf8)) == "OLD-0.7.0", "old app restored")
            expect(reason.contains("启动确认") && reason.contains("已自动恢复旧版本"), "timeout message accurate")
        }

        // 4) 不支持 RENAME_SWAP：安全中止，绝不做三步 move，旧版原样保留
        do {
            let f = makeSwapFixture(name: "probe-unsupported-swap")
            let plan = UpdateSwapper.Plan(
                targetAppPath: f.target.path, stagedAppPath: f.staged.path,
                stagingDirPath: f.stagingDir.path, workDirPath: f.workDir.path,
                expectedBundleID: "com.geekmai.VoxKey", expectedOldExecutablePath: "/unused",
                expectedOldCDHashBase64: nil, expectedNewVersion: "0.8.0",
                parentPID: 0, settingsPID: 0, confirmTimeoutSeconds: 0.2, stabilityWindowSeconds: 0.05
            )
            var launches = 0, reason = ""
            var ops = baseTestOps()
            ops.atomicSwap = { _, _ in throw UpdateError.atomicSwapUnsupported }
            ops.launchApp = { _, _ in launches += 1; return UpdateSwapper.LaunchResult(status: 0, pid: nil) }
            ops.recordFailure = { reason = $0 }

            let rc = UpdateSwapper.execute(plan: plan, ops: ops)
            expect(rc == 1, "unsupported atomic swap exits 1")
            expect(launches == 0, "no launch attempted when swap unsupported and parent untouched")
            expect((try? String(contentsOf: f.target.appendingPathComponent("marker.txt"), encoding: .utf8)) == "OLD-0.7.0", "old app untouched when swap unsupported")
            expect(reason.contains("不支持原子交换"), "unsupported swap reason recorded")
        }

        // 5) 正常成功路径：旧版备份保留至启动确认，确认后清理
        do {
            let f = makeSwapFixture(name: "probe-success")
            let plan = UpdateSwapper.Plan(
                targetAppPath: f.target.path, stagedAppPath: f.staged.path,
                stagingDirPath: f.stagingDir.path, workDirPath: f.workDir.path,
                expectedBundleID: "com.geekmai.VoxKey", expectedOldExecutablePath: "/unused",
                expectedOldCDHashBase64: nil, expectedNewVersion: "0.8.0",
                parentPID: 0, settingsPID: 0, confirmTimeoutSeconds: 0.5, stabilityWindowSeconds: 0.05
            )
            var ops = baseTestOps()
            ops.launchApp = { _, args in
                if let idx = args.firstIndex(of: "--update-confirm"), idx + 1 < args.count {
                    let backupIntact = (try? String(contentsOf: f.staged.appendingPathComponent("marker.txt"), encoding: .utf8)) == "OLD-0.7.0"
                    expect(backupIntact, "Old backup remains intact until new app confirms")
                    _ = UpdateSwapper.writeLaunchConfirmationIfRequested(
                        arguments: ["VoxKey", "--update-confirm", args[idx + 1]],
                        currentVersion: AppVersion("0.8.0")!
                    )
                }
                return UpdateSwapper.LaunchResult(status: 0, pid: ProcessInfo.processInfo.processIdentifier)
            }
            ops.verifyLaunchedPID = { pid, _, _ in pid == ProcessInfo.processInfo.processIdentifier }
            ops.recordFailure = { expect(false, "Unexpected failure: \($0)") }

            let rc = UpdateSwapper.execute(plan: plan, ops: ops)
            expect(rc == 0, "Confirmed launch exits 0")
            expect((try? String(contentsOf: f.target.appendingPathComponent("marker.txt"), encoding: .utf8)) == "NEW-0.8.0", "New app active after confirmation")
            expect(!fm.fileExists(atPath: f.stagingDir.path), "Staging & backup cleaned after confirmation")
        }

        // 6) Probe unverifiedAlive：已追踪 PID 存活但无法核实身份 -> 不发 SIGTERM（signals=0），绝不并行重启旧版（launches=1）
        do {
            let f = makeSwapFixture(name: "probe-unverifiedAlive")
            let plan = UpdateSwapper.Plan(
                targetAppPath: f.target.path, stagedAppPath: f.staged.path,
                stagingDirPath: f.stagingDir.path, workDirPath: f.workDir.path,
                expectedBundleID: "com.geekmai.VoxKey", expectedOldExecutablePath: "/unused",
                expectedOldCDHashBase64: nil, expectedNewVersion: "0.8.0",
                parentPID: 0, settingsPID: 0, confirmTimeoutSeconds: 0.2, stabilityWindowSeconds: 0.05
            )
            var launches = 0, signals = 0, reason = ""
            var ops = baseTestOps()
            ops.isProcessAlive = { _ in true }
            ops.launchApp = { _, _ in launches += 1; return UpdateSwapper.LaunchResult(status: 0, pid: 77777) }
            ops.verifyLaunchedPID = { _, _, _ in false }
            ops.terminateAndWait = { _, _ in signals += 1; return true }
            ops.recordFailure = { reason = $0 }

            let rc = UpdateSwapper.execute(plan: plan, ops: ops)
            expect(rc == 1, "unverifiedAlive returns 1")
            expect(signals == 0, "unverifiedAlive must NOT kill unverified PID")
            expect(launches == 1, "unverifiedAlive must NOT launch old app in parallel (launches=\(launches))")
            expect((try? String(contentsOf: f.target.appendingPathComponent("marker.txt"), encoding: .utf8)) == "OLD-0.7.0", "old app restored on disk")
            expect(reason.contains("无法确认新版本进程已完全退出"), "unverifiedAlive message accurate: \(reason)")
        }

        // 7) 异步启动请求超时（status=124）或进程扫描失败（findAppProcesses == nil）-> 绝不并行拉起旧版
        do {
            let f = makeSwapFixture(name: "probe-launch124")
            let plan = UpdateSwapper.Plan(
                targetAppPath: f.target.path, stagedAppPath: f.staged.path,
                stagingDirPath: f.stagingDir.path, workDirPath: f.workDir.path,
                expectedBundleID: "com.geekmai.VoxKey", expectedOldExecutablePath: "/unused",
                expectedOldCDHashBase64: nil, expectedNewVersion: "0.8.0",
                parentPID: 0, settingsPID: 0, confirmTimeoutSeconds: 0.2, stabilityWindowSeconds: 0.05
            )
            var launches = 0, reason = ""
            var ops = baseTestOps()
            ops.launchApp = { _, _ in launches += 1; return UpdateSwapper.LaunchResult(status: 124, pid: nil) }
            ops.recordFailure = { reason = $0 }
            let rc = UpdateSwapper.execute(plan: plan, ops: ops)
            expect(rc == 1 && launches == 1, "Launch timeout (124) must NOT relaunch old app in parallel")
            expect((try? String(contentsOf: f.target.appendingPathComponent("marker.txt"), encoding: .utf8)) == "OLD-0.7.0", "old app restored on 124")
            expect(reason.contains("未自动重启旧版"), "124 reason explains no parallel relaunch")
        }
        do {
            let f = makeSwapFixture(name: "probe-scan-failed")
            let plan = UpdateSwapper.Plan(
                targetAppPath: f.target.path, stagedAppPath: f.staged.path,
                stagingDirPath: f.stagingDir.path, workDirPath: f.workDir.path,
                expectedBundleID: "com.geekmai.VoxKey", expectedOldExecutablePath: "/unused",
                expectedOldCDHashBase64: nil, expectedNewVersion: "0.8.0",
                parentPID: 0, settingsPID: 0, confirmTimeoutSeconds: 0.2, stabilityWindowSeconds: 0.05
            )
            var launches = 0
            var ops = baseTestOps()
            ops.findAppProcesses = { _, _ in nil } // 模拟扫描失败/截断
            ops.launchApp = { _, _ in launches += 1; return UpdateSwapper.LaunchResult(status: 1, pid: nil) }
            ops.recordFailure = { _ in }
            let rc = UpdateSwapper.execute(plan: plan, ops: ops)
            expect(rc == 1 && launches == 1, "Failed/truncated process scan must NOT relaunch old app in parallel")
        }

        // 8) 退出等待后交换前暂存包摘要发生变化（TOCTOU）-> 拒绝交换，旧版完好
        do {
            let f = makeSwapFixture(name: "probe-preswap-cdhash-change")
            let plan = UpdateSwapper.Plan(
                targetAppPath: f.target.path, stagedAppPath: f.staged.path,
                stagingDirPath: f.stagingDir.path, workDirPath: f.workDir.path,
                expectedBundleID: "com.geekmai.VoxKey", expectedOldExecutablePath: "/unused",
                expectedOldCDHashBase64: nil, expectedNewVersion: "0.8.0",
                parentPID: 0, settingsPID: 0, confirmTimeoutSeconds: 0.2, stabilityWindowSeconds: 0.05
            )
            var cdCalls = 0, swaps = 0, reason = ""
            var ops = baseTestOps()
            ops.bundleCDHash = { _ in cdCalls += 1; return cdCalls == 1 ? Data([1]) : Data([2]) }
            ops.atomicSwap = { _, _ in swaps += 1 }
            ops.recordFailure = { reason = $0 }
            let rc = UpdateSwapper.execute(plan: plan, ops: ops)
            expect(rc == 1 && swaps == 0, "Changed staged CDHash before swap aborts with 0 swaps")
            expect(reason.contains("代码摘要发生变化"), "TOCTOU reason recorded")
        }
    }

    // --- 问题 8：进程身份核实、PID 复用防护、helper 计划/路径/清理边界与暂存包复核 ---
    static func testIssue8_ProcessIdentityAndHelperBoundaries(rootTemp: URL) {
        let fm = FileManager.default

        // 1) 无关进程 /bin/sleep 绝不被误杀
        let sleeper = Process()
        sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        sleeper.arguments = ["15"]
        try! sleeper.run()
        defer {
            if sleeper.isRunning { sleeper.terminate() }
            sleeper.waitUntilExit()
        }

        let helperParentDir = rootTemp.appendingPathComponent("Apps", isDirectory: true)
        let helperApp = helperParentDir.appendingPathComponent("VoxKey.app", isDirectory: true)
        try! makeSignedTestApp(at: helperApp, version: "0.7.0", minOS: "14.0", archs: [HostArchitecture.current], signIdentity: "-")
        let helperExec = helperApp.appendingPathComponent("Contents/MacOS/VoxKey").path

        expect(
            !ProcessIdentity.verifyProcess(
                pid: sleeper.processIdentifier,
                expectedExecutablePath: helperExec,
                expectedBundleID: "com.geekmai.VoxKey",
                expectedCDHash: nil
            ),
            "Unrelated /bin/sleep fails VoxKey identity check"
        )
        expect(
            !ProcessIdentity.verifyParentMenuBarProcess(
                claimedParentPID: getppid(),
                currentAppURL: helperApp,
                expectedBundleID: "com.geekmai.VoxKey"
            ),
            "Parent shell fails verifyParentMenuBarProcess"
        )

        // 2) Helper 计划来源、路径范围、权限、工作目录清理范围边界校验
        let stagingDir = helperParentDir.appendingPathComponent(".VoxKey-update-valid", isDirectory: true)
        let stagedApp = stagingDir.appendingPathComponent("VoxKey.app", isDirectory: true)
        let validTempRoot = rootTemp.appendingPathComponent("AllowedTmp", isDirectory: true)
        let validWorkDir = validTempRoot.appendingPathComponent("VoxKey-Update-123", isDirectory: true)
        try! fm.createDirectory(at: stagingDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try! fm.createDirectory(at: stagedApp, withIntermediateDirectories: true)
        try! fm.createDirectory(at: validWorkDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let validPlanFile = stagingDir.appendingPathComponent("plan.json")
        try! "{}".write(to: validPlanFile, atomically: true, encoding: .utf8)
        try! fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: validPlanFile.path)

        let ctx = UpdateSwapper.PlanValidationContext(
            helperAppURL: helperApp,
            helperExecutablePath: helperExec,
            helperBundleID: "com.geekmai.VoxKey",
            helperCDHash: Data([1, 2, 3, 4]),
            invokingPID: 4321,
            allowedTempRoot: validTempRoot,
            currentUID: getuid(),
            requireInvokingSettingsPID: true
        )

        func makePlan(
            target: String? = nil,
            staged: String? = nil,
            staging: String? = nil,
            work: String? = nil,
            bundleID: String = "com.geekmai.VoxKey",
            settingsPID: pid_t = 4321
        ) -> UpdateSwapper.Plan {
            UpdateSwapper.Plan(
                targetAppPath: target ?? helperApp.path,
                stagedAppPath: staged ?? stagedApp.path,
                stagingDirPath: staging ?? stagingDir.path,
                workDirPath: work ?? validWorkDir.path,
                expectedBundleID: bundleID,
                expectedOldExecutablePath: helperExec,
                expectedOldCDHashBase64: Data([1, 2, 3, 4]).base64EncodedString(),
                expectedNewVersion: "0.8.0",
                parentPID: 4320,
                settingsPID: settingsPID,
                confirmTimeoutSeconds: 1.0,
                stabilityWindowSeconds: 0.1
            )
        }

        // 正例通过
        expect(UpdateSwapper.validatePlan(makePlan(), planFileURL: validPlanFile, context: ctx) != nil, "Valid bound plan passes validatePlan")

        // 反例 1：targetAppPath 指向其他应用 -> 拒绝
        let otherApp = helperParentDir.appendingPathComponent("Other.app", isDirectory: true)
        try! fm.createDirectory(at: otherApp, withIntermediateDirectories: true)
        expect(UpdateSwapper.validatePlan(makePlan(target: otherApp.path), planFileURL: validPlanFile, context: ctx) == nil, "Rogue targetAppPath rejected")

        // 反例 2：workDirPath 指向任意用户目录（防止 rm -rf 误删）-> 拒绝
        let preciousUserDir = rootTemp.appendingPathComponent("UserDocs", isDirectory: true)
        try! fm.createDirectory(at: preciousUserDir, withIntermediateDirectories: true)
        expect(UpdateSwapper.validatePlan(makePlan(work: preciousUserDir.path), planFileURL: validPlanFile, context: ctx) == nil, "Arbitrary workDirPath outside temp root rejected")

        // 反例 3：plan 文件位于受控 stagingDir 之外 -> 拒绝
        let roguePlanFile = rootTemp.appendingPathComponent("rogue-plan.json")
        try! "{}".write(to: roguePlanFile, atomically: true, encoding: .utf8)
        expect(UpdateSwapper.validatePlan(makePlan(), planFileURL: roguePlanFile, context: ctx) == nil, "Plan file outside controlled stagingDir rejected")

        // 反例 4：严格 CLI 模式下 settingsPID 与实际 invokingPID 不一致（或为 0）-> 拒绝
        expect(UpdateSwapper.validatePlan(makePlan(settingsPID: 0), planFileURL: validPlanFile, context: ctx) == nil, "settingsPID=0 rejected in strict CLI mode")
        expect(UpdateSwapper.validatePlan(makePlan(settingsPID: 9999), planFileURL: validPlanFile, context: ctx) == nil, "Mismatched settingsPID rejected")

        // 反例 5：bundleID 不匹配 helper 自身 -> 拒绝
        expect(UpdateSwapper.validatePlan(makePlan(bundleID: "com.evil.other"), planFileURL: validPlanFile, context: ctx) == nil, "Mismatched bundleID rejected")

        // 3) Scope.swift 场景复现：非 VoxKey 调用方或已死调用方必须严格零副作用拒绝（不清理目录、不写偏好、不发信号）
        do {
            let scopeDir = helperParentDir.appendingPathComponent(".VoxKey-update-scope", isDirectory: true)
            let scopeStaged = scopeDir.appendingPathComponent("VoxKey.app", isDirectory: true)
            let scopePlanFile = scopeDir.appendingPathComponent("plan.json")
            try! fm.createDirectory(at: scopeStaged, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try! "keep-backup".write(to: scopeStaged.appendingPathComponent("old-marker"), atomically: true, encoding: .utf8)
            let scopePlan = UpdateSwapper.Plan(
                targetAppPath: helperApp.path, stagedAppPath: scopeStaged.path,
                stagingDirPath: scopeDir.path, workDirPath: "",
                expectedBundleID: "com.geekmai.VoxKey", expectedOldExecutablePath: helperExec,
                expectedOldCDHashBase64: nil, expectedNewVersion: "0.8.0",
                parentPID: 0, settingsPID: getppid(), confirmTimeoutSeconds: 0.5, stabilityWindowSeconds: 0.1
            )
            try! JSONEncoder().encode(scopePlan).write(to: scopePlanFile)
            try! fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: scopePlanFile.path)
            let scopeCtx = UpdateSwapper.PlanValidationContext(
                helperAppURL: helperApp, helperExecutablePath: helperExec,
                helperBundleID: "com.geekmai.VoxKey", helperCDHash: ProcessIdentity.signingInfo(ofBundleAt: helperApp)?.cdHash,
                invokingPID: getppid(), allowedTempRoot: validTempRoot,
                currentUID: getuid(), requireInvokingSettingsPID: true
            )
            let validated = UpdateSwapper.validatePlan(scopePlan, planFileURL: scopePlanFile, context: scopeCtx)
            expect(validated != nil, "Scope fixture passes structural validatePlan")

            var cleanupCalled = false, recordCalled = false, signalCalled = false
            var ops = UpdateSwapper.Operations.live
            ops.cleanupPaths = { _ in cleanupCalled = true }
            ops.recordFailure = { _ in recordCalled = true }
            ops.terminateAndWait = { _, _ in signalCalled = true; return true }
            let rc = UpdateSwapper.execute(plan: scopePlan, validatedPaths: validated, ops: ops)
            expect(rc == 3, "Unauthenticated caller returns 3")
            expect(!cleanupCalled && !recordCalled && !signalCalled, "Unauthenticated caller triggers ZERO cleanup, ZERO recordFailure, ZERO signals")
            expect(fm.fileExists(atPath: scopeStaged.appendingPathComponent("old-marker").path), "Staging backup untouched on unauthenticated rejection")

            // 两个 PID 均已死亡时同样零副作用拒绝
            var deadOps = ops
            deadOps.isProcessAlive = { _ in false }
            let deadPlan = UpdateSwapper.Plan(
                targetAppPath: helperApp.path, stagedAppPath: scopeStaged.path,
                stagingDirPath: scopeDir.path, workDirPath: "",
                expectedBundleID: "com.geekmai.VoxKey", expectedOldExecutablePath: helperExec,
                expectedOldCDHashBase64: nil, expectedNewVersion: "0.8.0",
                parentPID: 99998, settingsPID: 99999, confirmTimeoutSeconds: 0.5, stabilityWindowSeconds: 0.1
            )
            let rcDead = UpdateSwapper.execute(plan: deadPlan, validatedPaths: validated, ops: deadOps)
            expect(rcDead == 3 && !cleanupCalled && !recordCalled && !signalCalled, "Dead callers rejected with ZERO side effects")
        }

        // 4) proc_listallpids 完整条目数扫描（不再误除以 4 截断）
        do {
            let fullScan = ProcessIdentity.findRunningPIDs(forAppAt: helperApp, expectedBundleID: "com.geekmai.VoxKey")
            expect(fullScan != nil, "Real proc_listallpids full scan succeeds without truncation")
        }

        // 5) 发信号前复核设置进程身份：模拟等待主进程退出后设置 PID 发生复用（启动时间变化）-> 绝不向复用的 PID 发 SIGTERM！
        do {
            let parentPID: pid_t = 88001
            let settingsPID: pid_t = 88002
            var parentAlive = true
            var settingsStart = ProcessIdentity.ProcessStartTime(seconds: 1000, microseconds: 1)
            var signalledPIDs = [pid_t]()
            var reason = ""

            var ops = UpdateSwapper.Operations.live
            ops.verifyStagedBundle = { _, _, _, _, _ in true }
            ops.verifyStagedContentBinding = { _, _, _, _ in true }
            ops.bundleCDHash = { _ in Data([1, 2]) }
            ops.isProcessAlive = { pid in
                if pid == parentPID { return parentAlive }
                if pid == settingsPID { return true }
                return false
            }
            ops.processStartTime = { pid in
                if pid == settingsPID { return settingsStart }
                if pid == parentPID { return ProcessIdentity.ProcessStartTime(seconds: 900, microseconds: 1) }
                return nil
            }
            ops.verifyProcess = { pid, _, _, _, _, expectedStart in
                if pid == settingsPID {
                    if let expectedStart { return expectedStart == settingsStart }
                    return true
                }
                return pid == parentPID
            }
            ops.terminateAndWait = { pid, _ in
                signalledPIDs.append(pid)
                if pid == parentPID {
                    parentAlive = false
                    // 模拟等待主进程退出期间，settingsPID 被其他新进程复用！
                    settingsStart = ProcessIdentity.ProcessStartTime(seconds: 2000, microseconds: 999)
                }
                return true
            }
            ops.launchApp = { _, _ in UpdateSwapper.LaunchResult(status: 0, pid: nil) }
            ops.recordFailure = { reason = $0 }

            let plan = UpdateSwapper.Plan(
                targetAppPath: helperApp.path, stagedAppPath: stagedApp.path,
                stagingDirPath: stagingDir.path, workDirPath: "",
                expectedBundleID: "com.geekmai.VoxKey", expectedOldExecutablePath: helperExec,
                expectedOldCDHashBase64: nil, expectedNewVersion: "0.8.0",
                parentPID: parentPID, settingsPID: settingsPID,
                confirmTimeoutSeconds: 0.2, stabilityWindowSeconds: 0.05
            )
            let rc = UpdateSwapper.execute(plan: plan, ops: ops)
            expect(rc == 1, "Recycled settingsPID must abort before signalling")
            expect(signalledPIDs == [parentPID], "MUST NOT send SIGTERM to recycled settingsPID (signalled=\(signalledPIDs))")
            expect(reason.contains("设置进程身份发生变化"), "Pre-signal identity mismatch recorded: \(reason)")
        }

        // 6) Helper 内部暂存包复核失败 -> 在发任何信号前即中止！
        do {
            try! fm.createDirectory(at: stagedApp, withIntermediateDirectories: true)
            var signalled = false
            var reason = ""
            var ops = UpdateSwapper.Operations.live
            ops.verifyStagedBundle = { _, _, _, _, _ in false }
            ops.verifyStagedContentBinding = { _, _, _, _ in true }
            ops.isProcessAlive = { $0 == sleeper.processIdentifier }
            ops.verifyProcess = { _, _, _, _, _, _ in true }
            ops.terminateAndWait = { _, _ in signalled = true; return true }
            ops.recordFailure = { reason = $0 }
            let plan = UpdateSwapper.Plan(
                targetAppPath: helperApp.path, stagedAppPath: stagedApp.path,
                stagingDirPath: stagingDir.path, workDirPath: "",
                expectedBundleID: "com.geekmai.VoxKey", expectedOldExecutablePath: helperExec,
                expectedOldCDHashBase64: nil, expectedNewVersion: "0.8.0",
                parentPID: sleeper.processIdentifier, settingsPID: 0,
                confirmTimeoutSeconds: 0.2, stabilityWindowSeconds: 0.05
            )
            let rc = UpdateSwapper.execute(plan: plan, ops: ops)
            expect(rc == 1, "Failed helper staged-bundle re-verification aborts")
            expect(!signalled, "No SIGTERM sent when staged bundle re-verification fails")
            expect(reason.contains("暂存包"), "Staged re-verification failure recorded")
        }

        // 7) 自身进程真实身份正例验证
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let selfPath = ProcessIdentity.executablePath(of: selfPID) ?? ""
        let selfInfo = ProcessIdentity.signingInfo(of: selfPID)
        let selfStart = ProcessIdentity.processStartTime(of: selfPID)
        expect(!selfPath.isEmpty && selfStart != nil, "proc_pidpath and start time resolve for self")
        if let bundleID = selfInfo?.bundleID {
            expect(
                ProcessIdentity.verifyProcess(
                    pid: selfPID,
                    expectedExecutablePath: selfPath,
                    expectedBundleID: bundleID,
                    expectedCDHash: selfInfo?.cdHash,
                    expectedParentPID: getppid(),
                    expectedStartTime: selfStart
                ),
                "Positive case: verified self process with path, bundleID, CDHash, parentPID and startTime passes"
            )
        }
    }
}
