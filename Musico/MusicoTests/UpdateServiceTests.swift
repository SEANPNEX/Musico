import CryptoKit
import Foundation
import SwiftUI
import UIKit
import XCTest
@testable import Musico

final class UpdateServiceTests: XCTestCase {

    // MARK: - AppVersion

    func testAppVersionParsingAndComparison() {
        XCTAssertEqual(AppVersion("v1.1.1"), AppVersion(major: 1, minor: 1, patch: 1))
        XCTAssertEqual(AppVersion("V1.1.1"), AppVersion(major: 1, minor: 1, patch: 1))
        XCTAssertEqual(AppVersion("v.1.1.1"), AppVersion(major: 1, minor: 1, patch: 1))
        XCTAssertEqual(AppVersion("V.1.1.1"), AppVersion(major: 1, minor: 1, patch: 1))
        XCTAssertEqual(AppVersion(" 1.1.1 "), AppVersion(major: 1, minor: 1, patch: 1))
        XCTAssertEqual(AppVersion("1.2"), AppVersion(major: 1, minor: 2, patch: 0))
        XCTAssertEqual(AppVersion("1.10.0")?.description, "1.10.0")

        XCTAssertGreaterThan(AppVersion("1.10.0")!, AppVersion("1.9.0")!)
        XCTAssertGreaterThan(AppVersion("1.1.1")!, AppVersion("1.1.0")!)
        XCTAssertGreaterThan(AppVersion("2.0.0")!, AppVersion("1.99.99")!)
        XCTAssertEqual(AppVersion("v1.1.1"), AppVersion("1.1.1"))

        XCTAssertNil(AppVersion(""))
        XCTAssertNil(AppVersion("v"))
        XCTAssertNil(AppVersion("1"))
        XCTAssertNil(AppVersion("1.2.3.4"))
        XCTAssertNil(AppVersion("1.2.x"))
        XCTAssertNil(AppVersion("1.-2.3"))
        XCTAssertNil(AppVersion("abc"))
    }

    // MARK: - Release JSON Decoding & Filtering

    func testReleaseJSONDecodingAndDraftPrereleaseFiltering() throws {
        let validJSON = """
        {
          "tag_name": "v1.2.0",
          "name": "Musico 1.2.0",
          "body": "- Bug fixes\\n- Updater",
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/SEANPNEX/Musico/releases/tag/v1.2.0",
          "published_at": "2026-11-21T10:00:00Z",
          "assets": [
            {
              "name": "Musico-1.2.0-iOS-unsigned.ipa",
              "browser_download_url": "https://example.com/Musico-1.2.0-iOS-unsigned.ipa",
              "size": 100
            },
            {
              "name": "Musico-1.2.0-macOS.dmg",
              "browser_download_url": "https://example.com/Musico-1.2.0-macOS.dmg",
              "size": 200
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://example.com/SHA256SUMS.txt",
              "size": 64
            }
          ]
        }
        """

        let release = try XCTUnwrap(UpdateChecker.parseRelease(from: Data(validJSON.utf8)))
        XCTAssertEqual(release.version, AppVersion(major: 1, minor: 2, patch: 0))
        XCTAssertEqual(release.tagName, "v1.2.0")
        XCTAssertEqual(release.name, "Musico 1.2.0")
        XCTAssertEqual(release.body, "- Bug fixes\n- Updater")
        XCTAssertEqual(release.dmgAsset?.name, "Musico-1.2.0-macOS.dmg")
        XCTAssertEqual(release.sha256Asset?.name, "SHA256SUMS.txt")
        XCTAssertNotNil(release.publishedAt)

        let draftJSON = validJSON.replacingOccurrences(of: "\"draft\": false", with: "\"draft\": true")
        XCTAssertNil(try UpdateChecker.parseRelease(from: Data(draftJSON.utf8)))

        let preJSON = validJSON.replacingOccurrences(of: "\"prerelease\": false", with: "\"prerelease\": true")
        XCTAssertNil(try UpdateChecker.parseRelease(from: Data(preJSON.utf8)))
    }

