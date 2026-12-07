import Foundation
import XCTest
@testable import FileMann

final class FileMannUpdateTests: XCTestCase {
    let id = "641e0a3d-04f4-4cd5-8fea-6168faed021d"
    let origin = "https://ipa.781751.xyz:58443"

    private func releaseData(build: Any = "234", app: String = "filemann",
                             bundle: String = FileMannUpdatePolicy.bundleID,
                             manifest: String? = nil) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "app_key": app, "bundle_id": bundle, "version": "1.3.0",
            "build": build, "manifest_url": manifest ?? origin + "/manifest/" + id + ".plist",
            "release_notes": ["新增应用内更新"], "install_url": "https://untrusted.example/evil"
        ])
    }

    private func manifestData(build: String = "234", bundle: String = FileMannUpdatePolicy.bundleID,
                              asset: String? = nil) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: ["items": [[
            "metadata": ["bundle-identifier": bundle, "bundle-version": build, "kind": "software"],
            "assets": [["kind": "software-package", "url": asset ?? origin + "/ipa/" + id + ".ipa"]]
        ]]], format: .xml, options: 0)
    }

    func testOnlyHigherBuildIsOfferedEvenIfMarketingVersionIsUnchanged() throws {
        let release = try FileMannUpdatePolicy.release(from: releaseData())
        XCTAssertEqual(release.displayVersion, "1.3.0 · Build 234")
        XCTAssertTrue(FileMannUpdatePolicy.isNewer(release, installedBuild: 233))
        XCTAssertFalse(FileMannUpdatePolicy.isNewer(release, installedBuild: 234))
        XCTAssertFalse(FileMannUpdatePolicy.isNewer(release, installedBuild: 235))
        XCTAssertEqual(try FileMannUpdatePolicy.release(from: releaseData(build: 234)).build, 234)
        XCTAssertNil(FileMannUpdatePolicy.parseBuild("0"))
        XCTAssertNil(FileMannUpdatePolicy.parseBuild("234.1"))
        XCTAssertNil(FileMannUpdatePolicy.parseBuild(" 234"))
    }

    func testRejectWrongAppAndUntrustedManifest() throws {
        XCTAssertThrowsError(try FileMannUpdatePolicy.release(from: releaseData(app: "other")))
        XCTAssertThrowsError(try FileMannUpdatePolicy.release(from: releaseData(bundle: "other")))
        XCTAssertThrowsError(try FileMannUpdatePolicy.release(from: releaseData(build: -1)))
        let path = "/manifest/" + id + ".plist"
        for url in [
            "http://ipa.781751.xyz:58443" + path,
            "https://ipa.781751.xyz" + path,
            "https://ipa.781751.xyz.evil.example:58443" + path,
            "https://evil@ipa.781751.xyz:58443" + path,
            origin + path + "?redirect=1",
            origin + "/manifest/latest.plist",
            origin + "/manifest-direct/" + id + ".plist"
        ] {
            XCTAssertThrowsError(try FileMannUpdatePolicy.release(from: releaseData(manifest: url)), url)
        }
    }

    func testVerifyExactSignedManifestAndConstructSystemURL() throws {
        let release = try FileMannUpdatePolicy.release(from: releaseData())
        XCTAssertNoThrow(try FileMannUpdatePolicy.validateManifest(manifestData(), release: release))
        let install = try FileMannUpdatePolicy.installationURL(for: release)
        XCTAssertEqual(install.scheme, "itms-services")
        let parts = URLComponents(url: install, resolvingAgainstBaseURL: false)
        XCTAssertEqual(parts?.queryItems?.first(where: { $0.name == "action" })?.value, "download-manifest")
        XCTAssertEqual(parts?.queryItems?.first(where: { $0.name == "url" })?.value, release.manifestURL.absoluteString)
        XCTAssertThrowsError(try FileMannUpdatePolicy.validateManifest(manifestData(build: "233"), release: release))
        XCTAssertThrowsError(try FileMannUpdatePolicy.validateManifest(manifestData(bundle: "wrong"), release: release))
        XCTAssertThrowsError(try FileMannUpdatePolicy.validateManifest(
            manifestData(asset: "https://github.com/release/unsigned.ipa"), release: release))
        XCTAssertThrowsError(try FileMannUpdatePolicy.validateManifest(
            manifestData(asset: origin + "/ipa/" + UUID().uuidString + ".ipa"), release: release))
    }
}
