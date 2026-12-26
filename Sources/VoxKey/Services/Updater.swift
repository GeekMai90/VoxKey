import AppKit
import CryptoKit
import Darwin
import os
import Foundation
import MachO
import OSLog
import Security

struct AppVersion: Comparable, CustomStringConvertible, Codable, Equatable {
    let raw: String
    let numbers: [Int]
    let prerelease: String?

    var description: String { raw }

    init?(_ string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard !trimmed.contains(where: { $0.isWhitespace }) else { return nil }

        let stripped: String
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            stripped = String(trimmed.dropFirst())
        } else {
            stripped = trimmed
        }
        guard !stripped.isEmpty else { return nil }

        let buildParts = stripped.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false)
        let beforeBuild = String(buildParts[0])
        if buildParts.count == 2 {
            let buildMeta = String(buildParts[1])
            guard Self.isValidIdentifierList(buildMeta, allowPlus: false) else { return nil }
        }

        let preParts = beforeBuild.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let core = String(preParts[0])
        let prereleaseValue: String?
        if preParts.count == 2 {
            let pre = String(preParts[1])
            guard Self.isValidIdentifierList(pre, allowPlus: false) else { return nil }
            prereleaseValue = pre
        } else {
            prereleaseValue = nil
        }

        let segments = core.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(segments.count) else { return nil }
        var parsed = [Int]()
        parsed.reserveCapacity(segments.count)
        for seg in segments {
            guard !seg.isEmpty,
                  seg.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
                  !(seg.count > 1 && seg.first == "0"),
                  let num = Int(seg), num >= 0 else {
                return nil
            }
            parsed.append(num)
        }

        self.raw = stripped
        self.numbers = parsed
        self.prerelease = prereleaseValue
    }

    init(major: Int, minor: Int, patch: Int) {
        self.raw = "\(major).\(minor).\(patch)"
        self.numbers = [max(0, major), max(0, minor), max(0, patch)]
        self.prerelease = nil
    }

    static func fromOperatingSystemVersion(_ version: OperatingSystemVersion) -> AppVersion {
        AppVersion(major: version.majorVersion, minor: version.minorVersion, patch: version.patchVersion)
    }

    private static func isValidIdentifierList(_ text: String, allowPlus: Bool) -> Bool {
        guard !text.isEmpty else { return false }
        let items = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !items.isEmpty else { return false }
        for item in items {
            guard !item.isEmpty else { return false }
            let ok = item.unicodeScalars.allSatisfy { scalar in
                (scalar.value >= 48 && scalar.value <= 57) ||
                (scalar.value >= 65 && scalar.value <= 90) ||
                (scalar.value >= 97 && scalar.value <= 122) ||
                scalar.value == 45 || (allowPlus && scalar.value == 43)
            }
            guard ok else { return false }
        }
        return true
    }

    static var current: AppVersion {
        let value = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
        return AppVersion(value) ?? AppVersion("0.0.0")!
    }

    static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.numbers.count, rhs.numbers.count)
        for i in 0..<count {
            let a = i < lhs.numbers.count ? lhs.numbers[i] : 0
            let b = i < rhs.numbers.count ? rhs.numbers[i] : 0
            if a != b { return false }
        }
        return lhs.prerelease == rhs.prerelease
    }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.numbers.count, rhs.numbers.count)
        for i in 0..<count {
            let a = i < lhs.numbers.count ? lhs.numbers[i] : 0
            let b = i < rhs.numbers.count ? rhs.numbers[i] : 0
            if a != b { return a < b }
        }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil): return false
        case (_?, nil): return true
        case (nil, _?): return false
        case let (a?, b?):
            let lhsIDs = a.split(separator: ".", omittingEmptySubsequences: false)
            let rhsIDs = b.split(separator: ".", omittingEmptySubsequences: false)
            for (l, r) in zip(lhsIDs, rhsIDs) {
                if l == r { continue }
                let lNum = l.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) ? Int(l) : nil
                let rNum = r.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) ? Int(r) : nil
                switch (lNum, rNum) {
                case let (ln?, rn?): return ln < rn
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return String(l) < String(r)
                }
            }
            return lhsIDs.count < rhsIDs.count
        }
    }
}

enum HostArchitecture: String, Codable, CaseIterable, Equatable {
    case arm64
    case x86_64

    /// 返回本机原生架构（在 Apple Silicon 上通过 Rosetta 运行 x86_64 进程时仍返回 arm64）。
    static var current: HostArchitecture {
        #if arch(arm64)
        return .arm64
        #else
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0, translated == 1 {
            return .arm64
        }
        return .x86_64
        #endif
    }
}

enum MachOInspector {
    struct SliceInfo: Equatable {
        let architecture: HostArchitecture
        let cpuSubtype: Int32
        let platform: UInt32?
        let minOSVersion: AppVersion?
    }

    private static let mhMagic64: UInt32 = 0xfeedfacf
    private static let mhCigam64: UInt32 = 0xcffaedfe
    private static let fatMagic: UInt32 = 0xcafebabe
    private static let fatCigam: UInt32 = 0xbebafeca
    private static let fatMagic64: UInt32 = 0xcafebabf
    private static let fatCigam64: UInt32 = 0xbfbafeca
    private static let cpuTypeARM64: Int32 = 0x0100000c
    private static let cpuTypeX8664: Int32 = 0x01000007
    private static let subtypeMask: UInt32 = 0x00ffffff

    static func architectures(at executableURL: URL) throws -> Set<HostArchitecture> {
        let parsed = try slices(at: executableURL)
        return Set(parsed.map(\.architecture))
    }

    static func slices(at executableURL: URL) throws -> [SliceInfo] {
        let handle = try FileHandle(forReadingFrom: executableURL)
        defer { try? handle.close() }

        let fileSize = try handle.seekToEnd()
        guard fileSize >= 32 else { return [] }
        try handle.seek(toOffset: 0)
        let header = handle.readData(ofLength: min(4096, Int(fileSize)))
        guard header.count >= 8 else { return [] }

        let magicLE = readUInt32LE(header, offset: 0)
        let magicBE = readUInt32BE(header, offset: 0)

        if magicLE == mhMagic64 || magicLE == mhCigam64 {
            if let slice = try parseThin64Slice(handle: handle, offset: 0, limit: fileSize) {
                return [slice]
            }
            return []
        }

        if magicBE == fatMagic || magicLE == fatCigam {
            let count = Int(readUInt32BE(header, offset: 4))
            guard count > 0, count <= 32 else { return [] }
            let needed = 8 + count * 20
            let data = header.count >= needed ? header : readRange(handle, offset: 0, length: needed)
            guard data.count >= needed else { return [] }
            var results = [SliceInfo]()
            for i in 0..<count {
                let entryOffset = 8 + i * 20
                let sliceOffset = UInt64(readUInt32BE(data, offset: entryOffset + 8))
                let sliceSize = UInt64(readUInt32BE(data, offset: entryOffset + 12))
                guard sliceOffset < fileSize, sliceSize >= 32, sliceOffset + sliceSize <= fileSize else { continue }
                if let slice = try parseThin64Slice(handle: handle, offset: sliceOffset, limit: sliceOffset + sliceSize) {
                    results.append(slice)
                }
            }
            return results
        }

        if magicBE == fatMagic64 || magicLE == fatCigam64 {
            let count = Int(readUInt32BE(header, offset: 4))
            guard count > 0, count <= 32 else { return [] }
            let needed = 8 + count * 32
            let data = header.count >= needed ? header : readRange(handle, offset: 0, length: needed)
            guard data.count >= needed else { return [] }
            var results = [SliceInfo]()
            for i in 0..<count {
                let entryOffset = 8 + i * 32
                let sliceOffset = readUInt64BE(data, offset: entryOffset + 8)
                let sliceSize = readUInt64BE(data, offset: entryOffset + 16)
                guard sliceOffset < fileSize, sliceSize >= 32, sliceSize <= fileSize - sliceOffset else { continue }
                if let slice = try parseThin64Slice(handle: handle, offset: sliceOffset, limit: sliceOffset + sliceSize) {
                    results.append(slice)
                }
            }
            return results
        }

        return []
    }

    private static func parseThin64Slice(handle: FileHandle, offset: UInt64, limit: UInt64) throws -> SliceInfo? {
        guard limit >= offset + 32 else { return nil }
        let hdr = readRange(handle, offset: offset, length: 32)
        guard hdr.count == 32 else { return nil }

        let magicLE = readUInt32LE(hdr, offset: 0)
        let bigEndian: Bool
        if magicLE == mhMagic64 {
            bigEndian = false
        } else if magicLE == mhCigam64 {
            bigEndian = true
        } else {
            return nil
        }

        func read32(_ data: Data, _ off: Int) -> UInt32 {
            bigEndian ? readUInt32BE(data, offset: off) : readUInt32LE(data, offset: off)
        }

        let cpu = Int32(bitPattern: read32(hdr, 4))
        let rawSubtype = read32(hdr, 8)
        let cleanSubtype = Int32(bitPattern: rawSubtype & subtypeMask)
        guard let arch = mapValidArchitecture(cpu: cpu, subtype: cleanSubtype) else { return nil }

        let ncmds = Int(read32(hdr, 16))
        let sizeofcmds = UInt64(read32(hdr, 20))
        guard ncmds >= 0, ncmds <= 4096, sizeofcmds <= 2 * 1024 * 1024, offset + 32 + sizeofcmds <= limit else {
            return nil
        }

        let cmdData = readRange(handle, offset: offset + 32, length: Int(sizeofcmds))
        guard cmdData.count == Int(sizeofcmds) else { return nil }

        var platform: UInt32?
        var minOS: AppVersion?
        var cursor = 0
        for _ in 0..<ncmds {
            guard cursor + 8 <= cmdData.count else { break }
            let cmd = read32(cmdData, cursor)
            let cmdsize = Int(read32(cmdData, cursor + 4))
            guard cmdsize >= 8, cursor + cmdsize <= cmdData.count else { break }

            if cmd == UInt32(LC_BUILD_VERSION), cmdsize >= 24 {
                let plat = read32(cmdData, cursor + 8)
                let packedMinOS = read32(cmdData, cursor + 12)
                platform = plat
                minOS = unpackVersion(packedMinOS)
            } else if cmd == UInt32(LC_VERSION_MIN_MACOSX), cmdsize >= 16 {
                let packedMinOS = read32(cmdData, cursor + 8)
                platform = platform ?? UInt32(PLATFORM_MACOS)
                minOS = minOS ?? unpackVersion(packedMinOS)
            }
            cursor += cmdsize
        }

        // 若明确声明了非 macOS 平台（如 iOS / Simulator），视为不兼容。
        if let platform, platform != UInt32(PLATFORM_MACOS) {
            return nil
        }

        return SliceInfo(architecture: arch, cpuSubtype: cleanSubtype, platform: platform, minOSVersion: minOS)
    }

    private static func mapValidArchitecture(cpu: Int32, subtype: Int32) -> HostArchitecture? {
        switch cpu {
        case cpuTypeARM64:
            // 仅接受常规 arm64 / arm64v8，拒绝第三方不可直接运行的 arm64e。
            guard subtype == CPU_SUBTYPE_ARM64_ALL || subtype == CPU_SUBTYPE_ARM64_V8 else { return nil }
            return .arm64
        case cpuTypeX8664:
            guard subtype == CPU_SUBTYPE_X86_64_ALL || subtype == CPU_SUBTYPE_X86_64_H else { return nil }
            return .x86_64
        default:
            return nil
        }
    }

    private static func unpackVersion(_ packed: UInt32) -> AppVersion {
        let major = Int((packed >> 16) & 0xffff)
        let minor = Int((packed >> 8) & 0xff)
        let patch = Int(packed & 0xff)
        return AppVersion(major: major, minor: minor, patch: patch)
    }

    private static func readRange(_ handle: FileHandle, offset: UInt64, length: Int) -> Data {
        do {
            try handle.seek(toOffset: offset)
            return handle.readData(ofLength: length)
        } catch {
            return Data()
        }
    }

    private static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        (UInt32(data[offset]) << 24)
            | (UInt32(data[offset + 1]) << 16)
            | (UInt32(data[offset + 2]) << 8)
            | UInt32(data[offset + 3])
    }

    private static func readUInt64BE(_ data: Data, offset: Int) -> UInt64 {
        (UInt64(readUInt32BE(data, offset: offset)) << 32)
            | UInt64(readUInt32BE(data, offset: offset + 4))
    }
}

struct SignedReleaseManifest: Codable, Equatable {
    let version: String
    let assetName: String
    let sha256: String
    let architectures: [String]
    let minSystemVersion: String?
    let signature: String
    /// 可选：已封装应用包的 CodeDirectory 摘要（十六进制），由 Ed25519 签名覆盖以直接绑定暂存应用内容。
    let appCDHash: String?

    init(
        version: String,
        assetName: String,
        sha256: String,
        architectures: [String],
        minSystemVersion: String?,
        signature: String,
        appCDHash: String? = nil
    ) {
        self.version = version
        self.assetName = assetName
        self.sha256 = sha256
        self.architectures = architectures
        self.minSystemVersion = minSystemVersion
        self.signature = signature
        self.appCDHash = appCDHash
    }

