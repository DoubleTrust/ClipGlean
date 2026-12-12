import AppKit
import Combine
import Foundation

struct AppVersion: Comparable, Sendable {
    let display: String
    private let numbers: [UInt]

    init?(_ version: String) {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count),
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else {
            return nil
        }
        let parsed = parts.compactMap { UInt($0) }
        guard parsed.count == parts.count else { return nil }
        display = version
        numbers = parsed + Array(repeating: 0, count: 3 - parsed.count)
    }

    static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        lhs.numbers == rhs.numbers
    }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        lhs.numbers.lexicographicallyPrecedes(rhs.numbers)
    }
}

struct AppRelease: Sendable {
    let version: AppVersion
    let downloadURL: URL
    let size: Int64
    let digest: String

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let size: Int64
            let digest: String?
        }

        let tagName: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]
    }

    static func latest(after installed: AppVersion) async throws -> AppRelease? {
        let endpoint = URL(string: "https://api.github.com/repos/DoubleTrust/mac-clipboard-history/releases/latest")!
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 25)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("ClipGlean", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.scheme == "https", http.url?.host == "api.github.com" else {
            throw AppUpdateError.releaseUnavailable
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let release = try decoder.decode(Release.self, from: data)
        guard !release.draft, !release.prerelease, release.tagName.hasPrefix("v"),
              let version = AppVersion(String(release.tagName.dropFirst())) else {
            throw AppUpdateError.releaseUnavailable
        }
        guard installed < version else { return nil }
        guard let asset = release.assets.first(where: { $0.name == "ClipGlean.dmg" }),
              asset.size > 0, let checksum = asset.digest?.lowercased(),
              checksum.hasPrefix("sha256:"), checksum.count == 71 else {
            throw AppUpdateError.releaseUnavailable
        }
        let digest = String(checksum.dropFirst(7))
        guard digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let url = URL(string: "https://github.com/DoubleTrust/mac-clipboard-history/releases/download/\(release.tagName)/ClipGlean.dmg") else {
            throw AppUpdateError.releaseUnavailable
        }
        return AppRelease(version: version, downloadURL: url, size: asset.size, digest: digest)
    }

    func download(to destination: URL) async throws {
        let request = URLRequest(url: downloadURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        let (temporaryFile, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: temporaryFile) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme == "https" else {
            throw AppUpdateError.downloadFailed
        }
        try FileManager.default.moveItem(at: temporaryFile, to: destination)
    }
}

enum AppUpdateError: LocalizedError {
    case invalidVersion
    case releaseUnavailable
    case downloadFailed
    case invalidPackage
    case installationUnavailable
    case launchFailed
    case installedVersionCurrent
    case updateInProgress
    case recoveryFailed(URL)

    var errorDescription: String? {
        switch self {
        case .invalidVersion: return "无法读取当前版本号。"
        case .releaseUnavailable: return "暂时无法获取可用的 GitHub 更新，请稍后重试。"
        case .downloadFailed: return "下载更新失败，请检查网络后重试。"
        case .invalidPackage: return "安装包校验失败，请重新检查更新。"
        case .installationUnavailable: return "无法替换应用，请检查应用所在文件夹的写入权限。"
        case .launchFailed: return "新版启动失败，已恢复更新前的状态。请查看 macOS 的提示后重试。"
        case .installedVersionCurrent: return "「应用程序」中已有同版或更新版本，请从那里打开。"
        case .updateInProgress: return "另一份来贴正在安装更新。"
        case .recoveryFailed(let url): return "更新未能重启。旧版备份位于 \(url.path)。"
        }
    }
}

@MainActor
final class AppUpdates: ObservableObject {
    enum Phase {
        case idle
        case checking
        case current
        case available(AppRelease)
        case downloading
        case installing
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var errorMessage: String?

    private let bundle: Bundle
    private let installer = AppUpdateInstaller()
    private let relaunch: (URL) async throws -> Void

    init(bundle: Bundle = .main, relaunch: @escaping (URL) async throws -> Void) {
        self.bundle = bundle
        self.relaunch = relaunch
    }

    var currentVersion: String {
        bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    }

    var isBusy: Bool {
        switch phase {
        case .checking, .downloading, .installing: return true
        default: return false
        }
    }

    var isInstalling: Bool {
        if case .installing = phase { return true }
        return false
    }

    var actionTitle: String {
        if case .available = phase { return "下载并更新" }
        return "检查更新"
    }

    var statusText: String? {
        if let errorMessage { return errorMessage }
        switch phase {
        case .idle: return nil
        case .checking: return "正在检查更新…"
        case .current: return "已是最新版本。"
        case .available(let release): return "发现新版本 \(release.version.display)。安装后会重新打开应用。"
        case .downloading: return "正在下载更新…"
        case .installing: return "正在安装更新…"
        }
    }

    func performAction() async {
        guard !isBusy else { return }
        errorMessage = nil
        if case .available(let release) = phase {
            await install(release)
        } else {
            await check()
        }
    }

    private func check() async {
        phase = .checking
        do {
            guard let version = AppVersion(currentVersion) else { throw AppUpdateError.invalidVersion }
            if let release = try await AppRelease.latest(after: version) {
                phase = .available(release)
            } else {
                phase = .current
            }
        } catch {
            phase = .idle
            errorMessage = (error as? AppUpdateError ?? .releaseUnavailable).localizedDescription
        }
    }

    private func install(_ release: AppRelease) async {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("ClipGlean-update-\(UUID())", isDirectory: true)
        defer { try? files.removeItem(at: directory) }

        phase = .downloading
        do {
            guard let identifier = bundle.bundleIdentifier else { throw AppUpdateError.invalidPackage }
            try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let diskImage = directory.appendingPathComponent("ClipGlean.dmg")
            try await release.download(to: diskImage)

            phase = .installing
            let app = try await installer.install(release, from: diskImage, runningApp: bundle.bundleURL, identifier: identifier)
            do {
                try await relaunch(app)
            } catch {
                try await installer.finish(rollBack: true)
                throw AppUpdateError.launchFailed
            }
            try await installer.finish(rollBack: false)
            phase = .current
            NSApp.terminate(nil)
        } catch {
            let fallback: AppUpdateError = isInstalling ? .installationUnavailable : .downloadFailed
            phase = .idle
            errorMessage = (error as? AppUpdateError ?? fallback).localizedDescription
        }
    }
}
