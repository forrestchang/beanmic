// SPDX-License-Identifier: Apache-2.0

import Foundation

/// 语义化版本解析与比较（兼容 `v1.2.3`、`1.2.3`、`1.2` 及预发布标签）
struct SemanticVersion: Equatable, Hashable, Comparable, CustomStringConvertible, Sendable {
    let major: Int
    let minor: Int
    let patch: Int
    let prerelease: [String]

    init(major: Int, minor: Int, patch: Int, prerelease: [String] = []) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    init?(_ raw: String) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        guard !s.isEmpty else { return nil }

        // 忽略 build metadata（+...）
        if let plusIdx = s.firstIndex(of: "+") {
            s = String(s[..<plusIdx])
        }

        let corePart: String
        let prereleaseParts: [String]
        if let dashIdx = s.firstIndex(of: "-") {
            corePart = String(s[..<dashIdx])
            let pre = String(s[s.index(after: dashIdx)...])
            guard !pre.isEmpty else { return nil }
            let ids = pre.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
            guard !ids.contains(where: \.isEmpty) else { return nil }
            prereleaseParts = ids
        } else {
            corePart = s
            prereleaseParts = []
        }

        let parts = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }

        var nums: [Int] = []
        nums.reserveCapacity(3)
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), part.allSatisfy(\.isNumber),
                  let value = Int(part), value >= 0 else {
                return nil
            }
            nums.append(value)
        }

        self.major = nums[0]
        self.minor = nums[1]
        self.patch = nums.count == 3 ? nums[2] : 0
        self.prerelease = prereleaseParts
    }

    var description: String {
        let core = "\(major).\(minor).\(patch)"
        if prerelease.isEmpty {
            return core
        }
        return "\(core)-\(prerelease.joined(separator: "."))"
    }

    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        // 正式版优先级高于同版本号的预发布版
        if lhs.prerelease.isEmpty && rhs.prerelease.isEmpty { return false }
        if lhs.prerelease.isEmpty { return false }
        if rhs.prerelease.isEmpty { return true }

        for (a, b) in zip(lhs.prerelease, rhs.prerelease) {
            if a == b { continue }
            let aNum = Int(a)
            let bNum = Int(b)
            switch (aNum, bNum) {
            case let (x?, y?):
                return x < y
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return a < b
            }
        }
        return lhs.prerelease.count < rhs.prerelease.count
    }
}

/// 当前应用版本号读取（无 Info.plist 时优雅回退为 `dev`）
enum AppVersion {
    static let devFallback = "dev"

    static func current(bundle: Bundle = .main) -> String {
        resolve(infoDictionary: bundle.infoDictionary)
    }

    static func resolve(infoDictionary: [String: Any]?) -> String {
        guard let raw = infoDictionary?["CFBundleShortVersionString"] as? String else {
            return devFallback
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? devFallback : trimmed
    }

    static func displayString(for version: String) -> String {
        if let semver = SemanticVersion(version) {
            return "v\(semver.description)"
        }
        return version
    }
}

/// GitHub Release 信息
struct ReleaseInfo: Equatable, Sendable {
    let version: SemanticVersion
    let tagName: String
    let htmlURL: URL
    let releaseName: String?
}

/// 更新检查状态
enum UpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(latestVersion: SemanticVersion)
    case updateAvailable(ReleaseInfo)
    case failed(String)
}

/// 菜单栏展示辅助描述
struct UpdateMenuPresentation: Equatable, Sendable {
    let versionTitle: String
    let downloadTitle: String?
    let downloadURL: URL?
    let checkTitle: String
    let checkEnabled: Bool
    let checkTooltip: String?
}

enum UpdateCheckError: Error, Equatable {
    case noReleasePublished
    case rateLimited
    case httpStatus(Int)
    case invalidResponse
    case invalidVersion(String)
    case invalidDownloadURL
    case network(String)

    var userMessage: String {
        switch self {
        case .noReleasePublished:
            return "暂无已发布版本"
        case .rateLimited:
            return "请求过于频繁"
        case .httpStatus(let code):
            return "服务异常(\(code))"
        case .invalidResponse, .invalidVersion, .invalidDownloadURL:
            return "返回数据异常"
        case .network(let detail):
            return detail
        }
    }
}