    var canonicalPayload: Data {
        let archs = Set(architectures.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            .sorted()
            .joined(separator: ",")
        let minOS = minSystemVersion?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var lines = [
            "VoxKey-Release-v1",
            "version=\(version.trimmingCharacters(in: .whitespacesAndNewlines))",
            "asset=\(assetName)",
            "sha256=\(sha256.lowercased())",
            "architectures=\(archs)",
            "min_os=\(minOS)"
        ]
        if let cdHash = appCDHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !cdHash.isEmpty {
            lines.append("app_cdhash=\(cdHash)")
        }
        let text = lines.joined(separator: "\n") + "\n"
        return Data(text.utf8)
    }

    func verifySignature(publicKeyData: Data) -> Bool {
        guard let sigData = Data(base64Encoded: signature),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData) else {
            return false
        }
        return key.isValidSignature(sigData, for: canonicalPayload)
    }
}

struct PublisherTrustPolicy: Equatable {
    let expectedBundleID: String
    /// 可选：编译期锁定的 Apple Developer ID Team ID（如 10 位字母数字）。
    let pinnedDeveloperIDTeamID: String?
    /// 可选：独立离线发布签名 Ed25519 公钥（32 字节原始公钥的 Base64）。
    let releasePublicKeyBase64: String?
    /// 是否允许从当前运行且通过 Apple Developer ID 验证的应用提取 Team ID 作为绑定锚点。
    let allowCurrentAppDeveloperIDBinding: Bool

    static let `default` = PublisherTrustPolicy(
        expectedBundleID: Bundle.main.bundleIdentifier ?? "com.geekmai.VoxKey",
        pinnedDeveloperIDTeamID: nil,
        releasePublicKeyBase64: "0XAPQzcncHYmZwEY75c6rBY+NZ1YSyynqo9sxrYBZAw=",
        allowCurrentAppDeveloperIDBinding: true
    )
}

enum ResolvedTrustAnchor: Equatable {
    case none
    case developerID(teamID: String)
    case ed25519(publicKeyData: Data, developerIDTeamID: String?)
}

enum ProcessIdentity {
    struct SigningInfo: Equatable {
        let bundleID: String?
        let teamID: String?
        let cdHash: Data?
        let isAdHoc: Bool
    }

    struct ProcessStartTime: Equatable {
        let seconds: UInt64
        let microseconds: UInt64
    }

    static func bsdInfo(of pid: pid_t) -> proc_bsdinfo? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let expected = Int32(MemoryLayout<proc_bsdinfo>.size)
        let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, expected)
        guard size == expected else { return nil }
        return info
    }

    static func parentPID(of pid: pid_t) -> pid_t? {
        bsdInfo(of: pid).map { pid_t($0.pbi_ppid) }
    }

    static func processStartTime(of pid: pid_t) -> ProcessStartTime? {
        bsdInfo(of: pid).map { ProcessStartTime(seconds: $0.pbi_start_tvsec, microseconds: $0.pbi_start_tvusec) }
    }

    static func executablePath(of pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let raw = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return URL(fileURLWithPath: raw).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// 按 `proc_listallpids` 实际返回的条目数完整扫描存活进程；遇失败或多次扩容仍截断时返回 `nil`。
    static func findRunningPIDs(
        forAppAt appURL: URL,
        expectedBundleID: String?,
        excluding excludedPIDs: Set<pid_t> = [ProcessInfo.processInfo.processIdentifier]
    ) -> [pid_t]? {
        guard let targetExec = Bundle(url: appURL)?.executableURL?.resolvingSymlinksInPath().standardizedFileURL.path else {
            return nil
        }
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return nil }

        var capacity = max(Int(estimated) + 128, 256)
        var pids = [pid_t]()
        var actualCount = -1
        for _ in 0..<4 {
            pids = [pid_t](repeating: 0, count: capacity)
            let count = Int(proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.size)))
            guard count >= 0 else { return nil }
            if count < capacity {
                actualCount = count
                break
            }
            capacity *= 2
        }
        guard actualCount >= 0 else { return nil }

        var matched = [pid_t]()
        for pid in pids.prefix(actualCount) where pid > 1 && !excludedPIDs.contains(pid) {
            guard executablePath(of: pid) == targetExec else { continue }
            if let expectedBundleID, let info = signingInfo(of: pid), let actualID = info.bundleID {
                guard actualID == expectedBundleID else { continue }
            }
            matched.append(pid)
        }
        return matched
    }

    static func signingInfo(of pid: pid_t) -> SigningInfo? {
        guard pid > 0 else { return nil }
        var guestCode: SecCode?
        let attrs = [kSecGuestAttributePid: NSNumber(value: pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &guestCode) == errSecSuccess,
              let guest = guestCode else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(guest, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return nil
        }
        return signingInfo(of: code)
    }

    static func signingInfo(ofBundleAt url: URL) -> SigningInfo? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return nil
        }
        return signingInfo(of: code)
    }

    static func signingInfo(of staticCode: SecStaticCode) -> SigningInfo? {
        var infoCF: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF) == errSecSuccess,
              let info = infoCF as? [String: Any] else {
            return nil
        }
        let bundleID = info[kSecCodeInfoIdentifier as String] as? String
        let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String
        let cdHash = info[kSecCodeInfoUnique as String] as? Data
        let flags = info[kSecCodeInfoFlags as String] as? UInt32 ?? 0
        let isAdHoc = (flags & SecCodeSignatureFlags.adhoc.rawValue) != 0
        return SigningInfo(bundleID: bundleID, teamID: teamID, cdHash: cdHash, isAdHoc: isAdHoc)
    }

    static func verifiedDeveloperIDTeamID(ofBundleAt url: URL, expectedBundleID: String) -> String? {
        guard isSafeRequirementToken(expectedBundleID) else { return nil }
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode,
              let info = signingInfo(of: code),
              !info.isAdHoc,
              let teamID = info.teamID,
              isSafeTeamID(teamID) else {
            return nil
        }
        guard validateDeveloperIDSignature(staticCode: code, expectedBundleID: expectedBundleID, teamID: teamID) else {
            return nil
        }
        return teamID
    }

    static func validateDeveloperIDSignature(at bundleURL: URL, expectedBundleID: String, teamID: String) -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return false
        }
        return validateDeveloperIDSignature(staticCode: code, expectedBundleID: expectedBundleID, teamID: teamID)
    }

    static func validateDeveloperIDSignature(staticCode: SecStaticCode, expectedBundleID: String, teamID: String) -> Bool {
        guard isSafeRequirementToken(expectedBundleID), isSafeTeamID(teamID) else { return false }
        let reqString =
            "anchor apple generic and identifier \"\(expectedBundleID)\" " +
            "and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ " +
            "and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ " +
            "and certificate leaf[subject.OU] = \"\(teamID)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(reqString as CFString, [], &requirement) == errSecSuccess,
              let req = requirement else {
            return false
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(staticCode, flags, req) == errSecSuccess
    }

    /// 验证整个 DMG 容器本身是否具备同团队的 Apple Developer ID 签名。
    static func validateDeveloperIDContainerSignature(at fileURL: URL, teamID: String) -> Bool {
        guard isSafeTeamID(teamID) else { return false }
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(fileURL as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return false
        }
        let reqString =
            "anchor apple generic " +
            "and certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */ " +
            "and certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */ " +
            "and certificate leaf[subject.OU] = \"\(teamID)\""
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(reqString as CFString, [], &requirement) == errSecSuccess,
              let req = requirement else {
            return false
        }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(code, flags, req) == errSecSuccess
    }

    static func validateStrictBundleSignature(at bundleURL: URL, expectedBundleID: String) -> Bool {
        guard isSafeRequirementToken(expectedBundleID) else { return false }
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return false
        }
        var requirement: SecRequirement?
        let reqString = "identifier \"\(expectedBundleID)\""
        guard SecRequirementCreateWithString(reqString as CFString, [], &requirement) == errSecSuccess,
              let req = requirement else {
            return false
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        return SecStaticCodeCheckValidity(code, flags, req) == errSecSuccess
    }

    static func isSafeRequirementToken(_ token: String) -> Bool {
        !token.isEmpty && token.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) ||
            (scalar.value >= 65 && scalar.value <= 90) ||
            (scalar.value >= 97 && scalar.value <= 122) ||
            scalar.value == 46 || scalar.value == 45 || scalar.value == 95
        }
    }

    static func isSafeTeamID(_ teamID: String) -> Bool {
        teamID.count == 10 && teamID.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57) ||
            (scalar.value >= 65 && scalar.value <= 90)
        }
    }

    /// 严格核验目标进程：存在、父子关系匹配、进程启动时间一致（防 PID 复用）、可执行路径一致、签名标识/哈希匹配。
    static func verifyProcess(
        pid: pid_t,
        expectedExecutablePath: String,
        expectedBundleID: String,
        expectedCDHash: Data?,
        requiredParentOf childPID: pid_t? = nil,
        expectedParentPID: pid_t? = nil,
        expectedStartTime: ProcessStartTime? = nil
    ) -> Bool {
        guard pid > 1 else { return false }
        if let childPID {
            guard parentPID(of: childPID) == pid else { return false }
        }
        if let expectedParentPID {
            guard parentPID(of: pid) == expectedParentPID else { return false }
        }
        if let expectedStartTime {
            guard processStartTime(of: pid) == expectedStartTime else { return false }
        }
        let canonicalExpected = URL(fileURLWithPath: expectedExecutablePath)
            .resolvingSymlinksInPath()
            .standardizedFileURL
            .path
        guard let actualPath = executablePath(of: pid), actualPath == canonicalExpected else {
            return false
        }
        guard let info = signingInfo(of: pid), info.bundleID == expectedBundleID else {
            return false
        }
        if let expectedCDHash, info.cdHash != expectedCDHash {
            return false
        }
        return true
    }

    static func verifyParentMenuBarProcess(
        claimedParentPID: pid_t,
        currentAppURL: URL = Bundle.main.bundleURL,
        expectedBundleID: String? = Bundle.main.bundleIdentifier
    ) -> Bool {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        guard claimedParentPID > 1,
              claimedParentPID != selfPID,
              claimedParentPID == getppid(),
              let expectedBundleID,
              let executableURL = Bundle(url: currentAppURL)?.executableURL else {
            return false
        }
        let selfSigning = signingInfo(of: selfPID)
        return verifyProcess(
            pid: claimedParentPID,
            expectedExecutablePath: executableURL.path,
            expectedBundleID: expectedBundleID,
            expectedCDHash: selfSigning?.cdHash,
            requiredParentOf: selfPID
        )
    }
}

struct UpdateRelease: Codable, Equatable {
    let version: AppVersion
    let tagName: String
    let name: String
    let htmlURL: URL
    let notes: String
    let assetName: String?
    let assetURL: URL?
    let assetSize: Int64
    let sha256: String?
    let manifestName: String?
    let manifestURL: URL?
    let publishedAt: Date?

    init(
        version: AppVersion,
        tagName: String,
        name: String,
        htmlURL: URL,
        notes: String,
        assetName: String?,
        assetURL: URL?,
        assetSize: Int64,
        sha256: String?,
        manifestName: String? = nil,
        manifestURL: URL? = nil,
        publishedAt: Date? = nil
    ) {
        self.version = version
        self.tagName = tagName
        self.name = name
        self.htmlURL = htmlURL
        self.notes = notes
        self.assetName = assetName
        self.assetURL = assetURL
        self.assetSize = assetSize
        self.sha256 = sha256
        self.manifestName = manifestName
        self.manifestURL = manifestURL
        self.publishedAt = publishedAt
    }
}

enum UpdateCheckOutcome: Equatable {
    case upToDate(current: AppVersion)
    case available(UpdateRelease)
}

enum UpdateInstallCapability: Equatable {
    case manualWebPage
    case downloadPackageOnly
    case autoInstallInPlace
}

enum UpdateApplyOutcome: Equatable {
    case restarting
    case savedDMG(URL, opened: Bool)
    case savedVerifiedApp(URL)
}

enum UpdateError: LocalizedError, Equatable {
    case invalidResponse
    case httpStatus(Int)
    case missingAsset
    case missingDigest
    case untrustedURL
    case untrustedPublisher
    case manifestInvalid(String)
    case checksumMismatch
    case mountFailed
    case invalidAppBundle(String)
    case incompatibleArchitecture(HostArchitecture)
    case incompatibleSystem(required: String, current: String)
    case signatureInvalid
    case atomicSwapUnsupported
    case helperFailed
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "无法解析 GitHub 版本信息"
        case let .httpStatus(code): return code == 403 ? "GitHub 请求频率受限，请稍后再试" : "检查更新失败（HTTP \(code)）"
        case .missingAsset: return "该版本未附带适用于当前架构的 macOS 安装包（DMG）"
        case .missingDigest: return "安装包缺少 SHA-256 校验信息，请在 GitHub 手动下载"
        case .untrustedURL: return "下载链接来源不受信任，已终止更新"
        case .untrustedPublisher: return "当前版本无法建立受信任的发布者签名验证，请前往 GitHub 官方发布页手动下载"
        case let .manifestInvalid(reason): return "发布签名清单校验失败（\(reason)），请前往 GitHub 手动下载"
        case .checksumMismatch: return "安装包 SHA-256 校验不匹配，已取消更新"
        case .mountFailed: return "无法挂载安装包镜像"
        case let .invalidAppBundle(reason): return "安装包校验失败：\(reason)"
        case let .incompatibleArchitecture(arch): return "安装包不支持当前设备架构（\(arch.rawValue)）"
        case let .incompatibleSystem(required, current): return "新版本需要 macOS \(required)，当前系统为 macOS \(current)"
        case .signatureInvalid: return "新版本应用签名或发布者校验未通过，请前往 GitHub 手动下载"
        case .atomicSwapUnsupported: return "当前磁盘卷不支持原子替换，请前往 GitHub 手动安装"
        case .helperFailed: return "无法启动更新替换进程"
        case .cancelled: return "已取消更新"
        }
    }

    var shouldOfferManualDownload: Bool {
        switch self {
        case .missingAsset, .missingDigest, .untrustedPublisher, .manifestInvalid,
             .incompatibleArchitecture, .incompatibleSystem, .signatureInvalid,
             .atomicSwapUnsupported, .helperFailed:
            return true
        default:
            return false
        }
    }
}

