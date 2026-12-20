/**
 * [INPUT]: 本地 DMG 安装包、登录钥匙串或 stdin/受控文件中的 Ed25519 私钥（绝不输出）与生产 Updater.swift 类型
 * [OUTPUT]: 生成并自校验匹配生产验签格式的 <DMG>.manifest.json、独立验签，或使用临时测试密钥执行无密干跑演练
 * [POS]: 仓库本地与 CI 复用的发布清单工具，不参与主应用构建，绝不打印或外传私钥
 * [PROTOCOL]: 变更时更新此头部，然后检查 AGENTS.md
 */
import CryptoKit
import Foundation
import Security

@main
struct ReleaseManifestTool {
    private static let keychainService = "com.geekmai.VoxKey.release-ed25519"
    private static let keychainAccount = "release-signing-key"

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcmd = args.first else {
            usageAndExit(2)
        }
        do {
            switch subcmd {
            case "sign":
                try runSign(args: Array(args.dropFirst()))
            case "verify":
                try runVerify(args: Array(args.dropFirst()))
            case "dry-run":
                try runDryRun(args: Array(args.dropFirst()))
            case "fingerprint":
                try runFingerprint()
            default:
                usageAndExit(2)
            }
        } catch {
            fputs("ERROR: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func usageAndExit(_ code: Int32) -> Never {
        fputs("""
        Usage:
          sign-release-manifest.sh sign --dmg <path> [--output <manifest.json>] [--key-stdin | --key-file <path>]
          sign-release-manifest.sh verify --dmg <path> --manifest <manifest.json>
          sign-release-manifest.sh dry-run --dmg <path>
          sign-release-manifest.sh fingerprint
        """, stderr)
        exit(code)
    }

    private static func optionValue(_ flag: String, in args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }

    private static func embeddedPublicKeyData() throws -> Data {
        guard let b64 = PublisherTrustPolicy.default.releasePublicKeyBase64?.trimmingCharacters(in: .whitespacesAndNewlines),
              let data = Data(base64Encoded: b64),
              data.count == 32 else {
            throw NSError(domain: "ReleaseManifestTool", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "PublisherTrustPolicy.default 未配置有效的 32 字节 Ed25519 公钥"
            ])
        }
        return data
    }

    private static func loadPrivateKey(args: [String]) throws -> Curve25519.Signing.PrivateKey {
        if args.contains("--key-stdin") {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let raw = decodeKeyData(data) else {
                throw NSError(domain: "ReleaseManifestTool", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "无法从标准输入解析有效的 32 字节 Ed25519 私钥"
                ])
            }
            return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
        }

