import Foundation

/// Only the signer's formal, signed latest channel is an update source.
/// Never install the unsigned GitHub Release or a candidate channel.
struct FileMannUpdateRelease: Decodable, Equatable {
    let appKey: String
    let bundleID: String
    let version: String
    let build: Int
    let manifestURL: URL
    let createdAt: String?
    let releaseNotes: [String]

    private enum CodingKeys: String, CodingKey {
        case appKey = "app_key"
        case bundleID = "bundle_id"
        case version, build
        case manifestURL = "manifest_url"
        case createdAt = "created_at"
        case releaseNotes = "release_notes"
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        appKey = try c.decode(String.self, forKey: .appKey)
        bundleID = try c.decode(String.self, forKey: .bundleID)
        version = try c.decode(String.self, forKey: .version)
        if let integer = try? c.decode(Int.self, forKey: .build) {
            build = integer
        } else {
            let raw = try c.decode(String.self, forKey: .build)
            guard let value = FileMannUpdatePolicy.parseBuild(raw) else {
                throw FileMannUpdateError.invalidRelease
            }
            build = value
        }
        manifestURL = try c.decode(URL.self, forKey: .manifestURL)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        releaseNotes = Array(
            (try c.decodeIfPresent([String].self, forKey: .releaseNotes) ?? [])
                .map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(220)) }
                .filter { !$0.isEmpty }.prefix(4)
        )
    }

    var displayVersion: String { "\(version) · Build \(build)" }
}

enum FileMannUpdateError: LocalizedError {
    case invalidRelease
    case invalidManifest
    case unavailable
    case invalidInstalledBuild

    var errorDescription: String? {
        switch self {
        case .invalidRelease: return "更新服务返回的应用或版本信息不匹配"
        case .invalidManifest: return "安装清单与正式签名版本不匹配，已阻止安装"
        case .unavailable: return "暂时无法读取正式签名版本，请稍后重试"
        case .invalidInstalledBuild: return "无法识别当前安装包的 Build，已阻止更新"
        }
    }
}

enum FileMannUpdatePolicy {
    static let bundleID = "com.masakacj.filemann"
    static let origin = URL(string: "https://ipa.781751.xyz:58443")!
    static let latestURL = origin.appendingPathComponent("api/v1/apps/filemann/latest")

    static func parseBuild(_ raw: String) -> Int? {
        guard !raw.isEmpty, raw.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = Int(raw), value > 0 else { return nil }
        return value
    }

    /// Exact origin and exact path; never follow an arbitrary manifest URL.
    static func trustedPath(_ url: URL, path: String) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.scheme?.lowercased() == "https",
              c.host?.lowercased() == origin.host,
              c.port == origin.port,
              c.user == nil, c.password == nil,
              c.query == nil, c.fragment == nil else { return false }
        return c.percentEncodedPath == path
    }

    static func manifestID(_ url: URL) -> String? {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let path = c.percentEncodedPath
        guard path.hasPrefix("/manifest/"), path.hasSuffix(".plist") else { return nil }
        let id = String(path.dropFirst("/manifest/".count).dropLast(".plist".count))
        guard id.count == 36, UUID(uuidString: id) != nil,
              trustedPath(url, path: "/manifest/" + id + ".plist") else { return nil }
        return id
    }

    static func release(from data: Data) throws -> FileMannUpdateRelease {
        let value = try JSONDecoder().decode(FileMannUpdateRelease.self, from: data)
        guard value.appKey == "filemann", value.bundleID == bundleID,
              value.build > 0, !value.version.isEmpty,
              value.version.count <= 40,
              value.version.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }),
              manifestID(value.manifestURL) != nil else {
            throw FileMannUpdateError.invalidRelease
        }
        return value
    }

    static func isNewer(_ release: FileMannUpdateRelease, installedBuild: Int) -> Bool {
        release.build > installedBuild
    }

    /// The existing service generates a signed software-package manifest
    /// with an immutable release UUID. Recheck its identity and build
    /// immediately before asking iOS to install.
    static func validateManifest(_ data: Data, release: FileMannUpdateRelease) throws {
        guard let id = manifestID(release.manifestURL),
              let root = try PropertyListSerialization.propertyList(
                from: data, options: [], format: nil
              ) as? [String: Any],
              let items = root["items"] as? [[String: Any]], items.count == 1,
              let item = items.first,
              let meta = item["metadata"] as? [String: Any],
              meta["bundle-identifier"] as? String == bundleID,
              meta["kind"] as? String == "software",
              let buildString = meta["bundle-version"] as? String,
              parseBuild(buildString) == release.build,
              let assets = item["assets"] as? [[String: Any]],
              assets.count == 1,
              let asset = assets.first,
              asset["kind"] as? String == "software-package",
              let raw = asset["url"] as? String, let url = URL(string: raw),
              trustedPath(url, path: "/ipa/" + id + ".ipa") else {
            throw FileMannUpdateError.invalidManifest
        }
    }

    static func installationURL(for release: FileMannUpdateRelease) throws -> URL {
        guard manifestID(release.manifestURL) != nil else {
            throw FileMannUpdateError.invalidManifest
        }
        // Construct the system URL ourselves rather than trusting the
        // install_url field returned by the server.
        var components = URLComponents()
        components.scheme = "itms-services"
        components.host = ""
        components.queryItems = [
            URLQueryItem(name: "action", value: "download-manifest"),
            URLQueryItem(name: "url", value: release.manifestURL.absoluteString)
        ]
        guard let url = components.url else { throw FileMannUpdateError.invalidManifest }
        return url
    }
}

private final class UpdateNoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum FileMannUpdateClient {
    private static func read(_ url: URL) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 25
        let session = URLSession(configuration: configuration,
                                 delegate: UpdateNoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == url, data.count <= 256 * 1024 else {
            throw FileMannUpdateError.unavailable
        }
        return data
    }

    static func latest() async throws -> FileMannUpdateRelease {
        try FileMannUpdatePolicy.release(from: await read(FileMannUpdatePolicy.latestURL))
    }

    static func verifyInstallation(_ release: FileMannUpdateRelease) async throws -> URL {
        let data = try await read(release.manifestURL)
        try FileMannUpdatePolicy.validateManifest(data, release: release)
        return try FileMannUpdatePolicy.installationURL(for: release)
    }
}
