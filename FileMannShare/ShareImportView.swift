import SwiftUI
import UIKit

struct ShareImportView: View {
    @ObservedObject var model: ShareImportModel
    @State private var selected: ShareIssue?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("添加到 FileMann").font(.title2.bold())
            if model.phase == .ready {
                Text("iOS 已交付 \(model.received) 项，请核对选择数量。")
                Text("优先读取原格式。若只能取得 JPEG 副本，会先让你预览并决定是否保留。")
                    .foregroundStyle(.secondary)
                Text("实况需要原图和配对 MOV。已识别的实况缺件时，可以交给 FileMann 从相册补全。")
                    .font(.footnote).foregroundStyle(.secondary)
                if !model.message.isEmpty {
                    Text(model.message).foregroundStyle(.orange)
                }
                Spacer(minLength: 0)
                Button("添加到传输队列") { model.start() }
                    .buttonStyle(.borderedProminent).disabled(model.received == 0)
                Button("取消") { model.close() }
            } else if model.phase == .review {
                review
            } else {
                Spacer(minLength: 0)
                Text(model.message)
                ProgressView(value: model.progress)
                Text("已暂存 \(model.staged)/\(model.received) 项")
                    .font(.subheadline).foregroundStyle(.secondary)
                if model.liveCount > 0 {
                    Text("含 \(model.liveCount) 组实况原件").font(.subheadline)
                }
                Spacer(minLength: 0)
                if model.phase == .reading {
                    Button("停止并保留已暂存项目") { model.close() }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .interactiveDismissDisabled(model.phase == .reading || model.phase == .saving || model.pendingStills > 0 || model.hasLiveIssues)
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
                        Text("还有 \(model.issues.count - model.pendingStills) 项没有可保留的文件，需重新选择。")
                    }
                    if model.hasLiveIssues {
                        Text("这次未能从分享中取得可验证的原图和 MOV。转交后请打开 FileMann「传输 → 待补全实况」。仅记录序号、可用标识和小图等定位信息。只留静态图会缺少动态和声音。")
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
                    }
                }
            }
            Divider()
            if model.hasLiveIssues {
                Button { model.handOffLivePhotos() } label: {
                    Label("转交 FileMann 补全 \(model.liveIssueCount) 张实况", systemImage: "livephoto")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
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
