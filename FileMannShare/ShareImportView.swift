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
                Text("实况需要原图和配对 MOV。若系统只分享了静态图，请用「传输 → 从相册导入实况原件」。")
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
        .interactiveDismissDisabled(model.phase == .reading || model.phase == .saving || model.pendingJPEGs > 0)
        .sheet(item: $selected) { issue in
            NavigationStack {
                VStack(spacing: 12) {
                    IssueImage(issue: issue, enlarged: true)
                    if let name = issue.name {
                        Text(name).font(.headline).textSelection(.enabled)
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
            Text("已暂存 \(model.staged)/\(model.received) 项 · 未暂存 \(model.issues.count) 项")
                .font(.headline).monospacedDigit()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if model.unnamed > 0 {
                        Text("已暂存的项目中有 \(model.unnamed) 项待确认文件名。")
                    }
                    if model.pendingJPEGs > 0 {
                        Text("原件重试后仍有 \(model.pendingJPEGs) 项只能取到 JPEG。兼容副本可能损失画质或拍摄信息，不能单独恢复实况。")
                    }
                    if model.issues.count > model.pendingJPEGs {
                        Text("有 \(model.issues.count - model.pendingJPEGs) 项没有可保留的副本，需重新选择。")
                    }
                    Text("点按查看大图。需要原件时，可在「照片 → 分享 → 选项 → 格式」选择「当前」后仅补选缺项。")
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
            if model.pendingJPEGs > 0 {
                Button { model.approveJPEGs() } label: {
                    Text("保留这 \(model.pendingJPEGs) 份 JPEG 副本")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
            }
            Button {
                model.close()
            } label: {
                Text(model.staged > 0 ? "完成，仅保留已暂存的 \(model.staged) 项" : "关闭，不保留副本")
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
            let pixels = enlarged ? 1280 : 192
            if let file = issue.jpeg?.file {
                let thumb = await Task.detached(priority: .userInitiated) {
                    ShareJPEGReview.preview(at: file, maxPixels: pixels)
                }.value
                if let thumb { image = UIImage(cgImage: thumb) }
                loading = false
            } else {
                let size = CGSize(width: CGFloat(pixels), height: CGFloat(pixels))
                issue.provider.loadPreviewImage(options: [
                    NSItemProviderPreferredImageSizeKey: NSValue(cgSize: size)
                ]) { value, _ in
                    let thumb = (value as? UIImage)?.preparingThumbnail(of: size)
                    DispatchQueue.main.async {
                        image = thumb
                        loading = false
                    }
                }
            }
        }
    }
}
