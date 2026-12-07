import Foundation

@MainActor
final class RemoteMediaBrowserViewModel: ObservableObject {
    @Published var entries: [RemoteMediaEntry] = []
    @Published var otherFileCount = 0
    @Published var currentPath: String
    @Published var isLoading = false
    @Published var errorMessage: String?
    @Published var endpointLabel: String?
    @Published var endpointTitle: String?
    @Published var resolvedBaseURL: String?

    let settings: SMBSettings
    let password: String
    private var loadToken = LatestLoadToken()

    let rootPath: String

    init(settings: SMBSettings, password: String) {
        self.settings = settings
        self.password = password
        self.rootPath = ""
        self.currentPath = ""
    }

    var canGoUp: Bool {
        normalize(currentPath) != normalize(rootPath)
    }

    func load(path: String? = nil) {
        let target = normalize(path ?? currentPath)
        let requestID = loadToken.begin()
        currentPath = target
        isLoading = true
        errorMessage = nil

        Task {
            do {
                let resolved = try await WebDAVArchiveService.resolveBestBaseURL(
                    settings: settings,
                    password: password
                )
                let service = try WebDAVArchiveService(
                    settings: settings,
                    password: password,
                    baseURLString: resolved
                )

                let values = try await service.listRemoteMedia(at: target)
                // A late result from the previous folder must never
                // overwrite the current directory's listing.
                guard loadToken.isCurrent(requestID) else { return }
                resolvedBaseURL = service.baseURLString
                endpointLabel = service.endpointLabel
                endpointTitle = settings.webDAVTitle(
                    for: service.baseURLString
                )
                // Preserve every entry returned by the NAS (including
                // unsupported media extensions). Old code quietly hid
                // .other files, which could turn 156 real entries into
                // only 150 displayed cards with no explanation.
                entries = values
                otherFileCount = values.filter {
                    $0.kind == .other
                }.count
            } catch {
                guard loadToken.isCurrent(requestID) else { return }
                entries = []
                otherFileCount = 0
                errorMessage = error.localizedDescription
            }

            if loadToken.isCurrent(requestID) {
                isLoading = false
            }
        }
    }

    func enter(_ entry: RemoteMediaEntry) {
        guard entry.kind == .folder else { return }
        load(path: entry.path)
    }

    func goUp() {
        guard canGoUp else { return }

        let parent = (normalize(currentPath) as NSString)
            .deletingLastPathComponent

        if normalize(rootPath).isEmpty {
            load(path: parent)
        } else if parent.count >= normalize(rootPath).count {
            load(path: parent)
        } else {
            load(path: rootPath)
        }
    }

    private func normalize(_ value: String) -> String {
        value.trimmingCharacters(
            in: CharacterSet(charactersIn: "/ ")
        )
    }
}
