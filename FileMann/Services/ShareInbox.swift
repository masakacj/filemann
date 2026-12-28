import Foundation

/// One scan is one queue transaction. The staging key, not the Photos
/// filename, content or selection number, identifies an existing import.
enum ShareInbox {
    struct Result {
        var added: [ArchiveTask] = []
        var unreadable = 0
        var received = 0
        var missing: [Int] = []
        var compatibilityIndices: [Int] = []
        var livePhotos = 0
        var pendingLive: [LiveRecoveryRequest] = []
        var stillOnlyCount = 0
        var recoveryError: String?

        var summary: String? {
            var lines: [String] = []
            if received > 0 {
                lines.append("最近一次系统分享：iOS 交付 \(received) 项，当前队列中有 \(received - missing.count) 项。")
            }
            if livePhotos > 0 {
                lines.append("含 \(livePhotos) 张实况照片，每张对应静态图和 MOV 两个传输任务。")
            }
            if !pendingLive.isEmpty {
                lines.append("待补全实况共 \(pendingLive.count) 张，其中 \(stillOnlyCount) 张仅有静态图。请核对后再清理原件。")
            }
            if let recoveryError { lines.append(recoveryError) }
            if !compatibilityIndices.isEmpty {
                let indices = compatibilityIndices.prefix(20).map(String.init).joined(separator: "、")
                lines.append("其中 \(compatibilityIndices.count) 项为已确认的 JPEG 兼容副本（\(indices)\(compatibilityIndices.count > 20 ? "…" : "")）。")
            }
            if !missing.isEmpty {
                let indices = missing.prefix(20).map(String.init).joined(separator: "、")
                lines.append("队列外序号：\(indices)\(missing.count > 20 ? "…" : "")。已清理的任务不计入当前队列。")
            }
            if unreadable > 0 {
                lines.append("有 \(unreadable) 个暂存文件暂时无法入队，已保留，可重试。")
            }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
    }

