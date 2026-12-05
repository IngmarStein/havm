import Foundation
import Testing
@testable import HavmCore

/// Matching preloaded full images from `home-assistant/operating-system-full-images`
/// against the HA OS version selected from `home-assistant/operating-system`.
@Suite struct HAOSFullImageSelectionTests {

    private static let digestHex = "5b46d41fe26395a807b24ef42a77396c8e304ad30caf3ca194888752ee358304"

    private func fullRelease(
        tag: String = "stable-36f7f7be0c62f9803eb197df6a4a8e942833ff9c",
        prerelease: Bool = false,
        draft: Bool = false,
        assetNames: [String]
    ) -> GitHubRelease {
        GitHubRelease(
            tagName: tag,
            prerelease: prerelease,
            draft: draft,
            assets: assetNames.map {
                GitHubAsset(
                    name: $0,
                    browserDownloadURL: "https://github.com/home-assistant/operating-system-full-images/releases/download/\(tag)/\($0)",
                    size: 1_037_526_600,
                    digest: "sha256:\(Self.digestHex)"
                )
            }
        )
    }

    @Test("Matches the generic-aarch64 raw full image for the target OS version")
    func matchesMatchingOSVersion() {
        let release = fullRelease(assetNames: [
            "build-inputs.json",
            "SHA256SUMS",
            "haos_generic-aarch64-18.4-full-core-2026.12.0-stable-36f7f7be0c62.qcow2.xz",
            "haos_generic-aarch64-18.4-full-core-2026.12.0-stable-36f7f7be0c62.img.xz",
            "haos_generic-aarch64-18.4-full-core-2026.12.0-stable-36f7f7be0c62.vmdk.zip",
            "haos_rpi5-64-18.5-full-core-2026.12.0-stable-36f7f7be0c62.img.xz",
        ])

        let match = HAOSFullImageSelection.match(in: release, forOSVersion: "18.4")
        #expect(match?.asset.name == "haos_generic-aarch64-18.4-full-core-2026.12.0-stable-36f7f7be0c62.img.xz")
        #expect(match?.coreVersion == "2026.12.0")
    }

    @Test("Returns nil when the full image lags behind a newer HA OS version")
    func lagsBehindNewerOSVersion() {
        let release = fullRelease(assetNames: [
            "haos_generic-aarch64-18.4-full-core-2026.12.0-stable-36f7f7be0c62.img.xz",
        ])

        #expect(HAOSFullImageSelection.match(in: release, forOSVersion: "18.6") == nil)
    }

    @Test("Does not prefix-match a patch OS version against a shorter one")
    func exactOSVersionBoundary() {
        let release = fullRelease(assetNames: [
            "haos_generic-aarch64-18.4.1-full-core-2026.12.0-stable-36f7f7be0c62.img.xz",
        ])

        #expect(HAOSFullImageSelection.match(in: release, forOSVersion: "18.4") == nil)
        #expect(HAOSFullImageSelection.match(in: release, forOSVersion: "18.4.1") != nil)
    }

    @Test("Ignores non-raw formats, other boards, and checksum files")
    func ignoresOtherFormatsAndBoards() {
        let release = fullRelease(assetNames: [
            "haos_generic-aarch64-18.4-full-core-2026.12.0-stable-36f7f7be0c62.qcow2.xz",
            "haos_generic-aarch64-18.4-full-core-2026.12.0-stable-36f7f7be0c62.vdi.zip",
            "haos_generic-aarch64-18.4-full-core-2026.12.0-stable-36f7f7be0c62.img.xz.sha256",
            "haos_generic-x86-64-18.4-full-core-2026.12.0-stable-36f7f7be0c62.img.xz",
            "haos_rpi5-64-18.4-full-core-2026.12.0-stable-36f7f7be0c62.img.xz",
        ])

        #expect(HAOSFullImageSelection.match(in: release, forOSVersion: "18.4") == nil)
    }

    @Test("Rejects draft and prerelease full-image releases")
    func rejectsDraftsAndPrereleases() {
        let asset = ["haos_generic-aarch64-18.4-full-core-2026.12.0-stable-36f7f7be0c62.img.xz"]
        #expect(HAOSFullImageSelection.match(in: fullRelease(draft: true, assetNames: asset), forOSVersion: "18.4") == nil)
        #expect(HAOSFullImageSelection.match(in: fullRelease(prerelease: true, assetNames: asset), forOSVersion: "18.4") == nil)
    }

    @Test("Rejects empty OS or Core versions")
    func rejectsMalformedNames() {
        let release = fullRelease(assetNames: [
            "haos_generic-aarch64-18.4-full-core-.img.xz",
            "haos_generic-aarch64-18.4-full-core--stable-36f7f7be0c62.img.xz",
        ])

        #expect(HAOSFullImageSelection.match(in: release, forOSVersion: "18.4") == nil)
        #expect(HAOSFullImageSelection.match(in: fullRelease(assetNames: [
            "haos_generic-aarch64-18.4-full-core-2026.12.0-stable-36f7f7be0c62.img.xz",
        ]), forOSVersion: "") == nil)
    }

    @Test("Decodes a full-images release payload and exposes its SHA-256 digest")
    func decodesFullImageRelease() throws {
        let tag = "stable-36f7f7be0c62f9803eb197df6a4a8e942833ff9c"
        let name = "haos_generic-aarch64-18.4-full-core-2026.12.0-stable-36f7f7be0c62.img.xz"
        let downloadURL = "https://github.com/home-assistant/operating-system-full-images/releases/download/\(tag)/\(name)"
        let json = """
        {
          "tag_name": "\(tag)",
          "prerelease": false,
          "draft": false,
          "assets": [
            {
              "name": "\(name)",
              "browser_download_url": "\(downloadURL)",
              "size": 1037526600,
              "digest": "sha256:\(Self.digestHex)"
            }
          ]
        }
        """
        let release = try JSONDecoder().decode(GitHubRelease.self, from: Data(json.utf8))
        let match = try #require(HAOSFullImageSelection.match(in: release, forOSVersion: "18.4"))
        #expect(match.coreVersion == "2026.12.0")
        #expect(match.asset.digest.flatMap(HAOSChecksums.sha256(fromDigest:)) == Self.digestHex)
    }
}
