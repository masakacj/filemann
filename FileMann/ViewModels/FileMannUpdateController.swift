import SwiftUI
import UIKit

/// One update state shared by the app-wide banner and Settings.
@MainActor
final class FileMannUpdateController: ObservableObject {
    @Published private(set) var availableRelease: FileMannUpdateRelease?
    @Published private(set) var latestRelease: FileMannUpdateRelease?
    @Published private(set) var isChecking = false
    @Published private(set) var isInstalling = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var dismissedBuild: Int?
    @Published private(set) var installCenterFallback = false
    private var lastAutomaticAttempt: Date?
    private let automaticInterval: TimeInterval = 15 * 60

    let installedVersion = Bundle.main.object(
        forInfoDictionaryKey: "CFBundleShortVersionString"
    ) as? String ?? "未知"
    let installedBuildString = Bundle.main.object(
        forInfoDictionaryKey: "CFBundleVersion"
    ) as? String ?? "未知"

    var installedBuild: Int? { FileMannUpdatePolicy.parseBuild(installedBuildString) }
    var installedDisplayVersion: String { "\(installedVersion) · Build \(installedBuildString)" }

    var bannerRelease: FileMannUpdateRelease? {
        guard let availableRelease, dismissedBuild != availableRelease.build else { return nil }
        return availableRelease
    }

    func dismissBanner() { dismissedBuild = availableRelease?.build }

    func checkAutomatically() async {
        // Existing UI/WebDAV integration tests must not depend on the public signer.
        guard ProcessInfo.processInfo.environment["FILEMANN_UI_TEST"] != "1" else { return }
        if let lastAutomaticAttempt,
           Date().timeIntervalSince(lastAutomaticAttempt) < automaticInterval { return }
        guard !isChecking, !isInstalling else { return }
        lastAutomaticAttempt = Date()
        await check()
    }

    func check() async {
        guard !isChecking, !isInstalling else { return }
        isChecking = true
        installCenterFallback = false
        statusMessage = nil
        defer { isChecking = false }
        do {
            guard let installedBuild else { throw FileMannUpdateError.invalidInstalledBuild }
            let release = try await FileMannUpdateClient.latest()
            lastCheckedAt = Date()
            apply(release, installedBuild: installedBuild)
        } catch {
            // Do not describe an unavailable endpoint as "already up to date".
            availableRelease = nil
            latestRelease = nil
            statusMessage = "检查更新失败：" + error.localizedDescription
        }
    }

    private func apply(_ release: FileMannUpdateRelease, installedBuild: Int) {
        latestRelease = release
        if FileMannUpdatePolicy.isNewer(release, installedBuild: installedBuild) {
            availableRelease = release
            statusMessage = "发现已签名新版本"
        } else {
            availableRelease = nil
            statusMessage = release.build == installedBuild
                ? "当前已是最新正式版本"
                : "安装版本高于安装中心正式版本，不会降级"
        }
    }

    private func archiveBusy(_ archive: ArchiveViewModel) -> Bool {
        archive.isRunning || archive.isRecheckingArchives || archive.isScanningLocation ||
            archive.isRecoveringShareFilenames || TaskStore.shouldResumeArchive()
    }

    func install(archive: ArchiveViewModel) async {
        guard !isChecking, !isInstalling, let proposed = availableRelease else { return }
        isInstalling = true
        statusMessage = nil
        installCenterFallback = false
        defer { isInstalling = false }

        guard !archiveBusy(archive),
              !(await WebDAVBackgroundUploadManager.shared.hasAnySubmittedTasks()),
              !archiveBusy(archive) else {
            statusMessage = "仍有归档或系统上传任务（含暂停任务），请在传输结束后更新。现有队列未清空。"
            return
        }
        do {
            guard let installedBuild else { throw FileMannUpdateError.invalidInstalledBuild }
            // Check the formal channel again, in case the offered release
            // was revoked or another build has since been promoted.
            let fresh = try await FileMannUpdateClient.latest()
            apply(fresh, installedBuild: installedBuild)
            guard availableRelease != nil else { return }
            guard fresh.build == proposed.build,
                  fresh.manifestURL == proposed.manifestURL else {
                dismissedBuild = nil
                statusMessage = "正式版本刚刚更新，请确认最新版本后再次点击更新"
                return
            }
            let installURL = try await FileMannUpdateClient.verifyInstallation(fresh)
            guard !archiveBusy(archive),
                  !(await WebDAVBackgroundUploadManager.shared.hasAnySubmittedTasks()),
                  !archiveBusy(archive) else {
                statusMessage = "传输已开始，暂缓更新"
                return
            }
            // No IPA is written to the app sandbox, and no configuration,
            // share staging, or queued task is cleared. iOS owns installation.
            let opened = await UIApplication.shared.open(installURL)
            if opened {
                statusMessage = "已请求 iOS 安装。请确认系统提示，完成后重新打开 FileMann。"
            } else {
                statusMessage = "系统未接受直接安装请求，可打开安装中心手动更新"
                installCenterFallback = true
            }
        } catch {
            statusMessage = "无法安全发起更新：" + error.localizedDescription
        }
    }

    func openInstallCenter() {
        UIApplication.shared.open(FileMannUpdatePolicy.origin)
    }
}