/// 独立同卷原子替换、启动确认与安全回滚执行器（由 `VoxKey --update-helper` 驱动）。
enum UpdateSwapper {
    struct Plan: Codable {
        let targetAppPath: String
        let stagedAppPath: String
        let stagingDirPath: String
        let workDirPath: String
        let expectedBundleID: String
        let expectedOldExecutablePath: String
        let expectedOldCDHashBase64: String?
        let expectedNewVersion: String
        let parentPID: pid_t
        let settingsPID: pid_t
        let confirmTimeoutSeconds: Double
        let stabilityWindowSeconds: Double
        let manifest: SignedReleaseManifest?
        let dmgPath: String?

        init(
            targetAppPath: String,
            stagedAppPath: String,
            stagingDirPath: String,
            workDirPath: String,
            expectedBundleID: String,
            expectedOldExecutablePath: String,
            expectedOldCDHashBase64: String?,
            expectedNewVersion: String,
            parentPID: pid_t,
            settingsPID: pid_t,
            confirmTimeoutSeconds: Double,
            stabilityWindowSeconds: Double,
            manifest: SignedReleaseManifest? = nil,
            dmgPath: String? = nil
        ) {
            self.targetAppPath = targetAppPath
            self.stagedAppPath = stagedAppPath
            self.stagingDirPath = stagingDirPath
            self.workDirPath = workDirPath
            self.expectedBundleID = expectedBundleID
            self.expectedOldExecutablePath = expectedOldExecutablePath
            self.expectedOldCDHashBase64 = expectedOldCDHashBase64
            self.expectedNewVersion = expectedNewVersion
            self.parentPID = parentPID
            self.settingsPID = settingsPID
            self.confirmTimeoutSeconds = confirmTimeoutSeconds
            self.stabilityWindowSeconds = stabilityWindowSeconds
            self.manifest = manifest
            self.dmgPath = dmgPath
        }
    }

    struct PlanValidationContext {
        let helperAppURL: URL
        let helperExecutablePath: String
        let helperBundleID: String
        let helperCDHash: Data?
        let invokingPID: pid_t
        let allowedTempRoot: URL
        let currentUID: uid_t
        let requireInvokingSettingsPID: Bool
    }

    struct ValidatedPlanPaths {
        let targetApp: URL
        let stagedApp: URL
        let stagingDir: URL
        let workDir: URL?
        let dmgURL: URL?
        let enforcedCDHash: Data?
    }

    struct LaunchResult {
        let status: Int32
        let pid: pid_t?
    }

    struct LaunchedAppConfirmation {
        let pid: pid_t
        let version: String
    }

    struct Operations {
        var verifyProcess: (pid_t, String, String, Data?, pid_t?, ProcessIdentity.ProcessStartTime?) -> Bool
        var processStartTime: (pid_t) -> ProcessIdentity.ProcessStartTime?
        var isProcessAlive: (pid_t) -> Bool
        var terminateAndWait: (pid_t, TimeInterval) -> Bool
        var verifyStagedBundle: (URL, URL, AppVersion, String, SignedReleaseManifest?) -> Bool {
            didSet { customStagedBundleVerifier = true }
        }
        var verifyStagedContentBinding: (URL, URL, URL?, SignedReleaseManifest?) -> Bool {
            didSet { customContentBindingVerifier = true }
        }
        var bundleCDHash: (URL) -> Data?
        var atomicSwap: (URL, URL) throws -> Void
        var launchApp: (URL, [String]) -> LaunchResult
        var findAppProcesses: (URL, String) -> [pid_t]?
        var readReadyMarker: (URL) -> LaunchedAppConfirmation?
        var verifyLaunchedPID: (pid_t, URL, String) -> Bool
        var sleepInterval: (TimeInterval) -> Void
        var recordFailure: (String) -> Void
        var cleanupPaths: ([URL]) -> Void
        fileprivate var customStagedBundleVerifier: Bool = false
        fileprivate var customContentBindingVerifier: Bool = false

        static var live: Operations {
            Operations(
                verifyProcess: { pid, execPath, bundleID, cdHash, requiredChild, startTime in
                    ProcessIdentity.verifyProcess(
                        pid: pid,
                        expectedExecutablePath: execPath,
                        expectedBundleID: bundleID,
                        expectedCDHash: cdHash,
                        requiredParentOf: requiredChild,
                        expectedStartTime: startTime
                    )
                },
                processStartTime: { pid in
                    ProcessIdentity.processStartTime(of: pid)
                },
                isProcessAlive: { pid in
                    guard pid > 1 else { return false }
                    return kill(pid, 0) == 0 || errno == EPERM
                },
                terminateAndWait: { pid, timeout in
                    guard pid > 1 else { return true }
                    if kill(pid, SIGTERM) != 0 {
                        return errno == ESRCH
                    }
                    let deadline = Date().addingTimeInterval(timeout)
                    while Date() < deadline {
                        if kill(pid, 0) != 0 && errno == ESRCH { return true }
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                    return kill(pid, 0) != 0 && errno == ESRCH
                },
                verifyStagedBundle: { targetApp, stagedApp, expectedVersion, expectedBundleID, manifest in
                    let policy = PublisherTrustPolicy(
                        expectedBundleID: expectedBundleID,
                        pinnedDeveloperIDTeamID: PublisherTrustPolicy.default.pinnedDeveloperIDTeamID,
                        releasePublicKeyBase64: PublisherTrustPolicy.default.releasePublicKeyBase64,
                        allowCurrentAppDeveloperIDBinding: PublisherTrustPolicy.default.allowCurrentAppDeveloperIDBinding
                    )
                    let anchor = Updater.resolveTrustAnchor(policy: policy, currentAppURL: targetApp)
                    let currentVer = (Bundle(url: targetApp)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
                        .flatMap(AppVersion.init) ?? AppVersion.current
                    do {
                        try Updater.verifyStagedApp(
                            at: stagedApp,
                            expectedVersion: expectedVersion,
                            currentVersion: currentVer,
                            expectedBundleID: expectedBundleID,
                            trustAnchor: anchor,
                            hostArch: HostArchitecture.current,
                            currentOSVersion: AppVersion.fromOperatingSystemVersion(ProcessInfo.processInfo.operatingSystemVersion),
                            manifest: manifest
                        )
                        return true
                    } catch {
                        return false
                    }
                },
                verifyStagedContentBinding: { targetApp, stagedApp, dmgURL, manifest in
                    let expectedBundleID = Bundle(url: targetApp)?.bundleIdentifier ?? PublisherTrustPolicy.default.expectedBundleID
                    let policy = PublisherTrustPolicy(
                        expectedBundleID: expectedBundleID,
                        pinnedDeveloperIDTeamID: PublisherTrustPolicy.default.pinnedDeveloperIDTeamID,
                        releasePublicKeyBase64: PublisherTrustPolicy.default.releasePublicKeyBase64,
                        allowCurrentAppDeveloperIDBinding: PublisherTrustPolicy.default.allowCurrentAppDeveloperIDBinding
                    )
                    let anchor = Updater.resolveTrustAnchor(policy: policy, currentAppURL: targetApp)
                    return Updater.verifyStagedBundleContentBinding(
                        stagedApp: stagedApp,
                        dmgURL: dmgURL,
                        trustAnchor: anchor,
                        manifest: manifest
                    )
                },
                bundleCDHash: { bundleURL in
                    ProcessIdentity.signingInfo(ofBundleAt: bundleURL)?.cdHash
                },
                atomicSwap: { first, second in
                    try UpdateSwapper.performSameVolumeSwap(first, second)
                },
                launchApp: { appURL, extraArgs in
                    UpdateSwapper.launchApplicationTrackingPID(at: appURL, arguments: extraArgs)
                },
                findAppProcesses: { appURL, bundleID in
                    ProcessIdentity.findRunningPIDs(forAppAt: appURL, expectedBundleID: bundleID)
                },
                readReadyMarker: { markerURL in
                    UpdateSwapper.parseReadyMarker(at: markerURL)
                },
                verifyLaunchedPID: { pid, targetAppURL, expectedBundleID in
                    guard pid > 1, (kill(pid, 0) == 0 || errno == EPERM) else { return false }
                    guard let expectedExec = Bundle(url: targetAppURL)?.executableURL?.resolvingSymlinksInPath().standardizedFileURL.path,
                          let actualExec = ProcessIdentity.executablePath(of: pid),
                          actualExec == expectedExec else {
                        return false
                    }
                    return ProcessIdentity.signingInfo(of: pid)?.bundleID == expectedBundleID
                },
                sleepInterval: { interval in
                    Thread.sleep(forTimeInterval: interval)
                },
                recordFailure: { reason in
                    Updater.recordSwapFailure(reason)
                },
                cleanupPaths: { urls in
                    let fm = FileManager.default
                    for url in urls where !url.path.isEmpty {
                        try? fm.removeItem(at: url)
                    }
                }
            )
        }
    }

    static func launchApplicationTrackingPID(at appURL: URL, arguments: [String]) -> LaunchResult {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = true
        config.activates = true
        config.arguments = arguments

        let semaphore = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock(initialState: LaunchResult(status: 1, pid: nil))

        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, error in
            result.withLock { $0 = LaunchResult(status: error == nil ? 0 : 1, pid: app?.processIdentifier) }
            semaphore.signal()
        }

        if semaphore.wait(timeout: .now() + 10) == .timedOut {
            return LaunchResult(status: 124, pid: nil)
        }
        return result.withLock { $0 }
    }

    /// 严格校验计划来源、路径归属、目录权限与自身身份绑定，拒绝任意路径篡改或误删。
    static func validatePlan(
        _ plan: Plan,
        planFileURL: URL?,
        context: PlanValidationContext
    ) -> ValidatedPlanPaths? {
        let fm = FileManager.default

        func isOwnedNonSymlinkDirectory(_ url: URL, requirePrivateMode: Bool) -> Bool {
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard vals?.isDirectory == true, vals?.isSymbolicLink != true else { return false }
            guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return false }
            if let owner = attrs[.ownerAccountID] as? NSNumber, owner.uint32Value != context.currentUID {
                return false
            }
            if requirePrivateMode,
               let perms = attrs[.posixPermissions] as? NSNumber,
               (perms.intValue & 0o022) != 0 {
                return false
            }
            return true
        }

        // 1. 绑定目标应用为 helper 自身所在 .app，禁止替换为任意其他路径。
        let canonicalHelperApp = context.helperAppURL.resolvingSymlinksInPath().standardizedFileURL
        let targetApp = URL(fileURLWithPath: plan.targetAppPath).resolvingSymlinksInPath().standardizedFileURL
        guard targetApp == canonicalHelperApp, targetApp.pathExtension == "app" else {
            return nil
        }

        // 2. 绑定身份信息为 helper 自身真实身份。
        let canonicalHelperExec = URL(fileURLWithPath: context.helperExecutablePath).resolvingSymlinksInPath().standardizedFileURL.path
        let planExec = URL(fileURLWithPath: plan.expectedOldExecutablePath).resolvingSymlinksInPath().standardizedFileURL.path
        guard plan.expectedBundleID == context.helperBundleID,
              planExec == canonicalHelperExec else {
            return nil
        }
        let planCDHash = plan.expectedOldCDHashBase64.flatMap { Data(base64Encoded: $0) }
        if let helperCDHash = context.helperCDHash {
            if let planCDHash, planCDHash != helperCDHash { return nil }
        }

        // 3. 限制 stagingDir 必须为目标应用同级、属主受控且以 `.VoxKey-update-` 开头的真实目录。
        let stagingDir = URL(fileURLWithPath: plan.stagingDirPath).standardizedFileURL
        guard isOwnedNonSymlinkDirectory(stagingDir, requirePrivateMode: true),
              stagingDir.lastPathComponent.hasPrefix(".VoxKey-update-"),
              stagingDir.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL ==
                  targetApp.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL else {
            return nil
        }

        // 4. 若从 CLI 传入 plan 文件，要求 plan 文件为受控 stagingDir 内的普通文件且不可被他组写入。
        if let planFileURL {
            let stdPlan = planFileURL.standardizedFileURL
            let vals = try? stdPlan.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard vals?.isRegularFile == true,
                  vals?.isSymbolicLink != true,
                  stdPlan.deletingLastPathComponent() == stagingDir else {
                return nil
            }
            if let attrs = try? fm.attributesOfItem(atPath: stdPlan.path) {
                if let owner = attrs[.ownerAccountID] as? NSNumber, owner.uint32Value != context.currentUID {
                    return nil
                }
                if let perms = attrs[.posixPermissions] as? NSNumber, (perms.intValue & 0o022) != 0 {
                    return nil
                }
            }
        }

        // 5. 限制 stagedApp 必须是 stagingDir 直接子项 VoxKey.app（非符号链接）。
        let stagedApp = URL(fileURLWithPath: plan.stagedAppPath).standardizedFileURL
        guard stagedApp == stagingDir.appendingPathComponent("VoxKey.app", isDirectory: true) else {
            return nil
        }
        if fm.fileExists(atPath: stagedApp.path) {
            let vals = try? stagedApp.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard vals?.isDirectory == true, vals?.isSymbolicLink != true else { return nil }
        }

