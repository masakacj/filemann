#if targetEnvironment(simulator)
import SwiftUI
import Photos

/// CI-only PhotoKit round trip. This view is absent from device binaries.
struct LivePhotoSimulatorCheck: View {
    @State private var result = "Working"

    var body: some View {
        Text(result)
            .accessibilityIdentifier("live-check")
            .task {
                do { try await verify() }
                catch { result = "Error: " + error.localizedDescription }
            }
    }

    @MainActor
    private func verify() async throws {
        let fm = FileManager.default
        let folder = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard fm.fileExists(atPath: folder.appendingPathComponent(".filemann-live-ci").path) else {
            result = "Outside CI"
            return
        }
        let settings = TaskStore.loadSettings()
        let testURL = "http://127.0.0.1:8765"
        let service = try WebDAVArchiveService(
            settings: settings, password: ProcessInfo.processInfo.environment["FILEMANN_TEST_WEBDAV_PASSWORD"] ?? "",
            baseURLString: testURL
        )
        let stem = "IMG_" + UUID().uuidString
        func upload(_ ext: String) async throws -> RemoteMediaEntry {
            let name = stem + "." + ext
            let data = try Data(contentsOf: folder.appendingPathComponent(".pair." + ext))
            let request = service.makeAuthorizedRequest(path: name, method: "PUT")
            guard request.url?.host == "127.0.0.1" else { throw URLError(.badURL) }
            let (_, response) = try await URLSession.shared.upload(for: request, from: data)
            guard (response as? HTTPURLResponse)?.statusCode == 201 else { throw URLError(.badServerResponse) }
            return RemoteMediaEntry(path: name, name: name, kind: ext == "MOV" ? .video : .image,
                                    size: Int64(data.count), modifiedAt: nil)
        }
        let photo = try await upload("JPG")
        let movie = try await upload("MOV")
        result = "CI ready"
        guard await PHPhotoLibrary.requestAuthorization(for: .readWrite) == .authorized else {
            throw LivePhotoRestore.Failure.noPermission
        }
        try await LivePhotoRestore.restore(
            photo: photo, movie: movie,
            download: { try await service.downloadToTemporaryFile(path: $0) },
            save: LivePhotoRestore.addToLibrary
        )
        for _ in 0..<20 {
            let images = PHAsset.fetchAssets(with: .image, options: nil)
            for index in 0..<images.count {
                let asset = images.object(at: index)
                guard asset.mediaSubtypes.contains(.photoLive) else { continue }
                let files = PHAssetResource.assetResources(for: asset)
                if files.contains(where: { $0.type == .photo && $0.originalFilename == photo.name }),
                   files.contains(where: { $0.type == .pairedVideo }) {
                    result = "Verified"
                    return
                }
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        result = "Error: saved asset did not contain both Live Photo resources"
    }
}
#endif
