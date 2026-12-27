import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LivePhotoLogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []
    @State private var feedback = ""
    @State private var exporting = false
    @State private var confirmingClear = false
    @State private var loading = false
    private let store = LivePhotoLog.Store.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("重新尝试补全后，点刷新查看最新步骤。批次缩写和 # 序号对应分享列表。")
                    Text("仅保存在本机，最多 512 KB。日志不含照片、文件名、照片标识原文、拍摄时间或服务器地址。")
                        .font(.caption).foregroundStyle(.secondary)
                    if !store.isShared {
                        Text("共享目录不可用，只能查看主 App 日志。").foregroundStyle(.orange)
                    }
                    if !feedback.isEmpty {
                        Text(feedback).font(.footnote).foregroundStyle(.secondary)
                    }
                    Button { copyRecent() } label: {
                        Label("复制最近 100 条", systemImage: "doc.on.doc")
                    }.disabled(lines.isEmpty || loading)
                    Button { exporting = true } label: {
                        Label("导出完整日志 TXT", systemImage: "square.and.arrow.up")
                    }.disabled(lines.isEmpty || loading)
                    Button("清空日志", role: .destructive) { confirmingClear = true }
                        .disabled(lines.isEmpty || loading)
                }
                Section("最近记录 · 最新在前 · UTC") {
                    if lines.isEmpty {
                        Text(loading ? "正在读取…" : "暂无记录。请先分享或补全一张实况照片。")
                    } else {
                        ForEach(Array(lines.suffix(100).reversed().enumerated()), id: \.offset) { row in
                            Text(row.element).font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("实况诊断日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("live-log-done")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新") { Task { await reload() } }
                        .accessibilityIdentifier("live-log-refresh").disabled(loading)
                }
            }
        }
        .task { await reload() }
        .refreshable { await reload() }
        .confirmationDialog("清空本机的实况诊断日志？", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清空日志", role: .destructive) { Task { await reload(clear: true) } }
            Button("取消", role: .cancel) {}
        } message: { Text("不会影响待补全记录或传输任务。") }
        .fileExporter(isPresented: $exporting, document: LiveReport(text: store.report(lines)),
                      contentType: .plainText, defaultFilename: "FileMann-LivePhoto.txt") { result in
            switch result {
            case .success: feedback = "已导出日志。"
            case .failure: feedback = "导出未完成，可重试或复制最近记录。"
            }
        }
    }

    @MainActor private func reload(clear: Bool = false) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let file = store
            lines = try await Task.detached(priority: .userInitiated) {
                if clear { try file.clear() }
                return try file.lines()
            }.value
            feedback = clear ? "已清空日志。" : ""
        } catch {
            feedback = "日志读写失败。\(LivePhotoLog.reason(error))"
        }
    }

    private func copyRecent() {
        let recent = Array(lines.suffix(100))
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: store.report(recent)]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
        feedback = "已复制 \(recent.count) 条记录，剪贴板将在 10 分钟后过期。"
    }
}

struct LiveReport: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    let text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents,
              let content = String(data: bytes, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        text = content
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