        // 6. 限制 workDir（若提供）必须位于受控临时根目录且以 `VoxKey-Update-` 开头，绝不递归清理任意目录。
        var validatedWorkDir: URL?
        if !plan.workDirPath.isEmpty {
            let workDir = URL(fileURLWithPath: plan.workDirPath).standardizedFileURL
            let allowedTemp = context.allowedTempRoot.resolvingSymlinksInPath().standardizedFileURL
            guard workDir.lastPathComponent.hasPrefix("VoxKey-Update-"),
                  workDir.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == allowedTemp,
                  isOwnedNonSymlinkDirectory(workDir, requirePrivateMode: true) else {
                return nil
            }
            validatedWorkDir = workDir
        }

        // 6b. 限制 dmgPath（若提供）必须为已校验 workDir 内的普通非符号链接 .dmg 文件。
        var validatedDMG: URL?
        if let dmgPath = plan.dmgPath, !dmgPath.isEmpty {
            guard let workDir = validatedWorkDir else { return nil }
            let dmgURL = URL(fileURLWithPath: dmgPath).standardizedFileURL
            let vals = try? dmgURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard vals?.isRegularFile == true,
                  vals?.isSymbolicLink != true,
                  Updater.isSafeFilename(dmgURL.lastPathComponent, requiredExtension: ".dmg"),
                  dmgURL.deletingLastPathComponent() == workDir else {
                return nil
            }
            validatedDMG = dmgURL
        }

        // 7. 严格 CLI 模式下，settingsPID 必须等于实际拉起 helper 的父进程 PID。
        if context.requireInvokingSettingsPID {
            guard plan.settingsPID > 1, plan.settingsPID == context.invokingPID else {
                return nil
            }
        }

        return ValidatedPlanPaths(
            targetApp: targetApp,
            stagedApp: stagedApp,
            stagingDir: stagingDir,
            workDir: validatedWorkDir,
            dmgURL: validatedDMG,
            enforcedCDHash: context.helperCDHash ?? planCDHash
        )
    }

    static func runCLI(arguments: [String]) -> Int32 {
        // 在调用 setsid() 之前记录实际拉起 helper 的父进程 PID，避免断链后丢失来源。
        let invokingPID = getppid()
        signal(SIGHUP, SIG_IGN)
        _ = setsid()

        guard let idx = arguments.firstIndex(of: "--plan"), idx + 1 < arguments.count else {
            return 2
        }
        let planURL = URL(fileURLWithPath: arguments[idx + 1])
        guard let data = try? Data(contentsOf: planURL),
              let plan = try? JSONDecoder().decode(Plan.self, from: data) else {
            return 2
        }

        let selfPID = ProcessInfo.processInfo.processIdentifier
        guard let bundleID = Bundle.main.bundleIdentifier,
              let selfExec = ProcessIdentity.executablePath(of: selfPID) ?? Bundle.main.executableURL?.path else {
            return 2
        }
        let selfSigning = ProcessIdentity.signingInfo(of: selfPID)
        let context = PlanValidationContext(
            helperAppURL: Bundle.main.bundleURL,
            helperExecutablePath: selfExec,
            helperBundleID: bundleID,
            helperCDHash: selfSigning?.cdHash,
            invokingPID: invokingPID,
            allowedTempRoot: FileManager.default.temporaryDirectory,
            currentUID: getuid(),
            requireInvokingSettingsPID: true
        )
        guard let validated = validatePlan(plan, planFileURL: planURL, context: context) else {
            // 计划来源或路径校验未通过：绝不发任何信号、不触碰路径、也不污染应用偏好。
            return 3
        }
        return execute(plan: plan, validatedPaths: validated, ops: .live)
    }

    /// 严格要求内核级同卷原子交换（RENAME_SWAP），绝不回退到可能遗留破损目录的三步 rename。
    static func performSameVolumeSwap(_ first: URL, _ second: URL) throws {
        let rc = first.withUnsafeFileSystemRepresentation { p1 -> Int32 in
            guard let p1 else { errno = EINVAL; return -1 }
            return second.withUnsafeFileSystemRepresentation { p2 -> Int32 in
                guard let p2 else { errno = EINVAL; return -1 }
                return renamex_np(p1, p2, UInt32(RENAME_SWAP))
            }
        }
        if rc == 0 { return }
        let err = errno
        if err == ENOTSUP || err == EINVAL || err == EXDEV {
            throw UpdateError.atomicSwapUnsupported
        }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
    }

    @discardableResult
    static func writeLaunchConfirmationIfRequested(
        arguments: [String] = CommandLine.arguments,
        currentVersion: AppVersion = AppVersion.current
    ) -> Bool {
        guard let idx = arguments.firstIndex(of: "--update-confirm"),
              idx + 1 < arguments.count else {
            return false
        }
        let markerURL = URL(fileURLWithPath: arguments[idx + 1]).standardizedFileURL
        let parentURL = markerURL.deletingLastPathComponent()
        let parentName = parentURL.lastPathComponent
        guard parentName.hasPrefix(".VoxKey-update-"),
              Updater.isSafeFilename(markerURL.lastPathComponent) else {
            return false
        }
        let fm = FileManager.default
        let parentVals = try? parentURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard parentVals?.isDirectory == true, parentVals?.isSymbolicLink != true else {
            return false
        }
        if let attrs = try? fm.attributesOfItem(atPath: parentURL.path),
           let owner = attrs[.ownerAccountID] as? NSNumber,
           owner.uint32Value != getuid() {
            return false
        }
        let payload = "pid=\(ProcessInfo.processInfo.processIdentifier)\nversion=\(currentVersion.raw)\n"
        do {
            try Data(payload.utf8).write(to: markerURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: markerURL.path)
            return true
        } catch {
            return false
        }
    }

    static func parseReadyMarker(at url: URL) -> LaunchedAppConfirmation? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var pid: pid_t?
        var version: String?
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            if parts[0] == "pid" { pid = pid_t(parts[1]) }
            if parts[0] == "version" { version = String(parts[1]) }
        }
        guard let pid, pid > 1, let version, !version.isEmpty else { return nil }
        return LaunchedAppConfirmation(pid: pid, version: version)
    }

    @discardableResult
    static func execute(
        plan: Plan,
        validatedPaths: ValidatedPlanPaths? = nil,
        ops: Operations
    ) -> Int32 {
        let targetApp = validatedPaths?.targetApp ?? URL(fileURLWithPath: plan.targetAppPath)
        let stagedApp = validatedPaths?.stagedApp ?? URL(fileURLWithPath: plan.stagedAppPath)
        let stagingDir = validatedPaths?.stagingDir ?? URL(fileURLWithPath: plan.stagingDirPath)
        let workDir: URL? = validatedPaths != nil
            ? validatedPaths?.workDir
            : (plan.workDirPath.isEmpty ? nil : URL(fileURLWithPath: plan.workDirPath))
        let dmgURL: URL? = validatedPaths != nil
            ? validatedPaths?.dmgURL
            : (plan.dmgPath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) })
        let expectedCDHash = validatedPaths?.enforcedCDHash ?? plan.expectedOldCDHashBase64.flatMap { Data(base64Encoded: $0) }
        let fm = FileManager.default

        // 1. 强制认证活着且身份合法的调用者。认证未通过或调用者已死：严格零副作用拒绝（绝不清理目录、不写偏好、不发信号、不交换）！
        var settingsStartTime: ProcessIdentity.ProcessStartTime?
        var parentStartTime: ProcessIdentity.ProcessStartTime?

        let settingsAlive = plan.settingsPID > 1 && ops.isProcessAlive(plan.settingsPID)
        let parentAlive = plan.parentPID > 1 && ops.isProcessAlive(plan.parentPID)

        if validatedPaths != nil {
            // CLI 受控模式下必须有存活且通过身份验证的设置调用进程。
            guard plan.settingsPID > 1, settingsAlive else { return 3 }
        }
        if plan.settingsPID > 1 {
            guard settingsAlive,
                  ops.verifyProcess(
                      plan.settingsPID,
                      plan.expectedOldExecutablePath,
                      plan.expectedBundleID,
                      expectedCDHash,
                      nil,
                      nil
                  ) else {
                return validatedPaths != nil ? 3 : 1
            }
            settingsStartTime = ops.processStartTime(plan.settingsPID)
        }
        if plan.parentPID > 1 {
            // 若声明了 parentPID，主进程必须存活且通过身份及亲缘核验；绝不在死亡后跳过核验。
            if plan.settingsPID > 1 && !settingsAlive {
                return validatedPaths != nil ? 3 : 1
            }
            let requiredChild: pid_t? = settingsAlive ? plan.settingsPID : nil
            guard parentAlive,
                  ops.verifyProcess(
                      plan.parentPID,
                      plan.expectedOldExecutablePath,
                      plan.expectedBundleID,
                      expectedCDHash,
                      requiredChild,
                      nil
                  ) else {
                return validatedPaths != nil ? 3 : 1
            }
            parentStartTime = ops.processStartTime(plan.parentPID)
        }

        // --- 至此已认证本次受控事务，以下失败才允许清理本次事务路径与记录失败反馈 ---

        func cleanupList(includeStaging: Bool) -> [URL] {
            var list = [URL]()
            if includeStaging {
                list.append(stagedApp)
                list.append(stagingDir)
            }
            if let workDir { list.append(workDir) }
            return list
        }

        func abortBeforeSwap(_ reason: String, relaunchOld: Bool) -> Int32 {
            ops.cleanupPaths(cleanupList(includeStaging: true))
            ops.recordFailure(reason)
            if relaunchOld {
                _ = ops.launchApp(targetApp, ["--update-rollback-notice"])
            }
            return 1
        }

        guard let expectedNewVersion = AppVersion(plan.expectedNewVersion) else {
            return abortBeforeSwap("更新计划目标版本号无效，已保留原版本", relaunchOld: false)
        }

        // 2. 在发送任何信号前确认目标与暂存包存在，并核验暂存包身份、签名及纯 Ed25519 内容绑定。
        guard fm.fileExists(atPath: targetApp.path), fm.fileExists(atPath: stagedApp.path) else {
            return abortBeforeSwap("更新暂存包缺失，已保留原版本", relaunchOld: false)
        }
        guard ops.verifyStagedBundle(targetApp, stagedApp, expectedNewVersion, plan.expectedBundleID, plan.manifest) else {
            return abortBeforeSwap("暂存包发布者身份或兼容性复核未通过，已保留原版本", relaunchOld: false)
        }
        if !ops.customStagedBundleVerifier || ops.customContentBindingVerifier {
            guard ops.verifyStagedContentBinding(targetApp, stagedApp, dmgURL, plan.manifest) else {
                return abortBeforeSwap("暂存包内容与已签名发布清单/镜像绑定核验未通过，已保留原版本", relaunchOld: false)
            }
        }
        let provenStagedCDHash = ops.bundleCDHash(stagedApp)

        // 3. 每次发送 SIGTERM 前立即复核进程身份与启动时间，防等待窗口内 PID 复用。
        var parentExited = false
        if plan.parentPID > 1 && ops.isProcessAlive(plan.parentPID) {
            let childForCheck: pid_t? = (plan.settingsPID > 1 && ops.isProcessAlive(plan.settingsPID)) ? plan.settingsPID : nil
            guard ops.verifyProcess(
                plan.parentPID,
                plan.expectedOldExecutablePath,
                plan.expectedBundleID,
                expectedCDHash,
                childForCheck,
                parentStartTime
            ) else {
                return abortBeforeSwap("发信号前主进程身份发生变化，已终止自动替换", relaunchOld: false)
            }
            guard ops.terminateAndWait(plan.parentPID, 10.0) else {
                return abortBeforeSwap("旧版本主进程未能及时退出，已保留原版本", relaunchOld: false)
            }
            parentExited = true
        }

        if plan.settingsPID > 1 && ops.isProcessAlive(plan.settingsPID) {
            guard ops.verifyProcess(
                plan.settingsPID,
                plan.expectedOldExecutablePath,
                plan.expectedBundleID,
                expectedCDHash,
                nil,
                settingsStartTime
            ) else {
                return abortBeforeSwap("发信号前设置进程身份发生变化，已终止自动替换", relaunchOld: parentExited)
            }
            guard ops.terminateAndWait(plan.settingsPID, 10.0) else {
                return abortBeforeSwap("设置窗口未能及时退出，已保留原版本", relaunchOld: parentExited)
            }
        }

        // 4. 交换前再次复核暂存包身份与摘要（消除退出等待窗口内的暂存包替换风险），再执行严格同卷原子交换。
        guard fm.fileExists(atPath: stagedApp.path),
              ops.verifyStagedBundle(targetApp, stagedApp, expectedNewVersion, plan.expectedBundleID, plan.manifest) else {
            return abortBeforeSwap("交换前暂存包复核未通过，已保留原版本", relaunchOld: parentExited)
        }
        if let provenStagedCDHash {
            guard ops.bundleCDHash(stagedApp) == provenStagedCDHash else {
                return abortBeforeSwap("交换前暂存包代码摘要发生变化，已保留原版本", relaunchOld: parentExited)
            }
        }

        do {
            try ops.atomicSwap(stagedApp, targetApp)
        } catch UpdateError.atomicSwapUnsupported {
            return abortBeforeSwap("当前磁盘卷不支持原子交换，已安全取消替换并保留原版本", relaunchOld: parentExited)
        } catch {
            return abortBeforeSwap("原子替换应用失败，已保留原版本", relaunchOld: parentExited)
        }

        // 5. 启动新版本并可靠追踪实例 PID，等待启动确认，期间严格保留旧版备份。
        let readyMarker = stagingDir.appendingPathComponent("launched-\(UUID().uuidString).ok")
        try? fm.removeItem(at: readyMarker)

        func rollback(cause: String, trackedPIDs: Set<pid_t>, launchTimedOutInFlight: Bool = false) -> Int32 {
            let selfPID = ProcessInfo.processInfo.processIdentifier
            var allNewInstancesExited = !launchTimedOutInFlight
            var candidatePIDs = trackedPIDs

            if let scanned = ops.findAppProcesses(targetApp, plan.expectedBundleID) {
                for found in scanned { candidatePIDs.insert(found) }
            } else {
                // 进程扫描失败或发生截断，无法证明无残留实例，禁止自动并行启动旧版。
                allNewInstancesExited = false
            }
            candidatePIDs.remove(selfPID)

            for pid in candidatePIDs where pid > 1 && ops.isProcessAlive(pid) {
                if ops.verifyLaunchedPID(pid, targetApp, plan.expectedBundleID) {
                    if !ops.terminateAndWait(pid, 5.0) {
                        allNewInstancesExited = false
                    }
                } else {
                    // 已追踪的新实例仍然存活但无法核实身份：绝不误杀，也绝不并行拉起旧版！
                    allNewInstancesExited = false
                }
            }

            // 再次完整扫描确认没有任何残留新版进程存活。
            if let remainingScan = ops.findAppProcesses(targetApp, plan.expectedBundleID) {
                let remaining = remainingScan.filter { $0 != selfPID && $0 > 1 }
                if !remaining.isEmpty {
                    allNewInstancesExited = false
                }
            } else {
                allNewInstancesExited = false
            }

            do {
                try ops.atomicSwap(stagedApp, targetApp)
            } catch {
                // 反向交换失败：绝不删除旧版备份 stagedApp 与 stagingDir，也不拉起当前仍为新版的 targetApp。
                ops.cleanupPaths(cleanupList(includeStaging: false))
                ops.recordFailure("\(cause)，且自动回滚失败；旧版本仍完整保留于 \(stagedApp.path)，请手动恢复或前往 GitHub 重新安装")
                return 1
            }

            // 反向交换成功，目标路径已恢复为旧版；清理失败的新版暂存包与工作目录。
            ops.cleanupPaths(cleanupList(includeStaging: true))

            // 若新版本实例未确认退出、身份无法核实、扫描失败或启动请求仍在异步进行中，绝不并行启动旧版！
            guard allNewInstancesExited else {
                ops.recordFailure("\(cause)；已恢复旧版本文件，但无法确认新版本进程已完全退出，为避免双实例冲突未自动重启旧版，请确认无残留进程后重新打开 VoxKey")
                return 1
            }

            ops.recordFailure("\(cause)，已自动恢复旧版本")
            let relaunch = ops.launchApp(targetApp, ["--update-rollback-notice"])
            if relaunch.status != 0 {
                ops.recordFailure("\(cause)；已恢复旧版本文件，但自动重启旧版失败（状态码 \(relaunch.status)），请手动重新打开 VoxKey")
            }
            return 1
        }

        let launchResult = ops.launchApp(targetApp, ["--update-confirm", readyMarker.path])
        var trackedPIDs = Set<pid_t>()
        if let pid = launchResult.pid, pid > 1 {
            trackedPIDs.insert(pid)
        }
        guard launchResult.status == 0 else {
            return rollback(
                cause: "新版本启动失败（状态码 \(launchResult.status)）",
                trackedPIDs: trackedPIDs,
                launchTimedOutInFlight: launchResult.status == 124
            )
        }

        let timeout = max(0.2, plan.confirmTimeoutSeconds)
        let stability = max(0.05, plan.stabilityWindowSeconds)
        let pollStep = min(0.1, timeout / 5)
        let deadline = Date().addingTimeInterval(timeout)

        var confirmed: LaunchedAppConfirmation?
        while Date() < deadline {
            if let marker = ops.readReadyMarker(readyMarker) {
                confirmed = marker
                trackedPIDs.insert(marker.pid)
                break
            }
            if let scanned = ops.findAppProcesses(targetApp, plan.expectedBundleID) {
                for found in scanned { trackedPIDs.insert(found) }
            }
            ops.sleepInterval(pollStep)
        }

        guard let launchInfo = confirmed else {
            return rollback(cause: "新版本未能在限定时间内完成启动确认", trackedPIDs: trackedPIDs)
        }

        guard let actualVer = AppVersion(launchInfo.version), actualVer == expectedNewVersion else {
            return rollback(cause: "新版本启动回报版本不符", trackedPIDs: trackedPIDs)
        }

        guard ops.verifyLaunchedPID(launchInfo.pid, targetApp, plan.expectedBundleID) else {
            return rollback(cause: "新版本启动后进程校验失败", trackedPIDs: trackedPIDs)
        }

        ops.sleepInterval(stability)
        guard ops.verifyLaunchedPID(launchInfo.pid, targetApp, plan.expectedBundleID) else {
            return rollback(cause: "新版本启动后意外退出", trackedPIDs: trackedPIDs)
        }

        // 6. 新版已稳定运行，安全删除旧版备份和临时目录。
        ops.cleanupPaths(cleanupList(includeStaging: true))
        return 0
    }
}