    func testDmgAssetSelectionPrefersMacOSDmgAndFallsBack() {
        let genericFirst = [
            ReleaseAsset(name: "Musico-1.2.0-Setup.exe", browserDownloadURL: URL(string: "https://example.com/a.exe")!),
            ReleaseAsset(name: "other.dmg", browserDownloadURL: URL(string: "https://example.com/other.dmg")!),
            ReleaseAsset(name: "Musico-1.2.0-macOS.dmg", browserDownloadURL: URL(string: "https://example.com/mac.dmg")!),
        ]
        XCTAssertEqual(UpdateChecker.selectMacOSAsset(from: genericFirst)?.name, "Musico-1.2.0-macOS.dmg")

        let fallbackOnly = [
            ReleaseAsset(name: "Musico-1.2.0.apk", browserDownloadURL: URL(string: "https://example.com/a.apk")!),
            ReleaseAsset(name: "Musico-Universal.dmg", browserDownloadURL: URL(string: "https://example.com/u.dmg")!),
        ]
        XCTAssertEqual(UpdateChecker.selectMacOSAsset(from: fallbackOnly)?.name, "Musico-Universal.dmg")

        let noDmg = [
            ReleaseAsset(name: "Musico-1.2.0-iOS-unsigned.ipa", browserDownloadURL: URL(string: "https://example.com/a.ipa")!),
        ]
        XCTAssertNil(UpdateChecker.selectMacOSAsset(from: noDmg))
    }

    func testUpdateCheckerFetchLatestReleaseAndHTTPError() async throws {
        let payload = """
        {
          "tag_name": "V.1.3.0",
          "name": "",
          "body": null,
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/SEANPNEX/Musico/releases/tag/V.1.3.0",
          "assets": []
        }
        """
        let checker = UpdateChecker { request in
            XCTAssertEqual(request.url?.absoluteString, "https://api.github.com/repos/SEANPNEX/Musico/releases/latest")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(payload.utf8), response)
        }
        let fetched = try await checker.fetchLatestRelease()
        let info = try XCTUnwrap(fetched)
        XCTAssertEqual(info.version, AppVersion(major: 1, minor: 3, patch: 0))
        XCTAssertEqual(info.name, "V.1.3.0")
        XCTAssertEqual(info.body, "")

