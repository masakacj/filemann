import SwiftUI
import Photos

struct RecoverySuggestion: View {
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
