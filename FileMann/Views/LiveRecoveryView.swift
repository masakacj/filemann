import SwiftUI
import Photos
import PhotosUI

struct LiveRecoveryView: View {
    @EnvironmentObject private var model: ArchiveViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var picker: LiveRecoveryRequest?
    @State private var busy = false
    @State private var status = ""
    @State private var messages: [String: String] = [:]
    @State private var candidates: [String: [PHAsset]] = [:]
    @State private var confirmation: Choice?
    @State private var removal: LiveRecoveryRequest?
    @State private var stopAfterCurrent = false
    @State private var showLog = false

    private struct Choice: Identifiable {
        let request: LiveRecoveryRequest
        let asset: PHAsset
        var id: String { request.id + asset.localIdentifier }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if !model.pendingLive.isEmpty {
                        Button("从相册匹配并补全") { matchAll() }
                            .disabled(busy)
                        Text("授权后按系统照片标识补全。相近拍摄时间只用于推荐，请核对后选择。可手动指定单张，无需开放整个相册。")
                        Text("优先读取原件，可能从 iCloud 下载。仅有完整编辑版时会标注。验证通过后新增原图与视频两个任务，已有静态副本会保留。")
                    }
                    if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
                    if busy {
                        ProgressView()
                        Button("处理完当前项后停止") { stopAfterCurrent = true }
                            .disabled(stopAfterCurrent)
                    } else if model.pendingLive.isEmpty {
                        Label("当前没有待补全实况", systemImage: "checkmark.circle")
                    }
                }.font(.subheadline)
                ForEach(model.pendingLive) { request in
                    Section {
                        recoveryRow(request)
                    }.disabled(busy)
                }
            }
            .navigationTitle("待补全实况")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("诊断日志") { showLog = true }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .sheet(isPresented: $showLog) { LivePhotoLogView() }
        .sheet(item: $picker) { request in
            ReplacementPicker { selected in
                picker = nil
                guard let selected, !busy else {
                    request.log.note("未指定实况")
                    return
                }
                let asset = PhotoAssetFilenameResolver.accessibleAsset(selected.assetIdentifier)
                request.log.note("手动指定", ["标识": selected.assetIdentifier == nil ? 0 : 1,
                                         "相册可读": asset == nil ? 0 : 1])
                request.log.permission(PHPhotoLibrary.authorizationStatus(for: .readWrite))
                recover(request, asset: asset, provider: selected.itemProvider)
            }
        }
        .alert(item: $confirmation) { choice in
            Alert(title: Text("用这张实况补全第 \(choice.request.index) 项？"),
                  message: Text("拍摄时间相近的照片可能不同。确认后会读取所选照片的整对资源。"),
                  primaryButton: .default(Text("确认补全")) {
                      recover(choice.request, asset: choice.asset)
                  }, secondaryButton: .cancel(Text("取消")))
        }
        .confirmationDialog("移除这条待补全记录？", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), presenting: removal) { request in
            Button("仅移除记录", role: .destructive) {
                do {
                    try LiveRecoveryRequest.remove([request.id], in: FileMannShareGroup.incomingDirectory())
                    model.importShareInbox()
                } catch { status = error.localizedDescription }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("仅删除定位信息和预览。不会删除相册、队列或 NAS 中的文件。")
        }
    }

    private func keptStill(_ request: LiveRecoveryRequest) -> ArchiveTask? {
        model.tasks.first {
            $0.isLiveStillOnly == true && $0.shareBatchID == request.batchID &&
                $0.shareSelectionIndex == request.index
        }
    }

    @ViewBuilder private func recoveryRow(_ request: LiveRecoveryRequest) -> some View {
        let kept = keptStill(request)
        HStack(spacing: 12) {
            Group {
                if let data = request.preview, let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFit()
                } else if let kept {
                    FileThumbnailView(bookmark: kept.bookmark)
                } else {
                    Image(systemName: "livephoto.slash").foregroundStyle(.secondary)
                }
            }.frame(width: 84, height: 84).clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text("分享第 \(request.index) 项 · 批次 \(request.batchID.uuidString.prefix(6))").font(.headline)
                if let name = request.name { Text(name) }
                if let details = request.details { Text(details) }
                if kept != nil { Text("队列已有静态图").foregroundStyle(.orange) }
                Text(request.assetID == nil ? "无可用照片标识" : "可尝试按标识读取")
                    .foregroundStyle(.secondary)
            }.font(.caption)
        }
        if let message = messages[request.id] { Text(message).font(.footnote) }
        if let matches = candidates[request.id], !matches.isEmpty {
            Text("拍摄时间相近，请对照上图确认").font(.caption)
            ScrollView(.horizontal) {
                HStack {
                    ForEach(matches, id: \.localIdentifier) { asset in
                        Button { confirmation = Choice(request: request, asset: asset) } label: {
                            RecoverySuggestion(asset: asset)
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
        Button("手动指定对应实况") {
            request.log.note("打开手动选择器")
            picker = request
        }
        if kept == nil {
            Button("移除待补全记录", role: .destructive) { removal = request }
        }
    }

    @MainActor private func matchAll() {
        guard !busy else { return }
        busy = true
        stopAfterCurrent = false
        status = "正在检查相册权限…"
        let session = LivePhotoLog()
        session.note("批量补全开始", ["待补全": model.pendingLive.count])
        Task {
            defer { busy = false }
            let access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            session.permission(access)
            guard access == .authorized || access == .limited else {
                status = "没有相册读取权限，可逐项手动指定实况。"
                return
            }
            let pending = model.pendingLive
            var recovered = 0
            for (offset, request) in pending.enumerated() {
                if stopAfterCurrent { break }
                status = "正在匹配 \(offset + 1)/\(pending.count)…"
                let bookmark = keptStill(request)?.bookmark
                switch await LivePhotoRecovery.lookup(request, stillBookmark: bookmark) {
                case .exact(let asset):
                    if await stage(request, asset: asset, confirmed: false) { recovered += 1 }
                case .suggestions(let matches, let reason):
                    candidates[request.id] = matches
                    messages[request.id] = reason
                }
            }
            status = "已补全 \(recovered) 张，仍有 \(model.pendingLive.count) 张待处理。"
            session.note("批量补全结束", ["已补全": recovered, "待处理": model.pendingLive.count,
                                      "提前停止": stopAfterCurrent ? 1 : 0])
        }
    }

    @MainActor private func recover(_ request: LiveRecoveryRequest, asset: PHAsset?, provider: NSItemProvider? = nil) {
        guard !busy else { return }
        busy = true
        stopAfterCurrent = false
        Task {
            defer { busy = false }
            let ok = await stage(request, asset: asset, confirmed: true, provider: provider)
            status = ok ? "第 \(request.index) 项已成对入队。" : "未补全，请查看该项提示。"
        }
    }

    @MainActor private func stage(
        _ request: LiveRecoveryRequest, asset: PHAsset?, confirmed: Bool, provider: NSItemProvider? = nil
    ) async -> Bool {
        model.importShareInbox()
        guard !model.shareReadFailed, model.pendingLive.contains(where: { $0.id == request.id }) else {
            request.log.note("补全前检查未通过", ["读取异常": model.shareReadFailed ? 1 : 0])
            messages[request.id] = "请先重新检查分享暂存区。"
            return false
        }
        status = "正在从相册或 iCloud 读取并验证第 \(request.index) 项…"
        do {
            let inbox = try FileMannShareGroup.incomingDirectory()
            if let asset {
                try await LivePhotoRecovery.stage(request, asset: asset, in: inbox, confirmed: confirmed)
            } else if confirmed, let provider {
                request.log.note("通过系统选择器读取资源")
                _ = try await LivePhotoArchive.stage(
                    provider: provider, index: request.index, batchID: request.batchID, inbox: inbox
                )
            } else {
                throw LivePhotoArchive.Issue.missingPair
            }
            model.importShareInbox()
            guard !model.shareReadFailed, !model.pendingLive.contains(where: { $0.id == request.id }) else {
                request.log.note("队列保存未确认", ["读取异常": model.shareReadFailed ? 1 : 0])
                messages[request.id] = "原件已暂存，队列保存未确认。请重新检查分享暂存区。"
                return false
            }
            request.log.note("补全成功，已成对入队")
            return true
        } catch {
            request.log.note("补全失败", error: error)
            messages[request.id] = "读取或验证失败，可重试。\(error.localizedDescription)"
            return false
        }
    }
}

private struct RecoverySuggestion: View {
    let asset: PHAsset
    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID?

    var body: some View {
        VStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFit().frame(width: 108, height: 108)
            } else {
                Image(systemName: "icloud").frame(width: 108, height: 108)
            }
            if let date = asset.creationDate {
                Text(date.formatted(date: .omitted, time: .standard)).font(.caption)
            }
        }
        .onAppear {
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            requestID = PHImageManager.default().requestImage(
                for: asset, targetSize: CGSize(width: 240, height: 240),
                contentMode: .aspectFit, options: options
            ) { result, _ in
                if let result { DispatchQueue.main.async { image = result } }
            }
        }
        .onDisappear {
            if let requestID { PHImageManager.default().cancelImageRequest(requestID) }
        }
    }
}

private struct ReplacementPicker: UIViewControllerRepresentable {
    let finish: (PHPickerResult?) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(finish) }
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .livePhotos
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let finish: (PHPickerResult?) -> Void
        init(_ finish: @escaping (PHPickerResult?) -> Void) { self.finish = finish }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            finish(results.first)
        }
    }
}