        if let keyFile = optionValue("--key-file", in: args) {
            let url = URL(fileURLWithPath: keyFile).standardizedFileURL
            guard let data = try? Data(contentsOf: url), let raw = decodeKeyData(data) else {
                throw NSError(domain: "ReleaseManifestTool", code: 2, userInfo: [
                    NSLocalizedDescriptionKey: "无法从指定密钥文件解析有效的 32 字节 Ed25519 私钥"
                ])
            }
            return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let data = item as? Data, let raw = decodeKeyData(data) {
            return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
        }

        let fallbackFile = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/voxkey-release/ed25519-release.key")
        if FileManager.default.fileExists(atPath: fallbackFile.path),
           let data = try? Data(contentsOf: fallbackFile),
           let raw = decodeKeyData(data) {
            return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
        }

        throw NSError(domain: "ReleaseManifestTool", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "无法从登录钥匙串 (\(keychainService)/\(keychainAccount)) 或回退密钥文件读取正式 Ed25519 私钥 (OSStatus=\(status))"
        ])
    }

    private static func decodeKeyData(_ data: Data) -> Data? {
        if data.count == 32 { return data }
        guard let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let decoded = Data(base64Encoded: text),
              decoded.count == 32 else {
            return nil
        }
        return decoded
    }

    private static func runFingerprint() throws {
        let pub = try embeddedPublicKeyData()
        let fp = SHA256.hash(data: pub).map { String(format: "%02x", $0) }.joined()
        print("Embedded Ed25519 Public Key (Base64): \(pub.base64EncodedString())")
        print("Embedded Ed25519 Public Key (SHA-256): \(fp)")
    }

    private static func buildSignedManifest(dmgURL: URL, privateKey: Curve25519.Signing.PrivateKey) throws -> SignedReleaseManifest {
        let assetName = dmgURL.lastPathComponent
        guard Updater.isSafeFilename(assetName, requiredExtension: ".dmg") else {
            throw NSError(domain: "ReleaseManifestTool", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "DMG 文件名不符合安全规则: \(assetName)"
            ])
        }
        let dmgSHA = try Updater.computeSHA256(of: dmgURL)
        let inspected = try inspectAppInsideDMG(dmgURL)

        let unsigned = SignedReleaseManifest(
            version: inspected.version.raw,
            assetName: assetName,
            sha256: dmgSHA,
            architectures: inspected.architectures,
            minSystemVersion: inspected.minSystemVersion,
            signature: "",
            appCDHash: inspected.architectures.count == 1 ? inspected.appCDHashHex : nil
        )
        let signature = try privateKey.signature(for: unsigned.canonicalPayload)
        return SignedReleaseManifest(
            version: unsigned.version,
            assetName: unsigned.assetName,
            sha256: unsigned.sha256,
            architectures: unsigned.architectures,
            minSystemVersion: unsigned.minSystemVersion,
            signature: signature.base64EncodedString(),
            appCDHash: unsigned.appCDHash
        )
    }

    private static func runSign(args: [String]) throws {
        guard let dmgPath = optionValue("--dmg", in: args) else { usageAndExit(2) }
        let dmgURL = URL(fileURLWithPath: dmgPath).standardizedFileURL
        guard FileManager.default.fileExists(atPath: dmgURL.path) else {
            throw NSError(domain: "ReleaseManifestTool", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "DMG 文件不存在: \(dmgURL.path)"
            ])
        }

        let privateKey = try loadPrivateKey(args: args)
        let embeddedPub = try embeddedPublicKeyData()
        guard privateKey.publicKey.rawRepresentation == embeddedPub else {
            throw NSError(domain: "ReleaseManifestTool", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "提供的私钥与代码内嵌正式公钥不匹配，已拒绝签名"
            ])
        }

        let signed = try buildSignedManifest(dmgURL: dmgURL, privateKey: privateKey)
        guard signed.verifySignature(publicKeyData: embeddedPub) else {
            throw NSError(domain: "ReleaseManifestTool", code: 6, userInfo: [
                NSLocalizedDescriptionKey: "生成清单后自校验失败"
            ])
        }

        let outURL: URL
        if let outPath = optionValue("--output", in: args) {
            outURL = URL(fileURLWithPath: outPath).standardizedFileURL
        } else {
            let stem = (dmgURL.lastPathComponent as NSString).deletingPathExtension
            outURL = dmgURL.deletingLastPathComponent().appendingPathComponent("\(stem).manifest.json")
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let jsonData = try encoder.encode(signed)
        try jsonData.write(to: outURL, options: .atomic)

        print("Signed manifest: \(outURL.path)")
        print("  version: \(signed.version)")
        print("  assetName: \(signed.assetName)")
        print("  sha256: \(signed.sha256)")
        print("  architectures: \(signed.architectures.joined(separator: ","))")
        print("  minSystemVersion: \(signed.minSystemVersion ?? "")")
        print("  appCDHash: \(signed.appCDHash ?? "<omitted for universal multi-arch>")")
    }

    private static func verifyManifestAgainstPublicKey(
        dmgURL: URL,
        manifest: SignedReleaseManifest,
        publicKeyData: Data
    ) throws {
        guard manifest.verifySignature(publicKeyData: publicKeyData) else {
            throw UpdateError.manifestInvalid("Ed25519 签名不匹配")
        }
        guard manifest.assetName == dmgURL.lastPathComponent else {
            throw UpdateError.manifestInvalid("assetName 与 DMG 文件名不匹配")
        }
        let actualSHA = try Updater.computeSHA256(of: dmgURL)
        guard actualSHA == manifest.sha256.lowercased() else {
            throw UpdateError.checksumMismatch
        }
        guard let version = AppVersion(manifest.version) else {
            throw UpdateError.manifestInvalid("版本号无效")
        }

        let declaredArchs = manifest.architectures.compactMap { HostArchitecture(rawValue: $0.lowercased()) }
        guard !declaredArchs.isEmpty else {
            throw UpdateError.manifestInvalid("清单未声明有效架构")
        }
        if declaredArchs.count > 1,
           let cd = manifest.appCDHash?.trimmingCharacters(in: .whitespacesAndNewlines), !cd.isEmpty {
            throw UpdateError.manifestInvalid("多架构通用镜像清单不得固定单一架构 appCDHash")
        }

        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VoxKey-ManifestVerify-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let staged = tmpDir.appendingPathComponent("VoxKey.app", isDirectory: true)
        let anchor = ResolvedTrustAnchor.ed25519(publicKeyData: publicKeyData, developerIDTeamID: nil)
        let osVersion = AppVersion.fromOperatingSystemVersion(ProcessInfo.processInfo.operatingSystemVersion)
        try Updater.extractAndVerifyStagedApp(
            from: dmgURL,
            to: staged,
            expectedVersion: version,
            currentVersion: AppVersion("0.0.0")!,
            expectedBundleID: PublisherTrustPolicy.default.expectedBundleID,
            trustAnchor: anchor,
            hostArch: declaredArchs[0],
            currentOSVersion: osVersion,
            manifest: manifest
        )
        // 对清单声明的所有目标架构逐一验证兼容（确保通用包在 arm64 与 x86_64 两侧均可被更新器接受）。
        for arch in declaredArchs.dropFirst() {
            try Updater.verifyStagedApp(
                at: staged,
                expectedVersion: version,
                currentVersion: AppVersion("0.0.0")!,
                expectedBundleID: PublisherTrustPolicy.default.expectedBundleID,
                trustAnchor: anchor,
                hostArch: arch,
                currentOSVersion: osVersion,
                manifest: manifest
            )
        }
        guard Updater.verifyStagedBundleContentBinding(
            stagedApp: staged,
            dmgURL: dmgURL,
            trustAnchor: anchor,
            manifest: manifest
        ) else {
            throw UpdateError.manifestInvalid("暂存应用内容绑定校验失败")
        }
    }

    private static func runVerify(args: [String]) throws {
        guard let dmgPath = optionValue("--dmg", in: args),
              let manifestPath = optionValue("--manifest", in: args) else {
            usageAndExit(2)
        }
        let dmgURL = URL(fileURLWithPath: dmgPath).standardizedFileURL
        let manifestURL = URL(fileURLWithPath: manifestPath).standardizedFileURL
        let pub = try embeddedPublicKeyData()
        let manifestData = try Data(contentsOf: manifestURL)
        let manifest = try JSONDecoder().decode(SignedReleaseManifest.self, from: manifestData)

        try verifyManifestAgainstPublicKey(dmgURL: dmgURL, manifest: manifest, publicKeyData: pub)
        print("VERIFIED OK: \(manifestURL.lastPathComponent) <-> \(dmgURL.lastPathComponent) (v\(manifest.version))")
    }

    /// 无生产密钥干跑演练：内存生成一次性临时 Ed25519 测试密钥对，验证签名、生产验签全链与三类篡改拒绝。
    private static func runDryRun(args: [String]) throws {
        guard let dmgPath = optionValue("--dmg", in: args) else { usageAndExit(2) }
        let dmgURL = URL(fileURLWithPath: dmgPath).standardizedFileURL
        guard FileManager.default.fileExists(atPath: dmgURL.path) else {
            throw NSError(domain: "ReleaseManifestTool", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "DMG 文件不存在: \(dmgURL.path)"
            ])
        }

        let ephemeralPrivate = Curve25519.Signing.PrivateKey()
        let ephemeralPublic = ephemeralPrivate.publicKey.rawRepresentation
        let embeddedPublic = try embeddedPublicKeyData()

        let signed = try buildSignedManifest(dmgURL: dmgURL, privateKey: ephemeralPrivate)
        if signed.architectures.count > 1 {
            guard signed.appCDHash == nil else {
                throw NSError(domain: "ReleaseManifestTool", code: 7, userInfo: [
                    NSLocalizedDescriptionKey: "通用镜像清单不应写入单一 appCDHash"
                ])
            }
        }

        // 1. 使用对应临时公钥走完整生产验签路径（涵盖声明的全部架构与内容绑定）-> 必须通过
        try verifyManifestAgainstPublicKey(dmgURL: dmgURL, manifest: signed, publicKeyData: ephemeralPublic)

        // 2. 用生产内嵌公钥校验临时测试密钥签出的清单 -> 必须拒绝（验证密钥隔离）
        guard !signed.verifySignature(publicKeyData: embeddedPublic) else {
            throw NSError(domain: "ReleaseManifestTool", code: 7, userInfo: [
                NSLocalizedDescriptionKey: "安全断言失败：临时密钥签名不应通过生产内嵌公钥校验"
            ])
        }

        // 3. 篡改 version / sha256 / architectures / 注入 appCDHash -> 均必须拒绝
        let tamperedVersion = SignedReleaseManifest(
            version: "9.9.9", assetName: signed.assetName, sha256: signed.sha256,
            architectures: signed.architectures, minSystemVersion: signed.minSystemVersion,
            signature: signed.signature, appCDHash: signed.appCDHash
        )
        let tamperedSHA = SignedReleaseManifest(
            version: signed.version, assetName: signed.assetName, sha256: String(repeating: "0", count: 64),
            architectures: signed.architectures, minSystemVersion: signed.minSystemVersion,
            signature: signed.signature, appCDHash: signed.appCDHash
        )
        let tamperedArch = SignedReleaseManifest(
            version: signed.version, assetName: signed.assetName, sha256: signed.sha256,
            architectures: signed.architectures == ["arm64"] ? ["x86_64"] : ["arm64"], minSystemVersion: signed.minSystemVersion,
            signature: signed.signature, appCDHash: signed.appCDHash
        )
        let tamperedCD = SignedReleaseManifest(
            version: signed.version, assetName: signed.assetName, sha256: signed.sha256,
            architectures: signed.architectures, minSystemVersion: signed.minSystemVersion,
            signature: signed.signature, appCDHash: String(repeating: "f", count: 40)
        )
        for (label, bad) in [("version", tamperedVersion), ("sha256", tamperedSHA), ("architectures", tamperedArch), ("appCDHash", tamperedCD)] {
            guard !bad.verifySignature(publicKeyData: ephemeralPublic) else {
                throw NSError(domain: "ReleaseManifestTool", code: 8, userInfo: [
                    NSLocalizedDescriptionKey: "篡改 \(label) 后签名未拒绝"
                ])
            }
        }

        print("DRY-RUN VERIFIED OK: \(dmgURL.lastPathComponent) (v\(signed.version), archs=\(signed.architectures.joined(separator: ",")), appCDHash=\(signed.appCDHash == nil ? "nil" : "set"), tamper-checks=4/4 rejected, prod-key-isolation=ok)")
    }

    private struct InspectedApp {
        let version: AppVersion
        let architectures: [String]
        let minSystemVersion: String?
        let appCDHashHex: String
    }

    private static func inspectAppInsideDMG(_ dmgURL: URL) throws -> InspectedApp {
        let attach = Updater.runProcess("/usr/bin/hdiutil", [
            "attach", dmgURL.path, "-nobrowse", "-readonly", "-noautoopen", "-plist"
        ])
        guard attach.status == 0,
              let plist = try? PropertyListSerialization.propertyList(from: attach.stdout, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first else {
            throw UpdateError.mountFailed
        }
        defer {
            let normal = Updater.runProcess("/usr/bin/hdiutil", ["detach", mountPoint, "-quiet"])
            if normal.status != 0 {
                _ = Updater.runProcess("/usr/bin/hdiutil", ["detach", mountPoint, "-force", "-quiet"])
            }
        }

        let appURL = URL(fileURLWithPath: mountPoint, isDirectory: true).appendingPathComponent("VoxKey.app", isDirectory: true)
        let expectedBundleID = PublisherTrustPolicy.default.expectedBundleID
        guard let bundle = Bundle(url: appURL),
              bundle.bundleIdentifier == expectedBundleID,
              let verRaw = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let version = AppVersion(verRaw),
              let execURL = bundle.executableURL else {
            throw UpdateError.invalidAppBundle("镜像内 VoxKey.app 元数据无效")
        }
        guard ProcessIdentity.validateStrictBundleSignature(at: appURL, expectedBundleID: expectedBundleID),
              let cdHash = ProcessIdentity.signingInfo(ofBundleAt: appURL)?.cdHash else {
            throw UpdateError.signatureInvalid
        }
        let slices = try MachOInspector.slices(at: execURL)
        let archs = Set(slices.map { $0.architecture.rawValue }).sorted()
        guard !archs.isEmpty else {
            throw UpdateError.invalidAppBundle("未识别到有效的 macOS Mach-O 架构切片")
        }
        let minOS = bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String
        let cdHashHex = cdHash.map { String(format: "%02x", $0) }.joined()
        return InspectedApp(version: version, architectures: archs, minSystemVersion: minOS, appCDHashHex: cdHashHex)
    }
}
