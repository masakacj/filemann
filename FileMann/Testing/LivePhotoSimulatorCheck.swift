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
                    try await verifyRecovery(asset, resources: files, folder: folder)
                    result = "Verified"
                    return
                }
            }
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        result = "Error: saved asset did not contain both Live Photo resources"
    }

    @MainActor private func verifyRecovery(
        _ asset: PHAsset, resources: [PHAssetResource], folder: URL
    ) async throws {
        let fm = FileManager.default
        let inbox = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: inbox) }
        let source = LivePhotoArchive.Source()
        source.observe(resources.map(\.assetLocalIdentifier))
        let batch = try ShareBatch.begin(received: 1, in: inbox)
        let item = LiveRecoveryRequest(
            batchID: batch.id, index: 1, assetID: source.assetID, name: nil,
            details: nil, preview: nil, created: Date()
        )
        try LiveRecoveryRequest.save([item], in: inbox)
        let before = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        guard before.added.isEmpty, before.missing == [1],
              let request = before.pendingLive.first,
              case .exact(let exact) = await LivePhotoRecovery.lookup(request),
              exact.localIdentifier == asset.localIdentifier else { throw LivePhotoArchive.Issue.missingPair }
        let different = LiveRecoveryRequest(
            batchID: batch.id, index: 1, assetID: nil, name: resources.first?.originalFilename,
            details: nil, preview: nil, created: Date(), capturedAt: asset.creationDate
        )
        guard case .suggestions = await LivePhotoRecovery.lookup(different) else {
            throw LivePhotoArchive.Issue.invalidPair
        }
        do {
            try await LivePhotoRecovery.stage(different, asset: asset, in: inbox)
            throw CocoaError(.fileWriteUnknown)
        } catch LivePhotoArchive.Issue.invalidPair {}
        // A Photos share can leave only the 200 px reference in the handoff.
        guard let cg = ShareStillReview.preview(at: folder.appendingPathComponent(".pair.JPG"), maxPixels: 200),
              let thumb = UIImage(cgImage: cg).jpegData(compressionQuality: 0.72) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let anonymous = LiveRecoveryRequest(
            batchID: batch.id, index: 1, assetID: nil, name: nil,
            details: nil, preview: thumb, created: Date()
        )
        try LiveRecoveryRequest.save([anonymous], in: inbox)
        let handoff = try ShareInbox.ingest(from: inbox, existing: []) { _ in throw CocoaError(.fileWriteUnknown) }
        guard let pending = handoff.pendingLive.first,
              case .suggestions(let choices, _) = await LivePhotoRecovery.lookup(pending),
              choices.first?.localIdentifier == asset.localIdentifier else {
            throw NSError(domain: "RecoveryCheck", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Preview-only handoff did not suggest the restored Live Photo"
            ])
        }
        do {
            try await LivePhotoRecovery.stage(pending, asset: asset, in: inbox)
            throw CocoaError(.fileWriteUnknown)
        } catch LivePhotoArchive.Issue.invalidPair {}
        try await verifyShareMatch(asset, jpeg: thumb, jpegOnly: false)
        try await verifyShareMatch(asset, jpeg: thumb, jpegOnly: true)
        try await verifyPreviewBatch(asset, jpeg: thumb)
        // A square presentation can differ from the camera aspect ratio.
        // The original filename is still useful for a user-confirmed suggestion.
        guard let original = resources.first(where: { $0.type == .photo })?.originalFilename,
              let crop = cg.cropping(to: CGRect(x: 35, y: 25, width: 100, height: 100)),
              let cropped = UIImage(cgImage: crop).jpegData(compressionQuality: 0.72) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let named = LiveRecoveryRequest(
            batchID: batch.id, index: 1, assetID: nil, name: original,
            details: nil, preview: cropped, created: Date()
        )
        guard case .suggestions(let byName, let nameReason) = await LivePhotoRecovery.lookup(named),
              nameReason?.contains("同名") == true,
              byName.contains(where: { $0.localIdentifier == asset.localIdentifier }) else {
            throw NSError(domain: "RecoveryCheck", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "A changed preview hid a same-name Live Photo"
            ])
        }
        guard let embedded = ShareStillReview.pairingIdentifier(at: folder.appendingPathComponent(".pair.JPG")) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var download = LiveRecoveryRequest(batchID: batch.id, index: 1, assetID: nil, name: nil,
                                           details: "320 × 240", preview: thumb, created: Date(), pairingID: embedded)
        guard case .suggestions(let verified, let reason) = await LivePhotoRecovery.lookup(download),
              reason?.contains("配对标识一致") == true,
              verified.first?.localIdentifier == asset.localIdentifier else {
            throw NSError(domain: "RecoveryCheck", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Embedded pair identifier not found on the local asset"
            ])
        }
        try await verifyManualPick(folder: folder, expected: embedded)
        download.pairingID = UUID()
        guard case .suggestions(let excluded, _) = await LivePhotoRecovery.lookup(download),
              !excluded.contains(where: { $0.localIdentifier == asset.localIdentifier }) else {
            throw LivePhotoArchive.Issue.invalidPair
        }
        do {
            try await LivePhotoRecovery.stage(download, asset: asset, in: inbox, confirmed: true)
            throw CocoaError(.fileWriteUnknown)
        } catch LivePhotoArchive.Issue.differentSource {}
        try LiveRecoveryRequest.save([request], in: inbox)
        try await LivePhotoRecovery.stage(request, asset: exact, in: inbox)
        var saved = Data()
        let after = try ShareInbox.ingest(from: inbox, existing: []) { saved = try JSONEncoder().encode($0) }
        guard after.added.count == 2, after.livePhotos == 1, after.pendingLive.isEmpty,
              after.missing.isEmpty else { throw LivePhotoArchive.Issue.missingPair }
        for task in after.added {
            guard let key = task.sourceRelativePath, let part = task.livePart else {
                throw LivePhotoArchive.Issue.invalidPair
            }
            let original = folder.appendingPathComponent(part.role == .still ? ".pair.JPG" : ".pair.MOV")
            guard try Data(contentsOf: inbox.appendingPathComponent(key)) == Data(contentsOf: original)
            else { throw LivePhotoArchive.Issue.incompatibleStill }
        }
        let persisted = try JSONDecoder().decode([ArchiveTask].self, from: saved)
        let again = try ShareInbox.ingest(from: inbox, existing: persisted) { _ in throw CocoaError(.fileWriteUnknown) }
        guard again.added.isEmpty, again.pendingLive.isEmpty, again.livePhotos == 1 else {
            throw LivePhotoArchive.Issue.invalidPair
        }
        let key = "\(batch.id.uuidString.prefix(6)) #1 "
        let events = try LivePhotoLog.Store.shared.lines().filter { $0.contains(key) }
        let text = LivePhotoLog.Store.shared.report(events)
        guard ["系统标识精确匹配", "可读预览=1", "本机实况候选", "选用原始配对", "系统配对验证通过", "队列已保存实况配对"]
                .allSatisfy({ text.contains($0) }),
              !text.contains(asset.localIdentifier),
              !text.contains(embedded.uuidString),
              !resources.contains(where: { text.contains($0.originalFilename) }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    @MainActor private func verifyManualPick(folder: URL, expected: UUID) async throws {
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: inbox) }

        func provider(withMovie: Bool) -> NSItemProvider {
            let sender = NSItemProvider()
            sender.suggestedName = "IMG_0123.JPG"
            func register(_ type: String, _ ext: String) {
                let url = folder.appendingPathComponent(".pair." + ext)
                sender.registerFileRepresentation(
                    forTypeIdentifier: type, fileOptions: [.openInPlace], visibility: .all
                ) { done in
                    done(url, true, nil)
                    return nil
                }
            }
            register("public.jpeg", "JPG")
            if withMovie { register("com.apple.quicktime-movie", "MOV") }
            return sender
        }

        let item = NSExtensionItem()
        item.attachments = [provider(withMovie: false)]
        let model = ShareImportModel(items: [item], inboxDirectory: { inbox }) { _ in }
        model.start(recoverHiddenLivePhotos: true)
        await model.work?.value
        guard let issue = model.issues.first, issue.still?.pairingID == expected else {
            throw LivePhotoArchive.Issue.missingPair
        }
        model.usePickedPhoto(issue.id, provider: provider(withMovie: false))
        await model.work?.value
        guard model.phase == .review, model.staged == 0, model.pendingJPEGs == 1 else {
            throw LivePhotoArchive.Issue.invalidPair
        }
        model.usePickedPhoto(issue.id, provider: provider(withMovie: true))
        await model.work?.value
        let staged = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        guard model.phase == .closed, model.liveCount == 1, staged.livePhotos == 1,
              staged.added.count == 2, staged.pendingLive.isEmpty else { throw LivePhotoArchive.Issue.missingPair }
    }

    @MainActor private func verifyShareMatch(_ asset: PHAsset, jpeg: Data, jpegOnly: Bool) async throws {
        let inbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: inbox) }
        let sender = NSItemProvider()
        let source = inbox.appendingPathComponent(".reference.jpg")
        try jpeg.write(to: source)
        sender.registerFileRepresentation(
            forTypeIdentifier: "public.jpeg", fileOptions: [.openInPlace], visibility: .all
        ) { done in
            done(source, true, nil)
            return nil
        }
        if !jpegOnly {
            sender.registerDataRepresentation(forTypeIdentifier: LivePhotoArchive.identifier, visibility: .all) { done in
                done(nil, CocoaError(.fileReadNoSuchFile))
                return nil
            }
        }
        let item = NSExtensionItem()
        item.attachments = [sender]
        var finished = [Bool]()
        var failWrite = false
        let model = ShareImportModel(items: [item], inboxDirectory: {
            if failWrite { throw CocoaError(.fileWriteOutOfSpace) }
            return inbox
        }) { finished.append($0) }
        model.start(recoverHiddenLivePhotos: jpegOnly)
        await model.work?.value
        model.matchLivePhotos()
        model.stopMatching()
        await model.work?.value
        guard model.phase == .review, model.pendingJPEGs == 1 else { throw LivePhotoArchive.Issue.missingPair }
        model.matchLivePhotos()
        await model.work?.value
        guard model.phase == .review, model.staged == 0, finished.isEmpty,
              let issue = model.issues.first, let candidate = issue.candidates.first,
              candidate.localIdentifier == asset.localIdentifier,
              let file = issue.still?.file, FileManager.default.fileExists(atPath: file.path),
              try LiveRecoveryRequest.read(in: inbox).isEmpty else { throw LivePhotoArchive.Issue.invalidPair }
        failWrite = true
        model.confirmMatch(issue.id, asset: candidate)
        await model.work?.value
        guard model.phase == .review, model.staged == 0, model.pendingJPEGs == 1,
              FileManager.default.fileExists(atPath: file.path) else { throw CocoaError(.fileWriteUnknown) }
        failWrite = false
        model.confirmMatch(issue.id, asset: candidate)
        model.confirmMatch(issue.id, asset: candidate)
        await model.work?.value
        let staged = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        guard finished == [true], model.liveCount == 1, model.staged == 1,
              !FileManager.default.fileExists(atPath: file.path),
              staged.livePhotos == 1, staged.added.count == 2, staged.missing.isEmpty,
              staged.pendingLive.isEmpty else { throw LivePhotoArchive.Issue.invalidPair }
    }

    @MainActor private func verifyPreviewBatch(_ asset: PHAsset, jpeg: Data) async throws {
        let fm = FileManager.default
        let inbox = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: inbox) }
        let batch = try ShareBatch.begin(received: 10, in: inbox)
        let items = (1...10).map { index in
            LiveRecoveryRequest(batchID: batch.id, index: index, assetID: nil, name: nil,
                                details: nil, preview: jpeg, created: Date())
        }
        try LiveRecoveryRequest.save(items, in: inbox)
        var passes = 0
        let results = await LivePhotoRecovery.lookup(items, bookmarks: [:]) { index, _ in
            if index == 0 { passes += 1 }
            return true
        }
        guard passes == 1, results.count == items.count else { throw CocoaError(.fileReadCorruptFile) }
        for item in items {
            guard let result = results[item.id], case .suggestions(let matches, _) = result,
                  matches.count <= 4, matches.first?.localIdentifier == asset.localIdentifier else {
                throw LivePhotoArchive.Issue.invalidPair
            }
        }
        let stopped = await LivePhotoRecovery.lookup(items, bookmarks: [:]) { _, _ in false }
        guard let first = items.first, let result = stopped[first.id],
              case .suggestions(let skipped, _) = result, skipped.isEmpty else {
            throw LivePhotoArchive.Issue.invalidPair
        }
        try await LivePhotoRecovery.stage(first, asset: asset, in: inbox, confirmed: true)
        let staged = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        guard staged.livePhotos == 1, staged.added.count == 2, staged.pendingLive.count == 9,
              !staged.pendingLive.contains(where: { $0.id == first.id }) else {
            throw LivePhotoArchive.Issue.invalidPair
        }
    }
}
#endif