        let failingChecker = UpdateChecker { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
            return (Data(), response)
        }
        do {
            _ = try await failingChecker.fetchLatestRelease()
            XCTFail("Expected HTTP error")
        } catch let error as UpdateError {
            XCTAssertEqual(error, .httpStatus(403))
        }
    }

    // MARK: - SHA256SumsParser & Digest Verification

    func testSHA256SumsParserAndFileHashing() throws {
        let sampleData = Data("musico-dmg-payload".utf8)
        let expectedHash = SHA256.hash(data: sampleData).map { String(format: "%02x", $0) }.joined()
        let upperHash = expectedHash.uppercased()
        let otherHash = String(repeating: "a", count: 64)

        let sumsText = """
        # Release checksums
        \(otherHash)  Musico-1.2.0-Setup.exe
        \(upperHash) *./Musico-1.2.0-macOS.dmg
        not-a-hash  ignored.txt
        """

        let parsed = SHA256SumsParser.parse(sumsText)
        XCTAssertEqual(parsed["Musico-1.2.0-Setup.exe"], otherHash)
        XCTAssertEqual(parsed["Musico-1.2.0-macOS.dmg"], expectedHash)
        XCTAssertEqual(SHA256SumsParser.checksum(for: "Musico-1.2.0-macOS.dmg", in: sumsText), expectedHash)

        let dir = makeTempDir()
        let fileURL = dir.appendingPathComponent("Musico-1.2.0-macOS.dmg")
        try sampleData.write(to: fileURL)
        XCTAssertEqual(try SHA256SumsParser.sha256Hex(ofFile: fileURL), expectedHash)
    }

    // MARK: - UpdateManager Behavior

    @MainActor
    func testUpdateManagerSkippedVersionAndManualCheck() async throws {
        let suiteName = "UpdateServiceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let releaseJSON = """
        {
          "tag_name": "v1.2.0",
          "name": "Musico 1.2.0",
          "body": "Notes",
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/SEANPNEX/Musico/releases/tag/v1.2.0",
          "assets": [
            {
              "name": "Musico-1.2.0-macOS.dmg",
              "browser_download_url": "https://example.com/Musico-1.2.0-macOS.dmg",
              "size": 1024
            }
          ]
        }
        """

        let checker = UpdateChecker { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(releaseJSON.utf8), response)
        }

        let manager = UpdateManager(
            checker: checker,
            defaults: defaults,
            currentVersion: AppVersion(major: 1, minor: 1, patch: 1),
            cacheDirectory: makeTempDir()
        )

        // First auto-check finds 1.2.0
        await manager.checkForUpdates(manual: false)
        guard case .available(let found) = manager.state else {
            return XCTFail("Expected .available, got \(manager.state)")
        }
        XCTAssertEqual(found.version, AppVersion(major: 1, minor: 2, patch: 0))

        // Skipping persists version and auto-check ignores it
        manager.skipVersion(found.version)
        XCTAssertEqual(manager.skippedUpdateVersion, "1.2.0")
        XCTAssertEqual(manager.state, .idle)

        await manager.checkForUpdates(manual: false)
        XCTAssertEqual(manager.state, .idle)

        // Manual check always shows the newer version even if skipped
        await manager.checkForUpdates(manual: true)
        guard case .available(let manualFound) = manager.state else {
            return XCTFail("Expected .available on manual check, got \(manager.state)")
        }
        XCTAssertEqual(manualFound.version, AppVersion(major: 1, minor: 2, patch: 0))

        // When current version is already >= latest, manual check reports upToDate
        let currentManager = UpdateManager(
            checker: checker,
            defaults: defaults,
            currentVersion: AppVersion(major: 1, minor: 2, patch: 0),
            cacheDirectory: makeTempDir()
        )
        await currentManager.checkForUpdates(manual: true)
        XCTAssertEqual(currentManager.state, .upToDate)
    }

    @MainActor
    func testUpdateManagerDownloadVerifiesSHA256AndOpensDmg() async throws {
        let suiteName = "UpdateServiceTests.dl.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dmgPayload = Data("fake-dmg-bytes".utf8)
        let dmgHash = SHA256SumsParser.sha256Hex(of: dmgPayload)
        let sumsText = "\(dmgHash)  Musico-1.2.0-macOS.dmg\n"

        let releaseJSON = """
        {
          "tag_name": "v1.2.0",
          "name": "Musico 1.2.0",
          "body": "Release notes",
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/SEANPNEX/Musico/releases/tag/v1.2.0",
          "assets": [
            {
              "name": "Musico-1.2.0-macOS.dmg",
              "browser_download_url": "https://example.com/Musico-1.2.0-macOS.dmg",
              "size": \(dmgPayload.count)
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://example.com/SHA256SUMS.txt",
              "size": \(sumsText.utf8.count)
            }
          ]
        }
        """

        let checker = UpdateChecker { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(releaseJSON.utf8), response)
        }

        let cacheDir = makeTempDir()
        var openedURLs: [URL] = []

        let manager = UpdateManager(
            checker: checker,
            defaults: defaults,
            currentVersion: AppVersion(major: 1, minor: 1, patch: 1),
            cacheDirectory: cacheDir,
            downloadFile: { _, dest, progress in
                await progress(0.5)
                try dmgPayload.write(to: dest)
                await progress(1.0)
            },
            fetchData: { _ in Data(sumsText.utf8) },
            openURL: { url in
                openedURLs.append(url)
                return true
            }
        )

        await manager.checkForUpdates(manual: true)
        await manager.downloadAndOpenUpdate()

        let expectedPath = cacheDir.appendingPathComponent("Musico-1.2.0-macOS.dmg")
        XCTAssertEqual(openedURLs, [expectedPath])
        XCTAssertTrue(FileManager.default.fileExists(atPath: expectedPath.path))
        if case .readyToInstall(let info, let fileURL) = manager.state {
            XCTAssertEqual(info.version, AppVersion(major: 1, minor: 2, patch: 0))
            XCTAssertEqual(fileURL, expectedPath)
        } else {
            XCTFail("Expected .readyToInstall, got \(manager.state)")
        }

        // Mismatch test: tampered payload must fail cleanly and delete the downloaded file
        let badCacheDir = makeTempDir()
        var badOpened: [URL] = []
        let badManager = UpdateManager(
            checker: checker,
            defaults: defaults,
            currentVersion: AppVersion(major: 1, minor: 1, patch: 1),
            cacheDirectory: badCacheDir,
            downloadFile: { _, dest, _ in
                try Data("tampered-dmg".utf8).write(to: dest)
            },
            fetchData: { _ in Data(sumsText.utf8) },
            openURL: { url in
                badOpened.append(url)
                return true
            }
        )

        await badManager.checkForUpdates(manual: true)
        await badManager.downloadAndOpenUpdate()

        XCTAssertTrue(badOpened.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: badCacheDir.appendingPathComponent("Musico-1.2.0-macOS.dmg").path))
        guard case .error(let message) = badManager.state else {
            return XCTFail("Expected .error on checksum mismatch, got \(badManager.state)")
        }
        XCTAssertTrue(message.contains("SHA-256"))
    }

    @MainActor
    func testMacSelfUpdaterScriptAndInstallHook() async throws {
        let script = MacSelfUpdater.makeInstallScript()
        XCTAssertTrue(script.hasPrefix("#!/bin/sh"))
        XCTAssertTrue(script.contains("hdiutil attach"))
        XCTAssertTrue(script.contains("hdiutil detach"))
        XCTAssertTrue(script.contains("xattr -dr com.apple.quarantine"))
        XCTAssertTrue(script.contains("open -n \"$APP_PATH\""))
        XCTAssertTrue(script.contains("with administrator privileges"))

        let suiteName = "UpdateServiceTests.inst.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dmgPayload = Data("self-update-dmg-payload".utf8)
        let dmgHash = SHA256SumsParser.sha256Hex(of: dmgPayload)
        let sumsText = "\(dmgHash)  Musico-1.2.0-macOS.dmg\n"
        let releaseJSON = """
        {
          "tag_name": "v1.2.0",
          "name": "Musico 1.2.0",
          "body": "Self updater",
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/SEANPNEX/Musico/releases/tag/v1.2.0",
          "assets": [
            {
              "name": "Musico-1.2.0-macOS.dmg",
              "browser_download_url": "https://example.com/Musico-1.2.0-macOS.dmg",
              "size": \(dmgPayload.count)
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://example.com/SHA256SUMS.txt",
              "size": \(sumsText.utf8.count)
            }
          ]
        }
        """

        let checker = UpdateChecker { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(releaseJSON.utf8), response)
        }

        let cacheDir = makeTempDir()
        var installedURLs: [URL] = []
        let manager = UpdateManager(
            checker: checker,
            defaults: defaults,
            currentVersion: AppVersion(major: 1, minor: 1, patch: 3),
            cacheDirectory: cacheDir,
            downloadFile: { _, dest, progress in
                try dmgPayload.write(to: dest)
                await progress(1.0)
            },
            fetchData: { _ in Data(sumsText.utf8) },
            installUpdate: { url in
                installedURLs.append(url)
            }
        )

        await manager.checkForUpdates(manual: true)
        await manager.downloadAndOpenUpdate()

        let expectedPath = cacheDir.appendingPathComponent("Musico-1.2.0-macOS.dmg")
        XCTAssertEqual(installedURLs, [expectedPath])
        if case .installing(let info) = manager.state {
            XCTAssertEqual(info.version, AppVersion(major: 1, minor: 2, patch: 0))
        } else {
            XCTFail("Expected .installing, got \(manager.state)")
        }

        let failManager = UpdateManager(
            checker: checker,
            defaults: defaults,
            currentVersion: AppVersion(major: 1, minor: 1, patch: 3),
            cacheDirectory: makeTempDir(),
            downloadFile: { _, dest, _ in
                try dmgPayload.write(to: dest)
            },
            fetchData: { _ in Data(sumsText.utf8) },
            installUpdate: { _ in
                throw UpdateError.installFailed("Helper failed")
            }
        )
        await failManager.checkForUpdates(manual: true)
        await failManager.downloadAndOpenUpdate()
        guard case .error(let errMsg) = failManager.state else {
            return XCTFail("Expected .error when installUpdate throws, got \(failManager.state)")
        }
        XCTAssertEqual(errMsg, "Helper failed")
    }

    // MARK: - 403/429 Fallbacks, ETag Caching, Cooldown & Markdown Rendering

    func testUpdateCheckerFallsBackToStaticManifestOn403PreservingMarkdown() async throws {
        let manifestJSON = """
        {
          "tag_name": "v1.4.14",
          "name": "Musico v1.4.14",
          "body": "## Musico v1.4.14\\n\\n- **Fallback**: Preserves `Markdown` notes & [PR #5](https://github.com/SEANPNEX/Musico/pull/5)",
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/SEANPNEX/Musico/releases/tag/v1.4.14",
          "published_at": "2026-12-09T02:00:00Z",
          "assets": [
            {
              "name": "Musico-1.4.14-macOS.dmg",
              "browser_download_url": "https://github.com/SEANPNEX/Musico/releases/download/v1.4.14/Musico-1.4.14-macOS.dmg",
              "size": 12345678
            },
            {
              "name": "SHA256SUMS.txt",
              "browser_download_url": "https://github.com/SEANPNEX/Musico/releases/download/v1.4.14/SHA256SUMS.txt",
              "size": 256
            }
          ]
        }
        """

        final class Box: @unchecked Sendable { var urls: [String] = [] }
        let requested = Box()
        let checker = UpdateChecker { request in
            let url = request.url!.absoluteString
            requested.urls.append(url)
            if url == UpdateChecker.defaultEndpoint.absoluteString {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: ["X-RateLimit-Remaining": "0"])!
                return (Data(), resp)
            }
            if url == UpdateChecker.defaultManifestEndpoint.absoluteString {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(manifestJSON.utf8), resp)
            }
            XCTFail("Unexpected request URL: \(url)")
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }

        let fetched = try await checker.fetchLatestRelease()
        let info = try XCTUnwrap(fetched)
        XCTAssertEqual(requested.urls, [
            UpdateChecker.defaultEndpoint.absoluteString,
            UpdateChecker.defaultManifestEndpoint.absoluteString,
        ])
        XCTAssertEqual(info.version, AppVersion(major: 1, minor: 4, patch: 14))
        XCTAssertEqual(info.dmgAsset?.name, "Musico-1.4.14-macOS.dmg")
        XCTAssertEqual(info.dmgAsset?.size, 12_345_678)
        XCTAssertEqual(info.sha256Asset?.name, "SHA256SUMS.txt")
        XCTAssertTrue(info.body.contains("**Fallback**"))
        XCTAssertTrue(info.body.contains("[PR #5](https://github.com/SEANPNEX/Musico/pull/5)"))
    }

    func testUpdateCheckerFallsBackToWebPageAndChecksumsWhenManifestMissing() async throws {
        let htmlPage = """
        <html>
        <head><link rel="canonical" href="https://github.com/SEANPNEX/Musico/releases/tag/v1.4.13" /></head>
        <body>
          <div class="markdown-body my-3">
            <h2>Musico v1.4.13</h2>
            <p>Unified release with <strong>Markdown</strong> &amp; <code>SHA256SUMS.txt</code>.</p>
            <ul>
              <li><strong>Player</strong>: Fixed contrast and <a href="https://github.com/SEANPNEX/Musico/pull/5">PR #5</a></li>
            </ul>
          </div>
        </body>
        </html>
        """
        let fakeHash = String(repeating: "a", count: 64)
        let sumsText = """
        \(fakeHash)  Musico-1.4.13-macOS.dmg
        \(fakeHash)  Musico-1.4.13-iOS-unsigned.ipa
        """

        let checker = UpdateChecker { request in
            let url = request.url!.absoluteString
            if url == UpdateChecker.defaultEndpoint.absoluteString {
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!)
            }
            if url == UpdateChecker.defaultManifestEndpoint.absoluteString {
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
            }
            if url == UpdateChecker.defaultWebLatestEndpoint.absoluteString {
                let redirectedURL = URL(string: "https://github.com/SEANPNEX/Musico/releases/tag/v1.4.13")!
                return (Data(htmlPage.utf8), HTTPURLResponse(url: redirectedURL, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if url == "https://github.com/SEANPNEX/Musico/releases/download/v1.4.13/SHA256SUMS.txt" {
                return (Data(sumsText.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            XCTFail("Unexpected URL: \(url)")
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
        }

        let fetched = try await checker.fetchLatestRelease()
        let info = try XCTUnwrap(fetched)
        XCTAssertEqual(info.version, AppVersion(major: 1, minor: 4, patch: 13))
        XCTAssertEqual(info.tagName, "v1.4.13")
        XCTAssertEqual(info.dmgAsset?.name, "Musico-1.4.13-macOS.dmg")
        XCTAssertEqual(info.dmgAsset?.browserDownloadURL.absoluteString, "https://github.com/SEANPNEX/Musico/releases/download/v1.4.13/Musico-1.4.13-macOS.dmg")
        XCTAssertEqual(info.sha256Asset?.name, "SHA256SUMS.txt")
        XCTAssertTrue(info.body.contains("## Musico v1.4.13"))
        XCTAssertTrue(info.body.contains("**Player**"))
        XCTAssertTrue(info.body.contains("`SHA256SUMS.txt`"))
        XCTAssertTrue(info.body.contains("[PR #5](https://github.com/SEANPNEX/Musico/pull/5)"))
    }

    @MainActor
    func testUpdateManagerETagNotModifiedAndAutoCheckCooldown() async throws {
        let suiteName = "UpdateServiceTests.ETagCooldown.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let releaseJSON = """
        {
          "tag_name": "v1.4.14",
          "name": "Musico v1.4.14",
          "body": "### Highlights\\n- Cached ETag test",
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/SEANPNEX/Musico/releases/tag/v1.4.14",
          "assets": [
            {
              "name": "Musico-1.4.14-macOS.dmg",
              "browser_download_url": "https://example.com/Musico-1.4.14-macOS.dmg",
              "size": 100
            }
          ]
        }
        """

        final class StateBox: @unchecked Sendable {
            var clock = Date(timeIntervalSince1970: 1_700_000_000)
            var callCount = 0
            var seenIfNoneMatch: [String?] = []
        }
        let box = StateBox()

        let checker = UpdateChecker { request in
            box.callCount += 1
            let ifNoneMatch = request.value(forHTTPHeaderField: "If-None-Match")
            box.seenIfNoneMatch.append(ifNoneMatch)
            if ifNoneMatch == "\"etag-v1414\"" {
                let resp = HTTPURLResponse(url: request.url!, statusCode: 304, httpVersion: nil, headerFields: ["ETag": "\"etag-v1414\""])!
                return (Data(), resp)
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "\"etag-v1414\""])!
            return (Data(releaseJSON.utf8), resp)
        }

        let manager = UpdateManager(
            checker: checker,
            defaults: defaults,
            currentVersion: AppVersion(major: 1, minor: 4, patch: 13),
            cacheDirectory: makeTempDir(),
            autoCheckInterval: 6 * 60 * 60,
            now: { box.clock }
        )

        // 1. Initial auto-check fetches and stores ETag + JSON.
        await manager.checkForUpdates(manual: false)
        XCTAssertEqual(box.callCount, 1)
        XCTAssertEqual(box.seenIfNoneMatch, [nil])
        guard case .available(let first) = manager.state else {
            return XCTFail("Expected .available, got \(manager.state)")
        }
        XCTAssertEqual(first.version, AppVersion(major: 1, minor: 4, patch: 14))

        // 2. Second auto-check 1 hour later is served from cache without hitting network.
        box.clock = box.clock.addingTimeInterval(60 * 60)
        await manager.checkForUpdates(manual: false)
        XCTAssertEqual(box.callCount, 1)

        // 3. Manual check bypasses cooldown and sends If-None-Match, reusing cache on 304.
        await manager.checkForUpdates(manual: true)
        XCTAssertEqual(box.callCount, 2)
        XCTAssertEqual(box.seenIfNoneMatch.last ?? nil, "\"etag-v1414\"")
        guard case .available(let from304) = manager.state else {
            return XCTFail("Expected .available after 304, got \(manager.state)")
        }
        XCTAssertEqual(from304.body, "### Highlights\n- Cached ETag test")

        // 4. Auto-check after 7 hours hits network again with ETag.
        box.clock = box.clock.addingTimeInterval(7 * 60 * 60)
        await manager.checkForUpdates(manual: false)
        XCTAssertEqual(box.callCount, 3)
    }

    func testReleaseNotesMarkdownParsingAndLinkSanitization() {
        let md = """
        ## Musico v1.4.14

        Unified release across **macOS**, *iOS*, and `Windows`.

        ### Highlights
        - **Updater**: Added `release.json` fallback & [PR #5](https://github.com/SEANPNEX/Musico/pull/5)
          - Nested bullet item
        1. First ordered item
        ---
        Unsafe [click](javascript:alert(1)) link
        """

        let blocks = ReleaseNotesMarkdown.parseBlocks(md)
        XCTAssertEqual(blocks, [
            .heading(level: 2, text: "Musico v1.4.14"),
            .paragraph(text: "Unified release across **macOS**, *iOS*, and `Windows`."),
            .heading(level: 3, text: "Highlights"),
            .bullet(indent: 0, text: "**Updater**: Added `release.json` fallback & [PR #5](https://github.com/SEANPNEX/Musico/pull/5)"),
            .bullet(indent: 1, text: "Nested bullet item"),
            .numbered(number: "1", text: "First ordered item"),
            .divider,
            .paragraph(text: "Unsafe [click](javascript:alert(1)) link"),
        ])

        let safeAttr = ReleaseNotesMarkdown.attributedInline(
            "See [PR #5](https://github.com/SEANPNEX/Musico/pull/5) and `SHA256SUMS.txt`",
            codeBackground: .gray.opacity(0.2),
            linkColor: .red
        )
        let links = safeAttr.runs.compactMap(\.link)
        XCTAssertEqual(links.map(\.absoluteString), ["https://github.com/SEANPNEX/Musico/pull/5"])

        let unsafeAttr = ReleaseNotesMarkdown.attributedInline(
            "Unsafe [click](javascript:alert(1)) link",
            codeBackground: .gray.opacity(0.2),
            linkColor: .red
        )
        XCTAssertTrue(unsafeAttr.runs.compactMap(\.link).isEmpty, "Non-http/https links must be stripped")
    }

    #if targetEnvironment(macCatalyst)
    @MainActor
    func testUpdateSheetRendersMarkdownReleaseNotesAcrossThemes() async throws {
        let md = """
        ## Musico v1.4.14

        Unified release across **Windows 10/11**, **Android**, **macOS**, and **iOS**.

        ### What's New (since v1.4.13)

        #### macOS, iOS & iPadOS
        - **403-Proof Update Checker**: Added `If-None-Match` ETag caching, 6-hour auto-check cooldown, and automatic fallback to `release.json` + web release pages.
        - **Rendered Markdown Notes**: Headings, bullets, **bold**, *italic*, `inline code`, and [release links](https://github.com/SEANPNEX/Musico/releases/tag/v1.4.14) now render cleanly.

        ---

        Checksums are included in `SHA256SUMS.txt`.
        """
        let releaseJSON = """
        {
          "tag_name": "v1.4.14",
          "name": "Musico v1.4.14",
          "body": \(String(data: try JSONEncoder().encode(md), encoding: .utf8)!),
          "draft": false,
          "prerelease": false,
          "html_url": "https://github.com/SEANPNEX/Musico/releases/tag/v1.4.14",
          "assets": [
            {
              "name": "Musico-1.4.14-macOS.dmg",
              "browser_download_url": "https://github.com/SEANPNEX/Musico/releases/download/v1.4.14/Musico-1.4.14-macOS.dmg",
              "size": 12000000
            }
          ]
        }
        """

        let themes: [(bg: BackgroundColorPreset, fg: ForegroundColorPreset)] = [
            (.paper, .coral),
            (.obsidian, .coral),
        ]

        for entry in themes {
            let suiteName = "UpdateSheetUI.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suiteName)!
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let checker = UpdateChecker { request in
                let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(releaseJSON.utf8), resp)
            }
            let manager = UpdateManager(
                checker: checker,
                defaults: defaults,
                currentVersion: AppVersion(major: 1, minor: 4, patch: 13),
                cacheDirectory: makeTempDir()
            )
            await manager.checkForUpdates(manual: true)
            XCTAssertTrue(manager.hasAvailableUpdate)

            let themeManager = ThemeManager(directory: makeTempDir())
            themeManager.setBackgroundPreset(entry.bg)
            themeManager.setForegroundPreset(entry.fg)

            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: CGSize(width: 640, height: 520))
            window.rootViewController = UIHostingController(
                rootView: UpdateSheet()
                    .frame(width: 640, height: 520)
                    .environment(\.updateManager, manager)
                    .environment(\.languageManager, LanguageManager.shared)
                    .environment(\.locale, LanguageManager.shared.effectiveLocale)
                    .applyTheme(themeManager)
            )
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
                window.windowScene = nil
            }

            try await Task.sleep(for: .milliseconds(250))
            window.layoutIfNeeded()
            XCTAssertNotNil(window.rootViewController?.view)
        }
    }
    #endif
}
