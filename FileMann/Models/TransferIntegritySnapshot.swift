import Foundation

/// A row-by-row report, not an inferred "all uploaded" percentage.
/// Every ArchiveTask has exactly one state. This makes discrepancies
/// visible instead of silently showing only a subset of large batches.
struct TransferIntegritySnapshot: Equatable {
    let total: Int
    let visible: Int
    let queued: Int
    let uploading: Int
    let paused: Int
    let failed: Int
    let missingSource: Int
    let skipped: Int
    let verified: Int
    let unverifiedCompleted: Int
    let awaitingFilename: Int
    let duplicateIDs: Int

    init(tasks: [ArchiveTask], visibleCount: Int? = nil) {
        total = tasks.count
        visible = visibleCount ?? tasks.count
        queued = tasks.filter { $0.state == .queued }.count
        uploading = tasks.filter { $0.state == .uploading }.count
        paused = tasks.filter { $0.state == .paused }.count
        failed = tasks.filter { $0.state == .failed }.count
        missingSource = tasks.filter { $0.state == .missingSource }.count
        skipped = tasks.filter { $0.state == .skipped }.count
        verified = tasks.filter {
            $0.state == .completed && $0.verifiedAt != nil
        }.count
        unverifiedCompleted = tasks.filter {
            $0.state == .completed && $0.verifiedAt == nil
        }.count
        awaitingFilename = tasks.filter {
            $0.needsShareFilenameDecision
        }.count
        duplicateIDs = total - Set(tasks.map(\.id)).count
    }

    var accounted: Bool {
        queued + uploading + paused + failed + missingSource +
            skipped + verified + unverifiedCompleted == total
    }

    var hiddenByFilter: Int {
        max(0, total - visible)
    }
}

struct ShareInboxScanReport: Equatable {
    var observedFiles = 0
    var imported = 0
    var alreadyInQueue = 0
    var unsupported = 0
    var emptyOrUnreadable = 0
    var failedToImport = 0

    var accounted: Bool {
        observedFiles == imported + alreadyInQueue + unsupported +
            emptyOrUnreadable + failedToImport
    }
}

/// Safe state transition for a task whose URLSession has disappeared.
/// Never mark it completed without a matching verified receipt or a
/// positive verification of the recorded original NAS destination.
enum BackgroundTransferReconciliation {
    @discardableResult
    static func reconcile(
        tasks: inout [ArchiveTask],
        activeIDs: Set<UUID>,
        shouldResume: Bool
    ) -> Int {
        var detachedCount = 0
        for index in tasks.indices {
            if activeIDs.contains(tasks[index].id) {
                guard tasks[index].state != .completed,
                      tasks[index].state != .skipped else { continue }
                tasks[index].state = shouldResume
                    ? .uploading : .paused
                tasks[index].errorMessage = shouldResume
                    ? "系统后台上传任务已恢复"
                    : "已暂停；等待手动继续"
            } else if tasks[index].state == .uploading &&
                      tasks[index].verifiedAt == nil {
                tasks[index].state = .paused
                tasks[index].errorMessage =
                    "系统已无对应后台上传任务；正在核验 NAS 已写入部分，" +
                    "不会直接认定成功或覆盖已有文件"
                detachedCount += 1
            }
        }
        return detachedCount
    }
}


/// Avoid a slower old NAS/media scan overwriting the newest 156-item
/// snapshot with an older 150-item result. Used independently by each
/// browser/view model and safe across overlapping async loads.
struct LatestLoadToken {
    private var sequence: UInt64 = 0

    mutating func begin() -> UInt64 {
        sequence &+= 1
        return sequence
    }

    func isCurrent(_ token: UInt64) -> Bool {
        token == sequence
    }
}
