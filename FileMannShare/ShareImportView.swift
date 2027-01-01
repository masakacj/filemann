import SwiftUI
import UIKit
import Photos
import PhotosUI

struct ShareImportView: View {
    @ObservedObject var model: ShareImportModel
    @State private var recoverHiddenLivePhotos = false
    @State private var picking: ShareIssue?
    @State private var selected: ShareIssue?
    private struct Choice: Identifiable {
        let issue: ShareIssue
        let asset: PHAsset
        let id = UUID()
    }
    @State private var choice: Choice?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("添加到 FileMann").font(.title2.bold())
            if model.phase == .ready {
                Text("iOS 已交付 \(model.received) 项，请核对选择数量。")
                Text("优先读取原格式。若只能取得 JPEG 副本，会先让你预览并决定是否保留。")
                    .foregroundStyle(.secondary)
                Toggle("按隐藏相册实况添加", isOn: $recoverHiddenLivePhotos)
                Text("开启后，即使只收到 JPEG 或 HEIC，也会先保留供实况匹配。点「从相册匹配实况」时会包含系统允许访问的隐藏照片。")
                    .font(.footnote).foregroundStyle(.secondary)
                if !model.message.isEmpty {
                    Text(model.message).foregroundStyle(.orange)
                }
                Spacer(minLength: 0)
                Button("添加到传输队列") { model.start(recoverHiddenLivePhotos: recoverHiddenLivePhotos) }
                    .buttonStyle(.borderedProminent).disabled(model.received == 0)
                Button("取消") { model.close() }
            } else if model.phase == .review {
                review
            } else {
                Spacer(minLength: 0)
                Text(model.message)
                if model.phase == .recovering {
                    ProgressView()
                } else {
                    ProgressView(value: model.progress)
                }
                Text("已暂存 \(model.staged)/\(model.received) 项")
                    .font(.subheadline).foregroundStyle(.secondary)
                if model.liveCount > 0 {
                    Text("含 \(model.liveCount) 组实况原件").font(.subheadline)
                }
                Spacer(minLength: 0)
                if model.phase == .matching {
                    Button("停止查找") { model.stopMatching() }
                } else if model.phase == .reading {
                    Button("停止并保留已暂存项目") { model.close() }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .interactiveDismissDisabled(model.phase == .matching || model.phase == .reading || model.phase == .saving || model.pendingStills > 0 || model.hasLiveIssues)
        .sheet(item: $picking) { issue in
            ReplacementPicker { result in
                picking = nil
                if let result {
                    model.usePickedPhoto(issue.id, provider: result.itemProvider)
                }
            }
        }
        .sheet(item: $choice) { match in
            NavigationStack {
                ScrollView {
                    VStack(spacing: 12) {
                        Text("分享第 \(match.issue.id) 项")
                        IssueImage(issue: match.issue, enlarged: true).frame(height: 180)
                        Text("相册候选 · 确认后将读取原图和 MOV，可能使用 iCloud。")
                            .font(.footnote)
                        RecoverySuggestion(asset: match.asset) {
                            choice = nil
                            model.confirmMatch(match.issue.id, asset: match.asset)
                        }
                    }.padding()
                }
                .navigationTitle("核对实况")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("返回") { choice = nil }
                    }
                }
            }
        }
        .sheet(item: $selected) { issue in
            NavigationStack {
                VStack(spacing: 12) {
                    IssueImage(issue: issue, enlarged: true)
                    if let name = issue.name {
                        Text(name).font(.headline).textSelection(.enabled)
                    }
                    if let details = issue.still?.details {
                        Text(details).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(issue.reason).font(.callout).foregroundStyle(.secondary)
                }
                .padding()
                .navigationTitle("分享第 \(issue.id) 项")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { selected = nil }
                    }
                }
            }
        }
    }

    private var review: some View {
        Group {
            Text("已暂存 \(model.staged)/\(model.received) 项 · 待处理 \(model.issues.count) 项")
                .font(.headline).monospacedDigit()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if !model.message.isEmpty { Text(model.message).foregroundStyle(.red) }
                    if model.deferredCount > 0 {
                        Text("\(model.deferredCount) 张已转交，请打开 FileMann「传输 → 待补全实况」。")
                    }
                    if model.unnamed > 0 {
                        Text("已暂存的项目中有 \(model.unnamed) 项待确认文件名。")
                    }
                    if model.pendingStills > 0 {
                        let heic = model.pendingStills - model.pendingJPEGs
                        if heic > 0 {
                            Text("重试后有 \(heic) 份 HEIC 和 \(model.pendingJPEGs) 份 JPEG 静态图可保留。")
                        } else {
                            Text("重试后有 \(model.pendingJPEGs) 份 JPEG 副本可保留，画质或拍摄信息可能有变化。")
                        }
                    }
                    if model.issues.count > model.pendingStills {
                        Text("还有 \(model.issues.count - model.pendingStills) 项没有可保留的静态图或视频。")
                    }
                    if model.hasLiveIssues {
                        Text("锁定的隐藏照片不会出现在自动匹配中。可点下方「手动选取实况原件」，在系统选择器中解锁「已隐藏」并选中同一张。仅保留静态图会丢失动态和声音。")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    Text("点按查看大图。可在「照片 → 分享 → 选项 → 格式」选择「当前」后补选缺项。")
                        .font(.footnote).foregroundStyle(.secondary)
                    ForEach(model.issues) { issue in
                        Divider()
                        Button { selected = issue } label: {
                            HStack(spacing: 12) {
                                IssueImage(issue: issue, enlarged: false)
                                    .frame(width: 68, height: 68)
                                    .clipShape(RoundedRectangle(cornerRadius: 9))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("第 \(issue.id) 项").font(.subheadline.bold())
                                    if let name = issue.name {
                                        Text(name).font(.caption).lineLimit(2)
                                    }
                                    if let details = issue.still?.details {
                                        Text(details).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(issue.reason).font(.footnote)
                                        .foregroundStyle(.secondary).multilineTextAlignment(.leading)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        if issue.isLive {
                            Button { picking = issue } label: {
                                Label("手动选取实况原件", systemImage: "photo.on.rectangle")
                            }.buttonStyle(.bordered)
                        }
                        if !issue.candidates.isEmpty {
                            ScrollView(.horizontal) {
                                HStack {
                                    ForEach(issue.candidates, id: \.localIdentifier) { asset in
                                        Button { choice = Choice(issue: issue, asset: asset) } label: {
                                            RecoverySuggestion(asset: asset)
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            Divider()
            if model.hasLiveIssues {
                Button { model.matchLivePhotos() } label: {
                    Label("从相册匹配实况", systemImage: "livephoto")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                Button { model.handOffLivePhotos() } label: {
                    Label("转交 FileMann 补全 \(model.liveIssueCount) 张实况", systemImage: "tray.and.arrow.down")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
            if model.pendingStills > 0 {
                Button { model.approveStills() } label: {
                    Text(model.pendingStills == model.pendingJPEGs
                        ? "保留这 \(model.pendingJPEGs) 份 JPEG 副本"
                        : "保留这 \(model.pendingStills) 份静态图")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered).controlSize(.large)
            }
            Button {
                model.close()
            } label: {
                Text(model.deferredCount > 0 ? "完成，保留已暂存和已转交的项目" :
                    (model.staged > 0 ? "完成，仅保留已暂存的 \(model.staged) 项" : "关闭，不保留副本"))
                    .frame(maxWidth: .infinity)
            }.buttonStyle(.bordered)
        }
    }
}

/// Decode only the visible rows at thumbnail size. A sender's optional
/// preview is display-only and must never be offered as an archival file.
private struct IssueImage: View {
    let issue: ShareIssue
    let enlarged: Bool
    @State private var image: UIImage?
    @State private var loading = true

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.09)
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else if loading {
                ProgressView()
            } else {
                VStack(spacing: 4) {
                    Image(systemName: "photo")
                    Text("无预览").font(.caption2)
                }.foregroundStyle(.secondary)
            }
        }
        .task(id: issue.id) {
            loading = true
            image = nil
            let thumbnail = await issue.preview(maxPixels: enlarged ? 1280 : 192)
            guard !Task.isCancelled else { return }
            image = thumbnail
            loading = false
        }
    }
}
