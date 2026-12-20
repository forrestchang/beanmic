// SPDX-License-Identifier: Apache-2.0

import Foundation
import XCTest
@testable import BeanMic

final class SemanticVersionTests: XCTestCase {
    func testParsingStandardAndPrefixedFormats() {
        XCTAssertEqual(SemanticVersion("1.2.3"), SemanticVersion(major: 1, minor: 2, patch: 3))
        XCTAssertEqual(SemanticVersion("v1.2.3"), SemanticVersion(major: 1, minor: 2, patch: 3))
        XCTAssertEqual(SemanticVersion("V1.2.3"), SemanticVersion(major: 1, minor: 2, patch: 3))
        XCTAssertEqual(SemanticVersion("  v2.0.10 \n"), SemanticVersion(major: 2, minor: 0, patch: 10))
        XCTAssertEqual(SemanticVersion("1.2"), SemanticVersion(major: 1, minor: 2, patch: 0))
        XCTAssertEqual(SemanticVersion("v1.2.3-beta.1"), SemanticVersion(major: 1, minor: 2, patch: 3, prerelease: ["beta", "1"]))
        XCTAssertEqual(SemanticVersion("1.2.3+build.42"), SemanticVersion(major: 1, minor: 2, patch: 3))
        XCTAssertEqual(SemanticVersion("v1.2.3-rc.2+abc")?.description, "1.2.3-rc.2")
    }

    func testParsingInvalidStringsReturnsNil() {
        for invalid in ["", "   ", "dev", "v", "1", "1.2.3.4", "1.a.3", "-1.0.0", "1.2.-3", "1.2.3-", "1.2.3-alpha..1"] {
            XCTAssertNil(SemanticVersion(invalid), "Expected nil for '\(invalid)'")
        }
    }

    func testOrderingAndEquality() {
        XCTAssertEqual(SemanticVersion("v1.2.3"), SemanticVersion("1.2.3"))
        XCTAssertEqual(SemanticVersion("1.0"), SemanticVersion("v1.0.0"))
        XCTAssertEqual(SemanticVersion("1.0.0+1"), SemanticVersion("1.0.0+2"))

        XCTAssertLessThan(SemanticVersion("1.2.3")!, SemanticVersion("1.2.4")!)
        XCTAssertLessThan(SemanticVersion("1.2.0")!, SemanticVersion("v1.10.0")!)
        XCTAssertLessThan(SemanticVersion("1.9.9")!, SemanticVersion("2.0.0")!)
        XCTAssertLessThan(SemanticVersion("1.2.0-rc.1")!, SemanticVersion("1.2.0")!)
        XCTAssertLessThan(SemanticVersion("1.2.0-beta.2")!, SemanticVersion("1.2.0-beta.10")!)
        XCTAssertLessThan(SemanticVersion("1.2.0-beta.10")!, SemanticVersion("1.2.0-rc.1")!)
        XCTAssertLessThan(SemanticVersion("1.2.0-alpha")!, SemanticVersion("1.2.0-alpha.1")!)
        XCTAssertLessThan(SemanticVersion("1.2.0-1")!, SemanticVersion("1.2.0-alpha")!)
    }
}

final class AppVersionTests: XCTestCase {
    func testResolveFromInfoDictionary() {
        XCTAssertEqual(AppVersion.resolve(infoDictionary: ["CFBundleShortVersionString": "1.2.3"]), "1.2.3")
        XCTAssertEqual(AppVersion.resolve(infoDictionary: ["CFBundleShortVersionString": "  v1.2.3  "]), "v1.2.3")
        XCTAssertEqual(AppVersion.resolve(infoDictionary: ["CFBundleShortVersionString": "   "]), "dev")
        XCTAssertEqual(AppVersion.resolve(infoDictionary: [:]), "dev")
        XCTAssertEqual(AppVersion.resolve(infoDictionary: nil), "dev")
    }

    func testDisplayString() {
        XCTAssertEqual(AppVersion.displayString(for: "1.0.0"), "v1.0.0")
        XCTAssertEqual(AppVersion.displayString(for: "v1.0.0"), "v1.0.0")
        XCTAssertEqual(AppVersion.displayString(for: "1.2.3-beta.1"), "v1.2.3-beta.1")
        XCTAssertEqual(AppVersion.displayString(for: "dev"), "dev")
    }
}

@MainActor
final class UpdateCheckerTests: XCTestCase {
    private let testEndpoint = URL(string: "https://api.github.com/repos/forrestchang/beanmic/releases/latest")!

