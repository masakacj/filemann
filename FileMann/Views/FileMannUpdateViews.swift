import SwiftUI

/// Non-modal automatic notification: it remains available across tabs,
/// without interrupting duplicate decisions, imports or an active archive.
struct FileMannUpdateBanner: View {
    @EnvironmentObject private var updater: FileMannUpdateController
    @EnvironmentObject private var archive: ArchiveViewModel

    var body: some View {
        if let release = updater.bannerRelease {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.app.fill")
                        .foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("FileMann 有新版本").font(.subheadline.weight(.semibold))
                        Text(release.displayVersion)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 6)
                    Button {
                        Task { await updater.install(archive: archive) }
                    } label: {
                        if updater.isInstalling {
                            ProgressView()
                        } else {
                            Text("立即更新")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(updater.isInstalling || updater.isChecking)
                    .accessibilityIdentifier("filemann-update-install-banner")
                    Button("稍后") { updater.dismissBanner() }
                        .font(.caption)
                        .disabled(updater.isInstalling)
                }
                if let note = release.releaseNotes.first {
                    Text(note).font(.caption2).foregroundStyle(.secondary)
                }
                if let status = updater.statusMessage {
                    Text(status).font(.caption2).foregroundStyle(.secondary)
                }
                if updater.installCenterFallback {
                    Button("打开安装中心") { updater.openInstallCenter() }
                        .font(.caption)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(.regularMaterial)
        }
    }
}

struct FileMannUpdateSettingsSection: View {
    @EnvironmentObject private var updater: FileMannUpdateController
    @EnvironmentObject private var archive: ArchiveViewModel

    var body: some View {
        Section {
            LabeledContent("当前版本", value: updater.installedDisplayVersion)
                .accessibilityIdentifier("filemann-current-version")
            if let latest = updater.latestRelease {
                LabeledContent("最新正式版本", value: latest.displayVersion)
            }
            if let release = updater.availableRelease {
                if !release.releaseNotes.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("更新内容").font(.subheadline.weight(.medium))
                        ForEach(Array(release.releaseNotes.enumerated()), id: \.offset) { note in
                            Text("• " + note.element).font(.caption)
                        }
                    }
                }
                Button {
                    Task { await updater.install(archive: archive) }
                } label: {
                    if updater.isInstalling {
                        HStack { Text("验证安装包…"); Spacer(); ProgressView() }
                    } else {
                        Label("立即更新", systemImage: "arrow.down.app")
                    }
                }
                .disabled(updater.isChecking || updater.isInstalling)
                .accessibilityIdentifier("filemann-update-install-settings")
            }
            Button {
                Task { await updater.check() }
            } label: {
                HStack {
                    Label("检查更新", systemImage: "arrow.clockwise")
                    if updater.isChecking { Spacer(); ProgressView() }
                }
            }
            .disabled(updater.isChecking || updater.isInstalling)
            .accessibilityIdentifier("filemann-check-updates")
            if let status = updater.statusMessage {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
            if let checked = updater.lastCheckedAt {
                Text("上次检查：" + checked.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Button("打开 IPA 安装中心") { updater.openInstallCenter() }
        } header: {
            Text("版本与更新")
        } footer: {
            Text("仅使用安装中心的正式签名版本；覆盖安装由 iOS 确认。请勿卸载旧版，以保留配置和任务。")
        }
    }
}