enum Updater {
    static let repo = "GeekMai90/VoxKey"
    static let latestAPI = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!
    static let releasesPage = URL(string: "https://github.com/\(repo)/releases")!
    static let availableNotification = Notification.Name("com.geekmai.VoxKey.update.available")
    static let checkCompletedNotification = Notification.Name("com.geekmai.VoxKey.update.checked")

    static let lastCheckKey = "updater.lastCheck"
    static let cachedReleaseKey = "updater.cachedRelease"
    static let lastSwapFailureKey = "updater.lastSwapFailure"
    static let checkInterval: TimeInterval = 24 * 60 * 60

    private static let logger = Logger(subsystem: "com.geekmai.VoxKey", category: "Updater")
    private static let workQueue = DispatchQueue(label: "com.geekmai.VoxKey.updater", qos: .utility)

    private static let allowedDownloadHosts: Set<String> = [
        "api.github.com",
        "github.com",
        "objects.githubusercontent.com",
        "release-assets.githubusercontent.com"
    ]

    struct Environment {
        var defaults: UserDefaults
        var currentVersion: () -> AppVersion
        var currentOSVersion: () -> AppVersion
        var hostArchitecture: () -> HostArchitecture
        var currentAppURL: () -> URL
        var trustPolicy: PublisherTrustPolicy
        var sessionConfiguration: () -> URLSessionConfiguration
        var postDistributedNotifications: Bool
        var downloadsDirectory: () -> URL
        var openURL: (URL) -> Bool
        var revealFile: (URL) -> Void
        var now: () -> TimeInterval

        static var live: Environment {
            Environment(
                defaults: .standard,
                currentVersion: { AppVersion.current },
                currentOSVersion: { AppVersion.fromOperatingSystemVersion(ProcessInfo.processInfo.operatingSystemVersion) },
                hostArchitecture: { HostArchitecture.current },
                currentAppURL: { Bundle.main.bundleURL.standardizedFileURL },
                trustPolicy: .default,
                sessionConfiguration: {
                    let config = URLSessionConfiguration.ephemeral
                    config.requestCachePolicy = .reloadIgnoringLocalCacheData
                    config.urlCache = nil
                    return config
                },
                postDistributedNotifications: true,
                downloadsDirectory: {
                    FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
                        ?? FileManager.default.temporaryDirectory
                },
                openURL: { url in NSWorkspace.shared.open(url) },
                revealFile: { url in
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                },
                now: { Date().timeIntervalSince1970 }
            )
        }
    }


    // --- 发布者信任锚点解析与安装能力判定 ---

    static func resolveTrustAnchor(
        policy: PublisherTrustPolicy = .default,
        currentAppURL: URL = Bundle.main.bundleURL.standardizedFileURL
    ) -> ResolvedTrustAnchor {
        let devIDTeam: String?
        if let pinned = policy.pinnedDeveloperIDTeamID, ProcessIdentity.isSafeTeamID(pinned) {
            devIDTeam = pinned
        } else if policy.allowCurrentAppDeveloperIDBinding {
            devIDTeam = ProcessIdentity.verifiedDeveloperIDTeamID(
                ofBundleAt: currentAppURL,
                expectedBundleID: policy.expectedBundleID
            )
        } else {
            devIDTeam = nil
        }

        if let pubKeyB64 = policy.releasePublicKeyBase64?.trimmingCharacters(in: .whitespacesAndNewlines),
           !pubKeyB64.isEmpty,
           let keyData = Data(base64Encoded: pubKeyB64),
           keyData.count == 32,
           (try? Curve25519.Signing.PublicKey(rawRepresentation: keyData)) != nil {
            return .ed25519(publicKeyData: keyData, developerIDTeamID: devIDTeam)
        }

        if let devIDTeam {
            return .developerID(teamID: devIDTeam)
        }

        return .none
    }

    static func hasPublisherTrustAnchor(env: Environment = .live) -> Bool {
        resolveTrustAnchor(policy: env.trustPolicy, currentAppURL: env.currentAppURL()) != .none
    }

    static func canAutoInstall(_ release: UpdateRelease, env: Environment = .live) -> Bool {
        let anchor = resolveTrustAnchor(policy: env.trustPolicy, currentAppURL: env.currentAppURL())
        guard anchor != .none else { return false }
        guard let assetName = release.assetName,
              isSafeFilename(assetName, requiredExtension: ".dmg"),
              let assetURL = release.assetURL,
              isAllowedDownloadURL(assetURL),
              let sha = release.sha256,
              isValidSHA256(sha) else {
            return false
        }
        if case .ed25519 = anchor {
            guard let manifestURL = release.manifestURL, isAllowedDownloadURL(manifestURL) else {
                return false
            }
        }
        return true
    }

    static func installCapability(
        for release: UpdateRelease,
        parentPID: pid_t,
        requiresVerifiedParent: Bool,
        env: Environment = .live
    ) -> UpdateInstallCapability {
        guard canAutoInstall(release, env: env) else {
            return .manualWebPage
        }
        let targetApp = env.currentAppURL()
        let parentOK: Bool
        if requiresVerifiedParent {
            parentOK = ProcessIdentity.verifyParentMenuBarProcess(
                claimedParentPID: parentPID,
                currentAppURL: targetApp,
                expectedBundleID: env.trustPolicy.expectedBundleID
            )
        } else {
            parentOK = true
        }
        if canReplaceInPlace(targetApp) && parentOK && supportsSameVolumeAtomicSwap(in: targetApp.deletingLastPathComponent()) {
            return .autoInstallInPlace
        }
        return .downloadPackageOnly
    }

    static func supportsSameVolumeAtomicSwap(in directory: URL) -> Bool {
        let fm = FileManager.default
        let probeA = directory.appendingPathComponent(".VoxKey-swap-probe-a-\(UUID().uuidString)")
        let probeB = directory.appendingPathComponent(".VoxKey-swap-probe-b-\(UUID().uuidString)")
        defer {
            try? fm.removeItem(at: probeA)
            try? fm.removeItem(at: probeB)
        }
        guard fm.createFile(atPath: probeA.path, contents: Data(), attributes: [.posixPermissions: 0o600]),
              fm.createFile(atPath: probeB.path, contents: Data(), attributes: [.posixPermissions: 0o600]) else {
            return false
        }
        do {
            try UpdateSwapper.performSameVolumeSwap(probeA, probeB)
            return true
        } catch {
            return false
        }
    }

    // --- 缓存与失败通知持久化 ---

    static var cachedRelease: UpdateRelease? {
        cachedRelease(env: .live)
    }

    static func cachedRelease(env: Environment) -> UpdateRelease? {
        guard let data = env.defaults.data(forKey: cachedReleaseKey),
              let release = try? JSONDecoder().decode(UpdateRelease.self, from: data) else { return nil }
        if release.version <= env.currentVersion() || !isOfficialReleasePageURL(release.htmlURL) {
            clearCachedRelease(env: env)
            return nil
        }
        return release
    }

    static func cacheRelease(_ release: UpdateRelease?, env: Environment = .live) {
        if let release, release.version > env.currentVersion(),
           isOfficialReleasePageURL(release.htmlURL),
           let data = try? JSONEncoder().encode(release) {
            env.defaults.set(data, forKey: cachedReleaseKey)
        } else {
            env.defaults.removeObject(forKey: cachedReleaseKey)
        }
        if env.postDistributedNotifications {
            DistributedNotificationCenter.default().postNotificationName(
                availableNotification, object: release?.version.raw ?? "", userInfo: nil, deliverImmediately: true)
        }
    }

    static func clearCachedRelease(env: Environment = .live) {
        env.defaults.removeObject(forKey: cachedReleaseKey)
    }

    static func recordSwapFailure(_ message: String, defaults: UserDefaults = .standard) {
        defaults.set(message, forKey: lastSwapFailureKey)
        defaults.synchronize()
    }

    static func consumeSwapFailure(defaults: UserDefaults = .standard) -> String? {
        guard let msg = defaults.string(forKey: lastSwapFailureKey), !msg.isEmpty else { return nil }
        defaults.removeObject(forKey: lastSwapFailureKey)
        return msg
    }

    // --- URL 与文件名安全限制 ---