    private func makeHTTPResponse(statusCode: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: testEndpoint, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: nil)!
    }

    private func releaseJSON(tag: String, htmlURL: String = "https://github.com/forrestchang/beanmic/releases/tag/v1.2.0", name: String = "Release") -> Data {
        let payload = """
        {
          "tag_name": "\(tag)",
          "name": "\(name)",
          "html_url": "\(htmlURL)",
          "draft": false
        }
        """
        return Data(payload.utf8)
    }

    private func waitUntil(_ predicate: @escaping () -> Bool, timeout: TimeInterval = 2.0) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate() && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(predicate(), "Condition was not satisfied within \(timeout)s")
    }

    func testManualCheckFindsNewerReleaseAndSetsGitHubHeaders() async throws {
        final class RequestCapture: @unchecked Sendable {
            var request: URLRequest?
        }
        let capture = RequestCapture()
        let data = releaseJSON(tag: "v1.2.0", htmlURL: "https://github.com/forrestchang/beanmic/releases/tag/v1.2.0")
        let response = makeHTTPResponse(statusCode: 200)

        let checker = UpdateChecker(
            currentVersion: "1.0.0",
            endpoint: testEndpoint,
            startupDelayNanoseconds: 0,
            dataLoader: { req in
                capture.request = req
                return (data, response)
            },
            log: { _ in }
        )

        var observedStates: [UpdateState] = []
        checker.onChange = { [weak checker] in
            if let state = checker?.state {
                observedStates.append(state)
            }
        }

        checker.checkForUpdates()
        XCTAssertEqual(checker.state, .checking)
        XCTAssertEqual(checker.menuPresentation.checkTitle, "检查更新（检查中…）")
        XCTAssertFalse(checker.menuPresentation.checkEnabled)

        try await waitUntil {
            if case .updateAvailable = checker.state { return true }
            return false
        }

        XCTAssertEqual(observedStates.first, .checking)
        guard case .updateAvailable(let release) = checker.state else {
            return XCTFail("Expected .updateAvailable")
        }
        XCTAssertEqual(release.version, SemanticVersion("1.2.0"))
        XCTAssertEqual(release.htmlURL.absoluteString, "https://github.com/forrestchang/beanmic/releases/tag/v1.2.0")

        XCTAssertEqual(capture.request?.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
        XCTAssertEqual(capture.request?.value(forHTTPHeaderField: "User-Agent"), "BeanMic/1.0.0")

        let presentation = checker.menuPresentation
        XCTAssertEqual(presentation.versionTitle, "当前版本：v1.0.0")
        XCTAssertEqual(presentation.downloadTitle, "发现新版本 v1.2.0（点击前往下载）")
        XCTAssertEqual(presentation.downloadURL, release.htmlURL)
        XCTAssertEqual(presentation.checkTitle, "检查更新")
        XCTAssertTrue(presentation.checkEnabled)
    }

    func testManualCheckUpToDateWhenSameOrOlderRemote() async throws {
        let data = releaseJSON(tag: "1.2.0")
        let response = makeHTTPResponse(statusCode: 200)

        let checker = UpdateChecker(
            currentVersion: "v1.2.0",
            endpoint: testEndpoint,
            startupDelayNanoseconds: 0,
            dataLoader: { _ in (data, response) },
            log: { _ in }
        )

        checker.checkForUpdates()
        try await waitUntil { checker.state == .upToDate(latestVersion: SemanticVersion("1.2.0")!) }

        let presentation = checker.menuPresentation
        XCTAssertEqual(presentation.versionTitle, "当前版本：v1.2.0")
        XCTAssertNil(presentation.downloadTitle)
        XCTAssertEqual(presentation.checkTitle, "检查更新（已是最新）")
        XCTAssertTrue(presentation.checkEnabled)
    }

    func testManualCheckInDevBuildRecognizesLatestRelease() async throws {
        let data = releaseJSON(tag: "v1.0.0", htmlURL: "https://github.com/forrestchang/beanmic/releases/tag/v1.0.0")
        let response = makeHTTPResponse(statusCode: 200)

        let checker = UpdateChecker(
            currentVersion: "dev",
            endpoint: testEndpoint,
            startupDelayNanoseconds: 0,
            dataLoader: { _ in (data, response) },
            log: { _ in }
        )

        checker.checkForUpdates()
        try await waitUntil {
            if case .updateAvailable = checker.state { return true }
            return false
        }

        let presentation = checker.menuPresentation
        XCTAssertEqual(presentation.versionTitle, "当前版本：dev")
        XCTAssertEqual(presentation.downloadTitle, "发现新版本 v1.0.0（点击前往下载）")
    }

    func testManualCheckNetworkFailureShowsFriendlyFailedState() async throws {
        let checker = UpdateChecker(
            currentVersion: "1.0.0",
            endpoint: testEndpoint,
            startupDelayNanoseconds: 0,
            dataLoader: { _ in throw URLError(.notConnectedToInternet) },
            log: { _ in }
        )

        checker.checkForUpdates()
        try await waitUntil {
            if case .failed = checker.state { return true }
            return false
        }

        XCTAssertEqual(checker.state, .failed("网络不可用"))
        let presentation = checker.menuPresentation
        XCTAssertEqual(presentation.checkTitle, "检查更新（检查失败：网络不可用）")
        XCTAssertTrue(presentation.checkEnabled)
    }

    func testManualCheckHTTP404AndRateLimitAndMalformedJSON() async throws {
        let checker404 = UpdateChecker(
            currentVersion: "1.0.0",
            endpoint: testEndpoint,
            startupDelayNanoseconds: 0,
            dataLoader: { [response = makeHTTPResponse(statusCode: 404)] _ in (Data(), response) },
            log: { _ in }
        )
        checker404.checkForUpdates()
        try await waitUntil { checker404.state == .failed("暂无已发布版本") }

        let checker403 = UpdateChecker(
            currentVersion: "1.0.0",
            endpoint: testEndpoint,
            startupDelayNanoseconds: 0,
            dataLoader: { [response = makeHTTPResponse(statusCode: 403)] _ in (Data(), response) },
            log: { _ in }
        )
        checker403.checkForUpdates()
        try await waitUntil { checker403.state == .failed("请求过于频繁") }

        let checkerBadJSON = UpdateChecker(
            currentVersion: "1.0.0",
            endpoint: testEndpoint,
            startupDelayNanoseconds: 0,
            dataLoader: { [response = makeHTTPResponse(statusCode: 200)] _ in (Data("{invalid".utf8), response) },
            log: { _ in }
        )
        checkerBadJSON.checkForUpdates()
        try await waitUntil { checkerBadJSON.state == .failed("返回数据异常") }
    }

    func testLaunchCheckSilentlyIgnoresNetworkError() async throws {
        final class Flag: @unchecked Sendable { var called = false }
        let flag = Flag()

        let checker = UpdateChecker(
            currentVersion: "1.0.0",
            endpoint: testEndpoint,
            startupDelayNanoseconds: 10_000_000,
            dataLoader: { _ in
                flag.called = true
                throw URLError(.timedOut)
            },
            log: { _ in }
        )

        checker.startLaunchCheck()
        try await waitUntil { flag.called }
        // 等待状态回落并确认不会变成 .failed
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(checker.state, .idle)
    }

    func testLaunchCheckCanBeSafelyCancelled() async throws {
        final class Flag: @unchecked Sendable { var called = false }
        let flag = Flag()

        let checker = UpdateChecker(
            currentVersion: "1.0.0",
            endpoint: testEndpoint,
            startupDelayNanoseconds: 5_000_000_000,
            dataLoader: { _ in
                flag.called = true
                throw URLError(.notConnectedToInternet)
            },
            log: { _ in }
        )

        checker.startLaunchCheck()
        checker.cancel()
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertFalse(flag.called)
        XCTAssertEqual(checker.state, .idle)
    }

    func testLaunchCheckFindsUpdateWithoutBlocking() async throws {
        let data = releaseJSON(tag: "v2.0.0", htmlURL: "https://github.com/forrestchang/beanmic/releases/tag/v2.0.0")
        let response = makeHTTPResponse(statusCode: 200)

        let checker = UpdateChecker(
            currentVersion: "1.0.0",
            endpoint: testEndpoint,
            startupDelayNanoseconds: 10_000_000,
            dataLoader: { _ in (data, response) },
            log: { _ in }
        )

        checker.startLaunchCheck()
        try await waitUntil {
            if case .updateAvailable(let release) = checker.state {
                return release.version == SemanticVersion("2.0.0")
            }
            return false
        }
    }

    func testRejectsUnsafeDownloadURLScheme() async throws {
        let data = releaseJSON(tag: "v2.0.0", htmlURL: "file:///Applications/Evil.app")
        let response = makeHTTPResponse(statusCode: 200)

        let checker = UpdateChecker(
            currentVersion: "1.0.0",
            endpoint: testEndpoint,
            startupDelayNanoseconds: 0,
            dataLoader: { _ in (data, response) },
            log: { _ in }
        )

        checker.checkForUpdates()
        try await waitUntil { checker.state == .failed("返回数据异常") }
    }
}
