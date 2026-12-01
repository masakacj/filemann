import Foundation

enum TransferUploadLane: String, Codable {
    case foreground
    case background
}

/// The same durable queue feeds both executors. A foreground session isn't
/// subject to the background daemon's scheduling delay or upload-file copy.
/// Keep very large media with the system so switching apps does not cancel it.
enum TransferExecutionPolicy {
    static func lane(isForeground: Bool, fileSize: Int64) -> TransferUploadLane {
        isForeground && fileSize <= WebDAVUploadSchedulingPolicy.largeFileThresholdBytes
            ? .foreground : .background
    }

    static func slotLimit(isForeground: Bool, localLAN: Bool) -> Int {
        if !isForeground {
            return WebDAVUploadSchedulingPolicy.maximumPreparedSmallUploads
        }
        return localLAN
            ? WebDAVUploadSchedulingPolicy.maximumLANHTTPConnections
            : WebDAVUploadSchedulingPolicy.maximumWANHTTPConnections
    }

    static let maximumRetries = 5

    static func retryDelay(afterFailures count: Int) -> TimeInterval? {
        guard (1...maximumRetries).contains(count) else { return nil }
        return min(300, pow(2.0, Double(count - 1)) * 5)
    }

    static func isRetryableHTTP(_ code: Int) -> Bool {
        code == 408 || code == 425 || code == 429 || (500...599).contains(code)
    }

    static func isRetryableNetwork(_ error: Error) -> Bool {
        let value = error as NSError
        guard value.domain == NSURLErrorDomain else { return false }
        return [
            NSURLErrorTimedOut, NSURLErrorCannotFindHost,
            NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost,
            NSURLErrorDNSLookupFailed, NSURLErrorNotConnectedToInternet,
            NSURLErrorCancelled, NSURLErrorInternationalRoamingOff,
            NSURLErrorDataNotAllowed
        ].contains(value.code)
    }
}

/// Single-flight scheduling lives outside the UI view body. The pump
/// coalesces foreground wake events and never creates concurrent sweeps.
@MainActor
final class TransferOrchestrator {
    private(set) var isScheduling = false
    private var requested = false
    private var watchdog: Task<Void, Never>?

    func begin() -> Bool {
        guard !isScheduling else {
            requested = true
            return false
        }
        isScheduling = true
        return true
    }

    func finish() -> Bool {
        isScheduling = false
        let again = requested
        requested = false
        return again
    }

    func clearPendingRequest() { requested = false }

    func startForegroundWatchdog(_ tick: @escaping @MainActor () async -> Void) {
        guard watchdog == nil else { return }
        watchdog = Task { @MainActor in
            while !Task.isCancelled {
                await tick()
                do {
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                } catch { break }
            }
        }
    }

    func stopForegroundWatchdog() {
        watchdog?.cancel()
        watchdog = nil
    }
}
