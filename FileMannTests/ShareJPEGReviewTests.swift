import XCTest
import ImageIO
import UIKit
import UniformTypeIdentifiers
@testable import FileMann

final class ShareJPEGReviewTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var inbox: URL!

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        inbox = root.appendingPathComponent("Incoming-Share", isDirectory: true)
        try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    @MainActor
    private func photo(_ number: Int) throws -> URL {
        let rect = CGRect(x: 0, y: 0, width: 80, height: 60)
        let data = UIGraphicsImageRenderer(size: rect.size).jpegData(withCompressionQuality: 1) { ctx in
            UIColor(white: CGFloat(number % 20) / 20, alpha: 1).setFill()
            ctx.fill(rect)
        }
        let source = root.appendingPathComponent("IMG_\(number).JPG")
        try data.write(to: source)
        return source
    }

    private func provider(_ file: URL, heicName: Bool, type: UTType = .jpeg) -> NSItemProvider {
        let provider = NSItemProvider()
        provider.suggestedName = heicName
            ? file.deletingPathExtension().appendingPathExtension("HEIC").lastPathComponent
            : file.lastPathComponent
        provider.registerFileRepresentation(
            forTypeIdentifier: type.identifier, fileOptions: [.openInPlace], visibility: .all
        ) { completion in
            completion(file, true, nil)
            return nil
        }
        return provider
    }

    @MainActor
    func testHiddenLiveModeKeepsUntaggedJPEGForMatching() async throws {
        let item = NSExtensionItem()
        item.attachments = [provider(try photo(17), heicName: false)]
        let model = ShareImportModel(items: [item], inboxDirectory: { self.inbox }) { _ in }
        model.start(recoverHiddenLivePhotos: true)
        await model.work?.value
        XCTAssertEqual(model.phase, .review)
        XCTAssertTrue(model.hasLiveIssues)
        XCTAssertEqual(model.pendingJPEGs, 1)
        XCTAssertEqual(model.staged, 0)
        XCTAssertEqual(model.liveCount, 0)
        model.handOffLivePhotos()
        await model.work?.value
        let requests = try LiveRecoveryRequest.read(in: inbox)
        XCTAssertEqual(requests.count, 1)
        XCTAssertNotNil(requests.first?.preview)
    }

    @MainActor
    func testRecoveryRetainsCaptureTimeForApprovedLiveStillAfterQueueReload() async throws {
        let input = try photo(42)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(input as CFURL, nil))
        let output = root.appendingPathComponent("IMG_0042.JPG")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
            output as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ))
        CGImageDestinationAddImageFromSource(destination, source, 0, [
            kCGImagePropertyExifDictionary as String: [
                kCGImagePropertyExifDateTimeOriginal as String: "2024:09:07 12:34:56"
            ]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let sender = provider(output, heicName: false)
        sender.registerDataRepresentation(forTypeIdentifier: LivePhotoArchive.identifier, visibility: .all) {
            $0(nil, CocoaError(.fileReadNoSuchFile))
            return nil
        }
        let item = NSExtensionItem()
        item.attachments = [sender]
        let model = ShareImportModel(items: [item], inboxDirectory: { self.inbox }) { _ in }
        model.start()
        await model.work?.value
        let capture = try XCTUnwrap(model.issues.first?.still?.capturedAt)
        model.approveStills()
        await model.work?.value
        var disk = Data()
        _ = try ShareInbox.ingest(from: inbox, existing: []) { disk = try JSONEncoder().encode($0) }
        let tasks = try JSONDecoder().decode([ArchiveTask].self, from: disk)
        let again = try ShareInbox.ingest(from: inbox, existing: tasks) { _ in XCTFail("duplicate") }
        let pending = try XCTUnwrap(again.pendingLive.first)
        XCTAssertNil(pending.assetID)
        XCTAssertEqual(pending.capturedAt, capture, "A still with EXIF time must be eligible for suggestions")
        let kept = try XCTUnwrap(tasks.first)
        var stale = false
        let url = try URL(resolvingBookmarkData: kept.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        XCTAssertEqual(ShareStillReview.captureDate(at: url), capture)
        let prefix = String(pending.batchID.uuidString.prefix(6))
        let events = try LivePhotoLog.Store.shared.lines().filter { $0.contains(prefix + " #1 ") }
        XCTAssertTrue(events.contains(where: { $0.contains("独立文件资源不全") }))
        XCTAssertTrue(events.contains(where: { $0.contains("拍摄时间=1") }))
        XCTAssertTrue(events.contains(where: { $0.contains("已确认仅保留静态图") }))
        XCTAssertTrue(events.allSatisfy { !$0.contains("IMG_0042") && !$0.contains("2024:09:07") })
    }

    func testDiagnosticLogOnlyExportsPublicErrorCodesAndShortBatchReferences() throws {
        let store = LivePhotoLog.Store(directory: root.appendingPathComponent("logs"))
        let batch = UUID()
        let log = LivePhotoLog(batch, 23, store: store)
        let nested = NSError(domain: NSURLErrorDomain, code: -1009,
                             userInfo: [NSLocalizedDescriptionKey: "nas-secret-user:/private/IMG_0098.HEIC"])
        let error = NSError(domain: "PHPhotosErrorDomain", code: 3164, userInfo: [
            NSUnderlyingErrorKey: nested, NSFilePathErrorKey: "/private/IMG_0098.HEIC"
        ])
        log.note("资源读取失败", ["视频": 1], error: error)
        log.note("其他错误", error: NSError(domain: "malicious-domain\nprivate-name", code: 42))
        let reopened = LivePhotoLog.Store(directory: store.directory)
        let lines = try reopened.lines()
        XCTAssertEqual(lines.count, 2)
        let report = reopened.report(lines)
        XCTAssertTrue(report.contains("\(batch.uuidString.prefix(6)) #23"))
        XCTAssertTrue(report.contains("PHPhotosErrorDomain(3164)→NSURLErrorDomain(-1009)"))
        XCTAssertTrue(report.contains("其他(42)"))
        for secret in [batch.uuidString, "nas-secret", "IMG_0098", "private", "malicious-domain"] {
            XCTAssertFalse(report.contains(secret))
        }
        try reopened.clear()
        XCTAssertTrue(try store.lines().isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: inbox.path))
    }

    func testDiagnosticLogRotationKeepsCompleteUTF8LinesAndLatestEvent() throws {
        let store = LivePhotoLog.Store(directory: root.appendingPathComponent("bounded"), limit: 1024)
        let log = LivePhotoLog(store: store)
        for i in 1...50 { log.note("系统配对验证", ["编号": i]) }
        let lines = try store.lines()
        XCTAssertLessThan(lines.count, 50)
        XCTAssertTrue(lines.last?.hasSuffix("编号=50") == true)
        XCTAssertTrue(lines.allSatisfy { $0.contains("系统配对验证") && !$0.contains("�") })
        XCTAssertLessThanOrEqual(lines.joined(separator: "\n").utf8.count, store.limit)
    }

    @MainActor
    func testRecoveryHandoffRecordsIssuesWithoutUploadingPreviewsOrApprovingStillFiles() async throws {
        let item = NSExtensionItem()
        item.attachments = try (1...11).map { index in
            let sender = provider(try photo(index), heicName: false)
            if index != 1 {
                sender.registerDataRepresentation(forTypeIdentifier: LivePhotoArchive.identifier, visibility: .all) {
                    $0(nil, CocoaError(.fileReadNoSuchFile))
                    return nil
                }
            }
            return sender
        }
        var failedWrite = false
        var finished: [Bool] = []
        let model = ShareImportModel(items: [item], inboxDirectory: {
            if failedWrite { throw CocoaError(.fileWriteOutOfSpace) }
            return self.inbox
        }) { finished.append($0) }
        model.start()
        await model.work?.value
        let privateFiles = model.issues.compactMap { $0.still?.file }
        XCTAssertEqual(privateFiles.count, 10)
        failedWrite = true
        model.handOffLivePhotos()
        await model.work?.value
        XCTAssertEqual(model.phase, .review)
        XCTAssertTrue(finished.isEmpty)
        XCTAssertTrue(privateFiles.allSatisfy { fm.fileExists(atPath: $0.path) })
        failedWrite = false
        model.handOffLivePhotos()
        model.handOffLivePhotos()
        await model.work?.value
        XCTAssertEqual(finished, [true])
        XCTAssertEqual(model.deferredCount, 10)
        XCTAssertEqual(model.staged, 1)
        XCTAssertTrue(privateFiles.allSatisfy { !fm.fileExists(atPath: $0.path) })
        let first = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        XCTAssertEqual(first.added.count, 1)
        XCTAssertEqual(first.missing, Array(2...11))
        XCTAssertEqual(first.pendingLive.map(\.index), Array(2...11))
        for entry in first.pendingLive {
            XCTAssertNil(entry.assetID)
            let data = try XCTUnwrap(entry.preview)
            XCTAssertNotNil(UIImage(data: data))
            XCTAssertLessThanOrEqual(data.count, 60_000)
        }
        let again = try ShareInbox.ingest(from: inbox, existing: first.added) { _ in XCTFail("duplicate") }
        XCTAssertEqual(again.pendingLive.count, 10)
        try LiveRecoveryRequest.remove([first.pendingLive[0].id], in: inbox)
        XCTAssertEqual(try LiveRecoveryRequest.read(in: inbox).count, 9)
    }

    @MainActor
    func testLiveShareMissingMovieOffersRealStillBeforePublishing() async throws {
        let failures = [23, 34, 41, 42, 55, 66, 103, 104, 105, 106]
        let item = NSExtensionItem()
        item.attachments = try (1...252).map { index in
            let live = failures.contains(index)
            let input = provider(try photo(index), heicName: false, type: live && index % 2 == 1 ? .heic : .jpeg)
            if live {
                input.suggestedName = nil
                input.registerDataRepresentation(
                    forTypeIdentifier: LivePhotoArchive.identifier, visibility: .all
                ) { completion in
                    completion(nil, CocoaError(.fileReadNoSuchFile))
                    return nil
                }
            }
            return input
        }
        let model = ShareImportModel(items: [item], inboxDirectory: { self.inbox }) { _ in }
        model.start()
        await model.work?.value
        XCTAssertEqual(model.phase, .review)
        XCTAssertEqual(model.staged, 242)
        XCTAssertEqual(model.liveCount, 0)
        XCTAssertEqual(model.issues.map(\.id), failures)
        let first = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        XCTAssertEqual(first.missing, failures)
        XCTAssertEqual(model.pendingJPEGs, 10)
        XCTAssertEqual(model.pendingStills, 10)
        XCTAssertTrue(model.hasLiveIssues)
        for issue in model.issues {
            let file = try XCTUnwrap(issue.still?.file)
            let visible = await issue.preview(maxPixels: 96)
            XCTAssertNotNil(visible)
            XCTAssertNotNil(issue.still?.details)
            XCTAssertNotNil(ShareStillReview.preview(at: file, maxPixels: 192))
            XCTAssertNotNil(ShareStillReview.preview(at: file, maxPixels: 1280))
            XCTAssertEqual(try Data(contentsOf: file), try Data(contentsOf: root.appendingPathComponent("IMG_\(issue.id).JPG")))
        }
        model.approveStills()
        await model.work?.value
        let after = try ShareInbox.ingest(from: inbox, existing: first.added) { _ in }
        XCTAssertEqual(after.added.count, 10)
        XCTAssertTrue(after.missing.isEmpty)
        XCTAssertEqual(after.compatibilityIndices, failures)
        XCTAssertTrue(after.added.allSatisfy { $0.livePart == nil })
        XCTAssertTrue(after.added.allSatisfy { $0.isLiveStillOnly == true })
        // A full selection count must not imply the motion tracks made it.
        let reloaded = try ShareInbox.ingest(from: inbox, existing: first.added + after.added) { _ in
            XCTFail("rescan must not duplicate stills")
        }
        XCTAssertTrue(reloaded.summary?.contains("10 张仅有静态图") == true)
        XCTAssertTrue(reloaded.summary?.contains("待补全实况") == true)
        XCTAssertEqual(model.staged, 252)
        XCTAssertEqual(model.liveCount, 0)
    }

    @MainActor
    func testLiveShareRetryKeepsHEICInsteadOfFirstJPEGAndRequiresConsent() async throws {
        // A synthetic 64 x 64 RGB field encoded with libheif. Some simulators
        // can read HEIC but do not expose a hardware encoder.
        let bytes = try XCTUnwrap(Data(base64Encoded: """
        AAAAHGZ0eXBoZWljAAAAAG1pZjFoZWljbWlhZgAAAVZtZXRhAAAAAAAAACFoZGxyAAAAAAAAAABwaWN0
        AAAAAAAAAAAAAAAAAAAAACJpbG9jAAAAAERAAAEAAQAAAAABegABAAAAAAAAABwAAAAjaWluZgAAAAAA
        AQAAABVpbmZlAgAAAAABAABodmMxAAAAAA5waXRtAAAAAAABAAAA1mlwcnAAAAC3aXBjbwAAAHhodmND
        AQNwAAAAkAAAAAAAHvAA/P34+AAADwNgAAEAGEABDAH//wNwAAADAJAAAAMAAAMAHroCQGEAAQArQgEB
        A3AAAAMAkAAAAwAAAwAeoCCBBZbqSSmubgIaDAgAAAMAyAAAAwAIQGIAAQAHRAHBcrAiQAAAABNjb2xy
        bmNseAABAA0ABoAAAAAUaXNwZQAAAAAAAABAAAAAQAAAABBwaXhpAAAAAAMICAgAAAAXaXBtYQAAAAAAAA
        ABAAEEgQIDBAAAACRtZGF0AAAAGCgBrxOA5qhw07/8BlFf7rWr/sXqtJ5v3w==
        """, options: .ignoreUnknownCharacters))
        let jpg = try photo(55)
        let heic = root.appendingPathComponent("IMG_55.HEIC")
        try bytes.write(to: heic)
        let input = NSItemProvider()
        input.suggestedName = heic.lastPathComponent
        input.registerDataRepresentation(forTypeIdentifier: LivePhotoArchive.identifier, visibility: .all) {
            $0(nil, CocoaError(.fileReadNoSuchFile))
            return nil
        }
        var attempts = 0
        input.registerFileRepresentation(
            forTypeIdentifier: UTType.heic.identifier, fileOptions: [.openInPlace], visibility: .all
        ) { completion in
            attempts += 1
            completion(attempts == 1 ? jpg : heic, true, nil)
            return nil
        }
        let item = NSExtensionItem()
        item.attachments = [input]
        let model = ShareImportModel(items: [item], inboxDirectory: { self.inbox }) { _ in }
        model.start()
        await model.work?.value
        XCTAssertEqual(model.pendingStills, 1)
        XCTAssertEqual(model.pendingJPEGs, 0)
        XCTAssertEqual(model.staged, 0)
        XCTAssertEqual(model.issues.first?.still?.details, "64 × 64")
        let file = try XCTUnwrap(model.issues.first?.still?.file)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertTrue(try ShareInbox.ingest(from: inbox, existing: []) { _ in }.added.isEmpty)
        model.approveStills()
        await model.work?.value
        let after = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        XCTAssertEqual(after.added.count, 1)
        XCTAssertEqual(after.added.first?.remoteFileName, "IMG_55.HEIC")
        XCTAssertTrue(after.compatibilityIndices.isEmpty)
        XCTAssertEqual(after.added.first?.isLiveStillOnly, true)
        XCTAssertEqual(after.livePhotos, 0)
        XCTAssertFalse(fm.fileExists(atPath: file.path))
    }

    @MainActor
    func testLiveSharePreviewDataOrURLNeverBecomesAnArchiveFile() async throws {
        let url = try photo(23)
        let bytes = try Data(contentsOf: url)
        let item = NSExtensionItem()
        item.attachments = [true, false].map { useURL in
            let sender = NSItemProvider()
            sender.registerDataRepresentation(forTypeIdentifier: LivePhotoArchive.identifier, visibility: .all) {
                $0(nil, CocoaError(.fileReadNoSuchFile))
                return nil
            }
            sender.previewImageHandler = { completion, _, _ in
                if useURL { completion?(url as NSURL, nil) }
                else { completion?(bytes as NSData, nil) }
            }
            return sender
        }
        let model = ShareImportModel(items: [item], inboxDirectory: { self.inbox }) { _ in }
        model.start()
        await model.work?.value
        XCTAssertEqual(model.issues.count, 2)
        XCTAssertTrue(model.hasLiveIssues)
        for issue in model.issues {
            let image = await issue.preview(maxPixels: 48)
            XCTAssertNotNil(image)
            XCTAssertNil(issue.still)
        }
        model.approveStills()
        XCTAssertEqual(model.pendingStills, 0)
        model.close()
        XCTAssertTrue(try ShareInbox.ingest(from: inbox, existing: []) { _ in }.added.isEmpty)
    }

    @MainActor
    func testLargeBatchWaitsForOneDecisionAndPublishesOnlyApprovedJPEGs() async throws {
        let problemIndices = Array(stride(from: 10, through: 235, by: 25))
        let item = NSExtensionItem()
        var originals = [Int: Data]()
        item.attachments = try (1...247).map { index in
            let file = try photo(index)
            let converted = problemIndices.contains(index)
            if converted { originals[index] = try Data(contentsOf: file) }
            return provider(file, heicName: converted, type: index == 10 ? .heic : .jpeg)
        }
        var results: [Bool] = []
        let model = ShareImportModel(items: [item], inboxDirectory: { self.inbox }) {
            results.append($0)
        }
        model.start()
        await model.work?.value
        XCTAssertEqual(model.phase, .review)
        XCTAssertEqual(model.staged, 237)
        XCTAssertEqual(model.pendingJPEGs, 10)
        XCTAssertEqual(model.issues.map(\.id), problemIndices)
        XCTAssertTrue(results.isEmpty)
        let before = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        XCTAssertEqual(before.missing, problemIndices)
        XCTAssertEqual(before.added.count, 237)
        XCTAssertTrue(before.compatibilityIndices.isEmpty)
        let previews = try model.issues.map { issue in
            let url = try XCTUnwrap(issue.still?.file)
            XCTAssertFalse(url.path.hasPrefix(inbox.path))
            XCTAssertEqual(try Data(contentsOf: url), originals[issue.id])
            let image = try XCTUnwrap(ShareStillReview.preview(at: url, maxPixels: 48))
            XCTAssertLessThanOrEqual(max(image.width, image.height), 48)
            return url
        }
        model.approveStills()
        model.approveStills()
        await model.work?.value
        XCTAssertEqual(results, [true])
        XCTAssertEqual(model.staged, 247)
        XCTAssertTrue(previews.allSatisfy { !fm.fileExists(atPath: $0.path) })
        let after = try ShareInbox.ingest(from: inbox, existing: before.added) { _ in }
        XCTAssertEqual(after.compatibilityIndices, problemIndices)
        XCTAssertEqual(after.added.count, 10)
        XCTAssertTrue(after.missing.isEmpty)
        for task in after.added {
            let i = try XCTUnwrap(task.shareSelectionIndex)
            XCTAssertEqual(task.isCompatibilityJPEG, true)
            XCTAssertEqual(task.remoteFileName, "IMG_\(i).JPG")
            let key = try XCTUnwrap(task.sourceRelativePath)
            XCTAssertEqual(try Data(contentsOf: inbox.appendingPathComponent(key)), originals[i])
        }
        let saved = try JSONEncoder().encode(before.added + after.added)
        let restored = try JSONDecoder().decode([ArchiveTask].self, from: saved)
        let again = try ShareInbox.ingest(from: inbox, existing: restored) { _ in XCTFail("repeat write") }
        XCTAssertEqual(again.compatibilityIndices, problemIndices)
        XCTAssertTrue(again.added.isEmpty)
    }

    @MainActor
    func testDeclineDiscardsPrivateJPEGAndKeepsNormalImage() async throws {
        let item = NSExtensionItem()
        item.attachments = [
            provider(try photo(1), heicName: false),
            provider(try photo(2), heicName: true),
            NSItemProvider()
        ]
        let model = ShareImportModel(items: [item], inboxDirectory: { self.inbox }) {
            XCTAssertTrue($0)
        }
        model.start()
        await model.work?.value
        XCTAssertEqual(model.issues.map(\.id), [2, 3])
        XCTAssertEqual(model.pendingJPEGs, 1)
        let privateURL = try XCTUnwrap(model.issues.first?.still?.file)
        model.close()
        XCTAssertFalse(fm.fileExists(atPath: privateURL.path))
        let result = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        XCTAssertEqual(result.added.count, 1)
        XCTAssertEqual(result.missing, [2, 3])
    }

    @MainActor
    func testOnlyJPEGsCanBeSavedAndWriteFailureIsRetryable() async throws {
        let item = NSExtensionItem()
        item.attachments = [provider(try photo(3), heicName: true)]
        var fail = false
        let model = ShareImportModel(items: [item], inboxDirectory: {
            if fail { throw CocoaError(.fileWriteOutOfSpace) }
            return self.inbox
        }) { XCTAssertTrue($0) }
        model.start()
        await model.work?.value
        XCTAssertEqual(model.pendingJPEGs, 1)
        XCTAssertEqual(model.staged, 0)
        fail = true
        model.approveStills()
        await model.work?.value
        XCTAssertEqual(model.phase, .review)
        XCTAssertEqual(model.pendingJPEGs, 1)
        fail = false
        model.approveStills()
        await model.work?.value
        XCTAssertEqual(model.staged, 1)
        XCTAssertEqual(model.phase, .closed)
    }

    @MainActor
    func testIndependentlyAdvertisedJPEGIsOfferedAfterUnavailableOriginal() async throws {
        let photoURL = try photo(9)
        let sender = NSItemProvider()
        sender.suggestedName = "旅行 009.HEIC"
        sender.registerFileRepresentation(
            forTypeIdentifier: UTType.heic.identifier, fileOptions: [.openInPlace], visibility: .all
        ) { completion in
            completion(nil, false, CocoaError(.fileReadNoSuchFile))
            return nil
        }
        sender.registerFileRepresentation(
            forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [.openInPlace], visibility: .all
        ) { completion in
            completion(photoURL, true, nil)
            return nil
        }
        let batch = try ShareBatch.begin(received: 1, in: inbox)
        let outcome = try await ShareStillReview.receive(
            sender, index: 1, batchID: batch.id, inbox: inbox, filenameHint: nil
        )
        guard case .needsApproval(let candidate) = outcome else {
            return XCTFail("Cannot accept a JPEG as the HEIC original")
        }
        XCTAssertEqual(candidate.name?.value, "旅行 009.JPG")
        XCTAssertTrue(try ShareInbox.ingest(from: inbox, existing: []) { _ in }.added.isEmpty)
        let staged = try await candidate.approve(in: inbox)
        XCTAssertEqual(try Data(contentsOf: staged), try Data(contentsOf: photoURL))
    }

    @MainActor
    func testOriginalFromSecondAttemptWinsOverFirstJPEG() async throws {
        let converted = try photo(6)
        let original = root.appendingPathComponent("IMG_6.HEIC")
        let header = Data([0, 0, 0, 20] + Array("ftypheic".utf8) + [UInt8](repeating: 0, count: 8))
        try header.write(to: original)
        let sender = NSItemProvider()
        sender.suggestedName = original.lastPathComponent
        var attempts = 0
        sender.registerFileRepresentation(
            forTypeIdentifier: UTType.heic.identifier, fileOptions: [.openInPlace], visibility: .all
        ) { completion in
            attempts += 1
            completion(attempts == 1 ? converted : original, true, nil)
            return nil
        }
        let batch = try ShareBatch.begin(received: 1, in: inbox)
        let outcome = try await ShareStillReview.receive(
            sender, index: 1, batchID: batch.id, inbox: inbox, filenameHint: nil
        )
        guard case .original(let file) = outcome else { return XCTFail("Original was available") }
        XCTAssertEqual(try Data(contentsOf: file), header)
        let result = try ShareInbox.ingest(from: inbox, existing: []) { _ in }
        XCTAssertEqual(result.added.count, 1)
        XCTAssertTrue(result.compatibilityIndices.isEmpty)
    }

    @MainActor
    func testBrokenJPEGIsNotOfferedAsAUsableCopy() async throws {
        let file = root.appendingPathComponent("broken.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0]).write(to: file)
        let item = NSExtensionItem()
        item.attachments = [provider(file, heicName: true)]
        let model = ShareImportModel(items: [item], inboxDirectory: { self.inbox }) { _ in }
        model.start()
        await model.work?.value
        XCTAssertEqual(model.issues.count, 1)
        XCTAssertEqual(model.pendingJPEGs, 0)
        XCTAssertEqual(model.staged, 0)
    }
}
