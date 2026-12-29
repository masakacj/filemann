import SwiftUI
import Photos
import PhotosUI

struct LiveRecoveryView: View {
    @EnvironmentObject private var model: ArchiveViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var picker: LiveRecoveryRequest?
    @State private var busy = false
    @State private var matching = false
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
                        Text("只有系统照片标识精确匹配才会自动补全。其他候选请点开核对。若照片已隐藏且无法选取，可在「照片」中暂时取消隐藏，补全后再隐藏。")
                        Text("优先读取原件，可能从 iCloud 下载。仅有完整编辑版时会标注。验证通过后新增原图与视频两个任务，已有静态副本会保留。")
                    }
                    if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
                    if busy {
                        ProgressView()
                        if matching {
                            Button(stopAfterCurrent ? "正在停止…" : "停止匹配") { stopAfterCurrent = true }
                                .disabled(stopAfterCurrent)
                        }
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
        .sheet(item: $confirmation) { choice in comparison(choice) }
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

    @ViewBuilder private func referenceImage(_ request: LiveRecoveryRequest, size: CGFloat) -> some View {
        Group {
            if let data = request.preview, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFit()
            } else if let kept = keptStill(request) {
                FileThumbnailView(bookmark: kept.bookmark)
            } else {
                Label("无预览", systemImage: "livephoto.slash").font(.caption).foregroundStyle(.secondary)
            }
        }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func comparison(_ choice: Choice) -> some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    Text("分享第 \(choice.request.index) 项").font(.headline)
                    referenceImage(choice.request, size: 200)
                    if let name = choice.request.name { Text(name).font(.caption) }
                    Divider()
                    Text("相册中的实况").font(.headline)
                    if let reason = messages[choice.request.id] {
                        Text(reason).font(.subheadline).foregroundStyle(.orange)
                    }
                    Text("请核对画面和时间。确认后会读取这张实况的静态图和配对 MOV。")
                        .font(.footnote).foregroundStyle(.secondary)
                    RecoverySuggestion(asset: choice.asset, confirm: {
                        confirmation = nil
                        recover(choice.request, asset: choice.asset)
                    })
                }.padding()
            }
            .navigationTitle("核对实况")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { confirmation = nil }
                }
            }
        }
    }

    @ViewBuilder private func recoveryRow(_ request: LiveRecoveryRequest) -> some View {
        let kept = keptStill(request)
        HStack(spacing: 12) {
            referenceImage(request, size: 84)
            VStack(alignment: .leading, spacing: 4) {
                Text("分享第 \(request.index) 项 · 批次 \(request.batchID.uuidString.prefix(6))").font(.headline)
                if let name = request.name { Text(name) }
                if let details = request.details { Text(details) }
                if kept != nil { Text("队列已有静态图").foregroundStyle(.orange) }
                Text(request.assetID != nil ? "可按系统照片标识读取" :
                     (request.pairingID != nil ? "有实况配对标识，需核对候选" : "无可用系统照片标识"))
                    .foregroundStyle(.secondary)
            }.font(.caption)
        }
        if let message = messages[request.id] { Text(message).font(.footnote) }
        if let matches = candidates[request.id], !matches.isEmpty {
            ScrollView(.horizontal) {
                HStack {
                    ForEach(matches, id: \.localIdentifier) { asset in
                        Button {
                            confirmation = Choice(request: request, asset: asset)
                        } label: {
                            RecoverySuggestion(asset: asset)
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
        Button("从全部照片指定原图") {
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
        matching = true
        stopAfterCurrent = false
        candidates.removeAll()
        messages.removeAll()
        status = "正在检查相册权限…"
        let session = LivePhotoLog()
        session.note("批量补全开始", ["待补全": model.pendingLive.count])
        Task {
            defer { matching = false; busy = false }
            let access = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            session.permission(access)
            guard access == .authorized || access == .limited else {
                status = "没有相册读取权限，可逐项手动指定实况。"
                return
            }
            let pending = model.pendingLive
            status = "正在检查照片标识和拍摄时间…"
            var bookmarks = [String: Data]()
            for request in pending { bookmarks[request.id] = keptStill(request)?.bookmark }
            let results = await LivePhotoRecovery.lookup(pending, bookmarks: bookmarks) { done, total in
                status = "正在查找本机实况 \(done)/\(total)…"
                return !stopAfterCurrent
            }
            var recovered = 0
            var suggested = 0
            for request in pending {
                guard let result = results[request.id] else { continue }
                switch result {
                case .exact(let asset):
                    if stopAfterCurrent { continue }
                    if await stage(request, asset: asset, confirmed: false) { recovered += 1 }
                case .suggestions(let matches, let reason):
                    if !matches.isEmpty { suggested += 1 }
                    candidates[request.id] = matches
                    messages[request.id] = reason
                }
            }
            status = (stopAfterCurrent ? "已停止。" : "") +
                "已补全 \(recovered) 张，\(suggested) 张有候选待确认，共 \(model.pendingLive.count) 张待处理。"
            session.note("批量补全结束", ["已补全": recovered, "有候选": suggested, "待处理": model.pendingLive.count,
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
                    provider: provider, index: request.index, batchID: request.batchID, inbox: inbox,
                    expectedID: request.pairingID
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
    var confirm: (() -> Void)? = nil
    private var expanded: Bool { confirm != nil }
    @State private var image: UIImage?
    @State private var failed = false
    @State private var requestID: PHImageRequestID?

    var body: some View {
        let side: CGFloat = expanded ? 260 : 116
        VStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFit().frame(width: side, height: side)
            } else if failed {
                Label(expanded ? "无法读取预览，请返回重试" : "点开查看", systemImage: "icloud")
                    .font(.caption).frame(width: side, height: side)
            } else {
                ProgressView().frame(width: side, height: side)
            }
            if let date = asset.creationDate {
                Text(date.formatted(date: .numeric, time: .standard)).font(.caption)
            }
            if let confirm {
                Button("确认补全", action: confirm).buttonStyle(.borderedProminent)
                    .disabled(image == nil).padding(.top)
            }
        }
        .onAppear {
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = expanded
            requestID = PHImageManager.default().requestImage(
                for: asset, targetSize: CGSize(width: side * 2, height: side * 2),
                contentMode: .aspectFit, options: options
            ) { result, _ in
                DispatchQueue.main.async {
                    if let result { image = result }
                    else { failed = true }
                }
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
        config.filter = .images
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