    static func isOfficialReleasePageURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com",
              url.user == nil,
              url.password == nil,
              url.port == nil || url.port == 443 else {
            return false
        }
        let rawString = url.absoluteString.lowercased()
        if rawString.contains("..") || rawString.contains("%2e") || rawString.contains("%2f") ||
           rawString.contains("%5c") || rawString.contains("\\") {
            return false
        }
        let components = url.pathComponents
        let repoParts = repo.split(separator: "/").map { String($0).lowercased() }
        guard repoParts.count == 2, components.count >= 4 else { return false }
        guard components[0] == "/",
              components[1].lowercased() == repoParts[0],
              components[2].lowercased() == repoParts[1],
              components[3].lowercased() == "releases" else {
            return false
        }
        if components.count == 4 { return true }
        if components.count == 6,
           components[4].lowercased() == "tag",
           !components[5].isEmpty,
           components[5] != ".",
           components[5] != ".." {
            return true
        }
        return false
    }

    static func safeReleasePageURL(_ url: URL?) -> URL {
        if let url, isOfficialReleasePageURL(url) { return url }
        return releasesPage
    }

    static func isAllowedURL(_ url: URL?) -> Bool {
        isAllowedDownloadURL(url)
    }

    static func isAllowedDownloadURL(_ url: URL?) -> Bool {
        guard let url,
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(),
              allowedDownloadHosts.contains(host),
              url.user == nil,
              url.password == nil,
              url.port == nil || url.port == 443 else {
            return false
        }
        let raw = url.absoluteString.lowercased()
        if raw.contains("..") || raw.contains("%2e") || raw.contains("%5c") || raw.contains("\\") {
            return false
        }
        if host == "github.com" {
            let expectedPrefix = "/\(repo.lowercased())/releases/download/"
            return url.path.lowercased().hasPrefix(expectedPrefix)
        }
        if host == "api.github.com" {
            let expectedPrefix = "/repos/\(repo.lowercased())/releases/"
            return url.path.lowercased().hasPrefix(expectedPrefix)
        }
        return true
    }

    static func isSafeFilename(_ name: String, requiredExtension: String? = nil) -> Bool {
        guard !name.isEmpty,
              name.utf8.count <= 255,
              name != ".",
              name != "..",
              !name.hasPrefix(".") else {
            return false
        }
        let hasForbidden = name.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7F ||
            scalar.value == 47 || scalar.value == 92 || scalar.value == 58
        }
        guard !hasForbidden else { return false }
        guard URL(fileURLWithPath: name).lastPathComponent == name else { return false }
        if let ext = requiredExtension {
            guard name.lowercased().hasSuffix(ext.lowercased()),
                  name.count > ext.count else {
                return false
            }
        }
        return true
    }

    static func safeDMGFilename(assetName: String?, version: AppVersion) -> String {
        if let assetName, isSafeFilename(assetName, requiredExtension: ".dmg") {
            return assetName
        }
        return "VoxKey-\(sanitizedVersionToken(version)).dmg"
    }

    private static func sanitizedVersionToken(_ version: AppVersion) -> String {
        let chars = version.raw.unicodeScalars.map { scalar -> Character in
            let ok = (scalar.value >= 48 && scalar.value <= 57) ||
                     (scalar.value >= 65 && scalar.value <= 90) ||
                     (scalar.value >= 97 && scalar.value <= 122) ||
                     scalar.value == 46 || scalar.value == 45
            return ok ? Character(scalar) : "_"
        }
        return String(chars)
    }

    /// 永不覆盖或删除目标目录中的已有文件/目录，自动生成唯一不冲突路径。
    static func moveToUniqueDestination(
        from sourceURL: URL,
        in directory: URL,
        preferredFilename: String
    ) throws -> URL {
        guard isSafeFilename(preferredFilename) else {
            throw UpdateError.invalidAppBundle("无效的安装包文件名")
        }
        let fm = FileManager.default
        let nsName = preferredFilename as NSString
        let ext = nsName.pathExtension
        let stem = nsName.deletingPathExtension

        func candidateName(index: Int) -> String {
            if index == 0 { return preferredFilename }
            return ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
        }

        for index in 0..<1000 {
            let candidate = directory.appendingPathComponent(candidateName(index: index), isDirectory: false)
            if fm.fileExists(atPath: candidate.path) { continue }
            do {
                try fm.moveItem(at: sourceURL, to: candidate)
                return candidate
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileWriteFileExists.rawValue {
                continue
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST) {
                continue
            }
        }

        let uniqueName = ext.isEmpty
            ? "\(stem)-\(UUID().uuidString)"
            : "\(stem)-\(UUID().uuidString).\(ext)"
        let fallback = directory.appendingPathComponent(uniqueName, isDirectory: false)
        try fm.moveItem(at: sourceURL, to: fallback)
        return fallback
    }

    /// 仅交付经过完整发布者验签的 VoxKey.app 到下载目录内新建的唯一子目录，避免暴露未签名 DMG 中的其他内容。
    static func saveVerifiedAppToUniqueFolder(
        from stagedApp: URL,
        in directory: URL,
        version: AppVersion
    ) throws -> URL {
        let fm = FileManager.default
        let baseFolderName = "VoxKey-\(sanitizedVersionToken(version))"
        guard isSafeFilename(baseFolderName) else {
            throw UpdateError.invalidAppBundle("无效的目标目录名")
        }

        func createUniqueFolder() throws -> URL {
            for index in 0..<1000 {
                let name = index == 0 ? baseFolderName : "\(baseFolderName) (\(index))"
                let folder = directory.appendingPathComponent(name, isDirectory: true)
                if fm.fileExists(atPath: folder.path) { continue }
                do {
                    try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                    return folder
                } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileWriteFileExists.rawValue {
                    continue
                } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(EEXIST) {
                    continue
                }
            }
            let fallback = directory.appendingPathComponent("\(baseFolderName)-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: fallback, withIntermediateDirectories: false)
            return fallback
        }

        let folder = try createUniqueFolder()
        let destApp = folder.appendingPathComponent("VoxKey.app", isDirectory: true)
        do {
            try fm.moveItem(at: stagedApp, to: destApp)
            return destApp
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    // --- 请求 GitHub Latest Release 并与当前版本比较（重定向前拦截非白名单目标） ---

    static func checkForUpdates(env: Environment = .live) async throws -> UpdateCheckOutcome {
        let data = try await downloadSmallData(
            from: latestAPI,
            maxBytes: 1_048_576,
            extraHeaders: ["Accept": "application/vnd.github+json"],
            env: env
        )

        let dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
        guard !dto.draft,
              !dto.prerelease,
              let remoteVersion = AppVersion(dto.tagName),
              let htmlURL = URL(string: dto.htmlURL),
              isOfficialReleasePageURL(htmlURL) else {
            throw UpdateError.invalidResponse
        }

        // 仅在响应通过全部合法性校验后写入有效检查时间。
        env.defaults.set(env.now(), forKey: lastCheckKey)
        if env.postDistributedNotifications {
            DistributedNotificationCenter.default().postNotificationName(
                checkCompletedNotification, object: nil, userInfo: nil, deliverImmediately: true)
        }


        let current = env.currentVersion()
        guard remoteVersion > current else {
            cacheRelease(nil, env: env)
            return .upToDate(current: current)
        }

        let asset = selectAsset(from: dto.assets, for: env.hostArchitecture())
        let assetURL = asset.flatMap { URL(string: $0.browserDownloadURL) }.flatMap { isAllowedDownloadURL($0) ? $0 : nil }
        let manifest = selectManifestAsset(from: dto.assets, matchingAssetName: asset?.name, version: remoteVersion)
        let manifestURL = manifest.flatMap { URL(string: $0.browserDownloadURL) }.flatMap { isAllowedDownloadURL($0) ? $0 : nil }
        let sha = asset.flatMap { extractSHA256(digest: $0.digest, body: dto.body ?? "", assetName: $0.name) }
        let publishedAt = dto.publishedAt.flatMap { ISO8601DateFormatter().date(from: $0) }
        let release = UpdateRelease(
            version: remoteVersion,
            tagName: dto.tagName,
            name: dto.name ?? "VoxKey \(remoteVersion.raw)",
            htmlURL: htmlURL,
            notes: dto.body ?? "",
            assetName: asset?.name,
            assetURL: assetURL,
            assetSize: asset?.size ?? 0,
            sha256: sha,
            manifestName: manifest?.name,
            manifestURL: manifestURL,
            publishedAt: publishedAt
        )
        cacheRelease(release, env: env)
        return .available(release)
    }

    // --- 下载、发布者信任验证、SHA-256 校验、暂存包核验与安全替换/手动安装 ---

    static func downloadAndInstall(
        _ release: UpdateRelease,
        parentPID: pid_t,
        requiresVerifiedParent: Bool = true,
        env: Environment = .live,
        onStatus: @escaping @MainActor (String) -> Void,
        onProgress: (@MainActor (Double?) -> Void)? = nil,
        onTask: @escaping @MainActor (URLSessionDownloadTask?) -> Void,
        onHelperExitedEarly: (@MainActor (Int32, String?) -> Void)? = nil,
        canRestart: @escaping @MainActor () -> Bool = { true }
    ) async throws -> UpdateApplyOutcome {
        let targetApp = env.currentAppURL()
        let trustAnchor = resolveTrustAnchor(policy: env.trustPolicy, currentAppURL: targetApp)
        guard trustAnchor != .none else {
            throw UpdateError.untrustedPublisher
        }
        guard let assetURL = release.assetURL else {
            throw UpdateError.missingAsset
        }
        guard isAllowedDownloadURL(assetURL) else {
            throw UpdateError.untrustedURL
        }
        guard let expectedSHA = release.sha256, isValidSHA256(expectedSHA) else {
            throw UpdateError.missingDigest
        }
        guard let rawAssetName = release.assetName,
              isSafeFilename(rawAssetName, requiredExtension: ".dmg") else {
            throw UpdateError.invalidAppBundle("安装包文件名无效")
        }

        let verifiedManifest: SignedReleaseManifest?
        if case let .ed25519(publicKeyData, _) = trustAnchor {
            guard let manifestURL = release.manifestURL, isAllowedDownloadURL(manifestURL) else {
                throw UpdateError.manifestInvalid("缺少签名清单")
            }
            await onStatus("正在校验发布者签名清单…")
            let manifest = try await fetchAndVerifyManifest(
                from: manifestURL,
                publicKeyData: publicKeyData,
                expectedVersion: release.version,
                expectedAssetName: rawAssetName,
                expectedSHA256: expectedSHA,
                hostArch: env.hostArchitecture(),
                currentOSVersion: env.currentOSVersion(),
                env: env
            )
            verifiedManifest = manifest
        } else {
            verifiedManifest = nil
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VoxKey-Update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: workDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var keepWorkDir = false
        defer {
            if !keepWorkDir { try? FileManager.default.removeItem(at: workDir) }
        }

        let dmgName = safeDMGFilename(assetName: rawAssetName, version: release.version)
        let dmgURL = workDir.appendingPathComponent(dmgName, isDirectory: false)

        await onStatus("正在下载 0%…")
        await onProgress?(0)
        try await downloadFile(
            from: assetURL,
            to: dmgURL,
            env: env,
            onProgress: { written, expected in
                let total = expected > 0 ? expected : release.assetSize
                let text: String
                let fraction: Double?
                if total > 0 {
                    let ratio = min(1.0, max(0.0, Double(written) / Double(total)))
                    let percent = Int(ratio * 100)
                    text = "正在下载 \(percent)%…"
                    fraction = ratio
                } else {
                    text = "正在下载 \(ByteCountFormatter.string(fromByteCount: written, countStyle: .file))…"
                    fraction = nil
                }
                Task { @MainActor in
                    onStatus(text)
                    onProgress?(fraction)
                }
            },
            onTask: onTask
        )
        await onTask(nil)
        await onProgress?(nil)

        await onStatus("正在校验安装包…")
        let actualSHA = try await runWork { try computeSHA256(of: dmgURL) }
        guard actualSHA == expectedSHA.lowercased() else {
            throw UpdateError.checksumMismatch
        }

        // 判断是否可原地原子替换：需目标路径可写、父进程通过核验且所在卷支持 RENAME_SWAP。
        let parentVerified: Bool
        if requiresVerifiedParent {
            parentVerified = ProcessIdentity.verifyParentMenuBarProcess(
                claimedParentPID: parentPID,
                currentAppURL: targetApp,
                expectedBundleID: env.trustPolicy.expectedBundleID
            )
        } else {
            parentVerified = true
        }
        let allowInPlace = canReplaceInPlace(targetApp)
            && parentVerified
            && supportsSameVolumeAtomicSwap(in: targetApp.deletingLastPathComponent())

        // 无论原地替换还是降级手动交付，都必须先挂载暂存并完整验证最终暂存包！
        let stagingParent = allowInPlace ? targetApp.deletingLastPathComponent() : workDir
        let stagingDir = stagingParent.appendingPathComponent(".VoxKey-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stagingDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var keepStagingDir = false
        defer {
            if !keepStagingDir { try? FileManager.default.removeItem(at: stagingDir) }
        }

        await onStatus("正在验证新版本…")
        let stagedApp = stagingDir.appendingPathComponent("VoxKey.app", isDirectory: true)
        let osVersion = env.currentOSVersion()
        let arch = env.hostArchitecture()
        let bundleID = env.trustPolicy.expectedBundleID
        let currentVersion = env.currentVersion()
        try await runWork {
            try extractAndVerifyStagedApp(
                from: dmgURL,
                to: stagedApp,
                expectedVersion: release.version,
                currentVersion: currentVersion,
                expectedBundleID: bundleID,
                trustAnchor: trustAnchor,
                hostArch: arch,
                currentOSVersion: osVersion,
                manifest: verifiedManifest
            )
        }

        guard allowInPlace else {
            let downloads = env.downloadsDirectory()
            // 仅当整个 DMG 容器本身有发布者密码学背书（Ed25519 覆盖 DMG SHA-256，或同团队 Developer ID 签名的 DMG）时才交付原 DMG；
            // 否则只交付已验签的 VoxKey.app，绝不打开未签名的整个镜像！
            let wholeDMGAttested: Bool
            switch trustAnchor {
            case .ed25519:
                wholeDMGAttested = (verifiedManifest != nil)
            case let .developerID(teamID):
                wholeDMGAttested = ProcessIdentity.validateDeveloperIDContainerSignature(at: dmgURL, teamID: teamID)
            case .none:
                wholeDMGAttested = false
            }

            if wholeDMGAttested {
                let destination = try moveToUniqueDestination(from: dmgURL, in: downloads, preferredFilename: dmgName)
                let opened = env.openURL(destination)
                return .savedDMG(destination, opened: opened)
            } else {
                let savedApp = try saveVerifiedAppToUniqueFolder(from: stagedApp, in: downloads, version: release.version)
                env.revealFile(savedApp)
                return .savedVerifiedApp(savedApp)
            }
        }

        guard await canRestart() else { throw UpdateError.cancelled }
        await onStatus("正在准备重启更新…")
        let terminationHandler: (@Sendable (Process) -> Void)? = onHelperExitedEarly.map { callback in
            { @Sendable proc in
                let status = proc.terminationStatus
                if status != 0 {
                    Task { @MainActor in
                        let detail = Updater.consumeSwapFailure()
                        callback(status, detail)
                    }
                }
            }
        }
        _ = try launchSwapHelper(
            targetApp: targetApp,
            stagedApp: stagedApp,
            stagingDir: stagingDir,
            workDir: workDir,
            dmgURL: dmgURL,
            expectedBundleID: env.trustPolicy.expectedBundleID,
            expectedNewVersion: release.version,
            parentPID: requiresVerifiedParent ? parentPID : 0,
            manifest: verifiedManifest,
            terminationHandler: terminationHandler
        )
        keepWorkDir = true
        keepStagingDir = true
        return .restarting
    }

    // --- 内部实现 ---

    struct GitHubReleaseDTO: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int64
            let digest: String?
            let browserDownloadURL: String

            enum CodingKeys: String, CodingKey {
                case name, size, digest
                case browserDownloadURL = "browser_download_url"
            }
        }
        let tagName: String
        let name: String?
        let htmlURL: String
        let body: String?
        let draft: Bool
        let prerelease: Bool
        let publishedAt: String?
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case name, body, draft, prerelease, assets
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case publishedAt = "published_at"
        }
    }

    private enum AssetArchTag {
        case universal
        case arm64
        case x86_64
        case unsupported
        case unmarked
    }

    private static func classifyAssetArchitecture(_ name: String) -> AssetArchTag {
        let lower = name.lowercased()
        let stem = lower.hasSuffix(".dmg") ? String(lower.dropLast(4)) : lower
        let tokens = Set(stem.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        if tokens.contains("universal") || stem.contains("universal") {
            return .universal
        }
        if tokens.contains("i386") || tokens.contains("i686") || tokens.contains("ia32") || tokens.contains("32bit") {
            return .unsupported
        }
        let hasARM = tokens.contains("arm64") || tokens.contains("arm64e") || tokens.contains("aarch64") ||
                     tokens.contains("applesilicon") || stem.contains("apple-silicon") ||
                     stem.contains("apple_silicon")
        let hasX64 = tokens.contains("x86_64") || tokens.contains("amd64") ||
                     tokens.contains("x64") || tokens.contains("intel") || tokens.contains("x86") ||
                     stem.contains("x86_64") || stem.contains("x86-64")
        if hasARM && hasX64 { return .universal }
        if hasARM { return .arm64 }
        if hasX64 { return .x86_64 }
        return .unmarked
    }

    static func selectAsset(
        from assets: [GitHubReleaseDTO.Asset],
        for arch: HostArchitecture = .current
    ) -> GitHubReleaseDTO.Asset? {
        let dmgs = assets.filter {
            isSafeFilename($0.name, requiredExtension: ".dmg") &&
            isAllowedDownloadURL(URL(string: $0.browserDownloadURL))
        }
        if let universal = dmgs.first(where: { classifyAssetArchitecture($0.name) == .universal }) {
            return universal
        }
        let nativeTag: AssetArchTag = arch == .arm64 ? .arm64 : .x86_64
        if let native = dmgs.first(where: { classifyAssetArchitecture($0.name) == nativeTag }) {
            return native
        }
        return dmgs.first(where: { classifyAssetArchitecture($0.name) == .unmarked })
    }

    static func selectManifestAsset(
        from assets: [GitHubReleaseDTO.Asset],
        matchingAssetName: String?,
        version: AppVersion
    ) -> GitHubReleaseDTO.Asset? {
        let jsons = assets.filter {
            isSafeFilename($0.name, requiredExtension: ".json") &&
            isAllowedDownloadURL(URL(string: $0.browserDownloadURL))
        }
        if let matchingAssetName {
            let stem = (matchingAssetName as NSString).deletingPathExtension.lowercased()
            if let exact = jsons.first(where: {
                let lower = $0.name.lowercased()
                return lower == "\(stem).manifest.json" || lower == "\(matchingAssetName.lowercased()).manifest.json"
            }) {
                return exact
            }
        }
        let versioned = "voxkey-\(version.raw.lowercased())-manifest.json"
        if let byVersion = jsons.first(where: { $0.name.lowercased() == versioned }) {
            return byVersion
        }
        return jsons.first(where: {
            let lower = $0.name.lowercased()
            return lower == "release-manifest.json" || lower.hasSuffix("-manifest.json")
        })
    }

    static func extractSHA256(digest: String?, body: String, assetName: String) -> String? {
        if let digest {
            let lower = digest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lower.hasPrefix("sha256:") {
                let hex = String(lower.dropFirst(7))
                if isValidSHA256(hex) { return hex }
            } else if isValidSHA256(lower) {
                return lower
            }
        }
        // 分架构发布时只允许回退到同名镜像所在行，避免误读另一个安装包的摘要。
        let lines = body.split(whereSeparator: \.isNewline).filter {
            $0.contains(".dmg`") && $0.contains("SHA-256")
        }
        let lowerBody: String
        if lines.isEmpty {
            lowerBody = body.lowercased() // 兼容旧版单包说明
        } else {
            guard let line = lines.first(where: { $0.contains("`\(assetName)`") }) else { return nil }
            lowerBody = line.lowercased()
        }
        guard let marker = lowerBody.range(of: "sha-256") ?? lowerBody.range(of: "sha256") else { return nil }
        let tail = lowerBody[marker.upperBound...]
        var hex = ""
        hex.reserveCapacity(64)
        for ch in tail {
            if ("0"..."9").contains(ch) || ("a"..."f").contains(ch) {
                hex.append(ch)
                if hex.count == 64 { return hex }
            } else if !hex.isEmpty {
                hex.removeAll(keepingCapacity: true)
            }
        }
        return nil
    }

    static func isValidSHA256(_ hex: String) -> Bool {
        guard hex.utf8.count == 64 else { return false }
        return hex.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) || (65...70).contains($0) }
    }

    static func computeSHA256(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 65_536)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func canReplaceInPlace(_ appURL: URL) -> Bool {
        guard appURL.pathExtension == "app",
              !appURL.path.contains("/AppTranslocation/"),
              !appURL.path.hasPrefix("/Volumes/") else { return false }
        let fm = FileManager.default
        return fm.isWritableFile(atPath: appURL.path) &&
               fm.isWritableFile(atPath: appURL.deletingLastPathComponent().path)
    }

    private static func fetchAndVerifyManifest(
        from url: URL,
        publicKeyData: Data,
        expectedVersion: AppVersion,
        expectedAssetName: String,
        expectedSHA256: String,
        hostArch: HostArchitecture,
        currentOSVersion: AppVersion,
        env: Environment
    ) async throws -> SignedReleaseManifest {
        let data = try await downloadSmallData(from: url, maxBytes: 65_536, extraHeaders: [:], env: env)
        guard let manifest = try? JSONDecoder().decode(SignedReleaseManifest.self, from: data) else {
            throw UpdateError.manifestInvalid("格式损坏")
        }
        guard manifest.verifySignature(publicKeyData: publicKeyData) else {
            throw UpdateError.manifestInvalid("Ed25519 签名不匹配")
        }
        guard let manifestVersion = AppVersion(manifest.version), manifestVersion == expectedVersion else {
            throw UpdateError.manifestInvalid("版本号不匹配")
        }
        guard manifest.assetName == expectedAssetName else {
            throw UpdateError.manifestInvalid("安装包文件名不匹配")
        }
        guard manifest.sha256.lowercased() == expectedSHA256.lowercased() else {
            throw UpdateError.manifestInvalid("SHA-256 摘要不匹配")
        }
        let manifestArchs = Set(manifest.architectures.compactMap { HostArchitecture(rawValue: $0.lowercased()) })
        guard manifestArchs.contains(hostArch) else {
            throw UpdateError.incompatibleArchitecture(hostArch)
        }
        if let minOS = manifest.minSystemVersion, !minOS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let parsedMin = AppVersion(minOS) else {
                throw UpdateError.manifestInvalid("最低系统版本无效")
            }
            guard currentOSVersion >= parsedMin else {
                throw UpdateError.incompatibleSystem(required: parsedMin.raw, current: currentOSVersion.raw)
            }
        }
        return manifest
    }

    /// 挂载 DMG -> 仅接受精确命名的 VoxKey.app -> 复制至受保护暂存目录 -> 卸载镜像 -> 对最终暂存包执行全量安全与兼容性校验。
    static func extractAndVerifyStagedApp(
        from dmgURL: URL,
        to stagedApp: URL,
        expectedVersion: AppVersion,
        currentVersion: AppVersion,
        expectedBundleID: String,
        trustAnchor: ResolvedTrustAnchor,
        hostArch: HostArchitecture = .current,
        currentOSVersion: AppVersion = AppVersion.fromOperatingSystemVersion(ProcessInfo.processInfo.operatingSystemVersion),
        manifest: SignedReleaseManifest? = nil
    ) throws {
        let attach = runProcess("/usr/bin/hdiutil", [
            "attach", dmgURL.path, "-nobrowse", "-readonly", "-noautoopen", "-plist"
        ])
        guard attach.status == 0,
              let plist = try? PropertyListSerialization.propertyList(from: attach.stdout, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first else {
            throw UpdateError.mountFailed
        }

        do {
            defer {
                let normal = runProcess("/usr/bin/hdiutil", ["detach", mountPoint, "-quiet"])
                if normal.status != 0 {
                    _ = runProcess("/usr/bin/hdiutil", ["detach", mountPoint, "-force", "-quiet"])
                }
            }
            let mountURL = URL(fileURLWithPath: mountPoint, isDirectory: true)
            let candidate = mountURL.appendingPathComponent("VoxKey.app", isDirectory: true)
            guard FileManager.default.fileExists(atPath: candidate.path) else {
                throw UpdateError.invalidAppBundle("镜像根目录中未找到 VoxKey.app")
            }
            let candidateValues = try? candidate.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard candidateValues?.isDirectory == true, candidateValues?.isSymbolicLink != true else {
                throw UpdateError.invalidAppBundle("镜像中的 VoxKey.app 条目无效")
            }
            guard runProcess("/usr/bin/ditto", [candidate.path, stagedApp.path]).status == 0 else {
                throw UpdateError.invalidAppBundle("复制新版本至暂存目录失败")
            }
        }

        try verifyStagedApp(
            at: stagedApp,
            expectedVersion: expectedVersion,
            currentVersion: currentVersion,
            expectedBundleID: expectedBundleID,
            trustAnchor: trustAnchor,
            hostArch: hostArch,
            currentOSVersion: currentOSVersion,
            manifest: manifest
        )
    }

    /// 直接校验最终暂存包（无挂载窗口 TOCTOU）：包结构、Bundle ID、版本、plist 与 Mach-O 部署目标、实际 Mach-O 架构与子类型、发布者信任与独立清单签名。
    static func verifyStagedApp(
        at stagedApp: URL,
        expectedVersion: AppVersion,
        currentVersion: AppVersion,
        expectedBundleID: String,
        trustAnchor: ResolvedTrustAnchor,
        hostArch: HostArchitecture = .current,
        currentOSVersion: AppVersion = AppVersion.fromOperatingSystemVersion(ProcessInfo.processInfo.operatingSystemVersion),
        manifest: SignedReleaseManifest? = nil
    ) throws {
        guard trustAnchor != .none else {
            throw UpdateError.untrustedPublisher
        }

        if case let .ed25519(publicKeyData, _) = trustAnchor {
            guard let manifest else {
                throw UpdateError.manifestInvalid("缺少签名清单")
            }
            guard manifest.verifySignature(publicKeyData: publicKeyData) else {
                throw UpdateError.manifestInvalid("Ed25519 签名不匹配")
            }
            guard let manifestVersion = AppVersion(manifest.version), manifestVersion == expectedVersion else {
                throw UpdateError.manifestInvalid("清单版本号不匹配")
            }
            if let minOS = manifest.minSystemVersion, !minOS.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let parsedMin = AppVersion(minOS) else {
                    throw UpdateError.manifestInvalid("清单最低系统版本无效")
                }
                guard currentOSVersion >= parsedMin else {
                    throw UpdateError.incompatibleSystem(required: parsedMin.raw, current: currentOSVersion.raw)
                }
            }
        }

        let fm = FileManager.default
        let resourceValues = try? stagedApp.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard resourceValues?.isDirectory == true, resourceValues?.isSymbolicLink != true else {
            throw UpdateError.invalidAppBundle("暂存包不是有效的应用目录")
        }

        guard let bundle = Bundle(url: stagedApp),
              bundle.bundleIdentifier == expectedBundleID else {
            throw UpdateError.invalidAppBundle("应用标识不匹配")
        }

        guard let versionText = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let bundleVersion = AppVersion(versionText),
              bundleVersion == expectedVersion,
              bundleVersion > currentVersion else {
            throw UpdateError.invalidAppBundle("版本号与目标版本不符")
        }

        if let minSystemRaw = bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersion") as? String {
            guard let minSystemVersion = AppVersion(minSystemRaw) else {
                throw UpdateError.invalidAppBundle("最低系统版本配置无效")
            }
            guard currentOSVersion >= minSystemVersion else {
                throw UpdateError.incompatibleSystem(required: minSystemVersion.raw, current: currentOSVersion.raw)
            }
        }
        if let byArch = bundle.object(forInfoDictionaryKey: "LSMinimumSystemVersionByArchitecture") as? [String: String],
           let archMinRaw = byArch[hostArch.rawValue] {
            guard let archMinVersion = AppVersion(archMinRaw) else {
                throw UpdateError.invalidAppBundle("分架构最低系统版本配置无效")
            }
            guard currentOSVersion >= archMinVersion else {
                throw UpdateError.incompatibleSystem(required: archMinVersion.raw, current: currentOSVersion.raw)
            }
        }

        guard let executableURL = bundle.executableURL else {
            throw UpdateError.invalidAppBundle("缺少可执行文件")
        }
        let resolvedBundlePath = stagedApp.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let resolvedExecPath = executableURL.resolvingSymlinksInPath().standardizedFileURL.path
        let execValues = try? executableURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard resolvedExecPath.hasPrefix(resolvedBundlePath),
              execValues?.isRegularFile == true,
              execValues?.isSymbolicLink != true,
              fm.isExecutableFile(atPath: executableURL.path) else {
            throw UpdateError.invalidAppBundle("可执行文件路径异常")
        }

        let slices = (try? MachOInspector.slices(at: executableURL)) ?? []
        guard let matchingSlice = slices.first(where: { $0.architecture == hostArch }) else {
            throw UpdateError.incompatibleArchitecture(hostArch)
        }
        if let sliceMinOS = matchingSlice.minOSVersion, currentOSVersion < sliceMinOS {
            throw UpdateError.incompatibleSystem(required: sliceMinOS.raw, current: currentOSVersion.raw)
        }

        if let manifest {
            let declared = Set(manifest.architectures.compactMap { HostArchitecture(rawValue: $0.lowercased()) })
            let actualArchs = Set(slices.map(\.architecture))
            guard declared.contains(hostArch), !actualArchs.isDisjoint(with: declared) else {
                throw UpdateError.manifestInvalid("清单架构与可执行文件不符")
            }
        }

        switch trustAnchor {
        case .none:
            throw UpdateError.untrustedPublisher
        case let .developerID(teamID):
            guard ProcessIdentity.validateDeveloperIDSignature(
                at: stagedApp,
                expectedBundleID: expectedBundleID,
                teamID: teamID
            ) else {
                throw UpdateError.signatureInvalid
            }
        case let .ed25519(_, developerIDTeamID):
            if let developerIDTeamID {
                guard ProcessIdentity.validateDeveloperIDSignature(
                    at: stagedApp,
                    expectedBundleID: expectedBundleID,
                    teamID: developerIDTeamID
                ) else {
                    throw UpdateError.signatureInvalid
                }
            } else {
                guard ProcessIdentity.validateStrictBundleSignature(
                    at: stagedApp,
                    expectedBundleID: expectedBundleID
                ) else {
                    throw UpdateError.signatureInvalid
                }
            }
            if let manifest, let expectedCDHashHex = manifest.appCDHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !expectedCDHashHex.isEmpty {
                guard let actualCDHash = ProcessIdentity.signingInfo(ofBundleAt: stagedApp)?.cdHash else {
                    throw UpdateError.signatureInvalid
                }
                let actualHex = actualCDHash.map { String(format: "%02x", $0) }.joined()
                guard actualHex == expectedCDHashHex else {
                    throw UpdateError.manifestInvalid("暂存应用代码摘要与签名清单不符")
                }
            }
        }
    }

    /// 纯 Ed25519 模式下证明暂存应用与已签名清单/镜像内容严格一致（优先使用签名清单覆盖的 appCDHash，否则独立核验已签 DMG 的 SHA-256 与其内 VoxKey.app 的代码摘要）。
    static func verifyStagedBundleContentBinding(
        stagedApp: URL,
        dmgURL: URL?,
        trustAnchor: ResolvedTrustAnchor,
        manifest: SignedReleaseManifest?
    ) -> Bool {
        switch trustAnchor {
        case .none:
            return false
        case .developerID:
            return true
        case let .ed25519(_, developerIDTeamID):
            if developerIDTeamID != nil {
                return true
            }
            guard let manifest,
                  let stagedCDHash = ProcessIdentity.signingInfo(ofBundleAt: stagedApp)?.cdHash else {
                return false
            }
            if let expectedHex = manifest.appCDHash?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !expectedHex.isEmpty {
                let actualHex = stagedCDHash.map { String(format: "%02x", $0) }.joined()
                return actualHex == expectedHex
            }
            guard let dmgURL,
                  let actualDMGSHA = try? computeSHA256(of: dmgURL),
                  actualDMGSHA == manifest.sha256.lowercased() else {
                return false
            }
            let attach = runProcess("/usr/bin/hdiutil", [
                "attach", dmgURL.path, "-nobrowse", "-readonly", "-noautoopen", "-plist"
            ])
            guard attach.status == 0,
                  let plist = try? PropertyListSerialization.propertyList(from: attach.stdout, format: nil) as? [String: Any],
                  let entities = plist["system-entities"] as? [[String: Any]],
                  let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first else {
                return false
            }
            defer {
                let normal = runProcess("/usr/bin/hdiutil", ["detach", mountPoint, "-quiet"])
                if normal.status != 0 {
                    _ = runProcess("/usr/bin/hdiutil", ["detach", mountPoint, "-force", "-quiet"])
                }
            }
            let dmgApp = URL(fileURLWithPath: mountPoint, isDirectory: true)
                .appendingPathComponent("VoxKey.app", isDirectory: true)
            let vals = try? dmgApp.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard vals?.isDirectory == true, vals?.isSymbolicLink != true,
                  let dmgAppCDHash = ProcessIdentity.signingInfo(ofBundleAt: dmgApp)?.cdHash else {
                return false
            }
            return dmgAppCDHash == stagedCDHash
        }
    }

    private static func launchSwapHelper(
        targetApp: URL,
        stagedApp: URL,
        stagingDir: URL,
        workDir: URL,
        dmgURL: URL,
        expectedBundleID: String,
        expectedNewVersion: AppVersion,
        parentPID: pid_t,
        manifest: SignedReleaseManifest?,
        terminationHandler: (@Sendable (Process) -> Void)?
    ) throws -> Process {
        guard let executableURL = Bundle(url: targetApp)?.executableURL else {
            throw UpdateError.helperFailed
        }
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let selfSigning = ProcessIdentity.signingInfo(of: selfPID)
        let plan = UpdateSwapper.Plan(
            targetAppPath: targetApp.path,
            stagedAppPath: stagedApp.path,
            stagingDirPath: stagingDir.path,
            workDirPath: workDir.path,
            expectedBundleID: expectedBundleID,
            expectedOldExecutablePath: executableURL.resolvingSymlinksInPath().standardizedFileURL.path,
            expectedOldCDHashBase64: selfSigning?.cdHash?.base64EncodedString(),
            expectedNewVersion: expectedNewVersion.raw,
            parentPID: parentPID,
            settingsPID: selfPID,
            confirmTimeoutSeconds: 12.0,
            stabilityWindowSeconds: 0.5,
            manifest: manifest,
            dmgPath: dmgURL.path
        )
        let planURL = stagingDir.appendingPathComponent("plan.json", isDirectory: false)
        let planData = try JSONEncoder().encode(plan)
        try planData.write(to: planURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: planURL.path)

        let process = Process()
        process.executableURL = executableURL
        process.arguments = ["--update-helper", "--plan", planURL.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        if let terminationHandler {
            // 在 process.run() 之前注册 terminationHandler，避免极速早退竞态丢失回调。
            process.terminationHandler = terminationHandler
        }
        do {
            try process.run()
            return process
        } catch {
            process.terminationHandler = nil
            throw UpdateError.helperFailed
        }
    }

    private static func runWork<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            workQueue.async {
                do { continuation.resume(returning: try body()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    static func runProcess(_ path: String, _ args: [String]) -> (status: Int32, stdout: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, Data()) }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }

    private static func downloadSmallData(
        from url: URL,
        maxBytes: Int,
        extraHeaders: [String: String],
        env: Environment
    ) async throws -> Data {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
            let delegate = SmallDataDelegate(maxBytes: maxBytes) { result in
                continuation.resume(with: result)
            }
            let config = env.sessionConfiguration()
            config.timeoutIntervalForRequest = 15
            config.timeoutIntervalForResource = 30
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            delegate.session = session
            var request = URLRequest(url: url)
            request.setValue("VoxKey/\(env.currentVersion().raw)", forHTTPHeaderField: "User-Agent")
            for (k, v) in extraHeaders {
                request.setValue(v, forHTTPHeaderField: k)
            }
            let task = session.dataTask(with: request)
            task.resume()
        }
    }

    // 两个 delegate 的可变状态只在 URLSession 默认串行回调队列中读写。
    private final class SmallDataDelegate: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, @unchecked Sendable {
        private let maxBytes: Int
        private let completion: (Result<Data, Error>) -> Void
        private var buffer = Data()
        private var finished = false
        weak var session: URLSession?

        init(maxBytes: Int, completion: @escaping (Result<Data, Error>) -> Void) {
            self.maxBytes = maxBytes
            self.completion = completion
        }

        private func finish(_ result: Result<Data, Error>) {
            guard !finished else { return }
            finished = true
            session?.finishTasksAndInvalidate()
            completion(result)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            if Updater.isAllowedDownloadURL(request.url) {
                completionHandler(request)
            } else {
                completionHandler(nil)
                task.cancel()
                finish(.failure(UpdateError.untrustedURL))
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse else {
                completionHandler(.cancel)
                finish(.failure(UpdateError.invalidResponse))
                return
            }
            if let finalURL = http.url, !Updater.isAllowedDownloadURL(finalURL) {
                completionHandler(.cancel)
                finish(.failure(UpdateError.untrustedURL))
                return
            }
            if http.statusCode != 200 {
                completionHandler(.cancel)
                finish(.failure(UpdateError.httpStatus(http.statusCode)))
                return
            }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if buffer.count + data.count > maxBytes {
                dataTask.cancel()
                finish(.failure(UpdateError.manifestInvalid("响应体积超出限制")))
                return
            }
            buffer.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                finish(.failure(error))
            } else {
                finish(.success(buffer))
            }
        }
    }

    private static func downloadFile(
        from url: URL,
        to destination: URL,
        env: Environment,
        onProgress: @escaping (Int64, Int64) -> Void,
        onTask: @escaping @MainActor (URLSessionDownloadTask?) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let delegate = DownloadDelegate(destination: destination, onProgress: onProgress) { result in
                continuation.resume(with: result)
            }
            let config = env.sessionConfiguration()
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 300
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            delegate.session = session
            var request = URLRequest(url: url)
            request.setValue("VoxKey/\(env.currentVersion().raw)", forHTTPHeaderField: "User-Agent")
            let task = session.downloadTask(with: request)
            Task { @MainActor in onTask(task) }
            task.resume()
        }
    }

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, URLSessionTaskDelegate, @unchecked Sendable {
        private let destination: URL
        private let onProgress: (Int64, Int64) -> Void
        private let completion: (Result<Void, Error>) -> Void
        private var finished = false
        private var moveError: Error?
        weak var session: URLSession?

        init(destination: URL, onProgress: @escaping (Int64, Int64) -> Void, completion: @escaping (Result<Void, Error>) -> Void) {
            self.destination = destination
            self.onProgress = onProgress
            self.completion = completion
        }

        private func finish(_ result: Result<Void, Error>) {
            guard !finished else { return }
            finished = true
            session?.finishTasksAndInvalidate()
            completion(result)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            if Updater.isAllowedDownloadURL(request.url) {
                completionHandler(request)
            } else {
                completionHandler(nil)
                task.cancel()
                finish(.failure(UpdateError.untrustedURL))
            }
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
            onProgress(totalBytesWritten, totalBytesExpectedToWrite)
        }

        func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
            do {
                if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
                    throw UpdateError.httpStatus(http.statusCode)
                }
                guard !FileManager.default.fileExists(atPath: destination.path) else {
                    throw UpdateError.invalidAppBundle("临时下载目标已存在")
                }
                try FileManager.default.moveItem(at: location, to: destination)
            } catch {
                moveError = error
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let moveError {
                finish(.failure(moveError))
            } else if let error {
                let nsError = error as NSError
                if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                    finish(.failure(UpdateError.cancelled))
                } else {
                    finish(.failure(error))
                }
            } else {
                finish(.success(()))
            }
        }
    }
}