    static func ingest(
        from inbox: URL,
        existing: [ArchiveTask],
        persist: ([ArchiveTask]) throws -> Void
    ) throws -> Result {
        let fm = FileManager.default
        let receipt = ShareBatch.recordURL(in: inbox)
        let batch = try? JSONDecoder().decode(ShareBatch.self, from: Data(contentsOf: receipt))
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
        ]
        let files = try fm.contentsOfDirectory(
            at: inbox, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
        )
        let imported = Set(existing.compactMap { $0.isShareStaging == true ? $0.sourceRelativePath : nil })
        var names = Set(existing.map { $0.remoteFileName.lowercased() })
        var result = Result()
        var candidates: [(URL, FileMannShareFileNaming.StagedMetadata?)] = []
        for url in files {
            let key = url.lastPathComponent
            guard !imported.contains(key), !key.hasSuffix(".filemann-share.json") else { continue }
            let metadata = FileMannShareFileNaming.readMetadata(for: url)
            // Older entries have no sidecar. A damaged sidecar must not
            // silently turn an unresolved name into an approved original.
            if metadata == nil {
                guard !fm.fileExists(atPath: FileMannShareFileNaming.metadataURL(for: url).path),
                      FileMannShared.isSupportedMediaFile(url) else {
                    result.unreadable += 1
                    continue
                }
            }
            candidates.append((url, metadata))
        }
        candidates.sort {
            let a = $0.1?.selectionIndex ?? Int.max, b = $1.1?.selectionIndex ?? Int.max
            return a == b ? $0.0.lastPathComponent < $1.0.lastPathComponent : a < b
        }
        for (url, metadata) in candidates {
            do {
                let values = try url.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      let bytes = values.fileSize, bytes > 0,
                      metadata?.byteCount == nil || metadata?.byteCount == Int64(bytes) else {
                    result.unreadable += 1
                    continue
                }
                let key = url.lastPathComponent
                let name = metadata?.originalName ?? key.range(of: "__").map {
                    String(key[$0.upperBound...])
                } ?? key
                guard metadata?.isCompatibilityJPEG != true ||
                        ["jpg", "jpeg"].contains((name as NSString).pathExtension.lowercased()),
                      !name.isEmpty, name != ".", name != "..",
                      !name.contains("/"), !name.contains("\\"), !name.contains("\0") else {
                    result.unreadable += 1
                    continue
                }
                let bookmark = try url.bookmarkData(
                    options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil
                )
                let remote = reserveName(name, in: &names)
                var task = ArchiveTask(
                    bookmark: bookmark, displayName: name, remoteFileName: remote,
                    sourceRelativePath: key, fileSize: Int64(bytes),
                    sourceModifiedAt: values.contentModificationDate
                )
                task.isShareStaging = true
                task.shareBatchID = metadata?.batchID
                task.livePart = metadata?.livePart
                task.isCompatibilityJPEG = metadata?.isCompatibilityJPEG
                task.isLiveStillOnly = metadata?.isLiveStillOnly
                task.liveLocator = metadata?.liveLocator
                task.shareSelectionIndex = metadata?.selectionIndex
                let pending = metadata?.needsFilenameDecision ??
                    FileMannShareFileNaming.isGeneratedPlaceholderName(name)
                task.shareFilenameDecision = pending ? .pending :
                    (metadata?.inferredExtension == true ? .inferred : .original)
                result.added.append(task)
            } catch {
                result.unreadable += 1
            }
        }
        // A scan can run between the two publications. Commit both
        // members in a single queue transaction, or neither.
        let pairs = completePairs(in: result.added)
        let stagedCount = result.added.count
        result.added.removeAll { task in
            guard let part = task.livePart else { return false }
            return !pairs.contains(part.id)
        }
        result.unreadable += stagedCount - result.added.count
        let queue = existing + result.added
        if !result.added.isEmpty {
            do { try persist(queue) }
            catch {
                LivePhotoLog().note("队列持久化失败", ["新增任务": result.added.count], error: error)
                throw error
            }
            for task in result.added where task.livePart?.role == .still {
                LivePhotoLog(task.shareBatchID, task.shareSelectionIndex)
                    .note("队列已保存实况配对", ["编辑版": task.livePart?.edited == true ? 1 : 0])
            }
        }
        // A failed queue commit must leave the handoff intact. After a crash
        // between commit and cleanup, exact batch/selection keys deduplicate it.
        let allPairs = completePairs(in: queue)
        let resolved = Set(queue.compactMap { task -> String? in
            guard let part = task.livePart, allPairs.contains(part.id),
                  let batch = task.shareBatchID, let index = task.shareSelectionIndex else { return nil }
            return LiveRecoveryRequest.key(batch, index)
        })
        do {
            let requests = try LiveRecoveryRequest.read(in: inbox)
            result.pendingLive = requests.filter { !resolved.contains($0.id) }
            try LiveRecoveryRequest.remove(Set(requests.map(\.id)).intersection(resolved), in: inbox)
        } catch {
            LivePhotoLog().note("待补全记录读取或清理失败", error: error)
            result.recoveryError = "待补全列表读写失败，请重新检查分享暂存区。"
        }
        var keysSeen = Set(result.pendingLive.map(\.id))
        for task in queue where task.isLiveStillOnly == true {
            guard let batch = task.shareBatchID, let index = task.shareSelectionIndex else { continue }
            let key = LiveRecoveryRequest.key(batch, index)
            guard !resolved.contains(key) else { continue }
            result.stillOnlyCount += 1
            if keysSeen.insert(key).inserted {
                result.pendingLive.append(LiveRecoveryRequest(
                    batchID: batch, index: index, assetID: task.liveLocator?.assetID, name: task.displayName,
                    details: nil, preview: nil, created: task.sourceModifiedAt ?? .distantPast,
                    capturedAt: task.liveLocator?.capturedAt, pairingID: task.liveLocator?.pairingID
                ))
            }
        }
        if let batch, (1...1024).contains(batch.received) {
            let current = queue.filter { $0.shareBatchID == batch.id }
            let complete = completePairs(in: current)
            result.livePhotos = complete.count
            let delivered = Set(current.compactMap { task -> Int? in
                if let part = task.livePart, !complete.contains(part.id) { return nil }
                return task.shareSelectionIndex
            })
            result.received = batch.received
            result.missing = (1...batch.received).filter { !delivered.contains($0) }
            result.compatibilityIndices = queue.compactMap {
                $0.shareBatchID == batch.id && $0.isCompatibilityJPEG == true
                    ? $0.shareSelectionIndex : nil
            }.sorted()
        }
        return result
    }

    private static func completePairs(in tasks: [ArchiveTask]) -> Set<UUID> {
        var groups: [UUID: [ArchiveTask]] = [:]
        for task in tasks {
            if let part = task.livePart { groups[part.id, default: []].append(task) }
        }
        return Set(groups.compactMap { id, members in
            guard members.count == 2,
                  members[0].shareBatchID == members[1].shareBatchID,
                  members[0].shareSelectionIndex == members[1].shareSelectionIndex,
                  members[0].livePart?.role != members[1].livePart?.role,
                  members[0].livePart?.edited == members[1].livePart?.edited else { return nil }
            return id
        })
    }

    static func reserveName(_ original: String, in names: inout Set<String>) -> String {
        var candidate = original
        var number = 1
        while !names.insert(candidate.lowercased()).inserted {
            number += 1
            candidate = FileMannShareFileNaming.addingDuplicateSuffix(to: original, number: number)
        }
        return candidate
    }
}