/// 轻量零依赖的 GitHub Releases 更新检查器
@MainActor
final class UpdateChecker {
    nonisolated static let defaultEndpoint = URL(string: "https://api.github.com/repos/forrestchang/beanmic/releases/latest")!
    nonisolated static let defaultTimeout: TimeInterval = 10
    nonisolated static let defaultStartupDelayNanoseconds: UInt64 = 3_000_000_000

    typealias DataLoader = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private struct GitHubReleaseResponse: Decodable {
        let tagName: String
        let htmlURL: String
        let name: String?
        let draft: Bool?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case name
            case draft
        }
    }

    let currentVersion: String
    var currentVersionDisplay: String { AppVersion.displayString(for: currentVersion) }

    private(set) var state: UpdateState = .idle {
        didSet {
            if state != oldValue {
                onChange?()
            }
        }
    }

    var onChange: (() -> Void)?

    private let endpoint: URL
    private let timeout: TimeInterval
    private let startupDelayNanoseconds: UInt64
    private let dataLoader: DataLoader
    private let log: @Sendable (String) -> Void

    private var checkTask: Task<Void, Never>?
    private var activeCheckID: UInt64 = 0
    private var activeCheckIsUserInitiated = false

    init(
        currentVersion: String = AppVersion.current(),
        endpoint: URL = UpdateChecker.defaultEndpoint,
        timeout: TimeInterval = UpdateChecker.defaultTimeout,
        startupDelayNanoseconds: UInt64 = UpdateChecker.defaultStartupDelayNanoseconds,
        dataLoader: DataLoader? = nil,
        log: @escaping @Sendable (String) -> Void = { Log.write($0) }
    ) {
        self.currentVersion = currentVersion
        self.endpoint = endpoint
        self.timeout = timeout
        self.startupDelayNanoseconds = startupDelayNanoseconds
        self.dataLoader = dataLoader ?? { request in
            try await URLSession.shared.data(for: request)
        }
        self.log = log
    }

    /// 菜单栏展示文案与交互状态
    var menuPresentation: UpdateMenuPresentation {
        let versionTitle = "当前版本：\(currentVersionDisplay)"
        switch state {
        case .idle:
            return UpdateMenuPresentation(
                versionTitle: versionTitle,
                downloadTitle: nil,
                downloadURL: nil,
                checkTitle: "检查更新",
                checkEnabled: true,
                checkTooltip: nil
            )
        case .checking:
            return UpdateMenuPresentation(
                versionTitle: versionTitle,
                downloadTitle: nil,
                downloadURL: nil,
                checkTitle: "检查更新（检查中…）",
                checkEnabled: false,
                checkTooltip: nil
            )
        case .upToDate(let latest):
            return UpdateMenuPresentation(
                versionTitle: versionTitle,
                downloadTitle: nil,
                downloadURL: nil,
                checkTitle: "检查更新（已是最新）",
                checkEnabled: true,
                checkTooltip: "最新版本 v\(latest.description)，点击重新检查"
            )
        case .updateAvailable(let release):
            return UpdateMenuPresentation(
                versionTitle: versionTitle,
                downloadTitle: "发现新版本 v\(release.version.description)（点击前往下载）",
                downloadURL: release.htmlURL,
                checkTitle: "检查更新",
                checkEnabled: true,
                checkTooltip: nil
            )
        case .failed(let reason):
            let suffix = reason.isEmpty ? "检查失败" : "检查失败：\(reason.prefix(20))"
            return UpdateMenuPresentation(
                versionTitle: versionTitle,
                downloadTitle: nil,
                downloadURL: nil,
                checkTitle: "检查更新（\(suffix)）",
                checkEnabled: true,
                checkTooltip: "点击重试检查更新"
            )
        }
    }

    /// 启动后轻量异步检查：延迟数秒发起，不阻塞启动，失败时静默忽略
    func startLaunchCheck() {
        guard checkTask == nil, state == .idle else { return }
        startCheck(userInitiated: false, delayNanoseconds: startupDelayNanoseconds)
    }

    /// 手动触发检查更新（若当前仅在后台检查则升级为手动检查；若已有手动检查进行中则直接复用）
    func checkForUpdates() {
        if checkTask != nil && activeCheckIsUserInitiated {
            return
        }
        startCheck(userInitiated: true, delayNanoseconds: 0)
    }

    /// 取消正在进行的更新检查（退出或不再需要时调用）
    func cancel() {
        activeCheckID &+= 1
        activeCheckIsUserInitiated = false
        checkTask?.cancel()
        checkTask = nil
    }

    /// 解析并比对 Release 响应
    static func parseRelease(data: Data, response: URLResponse) throws -> ReleaseInfo {
        guard let http = response as? HTTPURLResponse else {
            throw UpdateCheckError.invalidResponse
        }

        switch http.statusCode {
        case 200:
            break
        case 404:
            throw UpdateCheckError.noReleasePublished
        case 403, 429:
            throw UpdateCheckError.rateLimited
        default:
            throw UpdateCheckError.httpStatus(http.statusCode)
        }

        let decoded: GitHubReleaseResponse
        do {
            decoded = try JSONDecoder().decode(GitHubReleaseResponse.self, from: data)
        } catch {
            throw UpdateCheckError.invalidResponse
        }

        if decoded.draft == true {
            throw UpdateCheckError.noReleasePublished
        }

        guard let version = SemanticVersion(decoded.tagName) else {
            throw UpdateCheckError.invalidVersion(decoded.tagName)
        }

        guard let url = URL(string: decoded.htmlURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            throw UpdateCheckError.invalidDownloadURL
        }

        return ReleaseInfo(
            version: version,
            tagName: decoded.tagName,
            htmlURL: url,
            releaseName: decoded.name
        )
    }

    private func startCheck(userInitiated: Bool, delayNanoseconds: UInt64) {
        checkTask?.cancel()
        activeCheckID &+= 1
        let checkID = activeCheckID
        activeCheckIsUserInitiated = userInitiated

        let previousState = state
        if userInitiated {
            state = .checking
        }

        let request = makeRequest()
        let loader = dataLoader
        let logFn = log
        let current = currentVersion
        let currentDisplay = currentVersionDisplay

        checkTask = Task { @MainActor [weak self] in
            if delayNanoseconds > 0 {
                do {
                    try await Task.sleep(nanoseconds: delayNanoseconds)
                } catch {
                    return
                }
            }

            guard !Task.isCancelled, let self, self.activeCheckID == checkID else { return }

            do {
                let (data, response) = try await loader(request)
                guard !Task.isCancelled, self.activeCheckID == checkID else { return }

                let release = try Self.parseRelease(data: data, response: response)
                self.finishCheck(checkID: checkID)

                if let localVersion = SemanticVersion(current) {
                    if release.version > localVersion {
                        self.state = .updateAvailable(release)
                        logFn("发现新版本：v\(release.version.description)（当前：\(currentDisplay)）")
                    } else {
                        self.state = .upToDate(latestVersion: release.version)
                        logFn("当前已是最新版本（当前：\(currentDisplay)，最新：v\(release.version.description)）")
                    }
                } else {
                    // 开发构建（如 dev）无正式语义化版本号时，仍展示最新已发布 Release 方便验证与跳转
                    self.state = .updateAvailable(release)
                    logFn("检测到最新发布版本：v\(release.version.description)（当前：\(currentDisplay)）")
                }
            } catch is CancellationError {
                self.finishCheck(checkID: checkID)
            } catch let urlError as URLError where urlError.code == .cancelled {
                self.finishCheck(checkID: checkID)
            } catch {
                guard !Task.isCancelled, self.activeCheckID == checkID else { return }
                self.finishCheck(checkID: checkID)

                let mapped = Self.mapError(error)
                if userInitiated {
                    logFn("检查更新失败：\(mapped.userMessage)（\(error.localizedDescription)）")
                    self.state = .failed(mapped.userMessage)
                } else {
                    logFn("启动后台检查更新已忽略：\(mapped.userMessage)（\(error.localizedDescription)）")
                    if self.state == .checking {
                        self.state = previousState
                    }
                }
            }
        }
    }

    private func finishCheck(checkID: UInt64) {
        if activeCheckID == checkID {
            checkTask = nil
            activeCheckIsUserInitiated = false
        }
    }

    private func makeRequest() -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("BeanMic/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        return request
    }

    private static func mapError(_ error: Error) -> UpdateCheckError {
        if let updateError = error as? UpdateCheckError {
            return updateError
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed:
                return .network("网络不可用")
            case .timedOut:
                return .network("请求超时")
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return .network("无法连接服务器")
            default:
                return .network("网络请求失败")
            }
        }
        return .network("网络请求失败")
    }
}
