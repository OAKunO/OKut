import CryptoKit
import Darwin
import Foundation
import Security

public enum UpdateError: LocalizedError {
    case invalid, incompatible, download, integrity, signature, location, launch, rollback
    public var errorDescription: String? {
        switch self {
        case .invalid: "版本信息无效，请稍后重新检查。"
        case .incompatible: "新版需要更高版本的 macOS。"
        case .download: "下载失败，请检查网络后重试。"
        case .integrity: "安装包不完整或校验失败，已取消安装。"
        case .signature: "无法验证 OKut 的签名或版本，已取消安装。"
        case .location: "请将 OKut 拖入可写的「应用程序」文件夹后再更新，也可以手动下载安装包。"
        case .launch: "新版启动失败，已恢复原版本。"
        case .rollback: "自动恢复未完成，请手动重新安装。原版本已保留。"
        }
    }
}

public struct UpdateRelease: Decodable, Sendable {
    public static let catalog = URL(string: "https://oakuno.com/updates/okut.json")!
    public static let latest = URL(string: "https://github.com/OAKunO/OKut/releases/latest")!
    public let version: String
    public let build: Int
    public let minimumSystemVersion: String
    public let download: URL
    public let bytes: Int64
    public let sha256: String
    public let notes: [String]

    private struct Catalog: Decodable { let macos: UpdateRelease }

    public static func parse(_ data: Data) throws -> UpdateRelease {
        guard data.count <= 65_536, let r = try? JSONDecoder().decode(Catalog.self, from: data).macos,
              r.version.range(of: #"^[0-9]{1,6}\.[0-9]{1,6}\.[0-9]{1,6}$"#, options: .regularExpression) != nil,
              r.minimumSystemVersion.range(of: #"^[0-9]{1,3}(\.[0-9]{1,3}){1,2}$"#, options: .regularExpression) != nil,
              r.build > 0, (1...2_147_483_648).contains(r.bytes),
              r.sha256.utf8.count == 64, r.sha256.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              r.download.absoluteString == "https://github.com/OAKunO/OKut/releases/download/v\(r.version)/OKut-\(r.version)-macOS-Universal.dmg"
                || r.download.absoluteString == "https://oakuno.com/downloads/okut/OKut-\(r.version)-macOS-Universal.dmg"
        else { throw UpdateError.invalid }
        return r
    }

    public func isNewer(than version: String, build: Int) -> Bool {
        self.build > build && self.version.compare(version, options: .numeric) != .orderedAscending
    }

    public func supports(_ os: OperatingSystemVersion) -> Bool {
        let numbers = minimumSystemVersion.split(separator: ".").compactMap { Int($0) }
        return ![os.majorVersion, os.minorVersion, os.patchVersion].lexicographicallyPrecedes(numbers)
    }

    public static func nextCheck(success: Date?, attempt: Date?, now: Date) -> TimeInterval {
        func remaining(_ date: Date?, _ interval: TimeInterval) -> TimeInterval {
            guard let date, date <= now else { return 0 }
            return max(0, interval - now.timeIntervalSince(date))
        }
        return max(remaining(success, 86_400), remaining(attempt, 3_600))
    }

    public func verifyFile(_ file: URL) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var count: Int64 = 0
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            count += Int64(data.count)
            guard count <= bytes else { throw UpdateError.integrity }
            hash.update(data: data)
        }
        guard count == bytes, hash.finalize().map({ String(format: "%02x", $0) }).joined() == sha256.lowercased()
        else { throw UpdateError.integrity }
    }

    private func checkSignature(_ file: URL, app: Bool) throws {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        var rule = #"anchor apple generic and certificate leaf[subject.OU] = "TQ3H9RKZW9" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"#
        if app { rule += #" and identifier "com.oakuno.okut""# }
        let options = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate)
        guard SecStaticCodeCreateWithPath(file as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCheckValidity(code, options, requirement) == errSecSuccess else { throw UpdateError.signature }
    }

    public func verifyApp(_ url: URL) throws {
        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else { throw UpdateError.signature }
        try checkSignature(url, app: true)
        let file = url.appendingPathComponent("Contents/Info.plist")
        guard let info = NSDictionary(contentsOf: file),
              info["CFBundleShortVersionString"] as? String == version,
              info["CFBundleVersion"] as? String == String(build),
              info["CFBundleExecutable"] as? String == "OKut" else { throw UpdateError.signature }
    }

    // Only mount a verified, Developer ID signed disk image. Stage on the destination volume.
    public func stage(dmg: URL, beside target: URL) throws -> URL {
        try verifyFile(dmg)
        try checkSignature(dmg, app: false)
        let fm = FileManager.default
        let parent = target.deletingLastPathComponent()
        guard target.pathExtension == "app", !target.path.hasPrefix("/Volumes/"),
              !target.path.contains("/AppTranslocation/"), fm.isWritableFile(atPath: parent.path),
              try target.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
        else { throw UpdateError.location }
        let mount = dmg.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: mount, withIntermediateDirectories: false)
        func disk(_ arguments: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            p.arguments = arguments
            p.standardInput = FileHandle.nullDevice
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else { throw UpdateError.integrity }
        }
        try disk(["attach", "-readonly", "-nobrowse", "-noautoopen", "-quiet", "-mountpoint", mount.path, dmg.path])
        defer { try? disk(["detach", "-quiet", mount.path]) }
        let image = mount.appendingPathComponent("OKut.app")
        try verifyApp(image)
        let folder = parent.appendingPathComponent(".okut-update-" + UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let candidate = folder.appendingPathComponent("OKut.app")
        do {
            try fm.copyItem(at: image, to: candidate)
            try verifyApp(candidate)
            return candidate
        } catch {
            try? fm.removeItem(at: folder)
            throw error
        }
    }

    // renamex_np exchanges two directory entries atomically. Neither copy is deleted on failure.
    static func exchange(_ a: URL, _ b: URL, launch: () throws -> Void) throws {
        guard renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 else { throw UpdateError.location }
        do { try launch() } catch {
            guard renamex_np(a.path, b.path, UInt32(RENAME_SWAP)) == 0 else { throw UpdateError.rollback }
            throw UpdateError.launch
        }
    }

    public func install(_ staged: URL, at target: URL, launch: () throws -> Void) throws {
        try verifyApp(staged)
        try Self.exchange(staged, target, launch: launch)
    }
}
