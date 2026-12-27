import SwiftUI

struct LivePhotoRestoreView: View {
    let photo: RemoteMediaEntry
    let movies: [RemoteMediaEntry]
    let settings: SMBSettings
    let password: String
    let baseURL: String
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selection: RemoteMediaEntry?
    @State private var running = false
    @State private var failure: String?
    @State private var saved = false

    var body: some View {
        NavigationStack {
            List {
                Section("静态原图") {
                    Label(photo.name, systemImage: "photo")
                    Text("请选取同目录下的配对 MOV。下载原件并验证通过后，系统将新增一张实况照片。NAS 文件保持不变。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("选择配对视频") {
                    if movies.isEmpty {
                        Text("本目录没有 MOV。仅凭静态图无法还原动态和声音。")
                    }
                    ForEach(movies.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { movie in
                        Button {
                            selection = movie
                        } label: {
                            HStack {
                                Text(movie.name).foregroundStyle(.primary)
                                Spacer()
                                if LivePhotoRestore.sameStem(photo, movie) {
                                    Text("同名").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .disabled(running || saved)
            .searchable(text: $query, prompt: "搜索 MOV 文件名")
            .navigationTitle("恢复实况到相册")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.disabled(running)
                }
            }
            .overlay {
                if running {
                    ProgressView("下载并验证实况原件…")
                        .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .alert("恢复实况到相册？", isPresented: Binding(
                get: { selection != nil }, set: { if !$0 { selection = nil } }
            ), presenting: selection) { clip in
                Button("验证并恢复") {
                    guard !running, !saved else { return }
                    running = true
                    Task { await restore(clip) }
                }
                Button("取消", role: .cancel) {}
            } message: { clip in
                Text("\(photo.name)\n\(clip.name)\n如果相册里已有原件，会新增一份。")
            }
            .alert("恢复失败", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) {
                Button("好") { failure = nil }
            } message: { Text(failure ?? "") }
            .alert("已将实况照片添加到相册", isPresented: $saved) {
                Button("完成") { dismiss() }
            }
        }
        .interactiveDismissDisabled(running)
    }

    @MainActor
    private func restore(_ clip: RemoteMediaEntry) async {
        defer { running = false }
        do {
            let service = try WebDAVArchiveService(
                settings: settings, password: password, baseURLString: baseURL
            )
            try await LivePhotoRestore.restore(
                photo: photo, movie: clip,
                download: { try await service.downloadToTemporaryFile(path: $0) },
                save: LivePhotoRestore.addToLibrary
            )
            saved = true
        } catch {
            failure = error.localizedDescription
        }
    }
}
