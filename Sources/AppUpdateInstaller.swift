import CryptoKit
import Darwin
import Foundation

actor AppUpdateInstaller {
    private struct Installation {
        let target: URL
        let stagingDirectory: URL
        let stagedApp: URL
        let replacedExistingApp: Bool
        let lock: Int32
    }

    private let files = FileManager.default
    private let applicationDirectories: [URL]
    private var installation: Installation?

    init(applicationDirectories: [URL] = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask)
        + FileManager.default.urls(for: .applicationDirectory, in: .userDomainMask)) {
        self.applicationDirectories = applicationDirectories
    }

    func install(_ release: AppRelease, from diskImage: URL, runningApp: URL, identifier: String) throws -> URL {
        guard installation == nil else { throw AppUpdateError.updateInProgress }
        try verify(diskImage, for: release)

        let lock = try acquireLock(for: identifier)
        defer {
            if installation == nil { Darwin.close(lock) }
        }

        let target = try destination(for: runningApp)
        let parent = target.deletingLastPathComponent()
        guard files.isWritableFile(atPath: parent.path) else { throw AppUpdateError.installationUnavailable }

        let mount = diskImage.deletingLastPathComponent()
            .appendingPathComponent("MountedUpdate-\(UUID())", isDirectory: true)
        try files.createDirectory(at: mount, withIntermediateDirectories: false)
        try run("/usr/bin/hdiutil", ["attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, diskImage.path])
        defer { try? run("/usr/bin/hdiutil", ["detach", mount.path]) }

        let sourceApp = mount.appendingPathComponent("ClipGlean.app", isDirectory: true)
        guard try readVersion(at: sourceApp, identifier: identifier, failure: .invalidPackage) == release.version else {
            throw AppUpdateError.invalidPackage
        }

        let staging = parent.appendingPathComponent(".ClipGlean-update-\(UUID())", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer {
            if installation == nil { try? files.removeItem(at: staging) }
        }
        let stagedApp = staging.appendingPathComponent("ClipGlean.app", isDirectory: true)
        try run("/usr/bin/ditto", [sourceApp.path, stagedApp.path], failure: .installationUnavailable)
        try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", stagedApp.path])

        let replacing = files.fileExists(atPath: target.path)
        if replacing {
            let version = try readVersion(at: target, identifier: identifier, failure: .installationUnavailable)
            guard version < release.version else { throw AppUpdateError.installedVersionCurrent }
            try swap(target, with: stagedApp)
        } else {
            try files.moveItem(at: stagedApp, to: target)
        }
        installation = Installation(
            target: target, stagingDirectory: staging, stagedApp: stagedApp,
            replacedExistingApp: replacing, lock: lock
        )
        return target
    }

    func finish(rollBack: Bool) throws {
        guard let pending = installation else { return }
        defer {
            Darwin.close(pending.lock)
            installation = nil
        }
        if rollBack {
            do {
                if pending.replacedExistingApp {
                    try swap(pending.target, with: pending.stagedApp)
                } else {
                    try files.moveItem(at: pending.target, to: pending.stagedApp)
                }
            } catch {
                if pending.replacedExistingApp { throw AppUpdateError.recoveryFailed(pending.stagedApp) }
                throw AppUpdateError.installationUnavailable
            }
        }
        try? files.removeItem(at: pending.stagingDirectory)
    }

    private func destination(for runningApp: URL) throws -> URL {
        let bundle = runningApp.resolvingSymlinksInPath()
        let volume = try bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey])
        if volume.volumeIsReadOnly != true, !bundle.pathComponents.contains("AppTranslocation") {
            return bundle
        }
        for directory in applicationDirectories {
            let app = directory.appendingPathComponent("ClipGlean.app", isDirectory: true)
            if files.fileExists(atPath: app.path) { return app }
        }
        if let writable = applicationDirectories.first(where: { files.isWritableFile(atPath: $0.path) }) {
            return writable.appendingPathComponent("ClipGlean.app", isDirectory: true)
        }
        guard let userApplications = applicationDirectories.last else { throw AppUpdateError.installationUnavailable }
        try files.createDirectory(at: userApplications, withIntermediateDirectories: true)
        return userApplications.appendingPathComponent("ClipGlean.app", isDirectory: true)
    }

    private func verify(_ diskImage: URL, for release: AppRelease) throws {
        let attributes = try files.attributesOfItem(atPath: diskImage.path)
        guard (attributes[.size] as? NSNumber)?.int64Value == release.size else {
            throw AppUpdateError.invalidPackage
        }
        let handle = try FileHandle(forReadingFrom: diskImage)
        defer { try? handle.close() }
        var sha = SHA256()
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            sha.update(data: bytes)
        }
        let digest = sha.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == release.digest else { throw AppUpdateError.invalidPackage }
    }

    private func readVersion(at app: URL, identifier: String, failure: AppUpdateError) throws -> AppVersion {
        guard let properties = try? app.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              properties.isDirectory == true, properties.isSymbolicLink != true,
              let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
              let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              info["CFBundleIdentifier"] as? String == identifier,
              info["CFBundlePackageType"] as? String == "APPL",
              let value = info["CFBundleShortVersionString"] as? String,
              let version = AppVersion(value) else { throw failure }
        return version
    }

    private func acquireLock(for identifier: String) throws -> Int32 {
        let url = files.temporaryDirectory.appendingPathComponent("\(identifier).update.lock")
        let lock = Darwin.open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard lock >= 0 else { throw AppUpdateError.installationUnavailable }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(lock)
            throw AppUpdateError.updateInProgress
        }
        return lock
    }

    private func swap(_ app: URL, with stagedApp: URL) throws {
        // Exchange the two bundles in one operation and retain the previous copy until launch succeeds.
        guard renamex_np(app.path, stagedApp.path, UInt32(RENAME_SWAP)) == 0 else {
            throw AppUpdateError.installationUnavailable
        }
    }

    private func run(_ executable: String, _ arguments: [String], failure: AppUpdateError = .invalidPackage) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw failure }
    }
}
