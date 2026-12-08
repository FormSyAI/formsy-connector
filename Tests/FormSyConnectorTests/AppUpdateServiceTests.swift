import Foundation
import Testing
@testable import FormSyConnector

struct AppUpdateServiceTests {
    private let asset = "FormSy-Connector-macOS-arm64.zip"

    private func release(_ tag: String = "v0.10.0", draft: Bool = false, prerelease: Bool = false,
                         digest: Bool = true, source: String? = nil) throws -> Data {
        var file: [String: Any] = [
            "name": asset, "state": "uploaded", "size": 256,
            "browser_download_url": source ?? "https://github.com/FormSyAI/formsy-connector/releases/download/\(tag)/\(asset)",
        ]
        if digest { file["digest"] = "sha256:" + String(repeating: "a", count: 64) }
        return try JSONSerialization.data(withJSONObject: [
            "tag_name": tag, "draft": draft, "prerelease": prerelease, "assets": [file],
        ])
    }

    @Test func newerStableReleaseOffersOnlyAMatchingArchitecture() throws {
        let data = try release()
        let update = try AppUpdateService.releaseOffer(data: data, installedVersion: "0.9.0", architecture: "arm64")
        #expect(update?.version == "0.10.0")
        #expect(update?.releaseURL.path == "/FormSyAI/formsy-connector/releases/tag/v0.10.0")
        #expect(try AppUpdateService.releaseOffer(data: data, installedVersion: "0.9.0", architecture: "x86_64") == nil)
        #expect(try AppUpdateService.releaseOffer(data: data, installedVersion: "0.10.0", architecture: "arm64") == nil)
        #expect(try AppUpdateService.releaseOffer(data: data, installedVersion: "0.10.1", architecture: "arm64") == nil)
    }

    @Test func badReleaseSourcesAndNonStableTagsDoNotOfferAnUpdate() throws {
        let wrongRepository = "https://github.com/another/formsy-connector/releases/download/v0.10.0/\(asset)"
        let cases = try [release(draft: true), release(prerelease: true), release("v0.10.0-beta"),
                         release("v0.09.0"), release(digest: false), release(source: wrongRepository)]
        for data in cases {
            #expect(try AppUpdateService.releaseOffer(data: data, installedVersion: "0.8.0", architecture: "arm64") == nil)
        }
    }

    @Test func rejectsArchivePathsOutsideTheApp() {
        #expect(AppUpdateService.allowedArchivePath("./FormSy Connector.app/Contents/Info.plist"))
        #expect(AppUpdateService.allowedArchivePath("__MACOSX/FormSy Connector.app/Contents/._Info.plist"))
        for path: Substring in ["Other.app/Contents", "/FormSy Connector.app", "FormSy Connector.app/../other", "__MACOSX/Other.app"] {
            #expect(!AppUpdateService.allowedArchivePath(path))
        }
    }
}
