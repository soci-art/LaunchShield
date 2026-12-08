import Foundation
import UIKit
import ImageIO
import AVFoundation


/// 更新提醒的种类：应用新版或规则新版（清单第 12 条）。
enum UpdateAlertKind {
    case app
    case rules
}

/// 一次后台活的真实进度（清单第 22 条）。done/total 都是实际数过
/// 的工作量：total 拿不到时为 nil，界面只报已处理数、不画假条。
struct WorkProgress {
    var label: String
    var done: Int
    var total: Int?
    var detail: String?
    /// done/total 是个数还是字节数，只影响文字怎么显示。
    var isBytes = false

    static func countText(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    private func valueText(_ value: Int) -> String {
        isBytes ? Format.bytes(UInt64(max(0, value))) : Self.countText(value)
    }

    var fractionText: String {
        if let total {
            return "\(valueText(done)) / \(valueText(total))"
        }
        return "已处理 \(valueText(done))"
    }
}

/// 配置文件的内容证据：从偏好/支持目录的配置里读出的 URL 与广告信号，
/// 只作识别证据，不修改任何文件。
struct LaunchHackContentEvidence {
    let sourcePath: String
    let urls: [String]
    let hasAdSignals: Bool
    /// 预先算好的匹配键：URL 路径文件名（编码/解码两种拼写、去扩展名、小写）
    /// 和 URL 的 MD5。每个数据文件都要跟每条证据比对，原来是每个文件把每条
    /// URL 重新 URLComponents 解析 + 算一遍 MD5，百万级操作；现在每条证据
    /// 只算一次，文件侧只做集合查询。
    let nameStems: Set<String>
    let digests: Set<String>

    init(sourcePath: String, urls: [String], hasAdSignals: Bool) {
        self.sourcePath = sourcePath
        self.urls = urls
        self.hasAdSignals = hasAdSignals
        var stems = Set<String>()
        var hashes = Set<String>()
        for url in urls {
            if let component = URLComponents(string: url),
               let last = component.percentEncodedPath.split(separator: "/").last {
                let encodedName = (String(last) as NSString).deletingPathExtension.lowercased()
                stems.insert(encodedName)
                if let decoded = encodedName.removingPercentEncoding {
                    stems.insert(decoded.lowercased())
                }
            }
            for digest in LocalADBlockRule.digests(for: url) {
                hashes.insert(digest)
            }
        }
        self.nameStems = stems
        self.digests = hashes
    }
}

/// 配置内容分析与证据 URL 脱敏（去掉 query 与 fragment，避免 token、
/// 追踪参数随识别数据上传）。原先住在 LaunchHackView.swift，截图流水线
/// 重构时被误删；数据文件识别线（路径＋内容证据）也靠它，这里按原实现
/// 完整恢复。
enum LaunchHackContentAnalyzer {
    private static let configExtensions: Set<String> = ["plist", "json", "xml"]

    static func isReadableConfig(_ path: String, size: UInt64) -> Bool {
        let lower = path.lowercased()
        let ext = (path as NSString).pathExtension.lowercased()
        let components = lower.split(separator: "/").map(String.init)
        let adSpecific = ["splash", "adcache", "ad_cache", "advert", "adsdk",
                          "launchad", "launch_ad", "bootimagebiz", "bootimagedoc"]
            .contains { marker in components.contains { $0.contains(marker) } }
        let preferences = lower.contains("/library/preferences/") || lower.hasPrefix("library/preferences/")
        let applicationSupport = lower.contains("/library/application support/")
            || lower.hasPrefix("library/application support/")
        return configExtensions.contains(ext) && size > 0 && size <= 512 * 1024
            && (preferences || applicationSupport || adSpecific)
    }

    static func analyze(path: String, relativePath: String, data: Data) -> LaunchHackContentEvidence? {
        let ext = (relativePath as NSString).pathExtension.lowercased()
        var structuredStrings: [String]?

        if (ext == "plist" || ext == "xml"),
           let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            structuredStrings = flattenStrings(object)
        } else if ext == "json",
                  let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            structuredStrings = flattenStrings(object)
        }

        // Binary plist 不能直接按 UTF-8 扫描；优先使用结构化解析结果。
        // XML/JSON 文本解析失败时才回退到 UTF-8 原文。
        let rawText = String(data: data, encoding: .utf8)
        let searchableText = ((structuredStrings ?? []) + (rawText.map { [$0] } ?? []))
            .joined(separator: "\n")
        let urls = extractURLs(searchableText)
        let lower = searchableText.lowercased()
        let markers = [
            "splash", "cold_launch", "coldlaunch", "launch_ad", "startup_ad",
            "advertisement", "ad_cache", "advertising", "promotion", "campaign",
            "adsdk", "ad_material", "admob", "gdt", "pangolin", "beizi",
            "activity_message", "content_url_list", "appopen", "openad"
        ]
        let hasSignals = markers.contains { lower.contains($0) }
        guard !urls.isEmpty || hasSignals else { return nil }
        return LaunchHackContentEvidence(sourcePath: path, urls: urls, hasAdSignals: hasSignals)
    }

    static func resourceMatchReasons(_ relativePath: String, evidence: LaunchHackContentEvidence) -> [String] {
        let name = ((relativePath as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        guard !name.isEmpty else { return [] }

        var reasons: [String] = []
        if evidence.nameStems.contains(name) {
            reasons.append("本地文件名与配置 URL 路径文件名一致")
        }
        if evidence.digests.contains(name) {
            reasons.append("本地文件名与配置 URL 的 MD5 对应")
        }
        return Array(Set(reasons)).sorted()
    }

    private static func extractURLs(_ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: "https?://[^\\s\"'<>]+") else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var seen = Set<String>()
        return regex.matches(in: text, range: range).compactMap { match in
            guard let matchRange = Range(match.range, in: text) else { return nil }
            let value = String(text[matchRange]).trimmingCharacters(in: CharacterSet(charactersIn: ".,);]"))
            guard seen.insert(value).inserted else { return nil }
            return value
        }
    }

    private static func flattenStrings(_ value: Any) -> [String] {
        if let text = value as? String { return [text] }
        if let dictionary = value as? [String: Any] {
            return dictionary.keys.sorted().flatMap { key in
                [key] + flattenStrings(dictionary[key] ?? NSNull())
            }
        }
        if let array = value as? [Any] {
            return array.flatMap { flattenStrings($0) }
        }
        return []
    }

    static func displayURL(_ value: String) -> String {
        guard var components = URLComponents(string: value) else { return value }
        components.query = nil
        components.fragment = nil
        return components.string ?? value
    }

    /// 对证据句子中的 URL 脱敏，避免 query/fragment 携带 token 或追踪参数。
    static func displayURLs(in text: String) -> String {
        let pattern = #"https?://[^\s"'<>]+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
        var result = text
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let raw = String(result[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".,);]"))
            result.replaceSubrange(range, with: displayURL(raw))
        }
        return result
    }
}

final class AppState: ObservableObject {
    /// LaunchShield 自己的 Bundle ID：永远排除在扫描/勾选/守护范围之外。
    /// 备份就存在自己的容器里，扫自己会把存着的别家广告图备份当素材
    /// 再备份一遍（备份套备份）；自己的容器一律不碰。
    static let ownBundleID = Bundle.main.bundleIdentifier ?? "com.sociart.launchshield"

    let channel = Channel.shared
    let logs = LogStore()
    let store = LibraryStore()

    @Published var target: AppTarget = .baidu
    /// 目标是否已由用户选定。默认未选择：打开先是空的，选了或一键勾选才有目标。
    @Published var targetChosen = false
    /// 用户手动标记的广告文件（持久化在 UserDefaults）。
    @Published var manualMarks: [ManualMark] = []
    @Published var containers: [ContainerInfo] = []
    /// 共享组（App Group）容器列表，按组标识命名。
    @Published var groupContainers: [ContainerInfo] = []
    /// 第 86 条：应用列表的图标（Bundle ID -> 图标），后台慢慢取，
    /// 取到一个补一个，列表自己会刷新。
    @Published private(set) var appIcons: [String: UIImage] = [:]
    private let iconProvider = AppIconProvider()
    private let iconQueue = DispatchQueue(label: "com.sociart.launchshield.appicons", qos: .utility)
    private var iconLoadStarted = false
    /// 通道就绪改成异步探明：冷启动先出界面，不再被通道发现堵住首帧。
    @Published private(set) var channelReady = false
    @Published private(set) var channelChecking = true
    /// 自动识别的签名方式："cert" / "free" / "livecontainer"。
    @Published private(set) var signMethod: String? = nil
    /// iOS 17/18 的内核链路：没启动、正在启动、已就绪、启动失败。
    enum KernelState { case idle, running, active, failed }
    @Published private(set) var kernelState: KernelState = .idle
    /// 这台设备是不是走内核链路（iOS 17.0–18.7.1）。
    var kernelSupported: Bool { channel.kernelSupported }
    /// 版本与系统不对应：内核专用版装在 iOS 17/18 以外的系统上。
    /// 界面除「应用更新」外全部置灰，弹窗提示改用正式版。
    var editionMismatch: Bool {
        let major = ProcessInfo.processInfo.operatingSystemVersion.majorVersion
        return major != 17 && major != 18
    }

    /// 强制更新锁（Grace 2026-11-30 定，三条线都生效，各查各线）：
    /// 打开和每次回前台都要先联网确认版本——查到新版锁全功能、
    /// 只放行「应用更新」；查不到也锁，确认是最新版才放行。
    enum VersionGate: Equatable {
        case off                    // 预留（当前三条线都启用）
        case checking               // 正在确认版本
        case open                   // 已确认是最新版
        case lockedUpdate(String)   // 有新版（值是远端版本字样）
        case lockedUnverified       // 查不到，没确认成
    }

    @Published private(set) var versionGate: VersionGate = .checking

    /// 锁着的时候，界面除「应用更新」外全部不可操作
    /// （和版本不对应置灰同款，ContentView 共用这一个判断）。
    var forceLocked: Bool {
        switch versionGate {
        case .checking, .lockedUpdate, .lockedUnverified: return true
        case .off, .open: return false
        }
    }

    private var versionGateInFlight = false

    /// 跑一次版本确认：启动和每次回前台都跑，查的过程中界面是锁的。
    /// 查到新版顺手把下载地址备好，「应用更新」里能直接下载。
    func runVersionGate() {
        guard !versionGateInFlight else { return }
        // 已经确认是最新版后，回前台只在后台悄悄复查，不再弹确认
        // 界面；查到新版才锁，复查没连上不锁（Grace 2026-11-30 改定）。
        let silent = versionGate == .open
        versionGateInFlight = true
        if !silent { versionGate = .checking }
        GitHubUpdate.fetchLatest { [weak self] info, _ in
            guard let self else { return }
            self.versionGateInFlight = false
            guard let info else {
                if silent {
                    self.log("回前台复查版本没连上：本次打开已确认是最新版，先不锁。", .info)
                } else {
                    self.versionGate = .lockedUnverified
                    self.stopForegroundRecurrenceMonitor()
                    self.log("版本确认失败：没连上，先锁定，联网后重新检查。", .warning)
                }
                return
            }
            self.handleAnnouncement(from: info)
            let current = self.appVersionText.components(separatedBy: "(").first ?? "0.1.0"
            let remoteBuildText = info.build.map { "构建 \($0)" } ?? "构建未知"
            self.log("检测更新：\(Self.editionLabel(info)) \(info.version)（\(remoteBuildText)），当前 \(current)（构建 \(self.appBuildNumber)）", .info)
            if Self.isUpdateAvailable(info, currentVersion: current, currentBuild: self.appBuildNumber) {
                self.availableVersion = info.version
                self.availableDownloadURL = info.downloadURL
                self.updateStatus = "有新版本 \(Self.remoteVersionText(info, currentVersion: current))"
                self.versionGate = .lockedUpdate(Self.remoteVersionText(info, currentVersion: current))
                // 不是最新版，所有操作都暂停，包括守护（Grace 定）。
                self.stopForegroundRecurrenceMonitor()
            } else {
                self.versionGate = .open
                // 放行时把锁着期间停下的自动工作补上：启动补扫、
                // 守护复查和前台复发监测都恢复。
                if self.startupWorkDeferred {
                    self.startupWorkDeferred = false
                    self.runStartupWork()
                }
                if self.foregroundRecurrenceTimer == nil {
                    self.startForegroundRecurrenceMonitor()
                }
            }
        }
    }
    /// 当前目标的容器路径（异步刷新缓存，界面读这个，不在渲染时现算）。
    @Published private(set) var targetPath: String?
    /// App 排除白名单：以 Bundle ID 为唯一标识，保存在本机。
    /// 小写索引只在这里重建一次。它原来是计算属性，每次访问都现做
    /// Set(appWhitelist.keys.map { ... })：白名单页排序比较器里每比较一次要
    /// 调两次 isWhitelisted，上千个应用就是上万次比较、每次重建一个 Set，
    /// 页面因此卡顿。
    @Published var appWhitelist: [String: String] =
        UserDefaults.standard.dictionary(forKey: "ls.appWhitelist") as? [String: String] ?? [:] {
        didSet { whitelistIndex = Set(appWhitelist.keys.map { $0.lowercased() }) }
    }
    private(set) var whitelistIndex: Set<String> =
        Set((UserDefaults.standard.dictionary(forKey: "ls.appWhitelist") as? [String: String] ?? [:]).keys.map { $0.lowercased() })
    var whitelistedBundleIDs: Set<String> { whitelistIndex }
    func isWhitelisted(_ bundleID: String) -> Bool {
        let normalized = bundleID.lowercased()
        if whitelistIndex.contains(normalized) { return true }
        guard normalized.hasPrefix("group.") else { return false }
        let groupOwner = String(normalized.dropFirst(6))
        return whitelistIndex.contains {
            groupOwner == $0 || groupOwner.hasPrefix($0 + ".")
        }
    }
    func whitelistName(for bundleID: String) -> String {
        appWhitelist[bundleID.lowercased()] ?? containers.first(where: { $0.bundleID.caseInsensitiveCompare(bundleID) == .orderedSame })?.name ?? bundleID
    }
    func addToWhitelist(_ container: ContainerInfo) {
        addWhitelistBundleID(container.bundleID, displayName: container.name)
    }

    /// 已识别的主应用里的游戏（不算共享组、系统应用和自己）。
    /// 游戏一直是「勾选处理除外」的口径，跳过游戏就是整批加白名单。
    var recognizedGameApps: [ContainerInfo] {
        containers.filter {
            !$0.isGroup && $0.bundleID != Self.ownBundleID &&
            !Self.isSystemApp($0) && isMainApp($0) && $0.isGame
        }
    }

    /// 还没在白名单里的游戏。
    var skippableGameApps: [ContainerInfo] {
        recognizedGameApps.filter { !isWhitelisted($0.bundleID) }
    }

    /// 已识别的游戏是不是全部已跳过（按钮在「跳过」和「取消跳过」之间切换）。
    var allGamesSkipped: Bool {
        let games = recognizedGameApps
        return !games.isEmpty && games.allSatisfy { isWhitelisted($0.bundleID) }
    }

    /// 一键把全部游戏加进排除白名单：不扫描、不清零、不守护。
    /// 返回这次新加的数量。
    @discardableResult
    func skipAllGames() -> Int {
        let games = skippableGameApps
        guard !games.isEmpty else { return 0 }
        for game in games {
            appWhitelist[game.bundleID.lowercased()] = game.name
        }
        UserDefaults.standard.set(appWhitelist, forKey: "ls.appWhitelist")
        let keys = Set(games.map { $0.bundleID.lowercased() })
        checkedIDs = Set(checkedIDs.filter { !keys.contains($0.lowercased()) })
        scanTargets.removeAll { keys.contains($0.bundleID.lowercased()) }
        launchHackFindings.removeAll { game in
            guard let id = game.bundleID?.lowercased() else { return false }
            return keys.contains(id)
        }
        persistLaunchHackFindings()
        launchHackMarks.removeAll { mark in
            guard let id = mark.bundleID?.lowercased() else { return false }
            return keys.contains(id)
        }
        persistLaunchHackMarks()
        candidates.removeAll { keys.contains($0.bundleID.lowercased()) }
        selectedCandidatePaths = Set(selectedCandidatePaths.filter { path in
            candidates.contains { $0.id == path }
        })
        lastRecognition.removeAll { keys.contains($0.bundleID.lowercased()) }
        log("已一键跳过 \(games.count) 个游戏（加入排除白名单）", .notice)
        return games.count
    }

    /// 取消「跳过全部游戏」：只把游戏从白名单里拿掉，别的白名单应用不动。
    func unskipAllGames() {
        let keys = Set(recognizedGameApps.map { $0.bundleID.lowercased() })
        let removed = keys.filter { appWhitelist[$0] != nil }
        guard !removed.isEmpty else { return }
        for key in removed { appWhitelist.removeValue(forKey: key) }
        UserDefaults.standard.set(appWhitelist, forKey: "ls.appWhitelist")
        log("已取消跳过 \(removed.count) 个游戏，恢复按普通应用处理", .notice)
    }

    func addWhitelistBundleID(_ rawID: String, displayName: String? = nil) -> Bool {
        let bundleID = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard bundleID.range(of: "^[A-Za-z0-9-]+(\\.[A-Za-z0-9-]+)+$", options: .regularExpression) != nil else {
            alertText = "Bundle ID 格式不正确，请输入类似 com.example.app 的标识符。"
            return false
        }
        let key = bundleID.lowercased()
        appWhitelist[key] = displayName?.isEmpty == false ? displayName! : (containers.first(where: { $0.bundleID.lowercased() == key })?.name ?? bundleID)
        UserDefaults.standard.set(appWhitelist, forKey: "ls.appWhitelist")
        checkedIDs = Set(checkedIDs.filter { $0.lowercased() != key })
        scanTargets.removeAll { $0.bundleID.lowercased() == key }
        launchHackFindings.removeAll { $0.bundleID?.lowercased() == key }
        persistLaunchHackFindings()
        launchHackMarks.removeAll { $0.bundleID?.lowercased() == key }
        persistLaunchHackMarks()
        candidates.removeAll { $0.bundleID.lowercased() == key }
        selectedCandidatePaths = Set(selectedCandidatePaths.filter { path in candidates.contains { $0.id == path } })
        lastRecognition.removeAll { $0.bundleID.lowercased() == key }
        beforeSnapshots = beforeSnapshots.filter { $0.key.lowercased() != key }
        if target.bundleID.lowercased() == key {
            beforeSnapshot = nil
            afterSnapshot = nil
            splash = nil
        }
        afterSnapshots = afterSnapshots.filter { $0.key.lowercased() != key }
        log("已将应用加入排除白名单：\(appWhitelist[key] ?? bundleID)（\(bundleID)）", .notice)
        return true
    }
    func removeFromWhitelist(_ bundleID: String) {
        let key = bundleID.lowercased()
        appWhitelist.removeValue(forKey: key)
        UserDefaults.standard.set(appWhitelist, forKey: "ls.appWhitelist")
        log("已从排除白名单移除：\(bundleID)，该应用恢复正常处理", .notice)
    }
    /// 一键勾选选中的应用（批量扫描/清零的目标集）；为空时按单个目标走。
    /// 极速模式：只清除并冻结，不备份（清掉后无法还原）。
    @Published var showFastModeConfirm = false

    @Published var fastMode: Bool = UserDefaults.standard.bool(forKey: "ls.fastMode") {
        didSet { UserDefaults.standard.set(fastMode, forKey: "ls.fastMode") }
    }

    @Published var checkedIDs: Set<String> = [] {
        didSet {
            // 勾选状态跨启动保留。
            UserDefaults.standard.set(Array(checkedIDs), forKey: "ls.checkedIDs")
        }
    }

    /// 手动勾选：在应用列表里逐个勾上/取消（可勾多个）。
    func toggleChecked(_ bundleID: String) {
        if checkedIDs.contains(bundleID) {
            checkedIDs.remove(bundleID)
        } else {
            checkedIDs.insert(bundleID)
        }
        beforeSnapshots = [:]
        afterSnapshots = [:]
        candidates = []
        selectedCandidatePaths = []
        scanTargets = []
    }

    /// 一键取消全部勾选：跟逐个取消一样，勾选变了就把上次的扫描结果作废。
    /// LaunchHack 页里选中它自己的目标应用（跟主页的选中互不影响）。
    func selectLaunchHackTarget(_ container: ContainerInfo) {
        if launchHackTargetChosen, !launchHackTarget.bundleID.isEmpty,
           launchHackTarget.bundleID.caseInsensitiveCompare(container.bundleID) != .orderedSame {
            deleteLaunchHackGallerySession()
        }
        launchHackTarget = AppTarget(bundleID: container.bundleID, name: container.name)
        launchHackTargetChosen = true
        launchHackTargetPath = container.path
        launchHackUploadMessage = ""
        log("LaunchHack 目标应用切换为 \(container.name)（\(container.bundleID)）", .notice)
    }

    func clearChecked() {
        guard !checkedIDs.isEmpty else { return }
        checkedIDs = []
        beforeSnapshots = [:]
        afterSnapshots = [:]
        candidates = []
        selectedCandidatePaths = []
        scanTargets = []
    }
    /// 最近一次扫描的识别数据（供上传攒指纹库用）。
    @Published var lastRecognition: [AppRecognition] = []
    /// 最近一次扫描跳过的已冻结 0 字节文件数（去重：不重复清零、不重复备份）。
    @Published var lastScanSkippedFrozen = 0
    @Published var updateStatus = ""
    /// 「内核专用更新」开关的状态（开关只在正式版的 iOS 17/18 上
    /// 显示；内核版自己只查本线，这个值在本线用不上）。
    @Published var checkKernelUpdates = UserDefaults.standard.bool(forKey: "app.checkKernelUpdates") {
        didSet { UserDefaults.standard.set(checkKernelUpdates, forKey: "app.checkKernelUpdates") }
    }
    @Published var rulesStatus = ""
    @Published var availableVersion: String?
    /// 有新版时要弹的更新提醒（清单第 12 条的新弹窗：一句话＋取消／更新两个按钮）。
    @Published var updateAlert: UpdateAlertKind?
    /// 更新公告（清单第 20 条）：跟着本机通道的发行版走（第 88 条），
    /// 检测更新时顺带取回。未读带红点，新公告只自动弹一次，之后从主页入口看。
    @Published var announcement: Announcement?
    @Published var announcementUnread = false
    @Published var announcementPopupReady = false
    /// GitHub 最新正式版安装包的直达地址：查到新版时记下，下载时按三级顺序用。
    var availableDownloadURL: URL?
    @Published var downloadProgress: Double?
    @Published var downloadedIPA: URL?
    @Published var recipes: [Recipe] = []
    @Published var directoryGuards: [DirectoryGuard] = []
    @Published var backups: [BackupRecord] = []
    @Published var scanTargets: [TargetFile] = []

    // MARK: - 未完成扫描落盘（重开 App 不用重新扫描）

    private var pendingScanURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("LaunchShield", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("pending-scan.json")
    }

    struct PendingScanSnapshot: Codable {
        let savedAt: Date
        let targets: [TargetFile]
    }

    @Published var restoredPendingCount = 0

    func persistPendingScan() {
        guard !scanTargets.isEmpty else {
            try? FileManager.default.removeItem(at: pendingScanURL)
            return
        }
        let snapshot = PendingScanSnapshot(savedAt: Date(), targets: scanTargets)
        guard let data = try? JSONEncoder().encode(snapshot) else {
            log("待清除清单编码失败，重开 App 后需要重新扫描", .warning)
            return
        }
        do {
            try data.write(to: pendingScanURL, options: .atomic)
        } catch {
            log("待清除清单保存失败：\(error.localizedDescription)", .warning)
        }
    }

    private func loadPendingScan() {
        guard let data = try? Data(contentsOf: pendingScanURL) else { return }
        guard let snapshot = try? JSONDecoder().decode(PendingScanSnapshot.self, from: data),
              !snapshot.targets.isEmpty else {
            log("上次的待清除清单无法读取（格式或版本变化），已忽略", .warning)
            return
        }
        scanTargets = snapshot.targets
        restoredPendingCount = snapshot.targets.count
        log("已恢复上次未完成的扫描：\(snapshot.targets.count) 个待清除文件，点「继续去除」即可，不用重新扫描", .notice)
    }

    func discardPendingScan() {
        try? FileManager.default.removeItem(at: pendingScanURL)
        restoredPendingCount = 0
    }
    /// 第 95 条：路径模板命中的文件，单独收着待用户确认；确认前不进
    /// 待处理清单、不参与自动清理和守护巡查。第 97 条的结构指纹命中
    /// （viaFingerprint）、第 98 条的穿山甲索引命中（viaIndex）也并进
    /// 这同一份清单，靠文件上的标记区分。
    @Published var templateTargets: [TargetFile] = []
    /// 第 72 条：各广告商累计识别数（落盘；清零、清除扫描都不清）。
    @Published var vendorTotals: [String: Int] = [:]
    /// LaunchHack 机器按证据查出的候选：不展示给用户，只作上传数据
    /// （Grace 2026-11-21 定）；用户手动标记的另存 launchHackMarks。
    @Published var launchHackFindings: [LaunchHackCandidate] = []
    /// 用户在图片墙里手动标记的收集：跨应用保留、落盘保存，同步进
    /// 素材清单处理，上传时作规则候选（Grace 2026-11-21 定）。
    @Published var launchHackMarks: [LaunchHackCandidate] = []
    /// LaunchHack 自己的目标应用：在 LaunchHack 页内单独选，
    /// 跟主页的目标与勾选互不影响。
    @Published var launchHackTarget: AppTarget = .baidu
    @Published var launchHackTargetChosen = false
    @Published private(set) var launchHackTargetPath: String?
    @Published var launchHackUploadMessage = ""
    @Published var isUploadingLaunchHackFindings = false
    /// 合并上传（扫描识别数据 + LaunchHack 识别数据）的进度与结果提示。
    @Published var mergedUploadMessage = ""
    @Published var isUploadingMergedRecognition = false
    @Published var launchHackUploadResultUncertain = UserDefaults.standard.bool(forKey: "ls.launchHackUploadResultUncertain")
    @Published var splash: SplashResolution?
    @Published var isBusy = false
    /// 清零因为写入量停下时，弹窗只给一个「继续」入口。
    @Published var offerBudgetOverride = false

    /// 用户点「继续」：接着清剩下的文件。
    func continueAfterBudgetOverride() {
        offerBudgetOverride = false
        WriteBudget.overrideToday()
        log("点「继续」：从上次停下处接着清剩下的文件", .notice)
        if restoredPendingCount > 0 || !scanTargets.isEmpty {
            clearAllAfterScan()
        }
    }

    /// 进后台时把 MCM 容器租约放掉。长任务跨几十个容器会把租约攒起来，
    /// 挂起时仍持有容器锁，RunningBoard 会以 0xDEAD10CC 杀掉进程；批量任务
    /// 在跑时不放，那是有意的（任务需要在后台跑完）。
    func releaseContainerLeasesIfIdle() {
        guard !isBusy, !backgroundWorkActive else { return }
        channel.releaseContainerLeases()
    }
    /// 后台长任务（LaunchHack 扫描）正在跑：期间别叠自动复查/整库扫描，
    /// 免得 CPU 和内存一起顶上去。
    var backgroundWorkActive = false
    @Published var busyText = ""
    /// 真进度（清单第 22 条）：数字全部来自实际计数——有总数按
    /// 已完成/总数走条，暂时不知道总数就只报已处理数，不编百分比。
    @Published var workProgress: WorkProgress?
    @Published var fileProgress: WorkProgress?
    @Published var alertText: String? {
        didSet {
            // 更新提醒排在别的弹窗后面时先候着：当前弹窗一关，候着的
            // 更新提醒接着弹，不再被顶掉（两个检查同批完成时发生过）。
            if alertText == nil { promotePendingUpdateAlert() }
        }
    }
    /// 等当前弹窗关掉后要补弹的更新提醒（应用或规则，二选一候着）。
    private var pendingUpdateAlert: UpdateAlertKind?

    /// 弹更新提醒：正有别的弹窗占着就先候着，不互相顶掉。
    func presentUpdateAlert(_ kind: UpdateAlertKind) {
        if updateAlert == nil, alertText == nil {
            updateAlert = kind
        } else {
            pendingUpdateAlert = kind
        }
    }

    private func promotePendingUpdateAlert() {
        guard updateAlert == nil, let pending = pendingUpdateAlert else { return }
        pendingUpdateAlert = nil
        updateAlert = pending
    }

    /// 更新提醒里点了「更新」：应用就下载新版，规则就更新规则。
    func confirmUpdateAlert() {
        let kind = updateAlert
        updateAlert = nil
        switch kind {
        case .app: downloadUpdate()
        case .rules: updateRules()
        case nil: break
        }
        promotePendingUpdateAlert()
    }

    /// 更新提醒里点了「取消」：关掉，有候着的接着弹。
    func cancelUpdateAlert() {
        updateAlert = nil
        promotePendingUpdateAlert()
    }
    /// 上次跑启动提醒检查（应用＋规则）的时间；回前台补查的节流用。
    private var lastReminderCheckAt: Date?
    /// 实时检测的定时器（清单第 12 条）：应用开着时每 30 分钟查一次。
    private var reminderTimer: Timer?
    @Published var beforeSnapshot: ContainerSnapshot?
    @Published var afterSnapshot: ContainerSnapshot?
    /// Per-app snapshots for the find-ad flow, keyed by bundle ID. The scope
    /// follows the check state: every checked app, or the single target.
    @Published var beforeSnapshots: [String: ContainerSnapshot] = [:]
    @Published var afterSnapshots: [String: ContainerSnapshot] = [:]
    @Published var candidates: [DiffCandidate] = []
    @Published var selectedCandidatePaths: Set<String> = []

    private let backupManager: BackupManager
    private let work = DispatchQueue(label: "com.sociart.launchshield.work", qos: .userInitiated)
    /// 全盘扫描（iOS 26 这类系统读不到应用列表时的兜底）：底层开扫前
    /// 先发通知问界面，用户点了开始才扫；进度也经通知回来。
    struct FullScanPrompt {
        let ids: Int64
        let seconds: Double
    }
    @Published var fullScanPrompt: FullScanPrompt?
    @Published var fullScanProgress: (done: Int64, total: Int64)?
    @Published var didLoadContainers = false
    private var fullScanTotalIds: Int64 = 0

    private var didBootstrap = false
    /// 补扫防重入（进程内静态标记）：别让两轮补扫同时跑、
    /// 撞同一批文件。
    static var sweepInFlight = false
    // 文件在清零期间连续变化时短暂退避，避免重复扫描反复撞同一文件。
    private var unstableClearFailureCounts: [String: Int] = UserDefaults.standard.dictionary(forKey: "ls.unstableClearFailureCounts") as? [String: Int] ?? [:]
    private var unstableClearFailureTimes: [String: Double] = UserDefaults.standard.dictionary(forKey: "ls.unstableClearFailureTimes") as? [String: Double] ?? [:]
    private let unstableClearFailureLimit = 3
    private let unstableClearCooldown: TimeInterval = 600

    init() {
        backupManager = BackupManager(store: store)
        loadLaunchHackFindings()
        loadLaunchHackMarks()
        loadVendorTotals()
        UserDefaults.standard.removeObject(forKey: "ls.signMethod")
        signMethod = channel.signMethod
        // 实时检测（清单第 12 条）：应用开着时每 30 分钟自动查一次
        // 更新（应用＋规则），有新版马上提醒，不用等重启或切回前台。
        reminderTimer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in
            self?.runReminderChecks()
        }
        NotificationCenter.default.addObserver(forName: Notification.Name("LSFullScanConfirmRequested"),
                                               object: nil, queue: .main) { [weak self] note in
            let ids = (note.userInfo?["ids"] as? NSNumber)?.int64Value ?? 0
            let seconds = (note.userInfo?["seconds"] as? NSNumber)?.doubleValue ?? 0
            self?.fullScanTotalIds = ids
            self?.fullScanPrompt = FullScanPrompt(ids: ids, seconds: seconds)
        }
        NotificationCenter.default.addObserver(forName: Notification.Name("LSFullScanProgress"),
                                               object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            if (note.userInfo?["finished"] as? NSNumber)?.boolValue ?? false {
                self.fullScanProgress = nil
            } else {
                let done = (note.userInfo?["done"] as? NSNumber)?.int64Value ?? 0
                let total = (note.userInfo?["total"] as? NSNumber)?.int64Value ?? 0
                self.fullScanProgress = (done: done, total: total)
            }
        }
        loadPendingScan()
        checkedIDs = Set(UserDefaults.standard.stringArray(forKey: "ls.checkedIDs") ?? [])
    }

    private var longOperationTask: UIBackgroundTaskIdentifier = .invalid
    private var longOperationExpired = false

    private func beginLongOperation(_ name: String) {
        DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = true }
        longOperationExpired = false
        guard longOperationTask == .invalid else { return }
        longOperationTask = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            guard let self else { return }
            self.longOperationExpired = true
            self.log("系统要收回后台时间：\(name) 会在当前文件后停下，回来再继续", .warning)
        }
    }

    private func endLongOperation() {
        DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = false }
        if longOperationTask != .invalid {
            UIApplication.shared.endBackgroundTask(longOperationTask)
            longOperationTask = .invalid
        }
        longOperationExpired = false
    }

    /// 用户在全盘扫描确认卡上点了开始/先不：把答复递给底层等着的那条线。
    func answerFullScan(_ yes: Bool) {
        fullScanPrompt = nil
        if yes { fullScanProgress = (done: 0, total: fullScanTotalIds) }
        channel.answerFullScan(yes)
    }

    func stopFullScan() {
        channel.stopFullScan()
    }

    // MARK: - Derived values

    var channelDetail: String {
        channel.isAvailable ? "\(channel.routeName)：\(channel.groupText)" : channel.unavailableReason
    }
    var containerPath: String? { channel.containerPath(for: target.bundleID) }
    var targetContainer: ContainerInfo? { channel.container(for: target.bundleID) }

    var appVersionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(version)(\(build))"
    }

    /// 本机这份的构建号（检测更新时跟远端比同版本谁更新）。
    var appBuildNumber: Int {
        Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 1
    }

    var systemText: String {
        "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
    }

    var healthyRecipeCount: Int {
        recipes.filter { (RecipeState(rawValue: $0.lastState) ?? .unknown).isHealthy }.count
    }

    var recurredRecipeCount: Int {
        recipes.filter { RecipeState(rawValue: $0.lastState) == .recurred }.count
    }

    func targetCount(for group: String) -> Int {
        scanTargets.filter { $0.group == group }.count
    }

    /// 第 96 条：一条配方算在哪家广告商名下。新配方记了来源就用来源；
    /// 老配方没记，按路径现认：LaunchHack 本地规则 → 规则写死目录 →
    /// 模板命中的目录 → 百度网盘自营素材根；都认不出就不计入任何一行。
    func recipeGroup(of recipe: Recipe) -> String? {
        if let source = recipe.source, !source.isEmpty { return source }
        if RulesStore.containsLocalCandidate(bundleID: recipe.bundleID, relativePath: recipe.relativePath) {
            return Self.launchHackTargetGroup
        }
        let path = recipe.relativePath
        for group in RulesStore.groups {
            for directory in group.directories where path == directory || path.hasPrefix(directory + "/") {
                return group.group
            }
            for template in group.templates {
                var dir = (path as NSString).deletingLastPathComponent
                while !dir.isEmpty && dir != "." {
                    if RulesStore.templateMatches(template, directory: dir) { return group.group }
                    dir = (dir as NSString).deletingLastPathComponent
                }
            }
        }
        if recipe.bundleID == LocalADBlockRule.dynamicSplashBundleID,
           path.hasPrefix(LocalADBlockRule.splashCacheRoot + "/") {
            return "软件自营"
        }
        return nil
    }

    /// 第 96 条：主页广告商汇总，按配方现算一份总账。配方任何增减
    /// （新处理出配方、删配方、手动还原清掉）都会让这个数即时变。
    /// LaunchHack 本地规则命中的配方也算在 LaunchHack 识别名下。
    var recipeTallies: [String: Int] {
        var result: [String: Int] = [:]
        for recipe in recipes {
            guard var owner = recipeGroup(of: recipe) else { continue }
            if owner == "LaunchHack 本地规则" { owner = Self.launchHackTargetGroup }
            result[owner, default: 0] += 1
        }
        return result
    }

    /// 第 95 条：模板命中按「应用＋命中的目录」成组，界面一组一行确认。
    struct TemplateHitGroup: Identifiable {
        let bundleID: String
        let appName: String
        let group: String
        let root: String
        let files: [TargetFile]
        var id: String { bundleID + "|" + root }
        var totalSize: UInt64 { files.reduce(0) { $0 + $1.size } }
        /// 第 97 条：这组是结构指纹命中的（不是就是模板命中），卡上据此标一句。
        var isFingerprint: Bool { files.contains { $0.viaFingerprint } }
        /// 第 98 条：这组是穿山甲索引对上的，卡上据此标一句。
        var isIndex: Bool { files.contains { $0.viaIndex } }
    }

    var templateHitGroups: [TemplateHitGroup] {
        let grouped = Dictionary(grouping: templateTargets) { $0.bundleID + "|" + $0.templateRoot }
        return grouped.values.compactMap { files in
            guard let first = files.first else { return nil }
            return TemplateHitGroup(bundleID: first.bundleID, appName: first.appName,
                                    group: first.group, root: first.templateRoot, files: files)
        }.sorted { ($0.appName, $0.root) < ($1.appName, $1.root) }
    }

    /// 用户确认一组模板命中：整组并入待处理清单，之后跟普通素材一样处理。
    func includeTemplateHitGroup(_ hit: TemplateHitGroup) {
        let moving = templateTargets.filter { $0.bundleID == hit.bundleID && $0.templateRoot == hit.root }
        guard !moving.isEmpty else { return }
        templateTargets.removeAll { $0.bundleID == hit.bundleID && $0.templateRoot == hit.root }
        let existing = Set(scanTargets.map { $0.path })
        scanTargets.append(contentsOf: moving.filter { !existing.contains($0.path) })
        log("已把模板命中的 \(moving.count) 个文件加入待处理：\(hit.appName) · \(hit.root)", .notice)
    }

    // MARK: - Startup

    /// 上次会话是否在前台被中断（崩溃 / 系统重启 / 强制退出）。panic 报告
    /// 只有在内核链路激活后才读得到，这条标记至少能让日志说清「上次不是正常退出」。
    private var sessionMarkerURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return support.appendingPathComponent("LaunchShield", isDirectory: true)
            .appendingPathComponent("session.state")
    }

    private func beginSessionTracking() {
        if let data = try? Data(contentsOf: sessionMarkerURL),
           let text = String(data: data, encoding: .utf8),
           text.hasPrefix("foreground") {
            log("上次运行是在前台被中断的（没有正常退到后台）：可能是崩溃、系统重启或被强制退出。系统 panic 报告要等内核链路启动成功后才会补读。", .warning)
        }
        try? FileManager.default.createDirectory(at: sessionMarkerURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? "foreground \(Date().timeIntervalSince1970)\n".write(to: sessionMarkerURL, atomically: true, encoding: .utf8)
    }

    /// 退到后台时标记成正常结束：这时内核链路已经把 icmp6 指针恢复过，
    /// 被系统杀掉是安全的，下次启动不该再报「异常结束」。
    func markSessionClean() {
        try? "background \(Date().timeIntervalSince1970)\n".write(to: sessionMarkerURL, atomically: true, encoding: .utf8)
    }

    func bootstrap() {
        guard !didBootstrap else { return }
        didBootstrap = true

        beginSessionTracking()
        if UserDefaults.standard.bool(forKey: "ls.runSelfTest") {
            log("自检：\(BackupSelfTest.run())", .notice)
        }
        // 旧构建成功的写入也会把写前快照留在 Documents/Backups 里（现在成功即删），
        // 启动时顺手清掉两天以前的，别让它无限占空间。
        DispatchQueue.global(qos: .utility).async { wq_purge_stale_backups(2) }

        recipes = store.file.recipes
        directoryGuards = store.file.directoryGuards
        backups = store.file.backups.sorted { $0.createdAt > $1.createdAt }
        if let loadFailure = store.loadFailure {
            log("本机守护库读取失败，已阻止覆盖原数据：\(loadFailure)", .warning)
            alertText = "本机守护库无法读取。为保护原有备份和守护记录，已暂停修改相关数据；请先备份并检查 library.json。"
        }
        loadMarks()
        runReminderChecks()
        runVersionGate()
        log("LaunchShield \(appVersionText) 已启动", .info)
        log("已请求系统下次启动不使用界面快照（界面重影对策）", .info)
        log("系统 \(systemText)，设备 \(UIDevice.current.model)", .info)
        refreshKernelBootWait()
        // 上次启动可能是被内核 panic 打断的，但崩溃报告只有在沙盒逃逸之后才
        // 可读（内核链路启动前它一直在沙盒外），所以这里不读——读到它们的
        // 地方是「启动内核链路」成功之后的路径。
        firstLaunchChecks()
        recheckChannel()
    }

    /// 签名方式由应用自动识别，不再由用户手动选择。

    /// 功能门拦下一次使用时记一笔（清单第 10 条：日志要记全用户动作）。
    func noteSignGateBlocked() {
        log("签名方式未能自动识别，拦下了一次功能使用", .warning)
    }

    /// 只清理可重新生成的数据：更新 IPA、Caches 与 tmp；云端规则文件保留。
    /// 配方、备份、守护名单、用户标记和持久运行日志均属于用户数据，不碰。
    func clearCache() {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let temporary = fm.temporaryDirectory
        var freed: Int64 = 0
        var removed: [String] = []

        func sizeOfItem(at url: URL) -> Int64 {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { return 0 }
            if values?.isDirectory == true {
                let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey, .isSymbolicLinkKey])
                var total: Int64 = 0
                while let child = enumerator?.nextObject() as? URL {
                    let childValues = try? child.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey])
                    if childValues?.isSymbolicLink == true {
                        enumerator?.skipDescendants()
                    } else if childValues?.isDirectory != true {
                        total += Int64(childValues?.fileSize ?? 0)
                    }
                }
                return total
            }
            return Int64(values?.fileSize ?? 0)
        }

        func removeItem(_ url: URL, label: String) {
            guard fm.fileExists(atPath: url.path) else { return }
            let size = sizeOfItem(at: url)
            do {
                try fm.removeItem(at: url)
                freed += size
                removed.append(label)
            } catch {
                log("缓存清理失败：\(label)，\(error.localizedDescription)", .warning)
            }
        }

        let updateIPA = downloadedIPA ?? docs.appendingPathComponent("LaunchShield-新版.ipa")
        if updateIPA.standardizedFileURL.path.hasPrefix(docs.standardizedFileURL.path + "/"), updateIPA.pathExtension.lowercased() == "ipa" {
            removeItem(updateIPA, label: "更新下载的 IPA")
        }

        // Caches 中只放可重建数据：扫描索引、缩略图、识别/目录缓存等。
        // 清空其内容但保留目录本身，避免影响后续写入。
        if let children = try? fm.contentsOfDirectory(at: caches, includingPropertiesForKeys: nil) {
            for child in children {
                // 全盘扫描记录不清：清掉又要重扫，代价太大（Grace 定）。
                if child.lastPathComponent == "wq-container-scan.plist" { continue }
                removeItem(child, label: "应用缓存")
            }
        }

        // tmp 仅用于解压和处理中间文件；不清理 Documents/Application Support。
        if downloadProgress == nil {
            if let children = try? fm.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil) {
                for child in children {
                    removeItem(child, label: "临时文件")
                }
            }
        } else {
            log("缓存清理：检测到更新正在下载，暂时跳过临时目录", .notice)
        }

        if removed.contains("更新下载的 IPA") || downloadedIPA != nil { downloadedIPA = nil }

        if removed.isEmpty {
            alertText = "没有可清的缓存。"
            log("清除缓存：没有可清的东西", .info)
        } else {
            let sizeText = freed >= 1_000_000
                ? String(format: "约 %.1f MB", Double(freed) / 1_000_000)
                : "\(max(1, Int(freed) / 1000)) KB"
            alertText = "缓存清完了：\(Array(Set(removed)).joined(separator: "、"))，一共腾出 \(sizeText)。"
            log("清除缓存：\(Array(Set(removed)).joined(separator: "、"))，腾出 \(freed) 字节", .success)
        }
    }

    /// 存储盘点（日志页「存储盘点」按钮，2026-12-09 Grace 定：手动
    /// 点、带真进度条、完成有弹窗）：先快数一遍总文件数当进度分母，
    /// 再逐个容器一次遍历量大小——子项和再下一层都按路径归组，不
    /// 重复遍历。通道快照库（Documents/Backups 与 AppBackups）的
    /// unit 带文件夹时间单列。结果逐项写进运行日志，完成弹窗报
    /// Documents 总数和快照库大小。只读，不动任何文件。构建 3 的
    /// 启动自动盘点就此撤掉，改由这个按钮触发。
    func startStorageInventory(completion: @escaping (_ icon: String, _ title: String, _ message: String) -> Void) {
        guard !isBusy else { return }
        isBusy = true
        busyText = "正在盘点存储…"
        workProgress = WorkProgress(label: "正在盘点存储", done: 0, total: nil,
                                    detail: "正在数文件总数…")
        DispatchQueue.global(qos: .utility).async {
            let fm = FileManager.default
            var roots: [(label: String, url: URL)] = []
            if let u = fm.urls(for: .documentDirectory, in: .userDomainMask).first { roots.append(("Documents", u)) }
            if let u = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first { roots.append(("Application Support", u)) }
            if let u = fm.urls(for: .cachesDirectory, in: .userDomainMask).first { roots.append(("Caches", u)) }
            roots.append(("临时目录", fm.temporaryDirectory))
            if let gid = self.channel.groupID, let u = fm.containerURL(forSecurityApplicationGroupIdentifier: gid) {
                roots.append(("共享组容器", u))
            }
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .totalFileAllocatedSizeKey, .isSymbolicLinkKey]
            func fmt(_ v: Int64) -> String { Format.bytes(UInt64(max(0, v))) }
            // 第一遍只数文件个数（不取大小，快得多），当进度分母。
            var totalFiles = 0
            var countedReport = 0
            for root in roots {
                let e = fm.enumerator(at: root.url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                while let child = e?.nextObject() as? URL {
                    let v = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    if v?.isSymbolicLink == true { e?.skipDescendants() }
                    else if v?.isDirectory != true {
                        totalFiles += 1
                        if totalFiles - countedReport >= 2000 {
                            countedReport = totalFiles
                            let c = totalFiles
                            DispatchQueue.main.async {
                                self.workProgress = WorkProgress(label: "正在盘点存储", done: c, total: nil,
                                                                 detail: "正在数文件总数…")
                            }
                        }
                    }
                }
            }
            DispatchQueue.main.async {
                self.workProgress = WorkProgress(label: "正在盘点存储", done: 0, total: totalFiles,
                                                 detail: "共 \(totalFiles) 个文件")
            }
            var doneFiles = 0
            var lastReported = 0
            var docsTotal: Int64 = 0
            var backupsLine = ""
            let timeFmt = DateFormatter()
            timeFmt.dateFormat = "yyyy-MM-dd HH:mm"
            for root in roots {
                var totalAllocated: Int64 = 0
                var totalLogical: Int64 = 0
                var perChild: [String: (allocated: Int64, files: Int)] = [:]
                var perGrand: [String: [String: (allocated: Int64, files: Int)]] = [:]
                let e = fm.enumerator(at: root.url, includingPropertiesForKeys: keys)
                while let child = e?.nextObject() as? URL {
                    let v = try? child.resourceValues(forKeys: Set(keys))
                    if v?.isSymbolicLink == true { e?.skipDescendants(); continue }
                    if v?.isDirectory == true { continue }
                    let allocated = Int64(v?.totalFileAllocatedSize ?? v?.fileSize ?? 0)
                    totalAllocated += allocated
                    totalLogical += Int64(v?.fileSize ?? 0)
                    doneFiles += 1
                    // 相对路径按路径组件锚定根目录的末组件算：字符串
                    // 前缀裁剪在真机上会错位（容器 URL 与枚举出的子
                    // 路径写法不完全一致，构建 6 首跑把子项名裁成了
                    // 「cuments」这类残名，unit 名单也跟着错位）。
                    let comps = child.pathComponents
                    let parts: [String]
                    if let idx = comps.firstIndex(of: root.url.lastPathComponent), idx + 1 < comps.count {
                        parts = Array(comps[(idx + 1)...])
                    } else {
                        parts = []
                    }
                    if let first = parts.first {
                        let name = String(first)
                        var c = perChild[name] ?? (allocated: 0, files: 0)
                        c.allocated += allocated; c.files += 1
                        perChild[name] = c
                        if parts.count > 1 {
                            let gname = String(parts[1])
                            var g = perGrand[name] ?? [:]
                            var ge = g[gname] ?? (allocated: 0, files: 0)
                            ge.allocated += allocated; ge.files += 1
                            g[gname] = ge
                            perGrand[name] = g
                        }
                    }
                    if doneFiles - lastReported >= 1000 {
                        lastReported = doneFiles
                        let d = doneFiles
                        let label = root.label
                        DispatchQueue.main.async {
                            self.workProgress = WorkProgress(label: "正在盘点存储", done: d, total: totalFiles,
                                                             detail: "正在量 \(label)")
                        }
                    }
                }
                if root.label == "Documents" { docsTotal = totalAllocated }
                self.log("存储盘点：\(root.label) 共 \(fmt(totalAllocated))（逻辑 \(fmt(totalLogical))）", .info)
                for (name, size) in perChild.sorted(by: { $0.value.allocated > $1.value.allocated }).prefix(12) where size.allocated > 0 {
                    self.log("存储盘点：\(root.label)/\(name) \(fmt(size.allocated))（\(size.files) 个文件）", .info)
                    if root.label == "Documents", name == "Backups", let b = perChild["Backups"] {
                        backupsLine = "通道快照库 Backups 占 \(fmt(b.allocated))（\(b.files) 个文件）。"
                    }
                    if size.allocated > 20_000_000, let grands = perGrand[name] {
                        for (gname, gsize) in grands.sorted(by: { $0.value.allocated > $1.value.allocated }).prefix(30) where gsize.allocated > 0 {
                            var line = "存储盘点：\(root.label)/\(name)/\(gname) \(fmt(gsize.allocated))（\(gsize.files) 个文件"
                            if root.label == "Documents", name == "Backups" || name == "AppBackups" {
                                let unitPath = root.url.appendingPathComponent(name).appendingPathComponent(gname).path
                                if let mtime = (try? fm.attributesOfItem(atPath: unitPath))?[.modificationDate] as? Date {
                                    line += "，文件夹时间 \(timeFmt.string(from: mtime))"
                                }
                            }
                            self.log(line + "）", .info)
                        }
                    }
                }
            }
            self.log("存储盘点完成", .success)
            DispatchQueue.main.async {
                // 先把条打满停一拍再撤：不然最后一格永远看不见，
                // 条像是没走完就消失了（Grace 2026-12-09 要求显示完整）。
                self.workProgress = WorkProgress(label: "正在盘点存储", done: totalFiles, total: totalFiles,
                                                 detail: "盘点完成")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                    self.isBusy = false
                    self.busyText = ""
                    self.workProgress = nil
                    completion("checkmark.circle", "盘点完成",
                               "Documents 共 \(fmt(docsTotal))。\(backupsLine)明细已写进运行日志，导出就能看。")
                }
            }
        }
    }

    /// 通道发现放到后台：界面先出来，就绪后再补上容器、配方复查和启动补扫。
    /// 签名方式由底层读取签名配置自动识别。
    func recheckChannel() {
        work.async {
            let detectedMethod = self.channel.signMethod
            let ok = self.channel.isAvailable
            let route = self.channel.routeDetail
            let group = self.channel.groupText
            DispatchQueue.main.async {
                self.signMethod = detectedMethod
                self.channelReady = ok
                self.channelChecking = false
                self.log("访问路线：\(route)", .info)
                if ok {
                    self.log("文件通道就绪（\(self.channel.routeName)），\(group)", .success)
                } else if self.channel.kernelSupported {
                    // iOS 17/18 还没启动内核链路是正常状态，不当成故障提醒。
                    self.log(self.channel.unavailableReason, .info)
                } else {
                    self.log(self.channel.unavailableReason, .warning)
                }
                if self.channel.kernelActive {
                    self.kernelState = .active
                }
                guard ok else { return }
                self.refreshTargetPath()
                if self.forceLocked {
                    // 强制更新锁：版本没确认放行之前，启动补扫
                    // 和守护复查都先停着，放行时在版本确认那边补跑。
                    self.startupWorkDeferred = true
                    self.log("版本还没确认是最新版，启动补扫和守护复查先暂停。", .info)
                } else {
                    self.runStartupWork()
                }
            }
        }
    }

    private var startupWorkDeferred = false

    /// 启动时自动跑的一轮：刷新容器后补扫一遍，再复查配方守护。
    private func runStartupWork() {
        refreshContainers {
            self.work.async { self.sweepAdDirectories(reason: "启动补扫") }
        }
        checkRecipes(silent: true)
    }

    /// 刚重启完还剩多少秒才能启动内核链路（0 = 现在就能启动）。
    /// 内核链路要接 512 MB 常驻窗口和两万多个套接字，上一轮留下的页和
    /// 套接字还没回收完就再起一轮，基本会立刻把整机打崩（实测日志里
    /// 重启后 60 秒内点的 7 次有 6 次在 3 秒内死）。所以先等一会儿。
    @Published private(set) var kernelBootWait: Int = 0
    private var kernelBootTimer: Timer?

    var kernelBootWaitSeconds: Int { kernelBootWait }

    /// Recomputes the boot wait and keeps a 1 s timer alive while it counts
    /// down, so the button enables itself the moment the device is ready
    /// instead of waiting for some other state change.
    func refreshKernelBootWait() {
        let wait = channel.kernelSupported ? Int(wq_kernel_boot_wait_seconds()) : 0
        if wait != kernelBootWait { kernelBootWait = wait }
        guard wait > 0 else {
            kernelBootTimer?.invalidate()
            kernelBootTimer = nil
            return
        }
        guard kernelBootTimer == nil else { return }
        kernelBootTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshKernelBootWait()
        }
    }

    private var kernelStartWatchdog: Timer?

    /// 「一直在启动」是用户唯一能看到的失败形态：启动是同步的，卡住时界面
    /// 只会停在这个状态上，没有任何提示。这里只是把等待时间说出来，不改状态
    /// （真正跑完时下面会自己覆盖）。
    private func startKernelWatchdog() {
        kernelStartWatchdog?.invalidate()
        let started = Date()
        kernelStartWatchdog = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            let minutes = Int(Date().timeIntervalSince(started) / 60)
            guard minutes >= 1 else { return }
            self.log("内核链路仍在处理：已 \(minutes) 分钟（通常 1–3 分钟）", .warning)
            if minutes >= 5 {
                self.alertText = "内核链路已经跑了 \(minutes) 分钟还没结束，这次很可能没成功。可以先等一会儿；如果一直没变化，强制退出应用、重启后再点一次「启动内核链路」。"
            }
        }
    }

    private func stopKernelWatchdog() {
        kernelStartWatchdog?.invalidate()
        kernelStartWatchdog = nil
    }

    /// iOS 17/18：启动内核链路。通常要跑 1–3 分钟，失败时应用可能重启，
    /// 所以只在用户点按时跑，不在启动时自动跑。
    func startKernel() {
        guard channel.kernelSupported else { return }
        guard kernelState != .running, kernelState != .active else { return }
        // 刚重启完就点：不是故障，是设备还没缓过来，等一会儿再点。
        refreshKernelBootWait()
        let wait = kernelBootWait
        if wait > 0 {
            log("内核链路：刚重启 \(wait) 秒后才能启动，这次没有执行", .warning)
            alertText = "手机刚重启完，内核链路要等 \(wait) 秒再启动。"
                + "上一轮留下的内存和套接字还没回收完，这时候点大概率会立刻重启一次——这不是故障，等一会儿就好。"
            return
        }
        kernelState = .running
        log("内核链路：开始启动，通常要 1–3 分钟，期间请保持应用在前台", .notice)
        startKernelWatchdog()
        work.async {
            let ok = self.channel.startKernel()
            DispatchQueue.main.async {
                self.stopKernelWatchdog()
                self.kernelState = ok ? .active : .failed
                guard ok else {
                    self.channelChecking = false
                    self.channelReady = false
                    // 内核链路是「竞争型」内核漏洞利用，本身就有概率失败，
                    // 失败的样子是手机重启一次。把它说清楚，避免被当成 bug。
                    let wait = wq_kernel_boot_wait_seconds()
                    self.log("内核链路没启动成功：不是故障，重启应用/手机后再点一次", .warning)
                    if wait > 0 {
                        self.alertText = "这次内核链路没起来——不是 bug。"
                            + "这类内核链路本身就是概率性的，大约一半能成功；失败时手机会重启一次。"
                            + "现在手机刚重启完，请再等 \(wait) 秒，然后重新打开应用点一次「启动内核链路」。"
                    } else {
                        self.alertText = "这次内核链路没起来——不是 bug。"
                            + "这类内核链路本身就是概率性的，大约一半能成功；失败时手机会重启一次。"
                            + "重启后等两分钟，重新打开应用再点一次「启动内核链路」，通常第二次就能过。"
                    }
                    return
                }
                self.log("内核链路已就绪：沙箱已放开，所有功能可用", .success)
                // 走一遍正常的通道就绪流程：列应用、复查配方。
                self.recheckChannel()
            }
        }
    }

    /// 首次打开检查联网：靠真发一次请求探明（顺带触发系统的数据
    /// 权限弹窗），结果写进日志。
    private func firstLaunchChecks() {
        let key = "app.didFirstLaunchChecks"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            GitHubUpdate.fetchLatest { info, _ in
                self?.log(info != nil ? "首次检查：联网正常" : "首次检查：暂时连不上服务器，上传、更新规则和检查更新需要联网",
                          .info)
            }
            self?.log("首次打开：已检查联网", .info)
        }
    }

    func refreshTargetPath() {
        let bundleID = target.bundleID
        work.async {
            let path = self.channel.containerPath(for: bundleID)
            DispatchQueue.main.async {
                if self.target.bundleID == bundleID {
                    self.targetPath = path
                }
            }
        }
    }

    func refresh() {
        refreshContainers()
        checkRecipes()
    }

    // MARK: - 前台实时检测复发（第 76 条）

    private var foregroundRecurrenceTimer: Timer?

    /// App 在前台时启动：先静默复查一次，之后每 5 秒复查
    /// 一次已冻结文件的状态，哪个文件又变大了，复发计数和
    /// 主页「一键冻结已复发」按钮立刻跟着变，不用重扫、
    /// 不用重开 App。忙着处理文件时跳过这一轮，不打架。
    func startForegroundRecurrenceMonitor() {
        // 强制更新锁着的时候守护也暂停，监测不启动。
        guard !forceLocked else { return }
        stopForegroundRecurrenceMonitor()
        checkRecipes(silent: true)
        let timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, !self.isBusy, !self.backgroundWorkActive else { return }
            self.checkRecipes(silent: true)
        }
        foregroundRecurrenceTimer = timer
    }

    func stopForegroundRecurrenceMonitor() {
        foregroundRecurrenceTimer?.invalidate()
        foregroundRecurrenceTimer = nil
    }

    func dismissAlert() {
        alertText = nil
    }

    // MARK: - Logging

    func log(_ message: String, _ level: LogLevel = .info) {
        logs.add(message, level: level)
    }

    func exportLogText() -> String {
        var text = logs.exportText(header: [
            "LaunchShield 运行日志",
            "应用版本：\(appVersionText)",
            "系统版本：\(systemText)",
            "设备：\(UIDevice.current.model)",
            "访问路线：\(channel.routeDetail)",
            "签名方式：\(signMethod == "cert" ? "证书签名（自动识别）" : (signMethod == "livecontainer" ? "LiveContainer（自动识别）" : (signMethod == "free" ? "免费 ID 签名（自动识别）" : "无法识别")))",
            "共享组：\(channel.groupText)",
            "导出时间：\(Format.fullDate(Date()))"
        ])
        // The channel layer keeps its own detailed log (wq_log); include it so
        // a failure inside the machinery is visible in the export.
        let accessLog = wq_log_text()
        if !accessLog.isEmpty {
            text += "\n\n———— 底层通道日志 ————\n" + accessLog
        }
        return text
    }

    /// 素材清单里 LaunchHack 结果的分组名（清单第 33 条）。
    static let launchHackTargetGroup = "LaunchHack 识别"

    /// 将 LaunchHack 的扫描结果交回主界面。这里只同步识别证据，不执行文件修改。
    /// 内容没变时不重复落盘、不重复记日志（主页与 LaunchHack 双向同步防循环）。
    func syncLaunchHackFindings(_ findings: [LaunchHackCandidate]) {
        let filtered = findings.filter { candidate in
            guard let bundleID = candidate.bundleID else { return true }
            return !isWhitelisted(bundleID)
        }
        let newFindings = Array(filtered.prefix(500))
        if newFindings != launchHackFindings {
            launchHackFindings = newFindings
            persistLaunchHackFindings()
            if !filtered.isEmpty {
                log("LaunchHack 识别结果已同步到主界面：\(filtered.count) 项", .success)
            }
        }
        refreshLaunchHackTargets()
    }

    /// 把用户手动标记同步进素材清单（清单第 33/42 条）：未冻结、
    /// 容器还找得到、规则扫描没列过的，转成待处理素材，走主页统一的
    /// 清零/冻结流程；素材清单不随切换应用清零，标记跨应用保留。
    func refreshLaunchHackTargets() {
        scanTargets.removeAll { $0.group == Self.launchHackTargetGroup }
        let existingPaths = Set(scanTargets.map { $0.path })
        var additions: [TargetFile] = []
        for candidate in launchHackMarks {
            guard let bundleID = candidate.bundleID, !candidate.isFrozen else { continue }
            let root: String?
            if let groupID = candidate.groupID {
                root = groupContainers.first { $0.bundleID.caseInsensitiveCompare(groupID) == .orderedSame }?.path
            } else {
                root = channel.containerPath(for: bundleID)
            }
            guard let root else { continue }
            let fullPath = root + "/" + candidate.relativePath
            guard !channel.isImmutable(fullPath) else { continue }
            guard let item = channel.item(at: fullPath), !item.isSymlink else { continue }
            if item.isDirectory {
                // 第 69 条：成套素材（Lottie/网页包）的标记指向
                // 文件夹本身，同步时把夹里的文件逐个展开成待处理
                // 素材；处理时整夹冻结的口径照旧。
                guard let walked = try? channel.walkFiles(at: fullPath, limit: 200) else { continue }
                for sub in walked where !sub.isDirectory && !sub.isSymlink {
                    guard !existingPaths.contains(sub.path), !channel.isImmutable(sub.path) else { continue }
                    let suffix = sub.path.hasPrefix(fullPath + "/")
                        ? String(sub.path.dropFirst(fullPath.count + 1)) : sub.name
                    additions.append(TargetFile(path: sub.path,
                                                relativePath: candidate.relativePath + "/" + suffix,
                                                group: Self.launchHackTargetGroup,
                                                note: "LaunchHack 手动标记（整套）",
                                                size: sub.size,
                                                isSmallConfig: false,
                                                bundleID: bundleID,
                                                appName: candidate.appName))
                }
                continue
            }
            guard !existingPaths.contains(fullPath) else { continue }
            additions.append(TargetFile(path: fullPath,
                                        relativePath: candidate.relativePath,
                                        group: Self.launchHackTargetGroup,
                                        note: "LaunchHack 手动标记",
                                        size: item.size,
                                        isSmallConfig: false,
                                        bundleID: bundleID,
                                        appName: candidate.appName))
        }
        if !additions.isEmpty {
            scanTargets.append(contentsOf: additions)
        }
    }

    // MARK: - LaunchHack 识别结果落盘

    private var launchHackFindingsURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("LaunchShield", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("launchhack-findings.json")
    }

    /// 识别结果存到本机，应用重启后还在；预览图不落盘（体积大、非必需）。
    func persistLaunchHackFindings() {
        let stored = launchHackFindings.map { candidate in
            LaunchHackCandidate(bundleID: candidate.bundleID,
                                groupID: candidate.groupID,
                                appName: candidate.appName,
                                relativePath: candidate.relativePath,
                                size: candidate.size,
                                modifiedAt: candidate.modifiedAt,
                                md5: candidate.md5,
                                isFrozen: candidate.isFrozen,
                                score: candidate.score,
                                evidence: candidate.evidence,
                                mediaDetails: candidate.mediaDetails,
                                previewData: nil)
        }
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? data.write(to: launchHackFindingsURL, options: [.atomic])
    }

    private func loadLaunchHackFindings() {
        guard let data = try? Data(contentsOf: launchHackFindingsURL),
              let decoded = try? JSONDecoder().decode([LaunchHackCandidate].self, from: data) else { return }
        launchHackFindings = Array(decoded.prefix(500))
    }

    // MARK: - LaunchHack 手动标记收集（落盘、跨应用保留）

    private var launchHackMarksURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("LaunchShield", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("launchhack-marks.json")
    }

    func persistLaunchHackMarks() {
        let stored = launchHackMarks.map { candidate in
            LaunchHackCandidate(bundleID: candidate.bundleID,
                                groupID: candidate.groupID,
                                appName: candidate.appName,
                                relativePath: candidate.relativePath,
                                size: candidate.size,
                                modifiedAt: candidate.modifiedAt,
                                md5: candidate.md5,
                                isFrozen: candidate.isFrozen,
                                score: candidate.score,
                                evidence: candidate.evidence,
                                mediaDetails: candidate.mediaDetails,
                                previewData: nil)
        }
        guard let data = try? JSONEncoder().encode(stored) else { return }
        try? data.write(to: launchHackMarksURL, options: [.atomic])
    }

    private func loadLaunchHackMarks() {
        guard let data = try? Data(contentsOf: launchHackMarksURL),
              let decoded = try? JSONDecoder().decode([LaunchHackCandidate].self, from: data) else { return }
        launchHackMarks = Array(decoded.prefix(500))
    }

    // MARK: - 广告商识别总数（第 72 条建、第 80 条改口径）

    private var vendorTotalsURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = base.appendingPathComponent("LaunchShield", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("vendor-totals.json")
    }

    private func loadVendorTotals() {
        guard let data = try? Data(contentsOf: vendorTotalsURL),
              let decoded = try? JSONDecoder().decode([String: Int].self, from: data) else { return }
        vendorTotals = decoded
    }

    private func persistVendorTotals() {
        guard let data = try? JSONEncoder().encode(vendorTotals) else { return }
        try? data.write(to: vendorTotalsURL, options: [.atomic])
    }

    /// 第 80 条：不累计。每次扫描完成后，把这次
    /// 识别到的按广告商总计、整表替换——每个类型显示的是
    /// 最近一次扫描的总数，再扫一次就换新数，绝不叠加。
    func replaceVendorTotals(from targets: [TargetFile]) {
        var totals: [String: Int] = [:]
        for (group, groupTargets) in Dictionary(grouping: targets, by: { $0.group }) {
            totals[group] = groupTargets.count
        }
        vendorTotals = totals
        persistVendorTotals()
    }

    /// 图片墙里新标记一张：收进标记收集、落盘、同步素材清单。
    func addLaunchHackMark(_ candidate: LaunchHackCandidate) {
        if let bundleID = candidate.bundleID, isWhitelisted(bundleID) { return }
        guard !launchHackMarks.contains(where: { $0.id == candidate.id }) else { return }
        launchHackMarks.append(candidate)
        persistLaunchHackMarks()
        refreshLaunchHackTargets()
        log("LaunchHack 手动标记已收集：\(candidate.appName) \(candidate.relativePath)", .success)
    }

    /// 第 82 条：取消标记。按应用＋容器＋相对路径把这条标记
    /// 从收集里删掉、落盘，再按剩下的标记重建素材清单——
    /// 主页那边同步的那条随之撤掉。成套标记存的是文件夹
    /// 路径，删掉它整套展开的目标一并消失。
    func removeLaunchHackMark(bundleID: String?, groupID: String?, relativePath: String) {
        let before = launchHackMarks.count
        launchHackMarks.removeAll {
            $0.bundleID?.caseInsensitiveCompare(bundleID ?? "") == .orderedSame
                && $0.groupID?.caseInsensitiveCompare(groupID ?? "") == .orderedSame
                && $0.relativePath == relativePath
        }
        guard launchHackMarks.count != before else { return }
        persistLaunchHackMarks()
        refreshLaunchHackTargets()
        log("LaunchHack 已取消标记：\(relativePath)", .info)
    }

    /// 识别数据上传由 LaunchHack 页发起（主页入口已随广告检测结果
    /// 整块移除）；上传内容为机器候选与手动标记的合并。
    func uploadLaunchHackRecognition(completion: ((Bool) -> Void)? = nil) {
        guard !isUploadingLaunchHackFindings else { completion?(false); return }
        // 上传内容 = 机器识别的（不展示）＋用户手动标记的，去重合并。
        let uploadCandidates = launchHackFindings + launchHackMarks.filter { mark in
            !launchHackFindings.contains { $0.id == mark.id }
        }
        guard !uploadCandidates.isEmpty else {
            launchHackUploadMessage = "没有可上传的识别数据。"
            completion?(false)
            return
        }
        let records: [[String: Any]] = uploadCandidates.map { candidate -> [String: Any] in
            let record: [String: Any] = [
                "bundleID": candidate.bundleID as Any? ?? NSNull(),
                "groupID": candidate.groupID as Any? ?? NSNull(),
                "appName": candidate.appName,
                "relativePath": candidate.relativePath,
                "size": candidate.size,
                "modifiedAt": ISO8601DateFormatter().string(from: candidate.modifiedAt),
                "md5": candidate.md5 as Any? ?? NSNull(),
                "isFrozen": candidate.isFrozen,
                "priorityScore": candidate.score,
                "evidence": candidate.evidence.map { LaunchHackContentAnalyzer.displayURLs(in: $0) },
                "mediaDetails": candidate.mediaDetails as Any? ?? NSNull()
            ]
            return record
        }
        let payload: [String: Any] = [
            "schemaVersion": 1,
            "uploadedAt": ISO8601DateFormatter().string(from: Date()),
            "source": "LaunchHack",
            "records": records
        ]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            launchHackUploadMessage = "识别数据序列化失败，未上传。"
            completion?(false)
            return
        }
        isUploadingLaunchHackFindings = true
        launchHackUploadMessage = "正在上传识别元数据…"
        CollectUploader.upload(kind: "launchhack-recognition",
                               contentType: "application/json",
                               body: data) { [weak self] success, message in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isUploadingLaunchHackFindings = false
                self.launchHackUploadResultUncertain = !success
                UserDefaults.standard.set(!success, forKey: "ls.launchHackUploadResultUncertain")
                self.launchHackUploadMessage = success
                    ? "识别数据上传成功（\(records.count) 项）。"
                    : "上传结果未确认：\(message)。服务器可能已经收到数据；请先核对服务器记录，再决定是否重试。"
                completion?(success)
            }
        }
    }

    /// 合并上传：现有的识别数据一次传完——有 LaunchHack 检测结果传检测结果，
    /// 有扫描结果传扫描识别数据，两份都有就先后都传，最后给一句汇总。
    func uploadAllRecognitionData() {
        guard !isUploadingMergedRecognition else { return }
        let findingsCount = launchHackFindings.count
            + launchHackMarks.filter { mark in !launchHackFindings.contains { $0.id == mark.id } }.count
        let hasFindings = findingsCount > 0
        let hasScan = !lastRecognition.isEmpty
        guard hasFindings || hasScan else {
            alertText = "还没有可上传的数据：先做一次扫描，或用 LaunchHack 完成一次广告检测。"
            return
        }
        isUploadingMergedRecognition = true
        mergedUploadMessage = "正在上传…"
        var succeeded: [String] = []
        var failed: [String] = []
        func finish() {
            isUploadingMergedRecognition = false
            var parts: [String] = []
            if !succeeded.isEmpty { parts.append("已上传：" + succeeded.joined(separator: "、")) }
            if !failed.isEmpty { parts.append("失败：" + failed.joined(separator: "、")) }
            mergedUploadMessage = parts.joined(separator: "；")
            log("合并上传识别数据：\(mergedUploadMessage)", failed.isEmpty ? .success : .warning)
        }
        func runConfigPart() {
            uploadConfigSnapshot { ok, count in
                if let ok {
                    if ok { succeeded.append("配置文件快照（\(count) 个文件）") } else { failed.append("配置文件快照") }
                }
                finish()
            }
        }
        func runScanPart() {
            guard hasScan else { runConfigPart(); return }
            uploadRecognition(stillSeesAds: false, reportWithAlert: false) { ok in
                if ok { succeeded.append("扫描识别数据") } else { failed.append("扫描识别数据") }
                runConfigPart()
            }
        }
        if hasFindings {
            uploadLaunchHackRecognition { ok in
                if ok { succeeded.append("LaunchHack 识别数据（\(findingsCount) 项）") } else { failed.append("LaunchHack 识别数据") }
                runScanPart()
            }
        } else {
            runScanPart()
        }
    }

    /// 配置文件快照（配置线第一步）：把目标应用容器里的小配置文件
    /// 原文随识别数据一并上传到收集箱，供离线逐个读、认各家开屏
    /// 开关。只读不写；只收文本类配置（plist/json/xml/cfg/ini）、
    /// 名字带 splash 的文件、以及广告 SDK 目录下的小数据库/数据
    /// 文件；单个 ≤256 KB、最多 400 个、内容合计 ≤4 MB。
    /// completion 的 Bool 为 nil 表示本轮跳过（没选目标应用，或
    /// 一个候选文件都没有）；false 是真上传失败。
    func uploadConfigSnapshot(completion: @escaping (Bool?, Int) -> Void) {
        guard targetChosen, !target.bundleID.isEmpty else { completion(nil, 0); return }
        let targetID = target.bundleID
        let appName = target.name
        var roots: [(rootPath: String, groupID: String?)] = []
        if let app = containers.first(where: { !$0.isGroup && $0.bundleID.caseInsensitiveCompare(targetID) == .orderedSame })
            ?? channel.container(for: targetID) {
            roots.append((app.path, nil))
        }
        for group in associatedGroups(for: targetID) where !group.path.isEmpty {
            roots.append((group.path, group.bundleID))
        }
        var seenRoots = Set<String>()
        roots = roots.filter { seenRoots.insert($0.rootPath).inserted }
        guard !roots.isEmpty else { completion(nil, 0); return }
        let channel = self.channel
        work.async {
            let markers = ["splash", "csj", "gdt", "beizi", "qumeng", "nad",
                           "ubix", "meishu", "buadsdk", "msadsdk", "vungle",
                           "admob", "config"]
            func isCandidate(_ file: FileItem) -> Bool {
                guard !file.isDirectory, !file.isSymlink,
                      file.size >= 1, file.size <= 262_144 else { return false }
                let lower = file.path.lowercased()
                let ext = (file.path as NSString).pathExtension.lowercased()
                if ["plist", "json", "xml", "cfg", "ini"].contains(ext) { return true }
                if lower.contains("splash") || lower.contains("settings") { return true }
                if ["sqlite", "db", "data"].contains(ext) {
                    return markers.contains { lower.contains($0) }
                }
                // 没有后缀名的 SDK 文件也要收：穿山甲的真设置
                // 文件 csj_settings_new（169 KB、无后缀）第一版
                // 筛选漏了它——路径带 SDK 标记就收。
                if ext.isEmpty {
                    return markers.contains { lower.contains($0) }
                }
                return false
            }
            var picked: [(file: FileItem, groupID: String?, root: String)] = []
            for root in roots {
                guard let files = try? channel.walkFiles(at: root.rootPath, limit: 16000,
                    skipDirNames: [".Trash", "Recently Deleted"],
                    skipDirSubstrings: PersonalMedia.personalDirectorySubstrings,
                    skipAccountDirs: true) else { continue }
                for file in files where isCandidate(file) {
                    picked.append((file, root.groupID, root.rootPath))
                }
            }
            // 带广告标记的路径优先，其次按修改时间倒序——超额时保住
            // 最相关的那批。
            func markerHit(_ entry: (file: FileItem, groupID: String?, root: String)) -> Int {
                let lower = entry.file.path.lowercased()
                return markers.contains { lower.contains($0) } ? 1 : 0
            }
            picked.sort {
                let aHit = markerHit($0), bHit = markerHit($1)
                if aHit != bHit { return aHit > bHit }
                return $0.file.modified > $1.file.modified
            }
            var records: [[String: Any]] = []
            var totalBytes = 0
            let formatter = ISO8601DateFormatter()
            for entry in picked {
                if records.count >= 400 || totalBytes >= 4_000_000 { break }
                guard let data = try? channel.read(entry.file.path, maxBytes: 262_144) else { continue }
                totalBytes += data.count
                let relative = entry.file.path.hasPrefix(entry.root + "/")
                    ? String(entry.file.path.dropFirst(entry.root.count + 1)) : entry.file.name
                var record: [String: Any] = [
                    "relativePath": relative,
                    "size": data.count,
                    "modifiedAt": formatter.string(from: entry.file.modified),
                ]
                if let groupID = entry.groupID { record["groupID"] = groupID }
                if let text = String(data: data, encoding: .utf8), !text.contains("\u{0}") {
                    record["encoding"] = "utf8"
                    record["content"] = text
                } else {
                    record["encoding"] = "base64"
                    record["content"] = data.base64EncodedString()
                }
                records.append(record)
            }
            guard !records.isEmpty else {
                DispatchQueue.main.async { completion(nil, 0) }
                return
            }
            let payload: [String: Any] = [
                "schemaVersion": 1,
                "source": "config-snapshot",
                "appName": appName,
                "bundleID": targetID,
                "capturedAt": formatter.string(from: Date()),
                "files": records,
            ]
            guard let body = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
                DispatchQueue.main.async { completion(false, 0) }
                return
            }
            let count = records.count
            CollectUploader.upload(kind: "config-snapshot", contentType: "application/json", body: body) { success, _ in
                DispatchQueue.main.async {
                    if success {
                        self.log("配置文件快照：\(appName) 的 \(count) 个配置文件原文已上传（供认开屏开关用）", .info)
                    }
                    completion(success, count)
                }
            }
        }
    }

    /// 清除扫描结果（清单第 46 条提出、第 49 条定稿）：真清——
    /// 素材清单全部条目、LaunchHack 标记、机器识别数据、扫描
    /// 识别数据连同图片墙落盘会话（已标记状态）一并清掉，清完
    /// 要重新扫描、重新标记。不动任何文件、不清零、不解冻。
    func clearScanResults() {
        let targetCount = scanTargets.count + templateTargets.count
        let markCount = launchHackMarks.count
        scanTargets.removeAll()
        templateTargets.removeAll()
        launchHackMarks.removeAll()
        persistLaunchHackMarks()
        if !launchHackFindings.isEmpty {
            launchHackFindings = []
            persistLaunchHackFindings()
        }
        lastRecognition = []
        lastScanSkippedFrozen = 0
        deleteLaunchHackGallerySession()
        log("已清除扫描结果：素材 \(targetCount) 项、标记 \(markCount) 个全清（只清结果，未动任何文件）", .notice)
    }

    // MARK: - Containers and target

    func refreshContainers(completion: (() -> Void)? = nil) {
        guard channel.isAvailable else {
            containers = []
            completion?()
            return
        }
        log("诊断[容器] 开始刷新：route=\(channel.routeName)，detail=\(channel.routeDetail)")
        work.async {
            // force：连底层的容器列表缓存和「标识→根路径」缓存一起失效。
            // 否则刷新出来的新列表和旧的根路径缓存会对不上，配方复查会在
            // 最多 5 分钟里一直报「找不到容器」。
            let all = self.channel.containers(force: true)
            // 把自己从容器列表里拿掉：选择应用、一键勾选、扫描、找广告、
            // 文件工具、守护补扫的范围全从这份列表来，一处排除处处生效。
            let list = all.filter { $0.bundleID != AppState.ownBundleID }
            if list.count != all.count {
                self.log("已把 LaunchShield 自己排除在处理范围外（不扫自己的容器）", .info)
            }
            let groups = self.channel.groupContainers(force: false)
            DispatchQueue.main.async {
                self.containers = list
                self.applyStoreGenres()
                self.groupContainers = groups
                self.reloadKernelAppIDSets()
                self.didLoadContainers = true
                self.log("诊断[容器] 刷新完成：应用容器 \(list.count) 个，共享组容器 \(groups.count) 个")
                self.loadAppIconsIfNeeded()
                if list.isEmpty {
                    self.log("没有读到应用容器列表，可能是系统版本不支持或权限被拒", .warning)
                }
                // 容器到位后，把重启恢复的 LaunchHack 结果补进素材清单。
                self.refreshLaunchHackTargets()
                completion?()
            }
        }
    }

    /// 第 86 条：容器列表到位后在后台取图标。缓存里有的先显示；
    /// 没有的、或缓存已过 30 天有效期的，排队去 App Store 目录
    /// 现查（过期的是先显示旧图、查到新图再换）。只跑一次。
    /// 第 91 条：轮次范围和「选择目标应用」同口径——系统应用直接
    /// 跳过（它们在选择页不显示、商店里也没条目，白查还刷日志）。
    func loadAppIconsIfNeeded() {
        guard !iconLoadStarted, channel.isAvailable else { return }
        iconLoadStarted = true
        let targets = containers.filter { !Self.isSystemApp($0) && isMainApp($0) }
        iconQueue.async { [weak self] in
            guard let self else { return }
            var cached = 0, newFetched = 0, refreshed = 0
            var missing: [String] = []
            var pending: [ContainerInfo] = []
            var shownFromCache = Set<String>()
            // 图标按批合并成一次改动：原来每取到一个就改一次 @Published 的
            // appIcons，几百个图标就是几百次整页重绘，主页会卡顿。
            var iconBatch: [String: UIImage] = [:]
            func flushIcons() {
                guard !iconBatch.isEmpty else { return }
                let batch = iconBatch
                iconBatch.removeAll(keepingCapacity: true)
                DispatchQueue.main.async { self.appIcons.merge(batch) { _, new in new } }
            }
            for info in targets {
                if let image = self.iconProvider.iconFromCache(bundleID: info.bundleID) {
                    iconBatch[info.bundleID] = image
                    if iconBatch.count >= 32 { flushIcons() }
                    cached += 1
                    shownFromCache.insert(info.bundleID)
                }
                if self.iconProvider.iconNeedsFetch(bundleID: info.bundleID)
                    || self.iconProvider.genreNeedsFetch(bundleID: info.bundleID) {
                    pending.append(info)
                }
            }
            flushIcons()
            if !pending.isEmpty {
                // 第 90 条：打包批量查商店目录（每批 30 个），不再一个个慢慢搜。
                let got = self.iconProvider.fetchIcons(bundleIDs: pending.map { $0.bundleID })
                for info in pending {
                    if let image = got[info.bundleID] {
                        iconBatch[info.bundleID] = image
                        if iconBatch.count >= 32 { flushIcons() }
                        if shownFromCache.contains(info.bundleID) { refreshed += 1 } else { newFetched += 1 }
                    } else if !shownFromCache.contains(info.bundleID) {
                        missing.append(info.bundleID)
                    }
                }
                flushIcons()
            }
            if !targets.isEmpty {
                // 第 91 条：只留一行汇总；没找到的名单不再整串写进
                // 日志（哪个没图标看列表里的占位图样就知道）。
                self.log("应用图标：\(targets.count) 个应用，读到 \(cached + newFetched) 个（缓存 \(cached)、新取 \(newFetched)、过期刷新 \(refreshed)），没找到 \(missing.count) 个", .info)
            }
            DispatchQueue.main.async {
                self.applyStoreGenres()
                let games = self.containers.filter { $0.isGame && !Self.isSystemApp($0) }.count
                self.log("应用分类：识别到 \(games) 个游戏", .info)
            }
        }
    }

    /// 删掉 LaunchHack 图片墙的落盘会话（只存一份，删了就无可恢复）。
    private func deleteLaunchHackGallerySession() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let url = base.appendingPathComponent("LaunchShield", isDirectory: true)
            .appendingPathComponent("launchhack-gallery.json")
        try? FileManager.default.removeItem(at: url)
    }

    var memoryGuardMB: Int {
        let physicalMB = Int(ProcessInfo.processInfo.physicalMemory / 1024 / 1024)
        // 20:18 的 vm-pageshortage 里 LaunchShield 已到 3.9 GB，闸门 2.2 GB
        // 没拦住：冻结/收尾阶段会在两次检查点之间突然抬升。压低到 25%、
        // 上限 1.6 GB，给系统和其他 App 留出余量。
        return min(1600, max(800, Int(Double(physicalMB) * 0.25)))
    }

    func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Int(info.phys_footprint / 1024 / 1024)
    }

    func residentMB() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return "?" }
        let page = UInt64(vm_page_size)
        let footprint = Int(info.phys_footprint / 1024 / 1024)
        let compressed = Int(UInt64(info.compressed) * page / 1024 / 1024)
        let internalMB = Int(UInt64(info.internal) * page / 1024 / 1024)
        return "\(footprint) MB（压缩 \(compressed)、内部 \(internalMB)）"
    }

    func applyStoreGenres() {
        guard !containers.isEmpty else { return }
        for index in containers.indices where containers[index].category.isEmpty {
            if let genre = iconProvider.genre(for: containers[index].bundleID), !genre.isEmpty {
                containers[index].category = genre
            }
        }
    }

    func select(_ container: ContainerInfo) {
        // 切换到别的应用（清单第 50 条）：上一个应用的图片墙会话
        // 一并作废，切回来也是空白、重新扫描；不切换、关页面重开
        // 才按第 36 条恢复。
        if targetChosen, !target.bundleID.isEmpty,
           target.bundleID.caseInsensitiveCompare(container.bundleID) != .orderedSame {
            deleteLaunchHackGallerySession()
        }
        target = AppTarget(bundleID: container.bundleID, name: container.name)
        targetChosen = true
        launchHackUploadMessage = ""
        lastScanSkippedFrozen = 0
        splash = nil
        candidates = []
        selectedCandidatePaths = []
        beforeSnapshot = nil
        afterSnapshot = nil
        beforeSnapshots = [:]
        afterSnapshots = [:]
        targetPath = container.path
        log("目标应用切换为 \(container.name)（\(container.bundleID)）", .notice)
    }

    // MARK: - 一键勾选

    var checkedContainers: [ContainerInfo] {
        containers.filter { checkedIDs.contains($0.bundleID) && !isWhitelisted($0.bundleID) }
    }

    /// 找广告的范围：一键勾选时是全部勾选的应用，否则是当前单个目标。
    var findAdScope: [ContainerInfo] {
        if !checkedIDs.isEmpty && checkedContainers.isEmpty { return [] }
        if checkedIDs.isEmpty && (!targetChosen || isWhitelisted(target.bundleID)) { return [] }
        let base: [ContainerInfo]
        if !checkedIDs.isEmpty {
            base = checkedContainers
        } else if !targetChosen {
            return []
        } else if let match = containers.first(where: { $0.bundleID == target.bundleID }) {
            base = [match]
        } else if let group = groupContainers.first(where: { $0.bundleID == target.bundleID }) {
            base = [group]
        } else if let path = targetPath {
            base = [ContainerInfo(bundleID: target.bundleID, path: path, name: target.name,
                                  isSystem: false, category: "")]
        } else {
            return []
        }
        // 关联到的共享组容器一并纳入：广告 SDK 把素材放共享组时不再是盲区。
        var extra: [ContainerInfo] = []
        for info in base where !info.isGroup {
            for group in associatedGroups(for: info.bundleID) {
                guard !base.contains(where: { $0.path == group.path }),
                      !extra.contains(where: { $0.path == group.path }) else { continue }
                extra.append(ContainerInfo(bundleID: group.bundleID, path: group.path,
                                           name: info.name + " 共享组", isSystem: false,
                                           category: "", isGroup: true))
            }
        }
        return base + extra
    }

    /// 按名字规律把共享组容器关联到应用：组标识去掉 group. 前缀后，
    /// 与应用 Bundle ID 相同、一方是另一方的前缀段，都算关联
    /// （如 group.com.baidu.netdisk ↔ com.baidu.netdisk、
    /// group.com.baidu ↔ 百度全家桶）。哈希组名关联不上，靠选择页单独选。
    func associatedGroups(for bundleID: String) -> [ContainerInfo] {
        let bid = bundleID.lowercased()
        return groupContainers.filter { group in
            var gid = group.bundleID.lowercased()
            let normalizedGroupID = gid.hasPrefix("group.") ? String(gid.dropFirst(6)) : gid
            if whitelistedBundleIDs.contains(where: { normalizedGroupID == $0 || normalizedGroupID.hasPrefix($0 + ".") }) {
                return false
            }
            if gid == bid { return true }
            if gid.hasPrefix("group.") { gid = String(gid.dropFirst(6)) }
            if gid == bid { return true }
            if gid.hasPrefix(bid + ".") { return true }
            if bid.hasPrefix(gid + ".") { return true }
            return false
        }
    }

    /// 一个文件生根在哪个容器：路径去掉相对路径剩下的根，跟应用自己的
    /// 容器对上就是应用文件（groupID 为 nil）；跟某个共享组容器对上，
    /// 返回那个组的标识；两个都对不上说明定位不到（isKnown 为 false），
    /// 这种文件备份照做，但不登记配方——登记了守护也找不回来。
    func locateFile(path: String, relativePath: String, ownerID: String) -> (groupID: String?, isKnown: Bool) {
        let root = String(path.dropLast(relativePath.count + 1))
        if channel.containerPath(for: ownerID) == root { return (nil, true) }
        if let group = channel.groupContainers().first(where: { $0.path == root }) {
            return (group.bundleID, true)
        }
        return (nil, false)
    }

    /// 批量入册时的去重键。一次清零可能有上万条配方，逐条去 contains
    /// 是 O(n²) 的字符串比较；先建一次 Set，再逐条 insert 判断。
    static func recipeKey(_ recipe: Recipe) -> String {
        recipe.bundleID + "\n" + (recipe.groupID ?? "") + "\n" + recipe.relativePath
    }

    static func guardKey(_ guardItem: DirectoryGuard) -> String {
        guardItem.bundleID + "\n" + (guardItem.groupID ?? "") + "\n" + guardItem.relativePath
    }

    // MARK: - 文件夹守护（第 52 条：优先冻结文件夹）

    /// 这些是容器里的大区根，本身太宽，绝不整夹守护/冻结；
    /// 要管也是管它们下面的具体文件夹。
    private static let genericGuardParents: Set<String> = [
        "Library", "Documents", "tmp", "SystemData",
        "Library/Caches", "Library/Preferences", "Library/WebKit",
        "Library/Caches/WebKit", "Library/Caches/WebKit/NetworkCache",
        "Library/Caches/WebKit/NetworkCache/Version 17",
        "Library/Caches/WebKit/NetworkCache/Version 17/Records"
    ]

    /// 一个文件所在的文件夹（容器内相对路径）；在容器根目录、
    /// 路径不安全或属于大区根时返回 nil，不登记守护。
    /// 只有明确属于广告 SDK 专属缓存根的目录才允许自动整夹守护。
    /// 普通缓存、用户内容目录和仅靠关键词猜中的目录不冻结。
    static func isSafeAdGuardDirectory(_ parent: String) -> Bool {
        guard !parent.isEmpty,
              RecipeEngine.isSafeRelativePath(parent),
              !genericGuardParents.contains(parent),
              !parent.contains("WebKit") else { return false }
        var roots = LocalADBlockRule.thirdPartyCacheGroups.flatMap { $0.directories }
        roots.append(LocalADBlockRule.splashCacheRoot)
        return roots.contains { parent == $0 || parent.hasPrefix($0 + "/") }
    }

    static func guardParentDirectory(of relativePath: String) -> String? {
        guard let slash = relativePath.lastIndex(of: "/") else { return nil }
        let parent = String(relativePath[..<slash])
        return isSafeAdGuardDirectory(parent) ? parent : nil
    }

    /// 按一个文件生成它所在文件夹的守护记录；不适合整夹管的返回 nil。
    func makeDirectoryGuard(bundleID: String, appName: String,
                            groupID: String?, fileRelativePath: String) -> DirectoryGuard? {
        guard let parent = AppState.guardParentDirectory(of: fileRelativePath) else { return nil }
        return DirectoryGuard(id: UUID(), bundleID: bundleID, appName: appName,
                              groupID: groupID, relativePath: parent, createdAt: Date())
    }

    /// 删掉一条文件夹守护（只停止今后的巡查和整夹冻结，已经冻结的
    /// 文件仍按各自的守护记录管理）；顺手把文件夹本身解冻。
    func removeDirectoryGuard(_ guardItem: DirectoryGuard) {
        if unfreezeDirectoryGuard(guardItem) {
            persistDirectoryGuards()
        } else {
            alertText = "这个文件夹解冻失败，守护记录先留着：\(guardItem.relativePath)"
        }
    }

    /// 第 77 条：批量删文件夹守护，和文件条目一个流程——先
    /// 解除守护（解冻）、再删记录。返回解冻失败、记录保留
    /// 的路径列表；有失败时统一弹一次提示。
    func removeDirectoryGuards(_ guards: [DirectoryGuard],
                               completion: (([String]) -> Void)? = nil) {
        guard !guards.isEmpty else { completion?([]); return }
        guard !isBusy else {
            // 已有操作在跑：退回同步执行，保持原有行为。
            var failed: [String] = []
            var removedAny = false
            for guardItem in guards {
                if unfreezeDirectoryGuard(guardItem) {
                    removedAny = true
                } else {
                    failed.append(guardItem.relativePath)
                }
            }
            if removedAny { persistDirectoryGuards() }
            if !failed.isEmpty {
                alertText = "有 \(failed.count) 个文件夹解冻失败，守护记录先留着。第一个：\(failed[0])"
            }
            completion?(failed)
            return
        }
        isBusy = true
        busyText = "正在移除文件夹守护…"
        workProgress = WorkProgress(label: "正在移除文件夹守护", done: 0,
                                    total: guards.count, detail: nil)
        work.async {
            var removable = Set<UUID>()
            var failed: [String] = []
            for (index, guardItem) in guards.enumerated() {
                if self.directoryGuardUnfreeze(guardItem) {
                    removable.insert(guardItem.id)
                } else {
                    failed.append(guardItem.relativePath)
                }
                self.reportWorkProgress(label: "正在移除文件夹守护",
                                        done: index + 1, total: guards.count)
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.busyText = ""
                self.workProgress = nil
                if !removable.isEmpty {
                    self.directoryGuards.removeAll { removable.contains($0.id) }
                    self.persistDirectoryGuards()
                    self.log("已批量移除文件夹守护：\(removable.count) 个", .notice)
                }
                if !failed.isEmpty {
                    self.alertText = "有 \(failed.count) 个文件夹解冻失败，守护记录先留着。第一个：\(failed[0])"
                }
                completion?(failed)
            }
        }
    }

    /// 先解冻、再删记录（第 67 条口径）。第 77 条补：文件夹
    /// 已经不存在的，冻结无从谈起，记录直接删——真机实证有
    /// 一批缓存文件夹被应用自己删掉/换名后，旧记录卡在解冻
    /// 失败上永远删不掉。解冻真失败才保留记录，返回 false。
    /// 只做通道侧的事、不动记录（第 78 条拆分：批量移除在后台
    /// 队列逐个解冻，主线程再统一删记录）。文件夹已不存在→
    /// 可删（true）；冻着→试解冻，失败→false。
    private func directoryGuardUnfreeze(_ guardItem: DirectoryGuard) -> Bool {
        if let root = channel.rootPath(bundleID: guardItem.bundleID, groupID: guardItem.groupID) {
            let full = root + "/" + guardItem.relativePath
            if !channel.exists(full) {
                log("文件夹已不存在、守护记录一并移除：\(guardItem.appName) · \(guardItem.relativePath)", .notice)
                return true
            }
            if channel.isImmutable(full) {
                do { try channel.setImmutable(full, false) }
                catch {
                    log("文件夹解冻失败、守护记录已保留：\(guardItem.relativePath)：\(error.localizedDescription)", .warning)
                    return false
                }
            }
        }
        return true
    }

    private func unfreezeDirectoryGuard(_ guardItem: DirectoryGuard) -> Bool {
        guard directoryGuardUnfreeze(guardItem) else { return false }
        directoryGuards.removeAll { $0.id == guardItem.id }
        log("已移除文件夹守护：\(guardItem.appName) · \(guardItem.relativePath)", .notice)
        return true
    }

    private func persistDirectoryGuards() {
        store.file.directoryGuards = directoryGuards
        if !store.save() {
            log("文件夹守护删除了，但没能保存到本机", .warning)
        }
    }

    /// 第 78 条：批量操作真进度上报。后台循环里每处理完一个
    /// 就调一次；界面以弹窗形式显示确定进度条＋已完成/总数。
    func reportWorkProgress(label: String, done: Int, total: Int) {
        // 每处理完一个文件就推一次进度：批量 2 万个目标时，主线程和
        // SwiftUI 会被迫重画两万次，进度条自己成了卡顿源。这里限到约
        // 10 Hz（收尾那一次一定发），界面看起来反而更顺。
        let now = Date().timeIntervalSince1970
        if done != total, now - lastProgressReportAt < 0.1 { return }
        lastProgressReportAt = now
        DispatchQueue.main.async {
            guard self.isBusy else { return }
            self.workProgress = WorkProgress(label: label, done: done,
                                             total: total, detail: nil)
        }
    }
    /// 只在 work 队列上读写：reportWorkProgress 的调用方都是批量干活循环。
    private var lastProgressReportAt: TimeInterval = 0

    /// Names of apps the latest scan found ad material in (for the find-ad guide).
    var appsWithAds: [String] {
        let fromRecognition = lastRecognition
            .filter { $0.groups.values.reduce(0, +) > 0 }
            .map { $0.name }
        if !fromRecognition.isEmpty { return fromRecognition }
        var seen: [String] = []
        for file in scanTargets where !seen.contains(file.appName) {
            seen.append(file.appName)
        }
        return seen
    }

    /// Installed app, not an app extension/plug-in.
    ///
    /// On iOS 17/18 the kernel route lists MCM class 2, which includes every
    /// extension container, and the App Store lookup can never find an icon
    /// for one. Those are the blank rows in the target picker. On iOS 26/27
    /// the container query already returns app data containers only, and the
    /// per-container LS walk on those systems can miss apps that the catalog
    /// does list, so filtering there risks hiding real apps.
    ///
    /// The filter therefore only runs on the kernel route. The rule is keyed
    /// on the bundle id rather than the container: an extension is a parent
    /// app id plus at least one more component, and the parent id itself is
    /// in the catalog. When the catalog is empty (LaunchServices unavailable)
    /// nothing is filtered.
    /// 主应用 / 扩展的 Bundle ID 集合。每次调用都去过一遍 ObjC 侧
    /// （wq_extension_bundle_ids / wq_main_app_bundle_ids，各带一把锁）在
    /// 上千行的列表里太贵，所以按容器列表刷新时取一次存下来。
    private(set) var kernelMainAppIDs: Set<String> = []
    private(set) var kernelExtensionIDs: Set<String> = []
    private var kernelIDSetsLoaded = false

    /// 刷新上面两份集合。容器列表更新后调用；链路上线但没刷新容器时
    /// 也会在 isMainApp 里懒加载一次，否则「扩展不算主应用」这条会失效。
    func reloadKernelAppIDSets() {
        guard wq_kernel_active() else {
            kernelMainAppIDs = []
            kernelExtensionIDs = []
            kernelIDSetsLoaded = false
            return
        }
        kernelExtensionIDs = wq_extension_bundle_ids()
        kernelMainAppIDs = wq_main_app_bundle_ids()
        kernelIDSetsLoaded = true
    }

    func isMainApp(_ container: ContainerInfo) -> Bool {
        if container.isGroup { return false }
        guard wq_kernel_active() else { return true }
        if !kernelIDSetsLoaded { reloadKernelAppIDSets() }
        let extensionIDs = kernelExtensionIDs
        if extensionIDs.contains(container.bundleID) { return false }
        let ids = kernelMainAppIDs
        if ids.isEmpty { return true }
        if ids.contains(container.bundleID) { return true }
        var parent = container.bundleID
        while let dot = parent.lastIndex(of: ".") {
            parent = String(parent[..<dot])
            if ids.contains(parent) { return false }
        }
        return true
    }

    /// 系统应用的第二道判断（清单第 21 条）：底层只按 com.apple. 前缀
    /// 标 isSystem，标识对不上就漏。应用层再自己复核一遍：前缀照查，
    /// 再加一份内置的系统应用名单，任一命中就算系统应用，一键勾选
    /// 不碰它。名单是第二道保险，宁可多列，不靠它做别的判断。
    static func isSystemApp(_ container: ContainerInfo) -> Bool {
        if container.isSystem { return true }
        let id = container.bundleID.lowercased()
        if id.hasPrefix("com.apple.") { return true }
        return systemAppIDs.contains(id)
    }

    private static let systemAppIDs: Set<String> = [
        "com.apple.appstore", "com.apple.mobilesafari", "com.apple.mobilephone",
        "com.apple.mobilesms", "com.apple.preferences", "com.apple.camera",
        "com.apple.mobileslideshow", "com.apple.music", "com.apple.videos",
        "com.apple.tv", "com.apple.podcasts", "com.apple.ibooks",
        "com.apple.health", "com.apple.fitness", "com.apple.bridge",
        "com.apple.documentsapp", "com.apple.shortcuts", "com.apple.weather",
        "com.apple.news", "com.apple.stocks", "com.apple.calculator",
        "com.apple.compass", "com.apple.voicememos", "com.apple.reminders",
        "com.apple.notes", "com.apple.calendar", "com.apple.mobilemail",
        "com.apple.maps", "com.apple.wallet",
        "com.apple.findmy", "com.apple.translate", "com.apple.magnifier",
        "com.apple.measure", "com.apple.clips", "com.apple.garageband",
        "com.apple.imovie", "com.apple.keynotes", "com.apple.pages",
        "com.apple.numbers", "com.apple.store.jolly", "com.apple.testflight",
        "com.apple.facetime", "com.apple.home",
    ]


    // MARK: - Scan and batch clear

    /// 扫描范围：一键勾选有勾选时扫全部勾选的应用，否则只扫当前单个目标。
    /// 软件自营的推导目前只对百度网盘成立，其余应用只扫第三方 SDK 分组。
    func scanBaidu(completion: (() -> Void)? = nil) {
        guard requireChannel() else { return }
        let scanSet: [ContainerInfo]
        if !checkedIDs.isEmpty {
            scanSet = checkedContainers
            if scanSet.isEmpty {
                alertText = "勾选的应用一个都没读到容器，先等应用列表出来再扫。"
                return
            }
        } else if !targetChosen {
            alertText = "先选一个应用，或者点「一键勾选」，再扫描。"
            return
        } else if isWhitelisted(target.bundleID) {
            alertText = "当前目标应用已加入排除白名单，LaunchShield 不会对它执行任何操作。"
            return
        } else if let group = groupContainers.first(where: { $0.bundleID == target.bundleID }) {
            scanSet = [group]
        } else if let info = channel.container(for: target.bundleID) {
            scanSet = [info]
        } else {
            alertText = "没有找到\(target.name)，请先安装并打开一次。"
            log("没有找到\(target.name)的数据容器", .warning)
            return
        }
        let singleNetdisk = scanSet.count == 1 && scanSet[0].bundleID == LocalADBlockRule.dynamicSplashBundleID
        let ruleGroups = LocalADBlockRule.thirdPartyCacheGroups
        let ruleDirectoryCount = ruleGroups.reduce(0) { $0 + $1.directories.count }
        let ruleTemplateCount = ruleGroups.reduce(0) { $0 + $1.templates.count }
        let ruleFingerprintCount = ruleGroups.reduce(0) { $0 + $1.fingerprints.count }
        log("诊断[扫描] 开始：目标应用 \(scanSet.count) 个，规则版本 \(RulesStore.currentDisplayVersion)，SDK组 \(ruleGroups.count)，固定目录 \(ruleDirectoryCount)，模板 \(ruleTemplateCount)，指纹 \(ruleFingerprintCount)，关键词 \(RulesStore.keywords.count)")
        isBusy = true
        busyText = scanSet.count == 1 ? "正在扫描\(scanSet[0].name)的素材…" : "正在扫描 \(scanSet.count) 个应用的素材…"
        workProgress = WorkProgress(label: busyText, done: 0,
                                    total: scanSet.count > 1 ? scanSet.count : nil,
                                    detail: nil)
        work.async {
            var allTargets: [TargetFile] = []
            var allTemplateTargets: [TargetFile] = []
            var selfSoldSplash: SplashResolution?
            var recognition: [AppRecognition] = []
            var skippedFrozen = 0
            // 真进度（清单第 22 条）：条按扫完的应用数走，文件数是
            // 走访时逐个实际数出来的，只报不编。
            var appsDone = 0
            var filesVisited = 0
            var currentName = ""
            let reportScanProgress = {
                DispatchQueue.main.async {
                    self.workProgress = WorkProgress(
                        label: scanSet.count > 1
                            ? "正在扫描（第 \(min(appsDone + 1, scanSet.count)) / \(scanSet.count) 个应用）"
                            : self.busyText,
                        done: appsDone,
                        total: scanSet.count > 1 ? scanSet.count : nil,
                        detail: "当前：\(currentName) · 已看 \(WorkProgress.countText(filesVisited)) 个文件 · 已找到 \(allTargets.count) 个素材")
                }
            }
            let onVisit = {
                filesVisited += 1
                if filesVisited % 100 == 0 { reportScanProgress() }
            }
            for info in scanSet {
                currentName = info.name
                reportScanProgress()
                let isNetdisk = info.bundleID == LocalADBlockRule.dynamicSplashBundleID
                let splash = isNetdisk ? LocalADBlockRule.resolveSelfSoldSplash(container: info.path, channel: self.channel) : nil
                if isNetdisk { selfSoldSplash = splash }
                var found = LocalADBlockRule.targets(container: info.path, channel: self.channel, splash: splash,
                                                 ownerBundleID: info.bundleID, ownerName: info.name,
                                                 onVisit: onVisit)
                // 关联的共享组容器一并扫，素材算在所属应用名下。
                let groups = info.isGroup ? [] : self.associatedGroups(for: info.bundleID)
                for group in groups where !LocalADBlockRule.shouldIgnoreAppGroup(group.bundleID) {
                    let groupFound = LocalADBlockRule.targets(container: group.path, channel: self.channel, splash: nil,
                                                          ownerBundleID: info.bundleID, ownerName: info.name,
                                                          onVisit: onVisit)
                    if !groupFound.isEmpty {
                        self.log("\(info.name) 的共享组容器（\(group.bundleID)）：找到 \(groupFound.count) 个素材", .notice)
                    }
                    found.append(contentsOf: groupFound)
                }
                // 第 95 条：路径模板单独扫一遍，命中进待确认清单，不混进
                // found——识别计数、自动清理都只认写死规则命中的。
                var templateFound = LocalADBlockRule.templateTargets(container: info.path, channel: self.channel,
                                                                     ownerBundleID: info.bundleID, ownerName: info.name,
                                                                     onVisit: onVisit)
                for group in groups where !LocalADBlockRule.shouldIgnoreAppGroup(group.bundleID) {
                    templateFound.append(contentsOf: LocalADBlockRule.templateTargets(container: group.path, channel: self.channel,
                                                                                      ownerBundleID: info.bundleID, ownerName: info.name,
                                                                                      onVisit: onVisit))
                }
                for file in templateFound {
                    if file.size == 0, self.channel.isImmutable(file.path) {
                        skippedFrozen += 1
                    } else {
                        allTemplateTargets.append(file)
                    }
                }
                // 第 97 条：结构指纹再单独扫一遍，命中并进同一份待确认清单
                // （卡上靠文件 note 区分是模板还是指纹命中）；模板这一轮已
                // 命中的目录不重复报。
                let templateRoots = Set(templateFound.map { $0.templateRoot })
                var fingerprintFound = LocalADBlockRule.fingerprintTargets(container: info.path, channel: self.channel,
                                                                           ownerBundleID: info.bundleID, ownerName: info.name,
                                                                           excludingRoots: templateRoots,
                                                                           onVisit: onVisit)
                for group in groups where !LocalADBlockRule.shouldIgnoreAppGroup(group.bundleID) {
                    fingerprintFound.append(contentsOf: LocalADBlockRule.fingerprintTargets(container: group.path, channel: self.channel,
                                                                                              ownerBundleID: info.bundleID, ownerName: info.name,
                                                                                              excludingRoots: templateRoots,
                                                                                              onVisit: onVisit))
                }
                for file in fingerprintFound {
                    if file.size == 0, self.channel.isImmutable(file.path) {
                        skippedFrozen += 1
                    } else {
                        allTemplateTargets.append(file)
                    }
                }
                // 第 98 条：穿山甲索引再单独读一遍——拿开屏广告记录里
                // 存着的素材名单逐个对号，命中的并进同一份待确认清单
                // （卡上靠 viaIndex 区分）。写死规则已收的、模板/指纹
                // 已列的按路径去掉，不重复报；索引读不到就当没有，
                // 不影响扫描。
                var indexFound = LocalADBlockRule.csjIndexTargets(container: info.path, channel: self.channel,
                                                                  ownerBundleID: info.bundleID, ownerName: info.name,
                                                                  onVisit: onVisit)
                for group in groups where !LocalADBlockRule.shouldIgnoreAppGroup(group.bundleID) {
                    indexFound.append(contentsOf: LocalADBlockRule.csjIndexTargets(container: group.path, channel: self.channel,
                                                                                   ownerBundleID: info.bundleID, ownerName: info.name,
                                                                                   onVisit: onVisit))
                }
                let alreadyListed = Set(found.map { $0.path }).union(allTemplateTargets.map { $0.path })
                indexFound.removeAll { alreadyListed.contains($0.path) }
                var indexAdded = 0
                for file in indexFound {
                    if file.size == 0, self.channel.isImmutable(file.path) {
                        skippedFrozen += 1
                    } else {
                        allTemplateTargets.append(file)
                        indexAdded += 1
                    }
                }
                if indexAdded > 0 {
                    self.log("穿山甲索引：\(info.name) 对上 \(indexAdded) 个文件，已列入待确认清单", .info)
                }
                // 去重：此刻是 0 字节并且正冻着的文件跳过待清零清单——
                // 不重复清零、不重复备份；变大或没冻上的照常列出，复发漏不掉。
                // 识别计数仍按全量 found 算，攒指纹库的数据不失真。
                self.log("诊断[扫描] \(info.name)（\(info.bundleID)）：固定规则命中 \(found.count) 个，模板/指纹/索引待确认 \(templateFound.count + fingerprintFound.count + indexAdded) 个")
                for file in found {
                    if file.size == 0, self.channel.isImmutable(file.path) {
                        skippedFrozen += 1
                    } else {
                        allTargets.append(file)
                    }
                }
                recognition.append(AppRecognition(bundleID: info.bundleID,
                                                  name: info.name,
                                                  groups: Dictionary(grouping: found, by: { $0.group }).mapValues { $0.count },
                                                  unknownDirs: self.unknownDirectories(container: info.path)))
                appsDone += 1
                reportScanProgress()
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.busyText = ""
                self.workProgress = nil
                self.splash = selfSoldSplash
                self.scanTargets = allTargets
                self.templateTargets = allTemplateTargets
                self.replaceVendorTotals(from: allTargets)
                self.refreshLaunchHackTargets()
                self.lastRecognition = recognition
                self.lastScanSkippedFrozen = skippedFrozen
                if skippedFrozen > 0 {
                    self.log(self.fastMode ? "扫描跳过已冻结的 0 字节文件 \(skippedFrozen) 个（不重复清除、不重复冻结）" : "扫描跳过已冻结的 0 字节文件 \(skippedFrozen) 个（不重复清零、不重复备份）", .info)
                }
                if singleNetdisk, let splash = selfSoldSplash {
                    let root = scanSet[0].path
                    if splash.exists {
                        let relative = LocalADBlockRule.relativePath(container: root, path: splash.path)
                        self.log("软件自营开屏素材：\(relative)", .info)
                        self.log("推导依据：\(splash.url) → MD5 \(splash.md5)", .info)
                    } else {
                        let relative = LocalADBlockRule.relativePath(container: root, path: splash.path)
                        self.log("按广告记录算出了素材路径，但那个文件现在不存在：\(relative)（网址 \(splash.url)）", .notice)
                    }
                } else if singleNetdisk {
                    self.log("没有读到开屏广告记录，可能广告还没缓存过，或记录文件暂时读不到", .notice)
                }
                if scanSet.count == 1 {
                    let groups = Dictionary(grouping: allTargets, by: { $0.group })
                    var groupOrder = ["软件自营"] + LocalADBlockRule.thirdPartyCacheGroups.map { $0.group }
                    for name in groups.keys where !groupOrder.contains(name) { groupOrder.append(name) }
                    for name in groupOrder {
                        guard let list = groups[name], !list.isEmpty else { continue }
                        let small = list.filter { $0.isSmallConfig }.count
                        let suffix = small > 0 ? "，其中清单小文件 \(small) 个" : ""
                        self.log("\(name)：\(list.count) 个文件\(suffix)", .info)
                    }
                } else {
                    for info in scanSet {
                        let mine = allTargets.filter { $0.bundleID == info.bundleID }
                        self.log("\(info.name)：\(mine.count) 个素材文件", .info)
                    }
                }
                if !allTemplateTargets.isEmpty {
                    self.log("另有模板/指纹/索引命中 \(allTemplateTargets.count) 个文件：可能认错，已单独列出，确认后才会处理", .notice)
                }
                self.log("扫描完成，共 \(allTargets.count) 个素材文件", .success)
                completion?()
            }
        }
    }

    /// 指纹库没登记过的顶层目录名（只记名字，供上传攒指纹库时人工核对）。
    private func unknownDirectories(container: String) -> [String] {
        var known = Set<String>()
        for group in LocalADBlockRule.thirdPartyCacheGroups {
            for directory in group.directories {
                var prefix = ""
                for part in directory.components(separatedBy: "/") {
                    prefix = prefix.isEmpty ? part : prefix + "/" + part
                    known.insert(prefix)
                }
            }
        }
        known.insert(LocalADBlockRule.splashCacheRoot)
        var result: [String] = []
        for parent in ["Library/Caches", "Library", "tmp", "Library/Application Support"] {
            let parentPath = container + "/" + parent
            guard let parentItem = channel.item(at: parentPath),
                  parentItem.isDirectory, !parentItem.isSymlink,
                  let items = try? channel.children(of: parentItem.path) else { continue }
            for item in items where item.isDirectory && !item.isSymlink {
                let relative = parent + "/" + item.name
                if !known.contains(relative) {
                    result.append(relative)
                }
            }
        }
        return Array(result.prefix(80))
    }

    /// 完成弹窗延后呈现：干活完成的那一刻要同时撤忙碌遮罩、重载清单，
    /// 完成弹窗若挤在同一瞬间弹出，在 iOS 27.2 beta 2 上会把界面合成弄出重影
    /// （真机对照实验定案：只扫描不弹完成弹窗就没事，扫描＋清零收尾必犯）。
    /// 先让界面安顿约半秒，再单独弹窗。
    func presentCompletionAlert(_ message: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.alertText = message
        }
    }


    func clearAllAfterScan() {
        // 第 68 条：全部清零只对已扫描到的素材执行。没有扫描
        // 结果时不再自动先扫一遍（主页按钮已改为弹提醒让用户
        // 先去扫描）；这里再兜底拦一道，防止别的入口绕过。
        if scanTargets.isEmpty {
            alertText = "还没有扫描到素材。开始去除广告只处理已经扫描到的素材，先去扫描一遍，扫完再回来去除。"
            return
        }
        performClear()
    }

    /// 第 83 条：冻结分批限速。清零收尾一口气连冻上百个文件和
    /// 文件夹时，通道操作在一秒内密集打出，界面出过重影（构建
    /// 39 真机复现：那场清零截断 0 个、失败 0 个，唯一的大动作
    /// 就是收尾冻了 139 个）。每真冻 10 个停一小会儿，把爆发
    /// 摊开；已经冻着的只是复数、不调冻结、不占额度。
    private func freezePaceTick(_ counter: inout Int) {
        counter += 1
        // 冻结限速：仍然避开 iOS 的界面重影，但从每 10 个放宽到每 25 个。
        if counter % 25 == 0 {
            Thread.sleep(forTimeInterval: 0.06)
        }
    }

    /// onlyGroup 不为空时只处理该组的待处理素材（LaunchHack 页内
    /// 「去除选中的广告」只处理用户标记的那组），主页扫描到的不动。
    private func performClear(onlyGroup: String? = nil) {
        let useFastMode = self.fastMode
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        guard requireChannel() else { return }
        let source = onlyGroup == nil ? scanTargets : scanTargets.filter { $0.group == onlyGroup }
        guard !source.isEmpty else {
            alertText = "没有可去除的素材，先扫描一次。"
            return
        }
        let targets = source.filter { !isWhitelisted($0.bundleID) }
        guard !targets.isEmpty else {
            if onlyGroup == nil { scanTargets = [] }
            alertText = "待处理文件均属于白名单应用，已全部跳过。"
            return
        }
        isBusy = true
        busyText = "去除中 \(targets.count) 个文件…"
        workProgress = WorkProgress(label: "去除中", done: 0,
                                    total: targets.count, detail: nil)
        log(fastMode ? "开始清零（极速模式）：\(targets.count) 个文件，逐个校验、截断并冻结" : "开始清零：\(targets.count) 个文件，逐个先备份再截断", .notice)
        beginLongOperation("批量清零")

        work.async {
            self.reportWorkProgress(label: "去除中", done: 0, total: targets.count)
            if self.footprintMB() >= self.memoryGuardMB {
                for _ in 0..<3 {
                    _ = malloc_zone_pressure_relief(nil, 0)
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
            var done = 0
            var frozenCount = 0
            var freezeFailureCount = 0
            var failures: [String] = []
            var skippedDB = 0
            var freezePace = 0
            var newBackups: [BackupRecord] = []
            var newRecipes: [Recipe] = []
            var paused = false
            var lastMemorySampleMB = 0
            var deferredFreeze: [String] = []
            // 逐文件的两条成功日志在几千个文件时会占满整个日志、把摘要挤掉，
            // 这里按批合并成一行（失败照旧逐条记）。
            var clearLogBatch: [String] = []
            var freezeLogBatch = 0
            func flushClearLog() {
                guard let last = clearLogBatch.last else { return }
                self.log("已清零 \(done) 个（最近：\(last)）", .success)
                clearLogBatch.removeAll(keepingCapacity: true)
            }
            if let carried = UserDefaults.standard.stringArray(forKey: "ls.deferredFreeze"), !carried.isEmpty {
                deferredFreeze = carried
                UserDefaults.standard.removeObject(forKey: "ls.deferredFreeze")
            }
            // 同一个文件在这次清零里要被问三次「它落在哪个容器」（备份、
            // 冻文件夹、建文件夹守护），每次都重算一遍容器比对没有意义。
            // 按路径记一次，后面直接查。
            var locationCache: [String: (groupID: String?, isKnown: Bool)] = [:]
            func location(of file: TargetFile, ownerID: String) -> (groupID: String?, isKnown: Bool) {
                if let cached = locationCache[file.path] { return cached }
                let resolved = self.locateFile(path: file.path, relativePath: file.relativePath, ownerID: ownerID)
                locationCache[file.path] = resolved
                return resolved
            }
            // 分段计时：改完之后光看总时长分不清是拷贝、截断还是冻结慢，
            // 收尾把三段报出来，真机上一眼就能对上。
            let clearStartedAt = Date().timeIntervalSince1970
            var timeBackup = 0.0
            var timeTruncate = 0.0

            for (index, targetFile) in targets.enumerated() {
                if self.longOperationExpired {
                    // 系统收回后台时间时的暂停以前只置 paused：清单没落盘、
                    // 主页也不会出现「继续去除」，用户只能重新扫描。和内存
                    // 闸门那条一样处理。
                    paused = true
                    self.persistPendingScan()
                    self.restoredPendingCount = self.scanTargets.count
                    self.log("系统收回后台时间：已停下并保留待清除清单（\(self.scanTargets.count) 个），点「继续去除」即可", .warning)
                    break
                }
                self.reportWorkProgress(label: "去除中", done: index, total: targets.count)
                if index > 0, index % 20 == 0 {
                    // 长批量里 malloc 释放的页不会自动还给系统，footprint 会随
                    // 文件数线性涨；每 20 个把闲置页交还，内存只跟活跃对象有关，
                    // 上万个文件也不会撞单进程上限。
                    let beforeMB = self.footprintMB()
                    _ = malloc_zone_pressure_relief(nil, 0)
                    let afterMB = self.footprintMB()
                    let delta = max(0, afterMB - lastMemorySampleMB)
                    lastMemorySampleMB = afterMB
                    self.log("清零检查点：\(index)/\(targets.count)，\(self.residentMB())，较上次 +\(delta) MB/20，交还 \(max(0, beforeMB - afterMB)) MB", .info)
                    // 写入配额：iOS 对单 App 每天有写入上限，撞线会被系统杀掉。
                    // 到线只在文件边界暂停，清单留着，用户可以在弹窗里放行。
                    if !useFastMode, WriteBudget.exhausted {
                        paused = true
                        self.persistPendingScan()
                        self.restoredPendingCount = self.scanTargets.count
                        self.log("清零已暂停：停在文件边界，点「继续」接着清就行", .warning)
                        break
                    }
                    if self.footprintMB() >= self.memoryGuardMB {
                        paused = true
                        self.persistPendingScan()
                        // 不断进程也要让主页立刻出现「继续去除」：暂停后
                        // 用户看到的第一颗按钮仍是「开始扫描」，就会再扫一遍，
                        // 这正是之前反复重扫的直接原因。
                        self.restoredPendingCount = self.scanTargets.count
                        self.log("内存接近单进程上限：已停下并保留待清除清单（\(self.scanTargets.count) 个），点「继续去除」即可，不用重新扫描", .warning)
                        break
                    }
                }
                // 数据库文件被所属应用常驻锁着：写尝试必然失败，还会把
                // 界面弄出双份（构建 43 定案），直接跳过——不备份、
                // 不清零、不冻结，也不再反复往备份里堆。
                if DatabaseFile.matches(relativePath: targetFile.relativePath) {
                    skippedDB += 1
                    self.log("跳过数据库文件：\(targetFile.relativePath)", .info)
                    continue
                }
                let wasImmutable = self.channel.isImmutable(targetFile.path)
                // 极速模式下失败分支也要用：文件可能已经被清成 0 字节却没冻住，
                // 仍然要登记守护配方，否则广告回填后没人复查。
                let fastOwnerID = targetFile.bundleID.isEmpty ? LocalADBlockRule.dynamicSplashBundleID : targetFile.bundleID
                let fastOwnerName = targetFile.appName.isEmpty ? LocalADBlockRule.dynamicSplashDisplayName : targetFile.appName
                let fastLocation = location(of: targetFile, ownerID: fastOwnerID)
                // 出错时把阶段带进日志：同一个「清不动」可能是备份、登记、
                // 解冻、写前复查或截断任何一步，不标出来只能猜。
                var stage = "检查"
                let memSample = index % 20 == 0
                let memIterationStart = memSample ? self.footprintMB() : 0
                var memAfterTruncate = 0
                var memAfterClearLog = 0
                do {
                    let current = try self.channel.inspectItem(at: targetFile.path)
                    guard let current, !current.isDirectory, !current.isSymlink else {
                        throw ChannelFailure("目标不存在、不是普通文件或已变成符号链接")
                    }
                    guard current.isImmutable == wasImmutable else {
                        throw ChannelFailure("目标冻结状态在操作前发生变化，请重新扫描")
                    }
                    let size = current.size
                    if size == 0 {
                        self.log("已经是 0 字节，跳过：\(targetFile.relativePath)", .info)
                    } else {
                        let ownerID = targetFile.bundleID.isEmpty ? LocalADBlockRule.dynamicSplashBundleID : targetFile.bundleID
                        let ownerName = targetFile.appName.isEmpty ? LocalADBlockRule.dynamicSplashDisplayName : targetFile.appName
                        // 这个文件生根在哪个容器：应用自己的，或某个共享组。
                        // 备份和配方都记准这个根，之后定位才不会找错地方。
                        let located = location(of: targetFile, ownerID: ownerID)
                        stage = "备份"
                        let memBeforeBackup = memIterationStart
                        let backupStarted = Date().timeIntervalSince1970
                        // 单个文件的工作包在自己的 autorelease pool 里：
                        // 清零/还原在同一个 work 块里连续跑上千个文件，块结束
                        // 前池子不排空，Foundation 桥接对象会按文件累积。
                        let record: BackupRecord
                        if useFastMode {
                            // 极速模式：不备份，只留一条当场抓到身份的记录，
                            // 后面的写前复查和截断都用它核对，不清就不产生任何副本。
                            var fast = BackupRecord(id: UUID(), bundleID: ownerID,
                                                    groupID: located.groupID, appName: ownerName,
                                                    relativePath: targetFile.relativePath,
                                                    localFileName: "", originalSize: size,
                                                    md5: "", createdAt: Date(),
                                                    source: targetFile.group)
                            // 冻结文件先解冻：带 UF_IMMUTABLE 的文件打不开 O_RDWR，
                            // 原生的「校验＋截断＋冻结」会在第一步就被拒。解冻会改
                            // ctime，所以身份要在解冻之后再抓一次，否则校验必然失败。
                            if wasImmutable {
                                stage = "解冻"
                                try self.channel.setImmutable(targetFile.path, false)
                            }
                            fast.sourceVersion = try self.channel.fileVersion(targetFile.path)
                            if let version = fast.sourceVersion {
                                try self.channel.clearAndFreeze(targetFile.path, matching: version)
                            }
                            record = fast
                        } else {
                            record = try autoreleasepool {
                                try self.backupManager.backup(path: targetFile.path,
                                                              relativePath: targetFile.relativePath,
                                                              bundleID: ownerID,
                                                              appName: ownerName,
                                                              source: targetFile.group,
                                                              groupID: located.groupID,
                                                              channel: self.channel)
                            }
                        }
                        stage = useFastMode ? "检查" : "登记"
                        let memAfterBackup = memSample ? self.footprintMB() : 0
                        if !useFastMode {
                            try self.store.registerBackup(record)
                        }
                        let memAfterRegister = memSample ? self.footprintMB() : 0
                        timeBackup += Date().timeIntervalSince1970 - backupStarted
                        if !useFastMode { newBackups.append(record) }
                        // 备份内部已经核对过「拷出来的字节 == 源文件字节」，
                        // 这里只复查文件身份（inode/大小/时间），不再把整份
                        // 素材重算一遍 MD5——大视频上这一遍就是几十 MB 的读。
                        // 极速模式下这三步已经由原生的那一次调用做完（同一把
                        // 文件锁里校验、截断、冻结），再查一次反而会因为文件已被
                        // 截断而误判成「发生了变化」。
                        if !useFastMode {
                            let postBackupVersion = try self.channel.fileVersion(targetFile.path)
                            guard let sourceVersion = record.sourceVersion,
                                  postBackupVersion.isSameObject(as: sourceVersion) else {
                                throw ChannelFailure("备份后源文件身份或内容发生变化，已取消去除")
                            }
                            if wasImmutable {
                                stage = "解冻"
                                try self.channel.setImmutable(targetFile.path, false)
                                self.log("备份登记完成后解冻：\(targetFile.relativePath)", .notice)
                            }
                            stage = "写前复查"
                            guard let preWriteItem = try self.channel.inspectItem(at: targetFile.path),
                                  !preWriteItem.isDirectory, !preWriteItem.isSymlink,
                                  preWriteItem.size == record.originalSize else {
                                throw ChannelFailure("备份后目标文件状态发生变化，已取消去除")
                            }
                        }
                        // truncate(_:matching:expectedMD5:) 在真正写入前会再核对
                        // 一次身份和 MD5；这里不再提前读第三遍整份文件。
                        stage = "截断"
                        let truncateStarted = Date().timeIntervalSince1970
                        if !useFastMode {
                            try self.channel.truncate(targetFile.path, matching: record.sourceVersion, expectedMD5: record.md5.isEmpty ? nil : record.md5)
                        }
                        timeTruncate += Date().timeIntervalSince1970 - truncateStarted
                        memAfterTruncate = memSample ? self.footprintMB() : 0
                        if memSample {
                            self.log("阶段样本：备份 +\(max(0, memAfterBackup - memBeforeBackup)) MB，登记 +\(max(0, memAfterRegister - memAfterBackup)) MB，截断 +\(max(0, memAfterTruncate - memAfterRegister)) MB", .info)
                        }
                        done += 1
                        clearLogBatch.append("\(targetFile.relativePath)（\(Format.bytes(size))）")
                        if clearLogBatch.count >= 40 { flushClearLog() }
                        memAfterClearLog = memSample ? self.footprintMB() : 0
                        // 清零过的都登记进守护名单，不再挑组：以前只有「软件自营」
                        // 才登记，优量汇、穿山甲这些清完不进名单、守护巡不到。
                        // 共享组里的文件把组标识一并记进配方，巡逻时按组容器
                        // 定位；根对不上任何已知容器的才不登记（定位不到）。
                        if located.isKnown {
                            newRecipes.append(Recipe(id: UUID(),
                                                     bundleID: ownerID,
                                                     appName: ownerName,
                                                     relativePath: targetFile.relativePath,
                                                     createdAt: Date(),
                                                     frozen: false,
                                                     placeholder: false,
                                                     lastCheckedAt: Date(),
                                                     lastState: RecipeState.normal.rawValue,
                                                     groupID: located.groupID,
                                                     source: targetFile.group))
                        }
                    }
                    // 已经是 0 字节且原本未冻结的文件不做额外冻结，避免制造没有守护记录的锁。
                    if self.footprintMB() >= self.memoryGuardMB {
                        if !self.channel.isImmutable(targetFile.path) {
                            deferredFreeze.append(targetFile.path)
                        }
                    } else if size > 0 || wasImmutable {
                    // 清零后顺手把每个文件都冻上，广告就写不回这些文件了。
                    // 冻结失败不算清零失败，只记下来在总结里说明。
                    if self.channel.isImmutable(targetFile.path) {
                        frozenCount += 1
                    } else {
                        do {
                            self.freezePaceTick(&freezePace)
                            try self.channel.setImmutable(targetFile.path, true)
                            guard self.channel.isImmutable(targetFile.path) else { throw ChannelFailure("冻结状态未能确认") }
                            frozenCount += 1
                            freezeLogBatch += 1
                            if freezeLogBatch % 40 == 0 {
                                self.log("已冻结 \(frozenCount) 个", .success)
                            }
                            if memSample {
                                let memAfterFreeze = self.footprintMB()
                                self.log("阶段样本2：清零日志 +\(max(0, memAfterClearLog - memAfterTruncate)) MB，冻结 +\(max(0, memAfterFreeze - memAfterClearLog)) MB，整轮 +\(max(0, memAfterFreeze - memIterationStart)) MB", .info)
                            }
                        } catch {
                            var finalError = error
                            if wasImmutable {
                                do {
                                    self.freezePaceTick(&freezePace)
                                    try self.channel.setImmutable(targetFile.path, true)
                                    guard self.channel.isImmutable(targetFile.path) else { throw ChannelFailure("冻结状态校验失败") }
                                } catch {
                                    finalError = error
                                }
                            }
                            if !self.channel.isImmutable(targetFile.path) {
                                freezeFailureCount += 1
                                self.log("冻结失败：\(targetFile.relativePath)：\(finalError.localizedDescription)", .warning)
                            } else {
                                frozenCount += 1
                            }
                        }
                    }
                    }
                } catch {
                    if wasImmutable, let current = self.channel.item(at: targetFile.path),
                       !current.isDirectory, !current.isSymlink {
                        do { try self.channel.setImmutable(targetFile.path, true) }
                        catch { self.log("恢复原冻结状态失败：\(targetFile.relativePath)：\(error.localizedDescription)", .warning) }
                    }
                    // 极速模式是一次调用「校验＋截断＋冻结」：截断成功、冻结失败时
                    // 文件已经变 0 字节又没有备份，如果这里不登记配方，它就变成
                    // 「清过但没人守」。所以只要文件已经是 0 字节，就补一条配方。
                    if useFastMode, fastLocation.isKnown,
                       let now = self.channel.item(at: targetFile.path), now.size == 0 {
                        newRecipes.append(Recipe(id: UUID(),
                                                 bundleID: fastOwnerID,
                                                 appName: fastOwnerName,
                                                 relativePath: targetFile.relativePath,
                                                 createdAt: Date(),
                                                 frozen: false,
                                                 placeholder: false,
                                                 lastCheckedAt: Date(),
                                                 lastState: RecipeState.normal.rawValue,
                                                 groupID: fastLocation.groupID,
                                                 source: targetFile.group))
                        self.log("极速模式：文件已清成 0 字节但没冻住，已登记守护配方，下一轮会再冻：\(targetFile.relativePath)", .warning)
                    }
                    // 一个文件清不动就跳过它，其余照清，最后在总结里汇总。
                    failures.append("\(targetFile.relativePath)：\(stage)：\(error.localizedDescription)")
                    self.log("跳过这个文件（清不动）：\(targetFile.relativePath)：\(stage)：\(error.localizedDescription)", .warning)
                }
            }

            // 文件都清完后，把广告商的专属文件夹本身也冻上（空文件夹也算），
            // 这样它们连新建文件备货都做不到。文件夹冻结失败只警告，不算清零失败。
            var frozenDirCount = 0
            var freezeDirFailureCount = 0
            var directoryRoots: [String: String] = [:]
            for file in targets {
                let owner = file.bundleID.isEmpty ? LocalADBlockRule.dynamicSplashBundleID : file.bundleID
                let located = location(of: file, ownerID: owner)
                if let root = self.channel.rootPath(bundleID: owner, groupID: located.groupID) {
                    directoryRoots[root] = owner
                }
            }
            for (root, owner) in directoryRoots {
                for relative in LocalADBlockRule.freezeDirectories(container: root, channel: self.channel, ownerBundleID: owner) {
                    let full = root + "/" + relative
                    if self.channel.isImmutable(full) {
                        frozenDirCount += 1
                        continue
                    }
                    do {
                        self.freezePaceTick(&freezePace)
                        try self.channel.setImmutable(full, true)
                        guard self.channel.isImmutable(full) else { throw ChannelFailure("文件夹冻结状态未能确认") }
                        frozenDirCount += 1
                        self.log("已冻结文件夹：\(relative)", .success)
                    } catch {
                        freezeDirFailureCount += 1
                        self.log("冻结文件夹失败：\(relative)：\(error.localizedDescription)", .warning)
                    }
                }
            }

            // 第 52 条：这次清的文件所在的文件夹，逐个登记守护并
            // 把文件夹本身冻上。之后新广告落回这些文件夹，启动
            // 巡查会一并清掉，不再「第三次冷启动又出现」。
            var newGuards: [DirectoryGuard] = []
            var guardKeys = Set<String>()
            for file in targets {
                let owner = file.bundleID.isEmpty ? LocalADBlockRule.dynamicSplashBundleID : file.bundleID
                let ownerName = file.appName.isEmpty ? LocalADBlockRule.dynamicSplashDisplayName : file.appName
                let located = location(of: file, ownerID: owner)
                guard located.isKnown,
                      let guardItem = self.makeDirectoryGuard(bundleID: owner, appName: ownerName,
                                                              groupID: located.groupID,
                                                              fileRelativePath: file.relativePath),
                      guardKeys.insert(Self.guardKey(guardItem)).inserted
                else { continue }
                newGuards.append(guardItem)
            }
            for guardItem in newGuards {
                guard let root = self.channel.rootPath(bundleID: guardItem.bundleID, groupID: guardItem.groupID) else { continue }
                let full = root + "/" + guardItem.relativePath
                guard !self.channel.isImmutable(full) else { continue }
                do {
                    self.freezePaceTick(&freezePace)
                    try self.channel.setImmutable(full, true)
                    guard self.channel.isImmutable(full) else { throw ChannelFailure("文件夹冻结状态未能确认") }
                    self.log("已冻结文件夹（整夹守护）：\(guardItem.relativePath)", .success)
                } catch {
                    self.log("冻结文件夹失败：\(guardItem.relativePath)：\(error.localizedDescription)", .warning)
                }
            }

            flushClearLog()
            if freezeLogBatch % 40 != 0 {
                self.log("已冻结 \(frozenCount) 个", .success)
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.busyText = ""
                self.workProgress = nil
                var recipeKeys = Set(self.store.file.recipes.map { Self.recipeKey($0) })
                for recipe in newRecipes where recipeKeys.insert(Self.recipeKey(recipe)).inserted {
                    self.store.file.recipes.append(recipe)
                }
                var knownGuards = Set(self.store.file.directoryGuards.map { Self.guardKey($0) })
                for guardItem in newGuards where knownGuards.insert(Self.guardKey(guardItem)).inserted {
                    self.store.file.directoryGuards.append(guardItem)
                }
                let recipesSaved = self.store.save()
                self.recipes = self.store.file.recipes
                self.directoryGuards = self.store.file.directoryGuards
                self.backups = self.store.file.backups.sorted { $0.createdAt > $1.createdAt }
                if !recipesSaved {
                    self.log("文件已清零，但守护配方未能保存到本机；重启后可能无法自动复查", .warning)
                }

                if !deferredFreeze.isEmpty {
                    var stillDeferred: [String] = []
                    for path in deferredFreeze {
                        if self.channel.isImmutable(path) { continue }
                        if self.footprintMB() >= self.memoryGuardMB {
                            stillDeferred.append(path)
                            continue
                        }
                        do {
                            try self.channel.setImmutable(path, true)
                            if !self.channel.isImmutable(path) { throw ChannelFailure("冻结状态未能确认") }
                        } catch {
                            stillDeferred.append(path)
                        }
                    }
                    if stillDeferred.isEmpty {
                        self.log("已补冻结 \(deferredFreeze.count) 个文件", .success)
                    } else {
                        var attempts = (UserDefaults.standard.dictionary(forKey: "ls.deferredFreezeAttempts") as? [String: Int]) ?? [:]
                        for path in stillDeferred { attempts[path, default: 0] += 1 }
                        let giveUp = stillDeferred.filter { (attempts[$0] ?? 0) >= 3 }
                        let keep = stillDeferred.filter { (attempts[$0] ?? 0) < 3 }
                        for path in giveUp { attempts.removeValue(forKey: path) }
                        UserDefaults.standard.set(keep, forKey: "ls.deferredFreeze")
                        UserDefaults.standard.set(attempts, forKey: "ls.deferredFreezeAttempts")
                        if !giveUp.isEmpty {
                            self.log("这些文件重试 3 次仍冻不上，已停止重试：\(giveUp.prefix(8).joined(separator: "；"))", .warning)
                        }
                        if !keep.isEmpty {
                            self.log("还有 \(keep.count) 个文件没冻上，下次清零会再补冻", .warning)
                        }
                    }
                }
                if paused {
                    self.log("已暂停：已清掉 \(done) 个文件，待清除清单已保留", .warning)
                } else {
                    self.log("清零完成：\(done) 个文件已截断为 0 字节", .success)
                }
                let clearElapsed = Date().timeIntervalSince1970 - clearStartedAt
                let paceSeconds = Double(freezePace / 10) * 0.06
                let otherSeconds = max(0, clearElapsed - timeBackup - timeTruncate)
                let avgMS = done > 0 ? clearElapsed / Double(done) * 1000 : 0
                self.log("清零耗时：\(String(format: "%.1f", clearElapsed)) 秒，\(done) 个文件平均 \(String(format: "%.0f", avgMS)) ms/个；拷贝+登记 \(String(format: "%.1f", timeBackup)) 秒，截断 \(String(format: "%.1f", timeTruncate)) 秒，其余 \(String(format: "%.1f", otherSeconds)) 秒（其中冻结限速睡眠约 \(String(format: "%.1f", paceSeconds)) 秒）", .info)
                if frozenCount > 0 {
                    self.log("清零的文件已全部冻结：\(frozenCount) 个", .success)
                }
                if freezeFailureCount > 0 {
                    self.log("有 \(freezeFailureCount) 个文件没冻上，详情看上面", .warning)
                }
                if frozenDirCount > 0 {
                    self.log("广告商的文件夹已冻结：\(frozenDirCount) 个", .success)
                }
                if freezePace >= 10 {
                    self.log("这次要冻的东西多，已分批慢慢冻结", .info)
                }
                if freezeDirFailureCount > 0 {
                    self.log("有 \(freezeDirFailureCount) 个文件夹没冻上，详情看上面", .warning)
                }
                let dbNote = skippedDB > 0
                    ? "另有 \(skippedDB) 个数据库文件已跳过（被应用占用着、清不动，也不是广告素材）。"
                    : ""
                let completionText: String
                if failures.isEmpty {
                    completionText = (frozenCount > 0
                        ? "去除完成：\(done) 个文件已截断为 0 字节，全部已冻结。请把处理过的应用完全退出，再重新打开看看。"
                        : "去除完成：\(done) 个文件已截断为 0 字节。请把处理过的应用完全退出，再重新打开看看。") + dbNote
                } else {
                    self.log("有 \(failures.count) 个文件清不动、已跳过：\(failures.joined(separator: "；"))", .warning)
                    completionText = "去除完成：\(done) 个文件已清掉。另有 \(failures.count) 个文件清不动、已经跳过（多半是正被应用占用着），详情看日志。" + dbNote
                }
                // 暂停时清单必须留着：同一次进程内点「继续去除」直接接着清，
                // 重开 App 也能从落盘文件恢复。之前这里无条件清空/删文件，
                // 所以每次暂停后都只能重新扫描。
                if !paused {
                    if let onlyGroup {
                        self.scanTargets.removeAll { $0.group == onlyGroup }
                    } else {
                        self.scanTargets = []
                    }
                    self.discardPendingScan()
                }
                self.checkRecipes(silent: true)
                self.endLongOperation()
                if paused {
                    if !useFastMode, WriteBudget.exhausted {
                        // 只给「继续」，不解释额度。
                        self.offerBudgetOverride = true
                    } else if self.longOperationExpired {
                        self.presentCompletionAlert("已暂停：系统收回了后台时间，已经清掉 \(done) 个文件。点主页的「继续去除」接着清就行，剩下的会自动跳过已清掉的文件，不用重新扫描。")
                    } else {
                        self.presentCompletionAlert("已暂停：内存接近单进程上限，已经清掉 \(done) 个文件。点主页的「继续去除」接着清就行，剩下的会自动跳过已清掉的文件，不用重新扫描。")
                    }
                } else {
                    self.presentCompletionAlert(completionText + (recipesSaved ? "" : " 注意：本机守护记录保存失败，请检查存储空间并复查。"))
                }
            }
        }
    }

    // MARK: - Backups

    func restoreAll() {
        guard requireChannel() else { return }
        let records = backupManager.originalBackups().filter { !isWhitelisted($0.bundleID) }
        guard !records.isEmpty else {
            alertText = "还没有备份可以还原。"
            return
        }
        performRestore(records, resumable: true)
    }

    /// 批量还原选中的备份：只还原选中里属于「原件」的那几份
    /// （同一文件有多份备份时写回最早的那份，和全部还原一个口径）。
    func restoreBackups(_ selected: [BackupRecord]) {
        guard requireChannel() else { return }
        let ids = Set(selected.map { $0.id })
        let records = backupManager.originalBackups().filter { ids.contains($0.id) && !isWhitelisted($0.bundleID) }
        guard !records.isEmpty else {
            alertText = "选中的备份里没有可还原的原件。"
            return
        }
        performRestore(records)
    }

    /// 第 104 条：这个错是不是「原来的位置已不存在」（备份层对
    /// 文件夹整夹被删单独报的那句）。
    private func isLocationGone(_ error: Error) -> Bool {
        error.localizedDescription.contains("原来的位置已经不存在")
    }

    private func performRestore(_ records: [BackupRecord], resumable: Bool = false) {
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        let records = records.filter { !isWhitelisted($0.bundleID) }
        guard !records.isEmpty else {
            alertText = "选中的备份均属于白名单应用，已跳过还原。"
            return
        }
        isBusy = true
        beginLongOperation("批量还原")
        busyText = "正在还原 \(records.count) 个文件…"
        workProgress = WorkProgress(label: "正在还原备份", done: 0, total: records.count, detail: nil)
        log("开始还原：\(records.count) 个备份，逐个写回并核对 MD5", .notice)

        work.async {
            var restored = 0
            var failures: [String] = []
            var goneFiles: [String] = []
            var skippedDB = 0
            var paused = false
            // 分批续跑：上次还原到一半被系统杀掉时，游标还留着；这次从
            // 下一条接着来，不用把几千个备份从头再写一遍。
            var startIndex = 0
            if resumable, let saved = UserDefaults.standard.string(forKey: "ls.restoreCursorID"),
               let idx = records.firstIndex(where: { $0.id.uuidString == saved }), idx + 1 < records.count {
                startIndex = idx + 1
                self.log("接着上次的进度还原：从第 \(startIndex + 1) / \(records.count) 个继续", .notice)
            }
            // 文件夹冻着的话先解开，还原才算全套撤销；共享组也按记录里的 groupID 定位。
            let roots = Set(records.compactMap { self.channel.rootPath(bundleID: $0.bundleID, groupID: $0.groupID) })
            for root in roots {
                let owner = records.first(where: { self.channel.rootPath(bundleID: $0.bundleID, groupID: $0.groupID) == root })?.bundleID ?? ""
                for relative in LocalADBlockRule.freezeDirectories(container: root, channel: self.channel, ownerBundleID: owner) {
                    let full = root + "/" + relative
                    if self.channel.isImmutable(full) {
                        do {
                            try self.channel.setImmutable(full, false)
                            guard !self.channel.isImmutable(full) else { throw ChannelFailure("文件夹解冻状态未能确认") }
                            self.log("已解冻文件夹：\(relative)", .notice)
                        } catch {
                            self.log("文件夹解冻失败：\(relative)：\(error.localizedDescription)", .warning)
                        }
                    }
                }
            }
            var processed = startIndex
            for record in records[startIndex...] {
                if self.longOperationExpired { paused = true; break }
                // 每 200 个记一次内存检查点：交还闲置页，过闸门就停；
                // 游标已存，重新打开 App 接着还原，不用从头来。
                if processed > startIndex, processed % 20 == 0 {
                    if processed % 200 == 0 {
                        let beforeMB = self.footprintMB()
                        _ = malloc_zone_pressure_relief(nil, 0)
                        let afterMB = self.footprintMB()
                        self.log("还原检查点：\(processed)/\(records.count)，\(self.residentMB())，交还 \(max(0, beforeMB - afterMB)) MB", .info)
                        if self.footprintMB() >= self.memoryGuardMB {
                            paused = true
                            self.log("内存接近单进程上限：先停下，重新打开 App 后再点还原（游标已保存）", .warning)
                            break
                        }
                    }
                    if WriteBudget.exhausted {
                        paused = true
                        self.log("还原已暂停：停在文件边界，下次接着还原", .warning)
                        break
                    }
                }
                let fileName = (record.relativePath as NSString).lastPathComponent
                DispatchQueue.main.async {
                    self.workProgress = WorkProgress(label: "正在还原备份", done: processed,
                                                     total: records.count, detail: "当前：\(fileName)")
                }
                // 数据库文件同清零：写回必然失败、还会弄坏界面，跳过。
                if DatabaseFile.matches(relativePath: record.relativePath) {
                    skippedDB += 1
                    processed += 1
                    self.log("跳过数据库文件的还原：\(record.relativePath)", .info)
                    continue
                }
                do {
                    guard let root = self.channel.rootPath(bundleID: record.bundleID, groupID: record.groupID) else {
                        throw ChannelFailure("找不到 \(record.appName) 的数据容器")
                    }
                    _ = try autoreleasepool {
                            try self.backupManager.restore(record, container: root, channel: self.channel)
                        }
                    restored += 1
                    self.log("已还原并核对 MD5：\(record.relativePath)", .success)
                } catch {
                    if self.isLocationGone(error) {
                        goneFiles.append(record.relativePath)
                        self.log("原来的位置已不存在、写不回去：\(record.relativePath)", .info)
                    } else {
                        failures.append("\(record.relativePath)：\(error.localizedDescription)")
                        self.log("跳过这个文件（还原不了）：\(record.relativePath)：\(error.localizedDescription)", .warning)
                    }
                }
                processed += 1
                if processed % 40 == 0 {
                    UserDefaults.standard.set(record.id.uuidString, forKey: "ls.restoreCursorID")
                }
            }
            DispatchQueue.main.async {
                self.endLongOperation()
                if !paused { UserDefaults.standard.removeObject(forKey: "ls.restoreCursorID") }
                self.isBusy = false
                self.busyText = ""
                self.workProgress = nil
                let dbNote = skippedDB > 0
                    ? "另有 \(skippedDB) 个数据库文件已跳过（被应用占用着，还原不了）。"
                    : ""
                let completionText: String
                if failures.isEmpty && goneFiles.isEmpty {
                    self.log("还原完成：\(restored) 个文件已写回，MD5 全部一致", .success)
                    completionText = "还原完成：\(restored) 个文件已写回，MD5 全部一致。" + dbNote
                } else {
                    var logParts = ["还原完成：\(restored) 个已写回"]
                    if !failures.isEmpty { logParts.append("\(failures.count) 个没还原成、已跳过：\(failures.joined(separator: "；"))") }
                    if !goneFiles.isEmpty { logParts.append("\(goneFiles.count) 个原来的位置已不存在：\(goneFiles.joined(separator: "；"))") }
                    self.log(logParts.joined(separator: "，"), .warning)
                    var textParts = ["还原完成：\(restored) 个文件已写回"]
                    if !failures.isEmpty { textParts.append("\(failures.count) 个没还原成、已跳过（多半是正被应用占着），详情看日志") }
                    if !goneFiles.isEmpty { textParts.append("\(goneFiles.count) 个原来的位置已不存在、写不回去，备份还留着，可以直接删掉这几份") }
                    completionText = textParts.joined(separator: "；") + "。" + dbNote
                }
                self.checkRecipes(silent: true)
                if paused {
                    self.presentCompletionAlert("已暂停：已经还原 \(restored) 个。回到前台后再点「还原全部」，会接着上次的进度继续。")
                } else {
                    self.presentCompletionAlert(completionText)
                }
            }
        }
    }

    func restore(_ record: BackupRecord) {
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        guard requireChannel() else { return }
        if DatabaseFile.matches(relativePath: record.relativePath) {
            alertText = "这是数据库文件，正被应用占用着，还原不了，已跳过。"
            return
        }
        guard let root = channel.rootPath(bundleID: record.bundleID, groupID: record.groupID) else {
            alertText = "找不到 \(record.appName) 的数据容器。"
            return
        }
        isBusy = true
        busyText = "正在还原…"
        // 单独还原的真进度（清单第 22 条）：底层是一次整段写回，没有
        // 中间回报，就盯着目标文件在磁盘上的实际大小看——写回是先
        // 清空再顺序写，大小从 0 长到原件大小，数是真的，不编。
        let targetPath = root + "/" + record.relativePath
        let totalBytes = Int(clamping: record.originalSize)
        let fileName = (record.relativePath as NSString).lastPathComponent
        workProgress = WorkProgress(label: "正在还原 \(fileName)",
                                    done: Int(clamping: channel.item(at: targetPath)?.size ?? 0),
                                    total: totalBytes > 0 ? totalBytes : nil,
                                    detail: nil,
                                    isBytes: true)
        let poller = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        poller.schedule(deadline: .now() + 0.2, repeating: 0.2)
        poller.setEventHandler { [weak self] in
            guard let self, let item = self.channel.item(at: targetPath) else { return }
            DispatchQueue.main.async {
                guard self.isBusy, self.workProgress != nil else { return }
                self.workProgress = WorkProgress(label: "正在还原 \(fileName)",
                                                 done: Int(clamping: item.size),
                                                 total: totalBytes > 0 ? totalBytes : nil,
                                                 detail: nil,
                                                 isBytes: true)
            }
        }
        poller.resume()
        work.async {
            do {
                _ = try self.backupManager.restore(record, container: root, channel: self.channel)
                poller.cancel()
                DispatchQueue.main.async {
                    self.isBusy = false
                    self.busyText = ""
                    self.workProgress = nil
                    self.log("已还原并核对 MD5：\(record.relativePath)", .success)
                    self.checkRecipes(silent: true)
                    self.alertText = "已还原：\(record.relativePath)，MD5 一致。"
                }
            } catch {
                poller.cancel()
                DispatchQueue.main.async {
                    self.isBusy = false
                    self.busyText = ""
                    self.workProgress = nil
                    self.log("还原失败：\(error.localizedDescription)", .warning)
                    self.alertText = "还原失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func deleteBackup(_ record: BackupRecord) {
        deleteBackups([record])
    }

    func deleteAllBackups() {
        deleteBackups(store.file.backups)
    }

    func deleteBackups(forApp bundleID: String) {
        deleteBackups(store.file.backups.filter { $0.bundleID == bundleID })
    }

    /// 第 67 条：删除备份默认先恢复再删——先把备份写回文件，
    /// 恢复成功才删；恢复失败的留着不删并报错。同一文件有多份
    /// 备份时按原件口径：只写回最早那份，成功后同组一起删。
    /// 数据库文件还原不了（正被应用占用），这类备份直接删、
    /// 结果里注明。
    func deleteBackups(_ selected: [BackupRecord]) {
        let ids = Set(selected.map { $0.id })
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        let records = store.file.backups.filter { ids.contains($0.id) }
        guard !records.isEmpty else {
            alertText = "先选择要删除的备份。"
            return
        }
        guard requireChannel() else { return }
        isBusy = true
        busyText = "正在先恢复、再删除备份…"
        workProgress = WorkProgress(label: "正在恢复并删除备份", done: 0, total: records.count, detail: nil)
        work.async {
            // 按文件分组：同组只写回最早那份（原件口径，与全部还原一致）。
            var groups: [String: [BackupRecord]] = [:]
            for record in records {
                let key = "\(record.bundleID)|\(record.groupID ?? "")|\(record.relativePath)"
                groups[key, default: []].append(record)
            }
            // 先把涉及容器的广告文件夹解冻（和还原一个口径）。
            let roots = Set(records.compactMap { self.channel.rootPath(bundleID: $0.bundleID, groupID: $0.groupID) })
            for root in roots {
                let owner = records.first(where: { self.channel.rootPath(bundleID: $0.bundleID, groupID: $0.groupID) == root })?.bundleID ?? ""
                for relative in LocalADBlockRule.freezeDirectories(container: root, channel: self.channel, ownerBundleID: owner) {
                    let full = root + "/" + relative
                    if self.channel.isImmutable(full) {
                        do {
                            try self.channel.setImmutable(full, false)
                            self.log("已解冻文件夹：\(relative)", .notice)
                        } catch {
                            self.log("文件夹解冻失败：\(relative)：\(error.localizedDescription)", .warning)
                        }
                    }
                }
            }
            var deletableIDs = Set<UUID>()
            var restoredFiles = 0
            var dbOnlyFiles = 0
            var keptFiles: [String] = []
            var goneFiles: [String] = []
            var processed = 0
            for group in groups.values {
                let sorted = group.sorted { $0.createdAt < $1.createdAt }
                guard let original = sorted.first else { continue }
                let doneSnapshot = processed
                DispatchQueue.main.async {
                    self.workProgress = WorkProgress(label: "正在恢复并删除备份", done: doneSnapshot,
                                                     total: records.count,
                                                     detail: "当前：\((original.relativePath as NSString).lastPathComponent)")
                }
                if DatabaseFile.matches(relativePath: original.relativePath) {
                    dbOnlyFiles += 1
                    deletableIDs.formUnion(sorted.map { $0.id })
                    self.log("数据库备份还原不了、直接删除：\(original.relativePath)", .info)
                } else if let root = self.channel.rootPath(bundleID: original.bundleID, groupID: original.groupID) {
                    do {
                        _ = try self.backupManager.restore(original, container: root, channel: self.channel)
                        restoredFiles += 1
                        deletableIDs.formUnion(sorted.map { $0.id })
                        self.log("已先恢复：\(original.relativePath)，这份备份可以删了", .success)
                    } catch {
                        if self.isLocationGone(error) {
                            // 第 104 条补正：原位置整个没了，恢复永远
                            // 不可能成功，「先恢复再删」对它没有意义
                            // ——跟数据库文件一个口径，直接删。
                            goneFiles.append(original.relativePath)
                            deletableIDs.formUnion(sorted.map { $0.id })
                            self.log("原来的位置已不存在、恢复不了，备份直接删除：\(original.relativePath)", .info)
                        } else {
                            keptFiles.append(original.relativePath)
                            self.log("恢复失败、备份已保留：\(original.relativePath)：\(error.localizedDescription)", .warning)
                        }
                    }
                } else {
                    keptFiles.append(original.relativePath)
                    self.log("找不到容器、备份已保留：\(original.relativePath)", .warning)
                }
                processed += group.count
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.busyText = ""
                self.workProgress = nil
                let toDelete = self.store.file.backups.filter { deletableIDs.contains($0.id) }
                if !toDelete.isEmpty {
                    let previous = self.store.file.backups
                    self.store.file.backups.removeAll { deletableIDs.contains($0.id) }
                    if self.store.save() {
                        // blob 记录的字节在 blobs/ 下，不在「一条记录一个目录」里；
                        // 只删目录的话，用户删完备份磁盘一点不回来（要等下次启动的
                        // 垃圾回收）。两种格式各删各的。
                        var failedDirs = 0
                        for record in toDelete {
                            let target: URL? = record.storageKind == "blob"
                                ? self.store.blobURL(for: record.localFileName)
                                : self.store.backupDirectoryURL(for: record.id)
                            guard let target, FileManager.default.fileExists(atPath: target.path) else { continue }
                            do { try FileManager.default.removeItem(at: target) }
                            catch { failedDirs += 1 }
                        }
                        if failedDirs > 0 {
                            self.log("另有 \(failedDirs) 个备份文件未能清理。", .warning)
                        }
                    } else {
                        self.store.file.backups = previous
                        self.log("备份索引保存失败，已取消删除；原备份仍保留（文件已经恢复写回）。", .warning)
                    }
                }
                self.backups = self.store.file.backups.sorted { $0.createdAt > $1.createdAt }
                var parts: [String] = []
                if restoredFiles > 0 { parts.append("已先恢复再删除：\(restoredFiles) 个文件已写回、对应备份已删除") }
                if dbOnlyFiles > 0 { parts.append("\(dbOnlyFiles) 个数据库文件还原不了、备份已直接删除") }
                if !keptFiles.isEmpty { parts.append("\(keptFiles.count) 个文件恢复失败、备份已保留：\(keptFiles.prefix(3).joined(separator: "；"))") }
                if !goneFiles.isEmpty { parts.append("\(goneFiles.count) 个文件原来的位置已不存在、恢复不了，备份已直接删除：\(goneFiles.prefix(3).joined(separator: "；"))") }
                let message = parts.isEmpty ? "没有删掉任何备份。" : parts.joined(separator: "。") + "。"
                self.log(message, keptFiles.isEmpty ? .notice : .warning)
                self.alertText = message
                self.checkRecipes(silent: true)
            }
        }
    }

    /// 清理残留备份文件（Grace 2026-12-09 定）：备份页仅在备份为空时
    /// 显示。删的是备份文件夹顶层不挂任何现存记录的目录（老版本按份
    /// 存的目录、备份/还原中途被杀留下的暂存目录）；纯本机文件操作，
    /// 不走通道。进度按已腾出的字节走（真进度），结束把删掉的个数和
    /// 腾出的大小报给界面弹窗。
    func cleanOrphanedBackups(completion: @escaping (_ icon: String, _ title: String, _ message: String) -> Void) {
        guard !isBusy else { return }
        guard let orphans = store.orphanedBackupDirectories() else {
            completion("exclamationmark.triangle", "清理残留备份文件", "备份索引读取失败，这次先不清理。")
            return
        }
        guard !orphans.isEmpty else {
            completion("info.circle", "清理残留备份文件", "没有发现残留备份文件。")
            return
        }
        isBusy = true
        busyText = "正在清理残留备份文件…"
        work.async {
            // 先逐个量大小：总数和总字节都知道了，进度条才是真的。
            var sizes: [(url: URL, size: Int64)] = []
            var total: Int64 = 0
            for url in orphans {
                let size = LibraryStore.directorySize(url)
                sizes.append((url, size))
                total += size
            }
            DispatchQueue.main.async {
                self.workProgress = WorkProgress(label: "正在清理残留备份文件", done: 0,
                                                 total: Int(total), detail: "已删 0 / \(sizes.count) 个文件夹",
                                                 isBytes: true)
            }
            var freed: Int64 = 0
            var deleted = 0
            var failed = 0
            for entry in sizes {
                do {
                    try LibraryStore.removeTreeClearingFlags(entry.url)
                    freed += entry.size
                    deleted += 1
                } catch {
                    failed += 1
                    // 失败原因必须进日志：首轮真机 1,974 个删不掉时日志
                    // 里只有个数、没原因，只能靠猜（2026-12-09 教训）。
                    if failed <= 5 {
                        self.log("清理残留备份文件：删不掉 \(entry.url.lastPathComponent)：\(error.localizedDescription)", .warning)
                    }
                }
                let freedNow = freed
                let deletedNow = deleted
                DispatchQueue.main.async {
                    self.workProgress = WorkProgress(label: "正在清理残留备份文件", done: Int(freedNow),
                                                     total: Int(total), detail: "已删 \(deletedNow) / \(sizes.count) 个文件夹",
                                                     isBytes: true)
                }
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.busyText = ""
                self.workProgress = nil
                if deleted > 0 {
                    self.log("清理残留备份文件：删掉 \(deleted) 个文件夹，腾出 \(freed) 字节\(failed > 0 ? "；另有 \(failed) 个没删掉" : "")", .success)
                    completion("checkmark.circle", "清理完成", "删掉 \(deleted) 个残留文件夹，腾出约 \(Format.bytes(UInt64(freed)))。")
                } else {
                    self.log("清理残留备份文件：\(failed) 个文件夹都没删掉", .warning)
                    completion("exclamationmark.triangle", "清理残留备份文件", "残留文件夹没能删掉，请稍后再试。")
                }
            }
        }
    }

    func takeSnapshot(before: Bool) {
        guard requireChannel() else { return }
        let scope = findAdScope
        guard !scope.isEmpty else {
            alertText = "先选一个目标应用，或先用一键勾选。"
            return
        }
        if !before && beforeSnapshots.isEmpty {
            alertText = "请先拍第一次快照。"
            return
        }
        let multi = scope.count > 1
        isBusy = true
        busyText = before ? "正在拍第一次快照…" : "正在拍第二次快照…"
        let snapshotLabel = before ? "正在拍第一次快照" : "正在拍第二次快照"
        workProgress = WorkProgress(label: snapshotLabel, done: 0,
                                    total: multi ? scope.count : nil, detail: nil)
        work.async {
            var snaps: [String: ContainerSnapshot] = [:]
            var failedNames: [String] = []
            var containersDone = 0
            for container in scope {
                // 共享组容器不在应用容器登记里，直接用它自己的路径。
                let resolvedRoot = container.isGroup ? container.path : self.channel.containerPath(for: container.bundleID)
                guard let root = resolvedRoot else {
                    failedNames.append(container.name)
                    containersDone += 1
                    continue
                }
                do {
                    snaps[container.bundleID] = try SnapshotDiff.take(
                        bundleID: container.bundleID,
                        root: root,
                        channel: self.channel,
                        onProgress: { files in
                            DispatchQueue.main.async {
                                self.workProgress = WorkProgress(
                                    label: snapshotLabel,
                                    done: containersDone,
                                    total: multi ? scope.count : nil,
                                    detail: "当前：\(container.name) · 已扫 \(WorkProgress.countText(files)) 个文件")
                            }
                        })
                } catch {
                    failedNames.append(container.name)
                }
                containersDone += 1
                let doneNow = containersDone
                DispatchQueue.main.async {
                    self.workProgress = WorkProgress(
                        label: snapshotLabel,
                        done: doneNow,
                        total: multi ? scope.count : nil,
                        detail: nil)
                }
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.busyText = ""
                self.workProgress = nil
                let totalFiles = snaps.values.reduce(0) { $0 + $1.fileCount }
                if before {
                    self.beforeSnapshots = snaps
                    self.afterSnapshots = [:]
                    self.beforeSnapshot = snaps.values.first
                    self.afterSnapshot = nil
                    self.candidates = []
                    self.selectedCandidatePaths = []
                    let incomplete = snaps.values.filter { $0.truncated }.count
                    self.log("第一次快照完成：\(snaps.count) 个应用，共 \(totalFiles) 个文件\(incomplete > 0 ? "；其中 \(incomplete) 个扫描不完整" : "")",
                             incomplete > 0 ? .warning : .success)
                    let nextStep = multi
                        ? "现在去打开有广告的应用，让开屏广告播一次，再回来拍第二次快照。"
                        : "现在去打开\(scope[0].name)，让开屏广告播一次，再回来拍第二次快照。"
                    self.alertText = incomplete > 0
                        ? "有 \(incomplete) 个应用未能完整扫描。请先检查日志/访问权限，再进行对比；\(nextStep)"
                        : nextStep
                } else {
                    self.afterSnapshots = snaps
                    self.afterSnapshot = snaps.values.first
                    var all: [DiffCandidate] = []
                    var incompleteNames: [String] = []
                    for container in scope {
                        guard let first = self.beforeSnapshots[container.bundleID],
                              let second = snaps[container.bundleID] else {
                            incompleteNames.append(container.name)
                            continue
                        }
                        guard !first.truncated, !second.truncated else {
                            incompleteNames.append(container.name)
                            continue
                        }
                        all += SnapshotDiff.diff(before: first, after: second, appName: container.name)
                    }
                    all.sort { first, second in
                        if first.isNew != second.isNew { return first.isNew }
                        if first.isNew { return first.modified > second.modified }
                        return first.delta > second.delta
                    }
                    self.candidates = Array(all.prefix(400))
                    self.selectedCandidatePaths = incompleteNames.isEmpty
                        ? Set(self.candidates.filter { $0.autoVerdict }.map { $0.id })
                        : []
                    self.log("第二次快照完成：\(snaps.count) 个应用，共 \(totalFiles) 个文件，\(self.candidates.count) 个候选\(incompleteNames.isEmpty ? "" : "；扫描不完整：\(incompleteNames.joined(separator: "、"))")",
                             incompleteNames.isEmpty ? .success : .warning)
                    if !incompleteNames.isEmpty {
                        self.alertText = "以下应用扫描不完整，已跳过它们的前后对比：\(incompleteNames.joined(separator: "、"))。请检查日志/访问权限后重新拍快照。"
                    } else {
                        self.alertText = self.candidates.isEmpty
                            ? "完整扫描后没有发现新文件或变大的文件。可以再让广告播一次试试。"
                            : "请勾选确实是广告素材的文件，再点去除。"
                    }
                }
                if !failedNames.isEmpty {
                    self.log("这些应用没拍上快照（找不到容器）：\(failedNames.joined(separator: "、"))", .warning)
                }
            }
        }
    }

    /// 找广告「自动判定」一组：把选择换成自动判定的候选，供一键清零用。
    func selectAutoCandidates() {
        let completeBundleIDs = Set(afterSnapshots.values.filter { !$0.truncated }.map { $0.bundleID })
        selectedCandidatePaths = Set(candidates.filter {
            completeBundleIDs.contains($0.bundleID) && $0.autoVerdict
        }.map { $0.id })
    }

    func clearSelectedCandidates() {
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        guard requireChannel() else { return }
        let selected = candidates.filter { selectedCandidatePaths.contains($0.id) }
        guard !selected.isEmpty else {
            alertText = "请先勾选要去除的文件。"
            return
        }
        isBusy = true
        busyText = "正在去除确认的素材…"
        workProgress = WorkProgress(label: "正在去除确认的素材", done: 0,
                                    total: selected.count, detail: nil)
        work.async {
            var done = 0
            var failure: String?
            var skippedDB = 0
            var skippedActiveFiles = 0
            var freezePace = 0
            var freezeFailureCount = 0
            var newBackups: [BackupRecord] = []
            var newRecipes: [Recipe] = []
            var newGuards: [DirectoryGuard] = []
            for (index, candidate) in selected.enumerated() {
                defer { self.reportWorkProgress(label: "正在去除确认的素材", done: index + 1, total: selected.count) }
                let root = candidate.containerRoot.isEmpty
                    ? (self.channel.containerPath(for: candidate.bundleID) ?? "")
                    : candidate.containerRoot
                guard !root.isEmpty else {
                    failure = "\(candidate.appName)：找不到容器"
                    continue
                }
                let appBundleID = candidate.bundleID.isEmpty ? self.target.bundleID : candidate.bundleID
                let appName = candidate.appName.isEmpty ? self.target.name : candidate.appName
                guard !self.isWhitelisted(appBundleID) else {
                    failure = "\(appName)：该应用已加入排除白名单，已跳过"
                    continue
                }
                let parts = candidate.relativePath.split(separator: "/", omittingEmptySubsequences: false)
                guard !candidate.relativePath.isEmpty, candidate.relativePath.count <= 512, !candidate.relativePath.hasPrefix("/"),
                      !candidate.relativePath.contains("\\"), !candidate.relativePath.unicodeScalars.contains(where: { $0.value == 0 }),
                      parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                    failure = "\(candidate.appName)：候选路径不安全，已跳过"
                    continue
                }
                let full = root.hasSuffix("/") ? root + candidate.relativePath : root + "/" + candidate.relativePath
                let changeKey = appBundleID + "\n" + full
                let now = Date().timeIntervalSince1970
                if let lastFailure = self.unstableClearFailureTimes[changeKey], now - lastFailure > self.unstableClearCooldown {
                    self.unstableClearFailureCounts.removeValue(forKey: changeKey)
                    self.unstableClearFailureTimes.removeValue(forKey: changeKey)
                }
                if (self.unstableClearFailureCounts[changeKey] ?? 0) >= self.unstableClearFailureLimit {
                    skippedActiveFiles += 1
                    self.log("应用正在使用中，暂时跳过：\(appName) \(candidate.relativePath)。关闭应用后再试", .notice)
                    continue
                }
                if DatabaseFile.matches(relativePath: candidate.relativePath) {
                    skippedDB += 1
                    self.log("跳过数据库文件：\(appName) \(candidate.relativePath)", .info)
                    continue
                }
                let wasImmutable = self.channel.isImmutable(full)
                do {
                    guard let current = self.channel.item(at: full),
                          !current.isDirectory, !current.isSymlink else {
                        throw ChannelFailure("目标已不存在、不是普通文件或已变成符号链接")
                    }
                    guard current.size == candidate.size,
                          abs(current.modified.timeIntervalSince(candidate.modified)) <= 2 else {
                        throw ChannelFailure("文件在第二次快照后发生变化，已取消去除；请重新扫描")
                    }
                    let located = self.locateFile(path: full,
                                                  relativePath: candidate.relativePath,
                                                  ownerID: appBundleID)
                    let record = try self.backupManager.backup(path: full,
                                                               relativePath: candidate.relativePath,
                                                               bundleID: appBundleID,
                                                               appName: appName,
                                                               source: "前后对比确认",
                                                               groupID: located.groupID,
                                                               channel: self.channel)
                    try self.store.registerBackup(record)
                    newBackups.append(record)
                    let sourceVersionAfterBackup = try self.channel.fileVersion(full)
                    guard let sourceVersion = record.sourceVersion,
                          sourceVersionAfterBackup.isSameObject(as: sourceVersion) else {
                        throw ChannelFailure("备份后源文件身份或内容发生变化，已取消去除")
                    }
                    if wasImmutable { try self.channel.setImmutable(full, false) }
                    guard let preWriteItem = try self.channel.inspectItem(at: full),
                          !preWriteItem.isDirectory, !preWriteItem.isSymlink,
                          preWriteItem.size == record.originalSize else {
                        throw ChannelFailure("备份后目标文件状态发生变化，已取消去除")
                    }
                    // truncate 在写入前会再核对身份和 MD5，这里不重复整文件读。
                    try self.channel.truncate(full, matching: record.sourceVersion, expectedMD5: record.md5.isEmpty ? nil : record.md5)
                    var frozen = false
                    do {
                        self.freezePaceTick(&freezePace)
                        try self.channel.setImmutable(full, true)
                        guard self.channel.isImmutable(full) else { throw ChannelFailure("冻结状态未能确认") }
                        frozen = true
                    } catch {
                        var finalError = error
                        if wasImmutable {
                            do {
                                try self.channel.setImmutable(full, true)
                                guard self.channel.isImmutable(full) else { throw ChannelFailure("冻结状态校验失败") }
                                frozen = true
                            } catch {
                                finalError = error
                            }
                        }
                        if !frozen {
                            freezeFailureCount += 1
                            self.log("已清零但冻结失败：\(appName) \(candidate.relativePath)：\(finalError.localizedDescription)", .warning)
                        }
                    }
                    done += 1
                    self.unstableClearFailureCounts.removeValue(forKey: changeKey)
                    self.unstableClearFailureTimes.removeValue(forKey: changeKey)
                    UserDefaults.standard.set(self.unstableClearFailureCounts, forKey: "ls.unstableClearFailureCounts")
                    UserDefaults.standard.set(self.unstableClearFailureTimes, forKey: "ls.unstableClearFailureTimes")
                    self.log("已清零确认的素材：\(appName) \(candidate.relativePath)", .success)
                    if located.isKnown {
                        newRecipes.append(Recipe(id: UUID(),
                                                 bundleID: appBundleID,
                                                 appName: appName,
                                                 relativePath: candidate.relativePath,
                                                 createdAt: Date(),
                                                 frozen: frozen,
                                                 placeholder: false,
                                                 lastCheckedAt: Date(),
                                                 lastState: RecipeState.normal.rawValue,
                                                 groupID: located.groupID,
                                                 source: Self.launchHackTargetGroup))
                        // 第 52 条：确认素材清零也登记文件夹守护。
                        if let guardItem = self.makeDirectoryGuard(bundleID: appBundleID, appName: appName,
                                                                   groupID: located.groupID,
                                                                   fileRelativePath: candidate.relativePath),
                           !newGuards.contains(where: { $0.bundleID == guardItem.bundleID && $0.relativePath == guardItem.relativePath && $0.groupID == guardItem.groupID }) {
                            newGuards.append(guardItem)
                        }
                    }
                } catch {
                    let failureMessage = error.localizedDescription
                    if failureMessage.localizedCaseInsensitiveContains("发生变化") || failureMessage.localizedCaseInsensitiveContains("changed") || failureMessage.contains("备份校验不一致") {
                        let count = (self.unstableClearFailureCounts[changeKey] ?? 0) + 1
                        self.unstableClearFailureCounts[changeKey] = count
                        self.unstableClearFailureTimes[changeKey] = Date().timeIntervalSince1970
                        UserDefaults.standard.set(self.unstableClearFailureCounts, forKey: "ls.unstableClearFailureCounts")
                        UserDefaults.standard.set(self.unstableClearFailureTimes, forKey: "ls.unstableClearFailureTimes")
                        if count >= self.unstableClearFailureLimit {
                            self.log("文件连续 \(count) 次在清零期间发生变化，后续 10 分钟暂时跳过：\(appName) \(candidate.relativePath)", .notice)
                        }
                    }
                    if wasImmutable, let current = self.channel.item(at: full),
                       !current.isDirectory, !current.isSymlink {
                        do {
                            try self.channel.setImmutable(full, true)
                        } catch {
                            self.log("恢复原冻结状态失败：\(appName) \(candidate.relativePath)：\(error.localizedDescription)", .warning)
                        }
                    }
                    if failure == nil {
                        failure = "\(candidate.relativePath)：\(error.localizedDescription)"
                    }
                    self.log("清零这个文件失败：\(appName) \(candidate.relativePath)：\(error.localizedDescription)", .warning)
                }
            }
            // 第 52 条：登记守护的文件夹本身也冻上（失败只警告）。
            for guardItem in newGuards {
                guard let root = self.channel.rootPath(bundleID: guardItem.bundleID, groupID: guardItem.groupID) else { continue }
                let full = root + "/" + guardItem.relativePath
                guard !self.channel.isImmutable(full) else { continue }
                do {
                    self.freezePaceTick(&freezePace)
                    try self.channel.setImmutable(full, true)
                    guard self.channel.isImmutable(full) else { throw ChannelFailure("文件夹冻结状态未能确认") }
                    self.log("已冻结文件夹（整夹守护）：\(guardItem.relativePath)", .success)
                } catch {
                    self.log("冻结文件夹失败：\(guardItem.relativePath)：\(error.localizedDescription)", .warning)
                }
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.busyText = ""
                self.workProgress = nil
                var recipeKeys = Set(self.store.file.recipes.map { Self.recipeKey($0) })
                for recipe in newRecipes where recipeKeys.insert(Self.recipeKey(recipe)).inserted {
                    self.store.file.recipes.append(recipe)
                }
                var knownGuards = Set(self.store.file.directoryGuards.map { Self.guardKey($0) })
                for guardItem in newGuards where knownGuards.insert(Self.guardKey(guardItem)).inserted {
                    self.store.file.directoryGuards.append(guardItem)
                }
                let recipesSaved = self.store.save()
                self.recipes = self.store.file.recipes
                self.directoryGuards = self.store.file.directoryGuards
                self.backups = self.store.file.backups.sorted { $0.createdAt > $1.createdAt }
                if !recipesSaved {
                    self.log("确认素材已清零，但守护配方未能保存到本机", .warning)
                }
                let dbNote = skippedDB > 0
                    ? "另有 \(skippedDB) 个数据库文件已跳过（被应用占用着、清不动，也不是广告素材）。"
                    : ""
                let busyNote = skippedActiveFiles > 0
                    ? "另有 \(skippedActiveFiles) 个文件因持续变化已暂时跳过；请关闭对应应用后再清理。"
                    : ""
                let freezeNote = freezeFailureCount > 0
                    ? "另有 \(freezeFailureCount) 个已去除文件未能确认冻结，请复查。"
                    : ""
                let completionText: String
                if let failure {
                    self.log("清零候选没有全部完成，没清成的：\(failure)", .warning)
                    completionText = "去除完成了一部分：\(done) 个已经清掉，有文件没清成（多半是正被应用占用着），详情看日志。" + dbNote + busyNote + freezeNote
                } else {
                    self.log("确认的素材已清零：\(done) 个，配方已存入守护列表", .success)
                    completionText = "已去除 \(done) 个素材，并加入已守护应用。" + dbNote + busyNote + freezeNote
                        + (recipesSaved ? "" : " 注意：本机守护记录保存失败，请检查存储空间并复查。")
                    self.candidates = []
                    self.selectedCandidatePaths = []
                }
                self.alertText = completionText + (recipesSaved ? "" : " 注意：本机守护记录保存失败，请检查存储空间并复查。")
            }
        }
    }

    // MARK: - 文件工具（大文件榜 / 搜文件名，找广告的辅助）

    @Published var bigFiles: [FoundFile] = []
    @Published var fileSearchResults: [FoundFile] = []
    @Published var fileToolsBusy = false

    /// 递归走一遍范围内的容器收集文件；keyword 非空时只收文件名命中的
    /// （上限 500 条），keyword 为空时全收（供大文件榜排序）。
    /// 找广告第 0 步（只对单个目标应用）：先把缓存和临时文件清干净，
    /// 再自动拍第一次快照当干净底子——广告图早就缓存好时，
    /// 只有这样它重新下载的那一份才会在对比里现形。
    /// 删是真删、不冻结；冻住的文件删不掉，自动跳过并计数。
    func clearCacheBeforeSnapshot() {
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        guard requireChannel() else { return }
        guard checkedIDs.isEmpty, targetChosen else {
            alertText = "这一步只对单个应用用：先取消一键勾选，只选一个应用。"
            return
        }
        guard let info = containers.first(where: { $0.bundleID == target.bundleID }) ?? channel.container(for: target.bundleID) else {
            alertText = "没找到\(target.name)的容器。"
            return
        }
        isBusy = true
        busyText = "正在清\(info.name)的缓存…"
        work.async {
            var deleted = 0
            var skippedFrozen = 0
            var failed = 0
            for root in ["Library/Caches", "tmp"] {
                var visited = 0
                func walk(dir: String) {
                    guard visited < 30000 else { return }
                    guard let items = try? self.channel.children(of: dir) else { return }
                    for item in items {
                        visited += 1
                        if item.isSymlink {
                            continue
                        } else if item.isDirectory {
                            walk(dir: item.path)
                        } else {
                            do {
                                try self.channel.delete(item.path)
                                deleted += 1
                            } catch {
                                if self.channel.isImmutable(item.path) { skippedFrozen += 1 } else { failed += 1 }
                            }
                        }
                    }
                }
                if let rootItem = self.channel.item(at: info.path + "/" + root),
                   rootItem.isDirectory, !rootItem.isSymlink {
                    walk(dir: rootItem.path)
                }
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.busyText = ""
                self.log("先清缓存：\(info.name) 删掉 \(deleted) 个缓存文件，冻住的跳过 \(skippedFrozen) 个，删不掉的 \(failed) 个", .notice)
                self.takeSnapshot(before: true)
                self.alertText = "缓存清完了，已顺手拍好第一次快照。现在去打开\(info.name)，让广告播一次，再回来拍第二次快照。"
            }
        }
    }

    private func walkFoundFiles(scope: [ContainerInfo], keyword: String,
                                onVisit: ((Int) -> Void)? = nil,
                                onFound: ((FoundFile) -> Void)? = nil,
                                onContainerDone: ((Int) -> Void)? = nil) -> [FoundFile] {
        var results: [FoundFile] = []
        let needle = keyword.lowercased()
        var visitedTotal = 0
        // 走访上限按容器分别算：一键勾选几十个应用时，每个容器都有自己的
        // 6000 条预算，不会排前面的先耗光、后面的扫不到。
        for (index, container) in scope.enumerated() {
            var visited = 0
            func walk(dir: String) {
                guard visited < 6000 else { return }
                guard let items = try? channel.children(of: dir) else { return }
                for item in items {
                    visited += 1
                    visitedTotal += 1
                    if visitedTotal % 100 == 0 { onVisit?(visitedTotal) }
                    if item.isSymlink {
                        continue
                    } else if item.isDirectory {
                        walk(dir: item.path)
                    } else if needle.isEmpty || item.name.lowercased().contains(needle) {
                        let relative = String(item.path.dropFirst(container.path.count + 1))
                        let found = FoundFile(path: item.path, containerPath: container.path,
                                              relativePath: relative, size: item.size,
                                              bundleID: container.bundleID, appName: container.name)
                        results.append(found)
                        onFound?(found)
                        if !needle.isEmpty && results.count >= 500 { return }
                    }
                }
            }
            walk(dir: container.path)
            onVisit?(visitedTotal)
            onContainerDone?(index + 1)
            if !needle.isEmpty && results.count >= 500 { break }
        }
        return results
    }

    func loadBigFiles() {
        let scope = findAdScope
        guard !scope.isEmpty else {
            alertText = "先选一个目标应用，再看大文件榜。"
            return
        }
        fileToolsBusy = true
        fileProgress = WorkProgress(label: "正在找大文件", done: 0,
                                    total: scope.count > 1 ? scope.count : nil, detail: nil)
        work.async {
            var largest: FoundFile?
            var lastVisited = 0
            var containersDone = 0
            let report = {
                DispatchQueue.main.async {
                    self.fileProgress = WorkProgress(
                        label: "正在找大文件",
                        done: containersDone,
                        total: scope.count > 1 ? scope.count : nil,
                        detail: "已看 \(WorkProgress.countText(lastVisited)) 个文件"
                            + (largest.map { " · 目前最大：\($0.fileName)（\($0.sizeText)）" } ?? ""))
                }
            }
            let all = self.walkFoundFiles(scope: scope, keyword: "",
                onVisit: { visited in
                    lastVisited = visited
                    report()
                },
                onFound: { file in
                    if largest == nil || file.size > largest!.size { largest = file }
                },
                onContainerDone: { done in
                    containersDone = done
                    report()
                })
            let top = Array(all.sorted { $0.size > $1.size }.prefix(100))
            DispatchQueue.main.async {
                self.fileToolsBusy = false
                self.fileProgress = nil
                self.bigFiles = top
                self.log("大文件榜：范围内共 \(all.count) 个文件，列出最大的 \(top.count) 个", .info)
            }
        }
    }

    func searchFiles(keyword: String) {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return }
        let scope = findAdScope
        guard !scope.isEmpty else {
            alertText = "先选一个目标应用，再搜文件名。"
            return
        }
        fileToolsBusy = true
        fileProgress = WorkProgress(label: "正在搜文件", done: 0,
                                    total: scope.count > 1 ? scope.count : nil, detail: nil)
        work.async {
            var lastVisited = 0
            var containersDone = 0
            var foundCount = 0
            let report = {
                DispatchQueue.main.async {
                    self.fileProgress = WorkProgress(
                        label: "正在搜文件",
                        done: containersDone,
                        total: scope.count > 1 ? scope.count : nil,
                        detail: "已看 \(WorkProgress.countText(lastVisited)) 个文件 · 已找到 \(foundCount) 个")
                }
            }
            let found = self.walkFoundFiles(scope: scope, keyword: kw,
                onVisit: { visited in
                    lastVisited = visited
                    report()
                },
                onFound: { _ in foundCount += 1 },
                onContainerDone: { done in
                    containersDone = done
                    report()
                })
            DispatchQueue.main.async {
                self.fileToolsBusy = false
                self.fileProgress = nil
                self.fileSearchResults = found
                self.log("按文件名搜「\(kw)」：找到 \(found.count) 个", .info)
            }
        }
    }

    /// 大文件榜/搜索里选中的文件加进找广告候选：自动勾选、自动打上
    /// 「我标记的」，之后在候选列表里确认清零；上传找广告结果时一并带上。
    func addToolCandidates(_ files: [FoundFile]) {
        guard !files.isEmpty else { return }
        for file in files {
            let candidate = DiffCandidate(relativePath: file.relativePath, size: file.size,
                                          modified: Date(), reason: "从大文件榜/文件名搜索找到的",
                                          isNew: true, delta: Int64(file.size),
                                          appName: file.appName, bundleID: file.bundleID,
                                          containerRoot: file.containerPath)
            if !candidates.contains(where: { $0.id == candidate.id }) { candidates.append(candidate) }
            selectedCandidatePaths.insert(candidate.id)
            if !isMarked(bundleID: file.bundleID, relativePath: file.relativePath) {
                manualMarks.append(ManualMark(bundleID: file.bundleID, appName: file.appName,
                                              relativePath: file.relativePath, size: file.size,
                                              markedAt: Date()))
            }
        }
        saveMarks()
        log("已把 \(files.count) 个文件加进找广告候选（已勾选、已标记为广告）", .success)
        alertText = "已加进找广告候选 \(files.count) 个，回到候选列表确认去除。"
    }

    // MARK: - Recipes

    /// LaunchHack 已定位的单个媒体资源：复核路径与文件指纹后，复用 LaunchShield 的备份、清零、冻结和 Recipe 守护链。
    func importLaunchHackCandidate(bundleID: String, appName: String, relativePath: String,
                                   expectedSize: UInt64, expectedModifiedAt: Date,
                                   expectedMD5: String?,
                                   groupID: String? = nil,
                                   completion: ((Bool, String) -> Void)? = nil) {
        func report(_ success: Bool, _ message: String) {
            DispatchQueue.main.async {
                self.log("LaunchHack 处理\(success ? "成功" : "失败")：\(appName)（\(bundleID)）\(relativePath)——\(message)",
                         success ? .success : .warning)
                if completion == nil { self.alertText = message }
                completion?(success, message)
            }
        }
        let ownerID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ownerID.isEmpty, !isWhitelisted(ownerID) else {
            report(false, "目标应用未关联或已加入排除白名单，不能处理。")
            return
        }
        if let groupID,
           !associatedGroups(for: ownerID).contains(where: { $0.bundleID.caseInsensitiveCompare(groupID) == .orderedSame }) {
            report(false, "共享容器与当前宿主 App 的关联未能确认，已拒绝处理。")
            return
        }
        guard requireChannel() else {
            report(false, channel.unavailableReason)
            return
        }
        guard FileKind.of(relativePath) == .image || FileKind.of(relativePath) == .video else {
            report(false, "配置文件只作为定位证据，不直接去除或冻结。请定位到它对应的图片/视频资源。")
            return
        }
        let parts = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !relativePath.isEmpty, relativePath.count <= 512, !relativePath.hasPrefix("/"), !relativePath.contains("\\"),
              !relativePath.unicodeScalars.contains(where: { $0.value == 0 }),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              !DatabaseFile.matches(relativePath: relativePath) else {
            report(false, "目标路径不安全或属于受保护文件类型，已拒绝处理。")
            return
        }
        guard let root = channel.rootPath(bundleID: ownerID, groupID: groupID) else {
            report(false, "找不到目标 App 容器，无法确认资源归属。")
            return
        }
        let recipeExists = recipes.first {
            $0.bundleID == ownerID && $0.groupID == groupID && $0.relativePath == relativePath
        }
        if recipeExists?.frozen == true {
            report(false, "该资源已经在 LaunchShield 守护列表中并处于冻结状态。")
            return
        }
        guard !isBusy else {
            report(false, "LaunchShield 正在执行其他文件操作，请稍后再试。")
            return
        }

        if fastMode {
            report(false, "极速模式不备份：这条入口需要备份，请改用主页「开始去除」统一处理。")
            return
        }
        isBusy = true
        busyText = "正在核验资源、备份并同步冻结规则…"
        work.async {
            let full = root.hasSuffix("/") ? root + relativePath : root + "/" + relativePath
            let wasImmutable = self.channel.isImmutable(full)
            do {
                guard let item = self.channel.item(at: full), !item.isDirectory, !item.isSymlink else {
                    throw ChannelFailure("目标文件不存在、不是普通文件或已变成符号链接")
                }
                guard item.size > 0 else {
                    throw ChannelFailure("目标文件为空，无需去除或建立冻结规则")
                }
                guard item.size == expectedSize,
                      abs(item.modified.timeIntervalSince(expectedModifiedAt)) <= 2 else {
                    throw ChannelFailure("资源在扫描后发生变化，请重新扫描并核验，未执行去除")
                }
                let currentMD5 = try self.channel.md5(full)
                if let expectedMD5, currentMD5.caseInsensitiveCompare(expectedMD5) != .orderedSame {
                    throw ChannelFailure("资源 MD5 与扫描记录不一致，已取消操作")
                }
                let record = try self.backupManager.backup(path: full,
                                                           relativePath: relativePath,
                                                           bundleID: ownerID,
                                                           appName: appName,
                                                           source: "LaunchHack 精准定位同步",
                                                           groupID: groupID,
                                                           channel: self.channel)
                try self.store.registerBackup(record)
                // blob 记录没有摘要：这次备份前的 currentMD5 就是这次要复核的基准。
                let expectedDigest = record.hasDigest ? record.md5 : currentMD5
                guard currentMD5.caseInsensitiveCompare(expectedDigest) == .orderedSame else {
                    throw ChannelFailure("备份校验失败，未去除目标文件")
                }
                if wasImmutable { try self.channel.setImmutable(full, false) }
                guard let preWriteItem = try self.channel.inspectItem(at: full),
                      !preWriteItem.isDirectory, !preWriteItem.isSymlink,
                      preWriteItem.size == record.originalSize else {
                    throw ChannelFailure("备份后目标文件状态发生变化，已取消去除")
                }
                let preWriteMD5 = try self.channel.md5(full)
                guard preWriteMD5.caseInsensitiveCompare(expectedDigest) == .orderedSame else {
                    throw ChannelFailure("备份后目标文件内容发生变化，已取消去除")
                }
                try self.channel.truncate(full, matching: record.sourceVersion, expectedMD5: record.md5.isEmpty ? nil : record.md5)
                var frozen = false
                var freezeFailure: String?
                do {
                    try self.channel.setImmutable(full, true)
                    guard self.channel.isImmutable(full) else { throw ChannelFailure("冻结状态未能确认") }
                    frozen = true
                } catch {
                    freezeFailure = error.localizedDescription
                    if wasImmutable {
                        do {
                            try self.channel.setImmutable(full, true)
                            guard self.channel.isImmutable(full) else { throw ChannelFailure("冻结状态校验失败") }
                            frozen = true
                            freezeFailure = nil
                        } catch {
                            freezeFailure = "\(freezeFailure ?? error.localizedDescription)；原冻结状态恢复失败：\(error.localizedDescription)"
                        }
                    }
                }
                let previousRecipes = self.store.file.recipes
                let recipe = Recipe(id: recipeExists?.id ?? UUID(),
                                    bundleID: ownerID,
                                    appName: appName,
                                    relativePath: relativePath,
                                    createdAt: recipeExists?.createdAt ?? Date(),
                                    frozen: frozen,
                                    placeholder: false,
                                    lastCheckedAt: Date(),
                                    lastState: RecipeState.normal.rawValue,
                                    groupID: groupID,
                                    source: recipeExists?.source)
                DispatchQueue.main.async {
                    self.isBusy = false
                    self.busyText = ""
                    if let index = self.store.file.recipes.firstIndex(where: {
                        $0.bundleID == ownerID && $0.groupID == groupID && $0.relativePath == relativePath
                    }) {
                        self.store.file.recipes[index] = recipe
                    } else {
                        self.store.file.recipes.append(recipe)
                    }
                    let recipeSaved = self.store.save()
                    self.recipes = self.store.file.recipes
                    self.backups = self.store.file.backups.sorted { $0.createdAt > $1.createdAt }
                    if !recipeSaved {
                        self.store.file.recipes = previousRecipes
                        self.recipes = previousRecipes
                        let detail = freezeFailure.map { "冻结也未成功：\($0)。" } ?? ""
                        self.log("LaunchHack 资源已处理，但守护配方未能写入本机：\(relativePath)", .warning)
                        let message = "原文件已备份并去除。\(frozen ? "文件当前已冻结，但" : detail)守护规则未能保存到本机，重启后可能无法自动复查或维持守护。请检查 LaunchShield 存储空间，并在已守护列表核对该项目。"
                        if completion == nil { self.alertText = message }
                        completion?(false, message)
                    } else if let freezeFailure {
                        self.log("LaunchHack 资源已备份并清零，但冻结失败：\(relativePath)：\(freezeFailure)", .warning)
                        let message = "已备份并去除，配方已同步；但冻结失败：\(freezeFailure)。请在已守护列表重试冻结。"
                        if completion == nil { self.alertText = message }
                        completion?(false, message)
                    } else {
                        self.log("LaunchHack 资源已备份、清零、冻结并同步到守护配方：\(relativePath)", .success)
                        let message = "已完成：原文件已备份，资源已去除并冻结，规则已同步到 LaunchShield「已守护应用」。"
                        if completion == nil { self.alertText = message }
                        completion?(true, message)
                    }
                }
            } catch {
                var lockRestoreFailure: String?
                if wasImmutable, let current = self.channel.item(at: full),
                   !current.isDirectory, !current.isSymlink {
                    do {
                        try self.channel.setImmutable(full, true)
                        guard self.channel.isImmutable(full) else { throw ChannelFailure("冻结状态校验失败") }
                    } catch {
                        lockRestoreFailure = error.localizedDescription
                        self.log("LaunchHack 失败后的冻结状态恢复失败：\(relativePath)：\(error.localizedDescription)", .warning)
                    }
                }
                DispatchQueue.main.async {
                    self.isBusy = false
                    self.busyText = ""
                    self.log("LaunchHack 规则同步失败：\(relativePath)：\(error.localizedDescription)", .warning)
                    let lockNote = lockRestoreFailure.map { "；原冻结状态恢复失败：\($0)" } ?? ""
                    let message = "处理失败，目标文件未完成处理：\(error.localizedDescription)\(lockNote)"
                    if completion == nil { self.alertText = message }
                    completion?(false, message)
                }
            }
        }
    }

    /// 第 76 条：复查在飞标记，防止前台定时复查叠着跑。
    private var recipeCheckInFlight = false

    func checkRecipes(silent: Bool = false) {
        let allRecipes = recipes
        let list = allRecipes.filter { !isWhitelisted($0.bundleID) }
        guard !list.isEmpty, channel.isAvailable else { return }
        guard !recipeCheckInFlight else { return }
        recipeCheckInFlight = true
        work.async {
            var updated = allRecipes
            var normal = 0
            var recurred = 0
            var other = 0
            for index in updated.indices where !self.isWhitelisted(updated[index].bundleID) {
                updated[index].lastCheckedAt = Date()
                guard RecipeEngine.isSafeRelativePath(updated[index].relativePath) else {
                    updated[index].lastState = RecipeState.unknown.rawValue
                    other += 1
                    continue
                }
                guard let container = self.channel.rootPath(bundleID: updated[index].bundleID, groupID: updated[index].groupID) else {
                    updated[index].lastState = RecipeState.missing.rawValue
                    other += 1
                    continue
                }
                let status = RecipeEngine.status(updated[index], container: container, channel: self.channel)
                updated[index].lastState = status.state.rawValue
                // 冻结标记按磁盘真实状态回写：以前建记录时写了 false 就再没更新，
                // 「已冻结 N 个」的计数因此一直是 0，其实文件冻得好好的。
                if status.state != .unknown {
                    updated[index].frozen = status.state == .frozen
                    updated[index].placeholder = status.state == .placeholder
                }
                switch status.state {
                case .normal, .frozen: normal += 1
                case .recurred: recurred += 1
                default: other += 1
                }
            }
            DispatchQueue.main.async {
                self.recipeCheckInFlight = false
                self.recipes = updated
                self.store.file.recipes = updated
                if !self.store.save() {
                    self.recipes = allRecipes
                    self.store.file.recipes = allRecipes
                    self.log("配方复查结果未能保存到本机，已保留上次记录；请检查存储空间", .warning)
                    if !silent { self.alertText = "配方复查完成，但结果保存失败；本次状态没有写入本机。" }
                    return
                }
                if !silent {
                    self.log("配方复查完成：正常 \(normal) 个，复发 \(recurred) 个，其他 \(other) 个",
                             recurred > 0 ? .warning : .info)
                }
            }
        }
    }

    func replaceRecipe(_ recipe: Recipe) {
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        guard RecipeEngine.isSafeRelativePath(recipe.relativePath) else {
            alertText = "守护记录中的路径不安全，已拒绝重新去除。"
            return
        }
        guard !isWhitelisted(recipe.bundleID) else {
            alertText = "该应用已加入排除白名单，不能执行重新去除。"
            return
        }
        guard requireChannel() else { return }
        guard let root = channel.rootPath(bundleID: recipe.bundleID, groupID: recipe.groupID) else {
            alertText = "找不到 \(recipe.appName) 的数据容器。"
            return
        }
        isBusy = true
        busyText = "正在重新去除…"
        work.async {
            if DatabaseFile.matches(relativePath: recipe.relativePath) {
                DispatchQueue.main.async {
                    self.isBusy = false
                    self.busyText = ""
                    self.alertText = "这是数据库文件，正被应用占用着，重新去除不了，已跳过。"
                }
                return
            }
            do {
                let full = RecipeEngine.fullPath(recipe, container: root)
                let wasImmutable = self.channel.isImmutable(full)
                guard let current = try self.channel.inspectItem(at: full),
                      !current.isDirectory, !current.isSymlink else {
                    throw ChannelFailure("目标不存在、不是普通文件或已变成符号链接，未执行重新去除")
                }
                guard current.isImmutable == wasImmutable else {
                    throw ChannelFailure("目标冻结状态在操作前发生变化，请重新复查")
                }
                let originalMD5 = try self.channel.md5(full)
                let originalVersion = try self.channel.fileVersion(full)
                if current.size > 0 {
                    let record = try self.backupManager.backup(path: full,
                                                               relativePath: recipe.relativePath,
                                                               bundleID: recipe.bundleID,
                                                               appName: recipe.appName,
                                                               source: "复发后重新去除",
                                                               groupID: recipe.groupID,
                                                               channel: self.channel)
                    try self.store.registerBackup(record)
                    // 旧记录带摘要就照旧核对；blob 记录没算摘要，这一步由
                    // 下面写前的 originalMD5 复核兜住。
                    if record.hasDigest, originalMD5.caseInsensitiveCompare(record.md5) != .orderedSame {
                        throw ChannelFailure("备份后源文件内容发生变化，已取消重新去除")
                    }
                }
                do {
                    if wasImmutable { try self.channel.setImmutable(full, false) }
                    guard let preWriteItem = try self.channel.inspectItem(at: full),
                          !preWriteItem.isDirectory, !preWriteItem.isSymlink,
                          preWriteItem.size == current.size else {
                        throw ChannelFailure("备份后目标文件状态发生变化，已取消重新去除")
                    }
                    let preWriteMD5 = try self.channel.md5(full)
                    guard preWriteMD5.caseInsensitiveCompare(originalMD5) == .orderedSame else {
                        throw ChannelFailure("备份后目标文件内容发生变化，已取消重新去除")
                    }
                    try self.channel.truncate(full, matching: originalVersion, expectedMD5: originalMD5)
                    if wasImmutable {
                        try self.channel.setImmutable(full, true)
                        guard self.channel.isImmutable(full) else {
                            throw ChannelFailure("文件已去除，但原冻结状态未能恢复")
                        }
                    }
                } catch {
                    let operationError = error
                    if wasImmutable {
                        do {
                            try self.channel.setImmutable(full, true)
                            guard self.channel.isImmutable(full) else { throw ChannelFailure("冻结状态校验失败") }
                        } catch {
                            throw ChannelFailure("重新去除失败：\(operationError.localizedDescription)；警告：原冻结状态恢复失败：\(error.localizedDescription)")
                        }
                    }
                    throw operationError
                }
                DispatchQueue.main.async {
                    self.isBusy = false
                    self.busyText = ""
                    self.log("已重新清零：\(recipe.relativePath)", .success)
                    self.checkRecipes(silent: true)
                }
            } catch {
                DispatchQueue.main.async {
                    self.isBusy = false
                    self.busyText = ""
                    self.log("重新清零失败：\(recipe.relativePath)：\(error.localizedDescription)", .warning)
                    self.alertText = "重新去除失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func setFrozen(_ recipe: Recipe, frozen: Bool) {
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        guard RecipeEngine.isSafeRelativePath(recipe.relativePath) else {
            alertText = "守护记录中的路径不安全，已拒绝冻结操作。"
            return
        }
        guard !isWhitelisted(recipe.bundleID) else {
            alertText = "该应用已加入排除白名单，不能修改冻结状态。"
            return
        }
        guard requireChannel() else { return }
        guard let root = channel.rootPath(bundleID: recipe.bundleID, groupID: recipe.groupID) else { return }
        isBusy = true
        busyText = frozen ? "正在冻结文件…" : "正在解冻文件…"
        work.async {
            do {
                let full = RecipeEngine.fullPath(recipe, container: root)
                guard let item = try self.channel.inspectItem(at: full), !item.isDirectory, !item.isSymlink else {
                    throw ChannelFailure("目标不存在、不是普通文件或已变成符号链接，拒绝修改冻结状态")
                }
                try self.channel.setImmutable(full, frozen)
                guard self.channel.isImmutable(full) == frozen else {
                    throw ChannelFailure(frozen ? "冻结状态未能确认" : "解冻状态未能确认")
                }
                DispatchQueue.main.async {
                    self.isBusy = false
                    self.busyText = ""
                    let previous = self.recipes
                    if let index = self.recipes.firstIndex(where: { $0.id == recipe.id }) {
                        self.recipes[index].frozen = frozen
                        self.store.file.recipes = self.recipes
                        if !self.store.save() {
                            self.recipes = previous
                            self.store.file.recipes = previous
                            self.log("冻结状态已改变，但守护记录保存失败；复查后会重新读取实际状态", .warning)
                            self.alertText = "文件冻结状态已改变，但本机守护记录保存失败。请检查存储空间并复查。"
                            self.checkRecipes(silent: true)
                            return
                        }
                    }
                    self.log(frozen ? "已冻结：\(recipe.relativePath)" : "已解冻：\(recipe.relativePath)", .success)
                    self.checkRecipes(silent: true)
                }
            } catch {
                DispatchQueue.main.async {
                    self.isBusy = false
                    self.busyText = ""
                    self.log(frozen ? "冻结失败：\(error.localizedDescription)" : "解冻失败：\(error.localizedDescription)", .warning)
                    self.alertText = "改冻结状态失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func setPlaceholder(_ recipe: Recipe, enabled: Bool) {
        guard RecipeEngine.isSafeRelativePath(recipe.relativePath) else {
            alertText = "守护记录中的路径不安全，已拒绝占位操作。"
            return
        }
        guard !isWhitelisted(recipe.bundleID) else {
            alertText = "该应用已加入排除白名单，不能执行占位操作。"
            return
        }
        guard requireChannel() else { return }
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        guard let root = channel.rootPath(bundleID: recipe.bundleID, groupID: recipe.groupID) else { return }
        isBusy = true
        busyText = enabled ? "正在做同名文件夹占位…" : "正在取消占位…"
        work.async {
            let full = RecipeEngine.fullPath(recipe, container: root)
            var originalWasDeleted = false
            var originalWasImmutable = false
            var placeholderWasDeleted = false
            var placeholderWasImmutable = false
            do {
                if enabled {
                    if let item = try self.channel.inspectItem(at: full) {
                        guard !item.isSymlink, !item.isDirectory else {
                            throw ChannelFailure("目标不是可占位的普通文件")
                        }
                        originalWasImmutable = item.isImmutable
                        let originalMD5 = try self.channel.md5(full)
                        if item.size > 0 {
                            let record = try self.backupManager.backup(path: full,
                                                                       relativePath: recipe.relativePath,
                                                                       bundleID: recipe.bundleID,
                                                                       appName: recipe.appName,
                                                                       source: "占位前备份",
                                                                       groupID: recipe.groupID,
                                                                       channel: self.channel)
                            try self.store.registerBackup(record)
                        }
                        if originalWasImmutable {
                            try self.channel.setImmutable(full, false)
                            guard !self.channel.isImmutable(full) else { throw ChannelFailure("原文件解冻状态未能确认") }
                        }
                        guard let preDeleteItem = try self.channel.inspectItem(at: full),
                              !preDeleteItem.isDirectory, !preDeleteItem.isSymlink,
                              preDeleteItem.size == item.size else {
                            throw ChannelFailure("备份后原文件状态发生变化，已取消占位")
                        }
                        let preDeleteMD5 = try self.channel.md5(full)
                        guard preDeleteMD5.caseInsensitiveCompare(originalMD5) == .orderedSame else {
                            throw ChannelFailure("备份后原文件内容发生变化，已取消占位")
                        }
                        try self.channel.delete(full)
                        originalWasDeleted = true
                    }
                    try self.channel.createDirectory(full)
                } else {
                    if let item = try self.channel.inspectItem(at: full) {
                        guard item.isDirectory && !item.isSymlink else {
                            throw ChannelFailure("占位目标已不是普通文件夹")
                        }
                        let children = try self.channel.children(of: full)
                        guard children.isEmpty else {
                            throw ChannelFailure("占位文件夹里还有东西，先手动清空再取消占位")
                        }
                        placeholderWasImmutable = item.isImmutable
                        if placeholderWasImmutable {
                            try self.channel.setImmutable(full, false)
                            guard !self.channel.isImmutable(full) else { throw ChannelFailure("占位文件夹解冻状态未能确认") }
                        }
                        try self.channel.delete(full)
                        placeholderWasDeleted = true
                    }
                    if let record = self.backupManager.originalBackup(bundleID: recipe.bundleID,
                                                                      relativePath: recipe.relativePath,
                                                                      groupID: recipe.groupID) {
                        _ = try self.backupManager.restore(record, container: root, channel: self.channel)
                    } else if try self.channel.inspectItem(at: full) == nil {
                        try self.channel.write(full, data: Data())
                    }
                }
                DispatchQueue.main.async {
                    self.isBusy = false
                    self.busyText = ""
                    let previous = self.recipes
                    if let index = self.recipes.firstIndex(where: { $0.id == recipe.id }) {
                        self.recipes[index].placeholder = enabled
                        self.store.file.recipes = self.recipes
                        if !self.store.save() {
                            self.recipes = previous
                            self.store.file.recipes = previous
                            self.log("占位文件操作已完成，但本机守护记录保存失败：\(recipe.relativePath)", .warning)
                            self.alertText = "占位文件操作已完成，但本机记录保存失败；正在按实际文件状态复查。"
                            self.checkRecipes(silent: true)
                            return
                        }
                    }
                    self.log(enabled ? "已做同名文件夹占位：\(recipe.relativePath)" : "已取消占位并写回文件：\(recipe.relativePath)", .success)
                    self.checkRecipes(silent: true)
                }
            } catch {
                // If creating the placeholder failed after deleting the source,
                // restore the backed-up original instead of leaving the path empty.
                if enabled && originalWasDeleted {
                    do {
                        if let item = try self.channel.inspectItem(at: full), item.isDirectory {
                            let children = try self.channel.children(of: full)
                            if children.isEmpty { try self.channel.delete(full) }
                        }
                        if let record = self.backupManager.originalBackup(bundleID: recipe.bundleID,
                                                                           relativePath: recipe.relativePath,
                                                                           groupID: recipe.groupID) {
                            _ = try self.backupManager.restore(record, container: root, channel: self.channel)
                        } else if try self.channel.inspectItem(at: full) == nil {
                            try self.channel.write(full, data: Data())
                        }
                        if originalWasImmutable { try self.channel.setImmutable(full, true) }
                    } catch {
                        self.log("占位失败后的原文件回滚失败：\(error.localizedDescription)", .warning)
                    }
                }
                // If restoring the original failed after deleting the empty
                // placeholder, put the placeholder back so its state is retryable.
                if !enabled && placeholderWasDeleted {
                    do {
                        if try self.channel.inspectItem(at: full) == nil {
                            try self.channel.createDirectory(full)
                            if placeholderWasImmutable { try self.channel.setImmutable(full, true) }
                        }
                    } catch {
                        self.log("取消占位失败后的文件夹回滚失败：\(error.localizedDescription)", .warning)
                    }
                }
                DispatchQueue.main.async {
                    self.isBusy = false
                    self.busyText = ""
                    self.log("占位操作失败：\(error.localizedDescription)", .warning)
                    self.alertText = "占位操作失败：\(error.localizedDescription)"
                }
            }
        }
    }

    /// 移出守护列表时默认解冻：不能只删名单、把文件还冻在原地没人管。
    func removeRecipe(_ recipe: Recipe) {
        removeRecipes([recipe])
    }

    /// 批量移除选中的守护条目（多选模式用）：和逐个移除一个口径——
    /// 冻着的先解冻、占位文件夹删掉，再从名单里拿掉。其他条目不动。
    func removeRecipes(_ selected: [Recipe]) {
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        let ids = Set(selected.filter { !isWhitelisted($0.bundleID) }.map { $0.id })
        let targets = recipes.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { alertText = "先勾选要移除的条目。"; return }
        isBusy = true
        busyText = "正在安全移除守护条目…"
        workProgress = WorkProgress(label: "正在移除守护条目", done: 0,
                                    total: targets.count, detail: nil)
        work.async {
            var removed = Set<UUID>()
            var failures: [String] = []
            for recipe in targets {
                var targetPath: String?
                var wasImmutable = false
                do {
                    guard RecipeEngine.isSafeRelativePath(recipe.relativePath) else {
                        throw ChannelFailure("守护记录中的相对路径不安全")
                    }
                    guard let root = self.channel.rootPath(bundleID: recipe.bundleID, groupID: recipe.groupID) else {
                        throw ChannelFailure("找不到对应容器")
                    }
                    let full = RecipeEngine.fullPath(recipe, container: root)
                    targetPath = full
                    if let item = try self.channel.inspectItem(at: full), item.isSymlink {
                        throw ChannelFailure("目标是符号链接，拒绝移除守护")
                    }
                    wasImmutable = self.channel.isImmutable(full)
                    if wasImmutable {
                        try self.channel.setImmutable(full, false)
                        guard !self.channel.isImmutable(full) else { throw ChannelFailure("解冻状态未能确认") }
                    }
                    if recipe.placeholder {
                        if let item = try self.channel.inspectItem(at: full) {
                            guard item.isDirectory && !item.isSymlink else { throw ChannelFailure("占位目标已不是普通文件夹") }
                            let children = try self.channel.children(of: full)
                            guard children.isEmpty else { throw ChannelFailure("占位文件夹非空，已保留守护条目") }
                            try self.channel.delete(full)
                        }
                        if let record = self.backupManager.originalBackup(bundleID: recipe.bundleID,
                                                                           relativePath: recipe.relativePath,
                                                                           groupID: recipe.groupID) {
                            _ = try self.backupManager.restore(record, container: root, channel: self.channel)
                        } else if try self.channel.inspectItem(at: full) == nil {
                            try self.channel.write(full, data: Data())
                        }
                    }
                    removed.insert(recipe.id)
                } catch {
                    if recipe.placeholder, let targetPath,
                       (try? self.channel.inspectItem(at: targetPath)) == nil {
                        try? self.channel.createDirectory(targetPath)
                    }
                    if wasImmutable, let targetPath,
                       let current = self.channel.item(at: targetPath),
                       !current.isDirectory, !current.isSymlink {
                        do {
                            try self.channel.setImmutable(targetPath, true)
                            guard self.channel.isImmutable(targetPath) else { throw ChannelFailure("冻结状态校验失败") }
                        } catch {
                            self.log("移除守护失败后的冻结回滚失败：\(recipe.relativePath)：\(error.localizedDescription)", .warning)
                        }
                    }
                    failures.append("\(recipe.relativePath)：\(error.localizedDescription)")
                }
                self.reportWorkProgress(label: "正在移除守护条目",
                                        done: removed.count + failures.count,
                                        total: targets.count)
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.busyText = ""
                self.workProgress = nil
                let previous = self.recipes
                let remaining = previous.filter { !removed.contains($0.id) }
                self.store.file.recipes = remaining
                let saved = self.store.save()
                if saved {
                    self.recipes = remaining
                } else {
                    self.store.file.recipes = previous
                    self.recipes = previous
                    failures.append("本机守护索引保存失败")
                    self.log("守护条目移除后索引保存失败，已保留原列表；请复查文件状态", .warning)
                }
                let removedCount = saved ? removed.count : 0
                self.log("守护条目移除：成功 \(removedCount) 个，失败 \(failures.count) 个", failures.isEmpty ? .success : .warning)
                if !failures.isEmpty { self.log(failures.joined(separator: "；"), .warning) }
                self.alertText = failures.isEmpty
                    ? "已安全移除 \(removedCount) 个守护条目；占位资源已尝试恢复原文件。"
                    : "已移除 \(removedCount) 个条目，\(failures.count) 个未完成或索引未保存。详情请查看日志。"
                self.checkRecipes(silent: true)
            }
        }
    }

    /// 清除功能：一键清掉所有「文件不见了」的守护条目。
    /// 文件本身已经没了，只删名单，守护也就不再白查它们。
    /// 一键冻结已复发文件：把所有又变大的配方文件重新备份、清零、冻结。
    /// 光冻不清空等于把广告内容锁在里面，所以顺序是先备份、清零、再冻。
    func refreezeRelapsed() {
        let useFastMode = self.fastMode
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        guard requireChannel() else { return }
        let targets = recipes.filter {
            !isWhitelisted($0.bundleID) &&
            RecipeEngine.isSafeRelativePath($0.relativePath) &&
            $0.lastState == RecipeState.recurred.rawValue && !$0.placeholder
        }
        guard !targets.isEmpty else {
            alertText = "现在没有已复发的文件。"
            return
        }
        isBusy = true
        busyText = "正在重新去除并冻结已复发文件…"
        workProgress = WorkProgress(label: "正在重新去除并冻结已复发文件", done: 0,
                                    total: targets.count, detail: nil)
        work.async {
            var done = 0
            var newBackups: [BackupRecord] = []
            for (index, recipe) in targets.enumerated() {
                defer { self.reportWorkProgress(label: "正在重新去除并冻结已复发文件", done: index + 1, total: targets.count) }
                guard let root = self.channel.rootPath(bundleID: recipe.bundleID, groupID: recipe.groupID) else { continue }
                let full = RecipeEngine.fullPath(recipe, container: root)
                guard let item = self.channel.item(at: full), !item.isDirectory, !item.isSymlink, item.size > 0 else { continue }
                if DatabaseFile.matches(relativePath: recipe.relativePath) { continue }
                if useFastMode {
                    let wasImmutable = self.channel.isImmutable(full)
                    do {
                        if wasImmutable { try self.channel.setImmutable(full, false) }
                        guard let version = try? self.channel.fileVersion(full) else {
                            throw ChannelFailure("无法读取文件身份")
                        }
                        try self.channel.clearAndFreeze(full, matching: version)
                        done += 1
                        self.log("已重新去除并冻结复发文件：\(recipe.appName) · \(recipe.relativePath)", .success)
                    } catch {
                        try? self.channel.setImmutable(full, true)
                        self.log("重新去除并冻结失败：\(recipe.relativePath)：\(error.localizedDescription)", .warning)
                    }
                    continue
                }
                do {
                    let wasImmutable = self.channel.isImmutable(full)
                    let preBackupDigest = try self.channel.md5(full)
                    let record = try self.backupManager.backup(path: full,
                                                                relativePath: recipe.relativePath,
                                                                bundleID: recipe.bundleID,
                                                                appName: recipe.appName,
                                                                source: "复发重冻",
                                                                groupID: recipe.groupID,
                                                                channel: self.channel)
                    self.store.file.backups.removeAll {
                        $0.bundleID == recipe.bundleID && $0.relativePath == recipe.relativePath && $0.groupID == recipe.groupID
                    }
                    try self.store.registerBackup(record)
                    newBackups.append(record)
                    do {
                        if wasImmutable { try self.channel.setImmutable(full, false) }
                        guard let preWriteItem = try self.channel.inspectItem(at: full),
                              !preWriteItem.isDirectory, !preWriteItem.isSymlink,
                              preWriteItem.size == record.originalSize else {
                            throw ChannelFailure("备份后目标文件状态发生变化，已取消去除")
                        }
                        let preWriteMD5 = try self.channel.md5(full)
                        let expectedDigest = record.hasDigest ? record.md5 : preBackupDigest
                        guard preWriteMD5.caseInsensitiveCompare(expectedDigest) == .orderedSame else {
                            throw ChannelFailure("备份后目标文件内容发生变化，已取消去除")
                        }
                        try self.channel.truncate(full, matching: record.sourceVersion, expectedMD5: record.md5.isEmpty ? nil : record.md5)
                        try self.channel.setImmutable(full, true)
                        guard self.channel.isImmutable(full) else { throw ChannelFailure("文件已去除，但冻结状态未能确认") }
                    } catch {
                        if wasImmutable {
                            do {
                                try self.channel.setImmutable(full, true)
                                guard self.channel.isImmutable(full) else { throw ChannelFailure("冻结状态校验失败") }
                            } catch {
                                self.log("复发重冻失败后的冻结状态恢复失败：\(recipe.relativePath)：\(error.localizedDescription)", .warning)
                            }
                        }
                        throw error
                    }
                    done += 1
                    self.log("已重新去除并冻结复发文件：\(recipe.appName) · \(recipe.relativePath)", .success)
                } catch {
                    self.log("重新去除并冻结失败：\(recipe.relativePath)：\(error.localizedDescription)", .warning)
                }
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.busyText = ""
                self.workProgress = nil
                if !newBackups.isEmpty {
                    self.backups = self.store.file.backups.sorted { $0.createdAt > $1.createdAt }
                }
                let completionText = done > 0
                    ? "已把 \(done) 个复发文件重新去除并冻结。"
                    : "复发文件都没能处理，详情看日志。"
                self.checkRecipes(silent: true)
                self.alertText = completionText
            }
        }
    }

    func clearMissingRecipes() {
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        let missing = recipes.filter { !isWhitelisted($0.bundleID) && $0.lastState == RecipeState.missing.rawValue }
        guard !missing.isEmpty else {
            alertText = "没有「文件不见了」的条目要清。"
            return
        }
        let previous = recipes
        let missingIDs = Set(missing.map { $0.id })
        recipes.removeAll { missingIDs.contains($0.id) }
        store.file.recipes = recipes
        guard store.save() else {
            recipes = previous
            store.file.recipes = previous
            log("清除缺失守护条目失败：本机索引保存失败", .warning)
            alertText = "本机守护记录保存失败，未清除缺失条目。"
            return
        }
        log("已清除 \(missing.count) 个「文件不见了」的守护条目", .notice)
        alertText = "已清除 \(missing.count) 个文件不见了的条目。"
    }

    /// 按应用结束守护：这个应用的条目一次全移除，冻结的文件默认解冻、
    /// 占位文件夹删掉、广告文件夹也一并解冻（跟移出单个文件的口径一致，
    /// 不能把文件还冻在原地没人管）。其他应用的守护不动。
    func endGuard(forApp bundleID: String) {
        guard !isWhitelisted(bundleID) else {
            alertText = "该应用已加入排除白名单，不会执行结束守护或解冻。"
            return
        }
        guard requireChannel() else { return }
        let associatedGroupIDs = Set(associatedGroups(for: bundleID).map { $0.bundleID.lowercased() })
        let normalizedBundleID = bundleID.lowercased()
        let targets = recipes.filter {
            $0.bundleID.lowercased() == normalizedBundleID
                || associatedGroupIDs.contains(($0.groupID ?? $0.bundleID).lowercased())
        }
        if targets.isEmpty {
            // 第 57 条：文件夹守护收进应用折叠后，会出现只有文件夹
            // 守护、没有文件条目的应用——逐个移除并解冻即可。
            let appGuards = directoryGuards.filter {
                $0.bundleID.lowercased() == normalizedBundleID
                    || associatedGroupIDs.contains(($0.groupID ?? $0.bundleID).lowercased())
            }
            guard !appGuards.isEmpty else {
                alertText = "这个应用没有在守护的条目。"
                return
            }
            let guardAppName = appGuards.first?.appName ?? bundleID
            // 第 77 条：走批量移除（失败会统一提示），全成才报已结束。
            // 第 78 条：批量移除带真进度，改异步回调。
            removeDirectoryGuards(appGuards) { [weak self] failed in
                if failed.isEmpty {
                    self?.alertText = "已结束 \(guardAppName) 的守护：文件夹已解冻，今后不再巡查。"
                }
            }
            return
        }
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        let name = targets.first?.appName ?? bundleID
        isBusy = true
        busyText = "正在结束 \(name) 的守护…"
        workProgress = WorkProgress(label: "正在结束 \(name) 的守护", done: 0,
                                    total: targets.count, detail: nil)
        work.async {
            var completed = Set<UUID>()
            var unfrozen = 0, dirs = 0, failures = 0
            var roots = Set<String>()
            for recipe in targets {
                var targetPath: String?
                var wasImmutable = false
                do {
                    guard RecipeEngine.isSafeRelativePath(recipe.relativePath) else {
                        throw ChannelFailure("守护记录中的相对路径不安全")
                    }
                    guard let root = self.channel.rootPath(bundleID: recipe.bundleID, groupID: recipe.groupID) else {
                        throw ChannelFailure("找不到对应容器")
                    }
                    roots.insert(root)
                    let full = RecipeEngine.fullPath(recipe, container: root)
                    targetPath = full
                    if let item = try self.channel.inspectItem(at: full), item.isSymlink {
                        throw ChannelFailure("目标是符号链接，拒绝结束守护")
                    }
                    wasImmutable = self.channel.isImmutable(full)
                    if wasImmutable {
                        try self.channel.setImmutable(full, false)
                        guard !self.channel.isImmutable(full) else { throw ChannelFailure("文件解冻状态未能确认") }
                        unfrozen += 1
                    }
                    if recipe.placeholder {
                        if let item = try self.channel.inspectItem(at: full) {
                            guard item.isDirectory && !item.isSymlink else { throw ChannelFailure("占位目标已不是普通文件夹") }
                            let children = try self.channel.children(of: full)
                            guard children.isEmpty else { throw ChannelFailure("占位文件夹非空，无法结束此条守护") }
                            try self.channel.delete(full)
                        }
                        if let record = self.backupManager.originalBackup(bundleID: recipe.bundleID,
                                                                           relativePath: recipe.relativePath,
                                                                           groupID: recipe.groupID) {
                            _ = try self.backupManager.restore(record, container: root, channel: self.channel)
                        } else if try self.channel.inspectItem(at: full) == nil {
                            try self.channel.write(full, data: Data())
                        }
                    }
                    completed.insert(recipe.id)
                    self.reportWorkProgress(label: "正在结束 \(name) 的守护",
                                            done: completed.count + failures, total: targets.count)
                } catch {
                    if recipe.placeholder, let targetPath,
                       (try? self.channel.inspectItem(at: targetPath)) == nil {
                        try? self.channel.createDirectory(targetPath)
                    }
                    if wasImmutable, let targetPath,
                       let current = self.channel.item(at: targetPath),
                       !current.isDirectory, !current.isSymlink {
                        do {
                            try self.channel.setImmutable(targetPath, true)
                            guard self.channel.isImmutable(targetPath) else { throw ChannelFailure("冻结状态校验失败") }
                        } catch {
                            self.log("结束守护失败后的冻结回滚失败：\(recipe.relativePath)：\(error.localizedDescription)", .warning)
                        }
                    }
                    failures += 1
                    self.log("结束守护失败：\(recipe.relativePath)：\(error.localizedDescription)", .warning)
                    self.reportWorkProgress(label: "正在结束 \(name) 的守护",
                                            done: completed.count + failures, total: targets.count)
                }
            }
            if completed.count == targets.count {
                for root in roots {
                    for relative in self.adDirectoryTree(container: root) {
                        let full = root + "/" + relative
                        guard self.channel.isImmutable(full) else { continue }
                        do {
                            try self.channel.setImmutable(full, false)
                            guard !self.channel.isImmutable(full) else { throw ChannelFailure("文件夹解冻状态未能确认") }
                            dirs += 1
                        } catch { failures += 1 }
                    }
                }
            } else {
                failures += 1
                self.log("部分守护条目未能安全解除，保留广告目录冻结状态", .warning)
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.busyText = ""
                self.workProgress = nil
                let previous = self.recipes
                let remaining = previous.filter { !completed.contains($0.id) }
                self.store.file.recipes = remaining
                if self.store.save() {
                    self.recipes = remaining
                } else {
                    self.store.file.recipes = previous
                    self.recipes = previous
                    failures += 1
                }
                if completed.count == targets.count {
                    // 文件条目全摘干净后，这个应用的文件夹守护记录
                    // 也一并移除并解冻（第 57 条，两边要一致）。
                    let appGuards = self.directoryGuards.filter {
                        $0.bundleID.lowercased() == normalizedBundleID
                            || associatedGroupIDs.contains(($0.groupID ?? $0.bundleID).lowercased())
                    }
                    for item in appGuards { self.removeDirectoryGuard(item) }
                }
                self.log("结束 \(name) 的守护：移除 \(completed.count) 个条目，解冻文件 \(unfrozen) 个、文件夹 \(dirs) 个，失败 \(failures) 项",
                         failures == 0 ? .success : .warning)
                self.alertText = failures == 0
                    ? "已结束 \(name) 的守护：文件与文件夹已解冻；占位资源已尝试恢复。"
                    : "结束守护部分完成：\(completed.count) 个条目已处理，仍有 \(failures) 项失败或索引未保存。请查看日志。"
                self.checkRecipes(silent: true)
            }
        }
    }

    func endGuardAll() {
        guard requireChannel() else { return }
        let whitelistedApps = Set(recipes.filter { isWhitelisted($0.bundleID) }.map { $0.bundleID.lowercased() })
        let targets = recipes.filter { !isWhitelisted($0.bundleID) }
        if targets.isEmpty {
            // 只有文件夹守护、没有文件条目的应用也算在内。
            let allGuards = directoryGuards.filter { !isWhitelisted($0.bundleID) }
            guard !allGuards.isEmpty else {
                alertText = "没有在守护的条目。"
                return
            }
            removeDirectoryGuards(allGuards) { [weak self] failed in
                if failed.isEmpty {
                    self?.alertText = "已结束全部守护：文件夹已解冻，今后不再巡查。"
                }
            }
            return
        }
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        isBusy = true
        busyText = "正在结束全部守护…"
        workProgress = WorkProgress(label: "正在结束全部守护", done: 0,
                                    total: targets.count, detail: nil)
        work.async {
            var completed = Set<UUID>()
            var unfrozen = 0, dirs = 0, failures = 0
            var rootsByApp: [String: Set<String>] = [:]
            var incompleteRoots = Set<String>()
            var appTotals: [String: Int] = [:]
            var appCompleted: [String: Int] = [:]
            for recipe in targets {
                appTotals[recipe.bundleID.lowercased(), default: 0] += 1
            }
            for recipe in targets {
                let appKey = recipe.bundleID.lowercased()
                var targetPath: String?
                var wasImmutable = false
                var recipeRoot: String?
                do {
                    guard RecipeEngine.isSafeRelativePath(recipe.relativePath) else {
                        throw ChannelFailure("守护记录中的相对路径不安全")
                    }
                    guard let root = self.channel.rootPath(bundleID: recipe.bundleID, groupID: recipe.groupID) else {
                        throw ChannelFailure("找不到对应容器")
                    }
                    recipeRoot = root
                    rootsByApp[appKey, default: []].insert(root)
                    let full = RecipeEngine.fullPath(recipe, container: root)
                    targetPath = full
                    if let item = try self.channel.inspectItem(at: full), item.isSymlink {
                        throw ChannelFailure("目标是符号链接，拒绝结束守护")
                    }
                    wasImmutable = self.channel.isImmutable(full)
                    if wasImmutable {
                        try self.channel.setImmutable(full, false)
                        guard !self.channel.isImmutable(full) else { throw ChannelFailure("文件解冻状态未能确认") }
                        unfrozen += 1
                    }
                    if recipe.placeholder {
                        if let item = try self.channel.inspectItem(at: full) {
                            guard item.isDirectory && !item.isSymlink else { throw ChannelFailure("占位目标已不是普通文件夹") }
                            let children = try self.channel.children(of: full)
                            guard children.isEmpty else { throw ChannelFailure("占位文件夹非空，无法结束此条守护") }
                            try self.channel.delete(full)
                        }
                        if let record = self.backupManager.originalBackup(bundleID: recipe.bundleID,
                                                                           relativePath: recipe.relativePath,
                                                                           groupID: recipe.groupID) {
                            _ = try autoreleasepool {
                            try self.backupManager.restore(record, container: root, channel: self.channel)
                        }
                        } else if try self.channel.inspectItem(at: full) == nil {
                            try self.channel.write(full, data: Data())
                        }
                    }
                    completed.insert(recipe.id)
                    appCompleted[appKey, default: 0] += 1
                    self.reportWorkProgress(label: "正在结束全部守护",
                                            done: completed.count + failures, total: targets.count)
                } catch {
                    if let recipeRoot { incompleteRoots.insert(recipeRoot) }
                    if recipe.placeholder, let targetPath,
                       (try? self.channel.inspectItem(at: targetPath)) == nil {
                        try? self.channel.createDirectory(targetPath)
                    }
                    if wasImmutable, let targetPath,
                       let current = self.channel.item(at: targetPath),
                       !current.isDirectory, !current.isSymlink {
                        do {
                            try self.channel.setImmutable(targetPath, true)
                            guard self.channel.isImmutable(targetPath) else { throw ChannelFailure("冻结状态校验失败") }
                        } catch {
                            self.log("结束守护失败后的冻结回滚失败：\(recipe.relativePath)：\(error.localizedDescription)", .warning)
                        }
                    }
                    failures += 1
                    self.log("结束守护失败：\(recipe.relativePath)：\(error.localizedDescription)", .warning)
                    self.reportWorkProgress(label: "正在结束全部守护",
                                            done: completed.count + failures, total: targets.count)
                }
            }
            // 广告目录解冻：只动名下条目全部结束成功的应用的容器，
            // 和按应用结束守护一个口径。
            for (appKey, roots) in rootsByApp where appCompleted[appKey] == appTotals[appKey] {
                for root in roots where !incompleteRoots.contains(root) {
                    for relative in self.adDirectoryTree(container: root) {
                        let full = root + "/" + relative
                        guard self.channel.isImmutable(full) else { continue }
                        do {
                            try self.channel.setImmutable(full, false)
                            guard !self.channel.isImmutable(full) else { throw ChannelFailure("文件夹解冻状态未能确认") }
                            dirs += 1
                        } catch { failures += 1 }
                    }
                }
            }
            let finishedApps = appTotals.keys.filter { appCompleted[$0] == appTotals[$0] }
            DispatchQueue.main.async {
                self.isBusy = false
                self.busyText = ""
                self.workProgress = nil
                let previous = self.recipes
                let remaining = previous.filter { !completed.contains($0.id) }
                self.store.file.recipes = remaining
                if self.store.save() {
                    self.recipes = remaining
                } else {
                    self.store.file.recipes = previous
                    self.recipes = previous
                    failures += 1
                }
                // 条目全摘干净的应用，文件夹守护记录也一并移除并解冻。
                for appKey in finishedApps {
                    let associated = Set(self.associatedGroups(for: appKey).map { $0.bundleID.lowercased() })
                    let appGuards = self.directoryGuards.filter {
                        $0.bundleID.lowercased() == appKey
                            || associated.contains(($0.groupID ?? $0.bundleID).lowercased())
                    }
                    for item in appGuards { self.removeDirectoryGuard(item) }
                }
                self.log("结束全部守护：移除 \(completed.count) 个条目，解冻文件 \(unfrozen) 个、文件夹 \(dirs) 个，失败 \(failures) 项",
                         failures == 0 ? .success : .warning)
                let skipNote = whitelistedApps.isEmpty ? "" : "白名单里的 \(whitelistedApps.count) 个应用没动。"
                self.alertText = failures == 0
                    ? "已结束全部守护：文件与文件夹已解冻；占位资源已尝试恢复。\(skipNote)"
                    : "结束全部守护部分完成：\(completed.count) 个条目已处理，仍有 \(failures) 项失败或索引未保存。请查看日志。\(skipNote)"
                self.checkRecipes(silent: true)
            }
        }
    }

    func unfreezeAll() {
        guard requireChannel() else { return }
        guard !isBusy else { alertText = "当前有文件操作正在执行，请稍后再试。"; return }
        let allowedRecipes = recipes.filter { !isWhitelisted($0.bundleID) }
        guard !allowedRecipes.isEmpty else {
            alertText = "白名单应用不会执行解冻操作。"
            return
        }
        let allowedIDs = Set(allowedRecipes.map { $0.id })
        isBusy = true
        busyText = "正在全部解冻…"
        work.async {
            var unfrozenIDs = Set<UUID>()
            var files = 0, dirs = 0, failures = 0
            var roots = Set<String>()
            for recipe in allowedRecipes {
                guard RecipeEngine.isSafeRelativePath(recipe.relativePath) else {
                    failures += 1
                    continue
                }
                guard let root = self.channel.rootPath(bundleID: recipe.bundleID, groupID: recipe.groupID) else {
                    failures += 1
                    continue
                }
                roots.insert(root)
                let full = RecipeEngine.fullPath(recipe, container: root)
                do {
                    if let item = try self.channel.inspectItem(at: full), item.isSymlink {
                        throw ChannelFailure("目标是符号链接，拒绝解冻")
                    }
                    if self.channel.isImmutable(full) {
                        try self.channel.setImmutable(full, false)
                        guard !self.channel.isImmutable(full) else { throw ChannelFailure("文件解冻状态未能确认") }
                        files += 1
                    }
                    unfrozenIDs.insert(recipe.id)
                } catch { failures += 1 }
            }
            for root in roots {
                for relative in self.adDirectoryTree(container: root) {
                    let full = root + "/" + relative
                    guard self.channel.isImmutable(full) else { continue }
                    do {
                        try self.channel.setImmutable(full, false)
                        guard !self.channel.isImmutable(full) else { throw ChannelFailure("文件夹解冻状态未能确认") }
                        dirs += 1
                    } catch { failures += 1 }
                }
            }
            DispatchQueue.main.async {
                self.isBusy = false
                self.busyText = ""
                let previous = self.recipes
                for index in self.recipes.indices where allowedIDs.contains(self.recipes[index].id)
                    && unfrozenIDs.contains(self.recipes[index].id) {
                    self.recipes[index].frozen = false
                }
                self.store.file.recipes = self.recipes
                if !self.store.save() {
                    self.recipes = previous
                    self.store.file.recipes = previous
                    failures += 1
                }
                self.log("全部解冻：文件 \(files) 个、文件夹 \(dirs) 个，失败 \(failures) 项", failures == 0 ? .success : .warning)
                self.alertText = failures == 0
                    ? "已全部解冻：文件 \(files) 个、文件夹 \(dirs) 个。"
                    : "解冻部分完成：文件 \(files) 个、文件夹 \(dirs) 个，另有 \(failures) 项失败或索引未保存。"
                self.checkRecipes(silent: true)
            }
        }
    }

    private func adDirectoryTree(container: String) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        func addTree(_ relative: String) {
            let full = container + "/" + relative
            guard let rootItem = channel.item(at: full),
                  rootItem.isDirectory, !rootItem.isSymlink else { return }
            if seen.insert(relative).inserted { result.append(relative) }
            if let items = try? channel.children(of: full) {
                for item in items where item.isDirectory && !item.isSymlink {
                    addTree(relative + "/" + item.name)
                }
            }
        }
        for group in LocalADBlockRule.thirdPartyCacheGroups {
            for directory in group.directories { addTree(directory) }
        }
        addTree(LocalADBlockRule.splashCacheRoot)
        return result.sorted { $0.components(separatedBy: "/").count > $1.components(separatedBy: "/").count }
    }

    // MARK: - 手动标记

    private func loadMarks() {
        if let data = UserDefaults.standard.data(forKey: "ls.manualMarks"),
           let marks = try? JSONDecoder().decode([ManualMark].self, from: data) {
            manualMarks = marks
        }
    }

    private func saveMarks() {
        if let data = try? JSONEncoder().encode(manualMarks) {
            UserDefaults.standard.set(data, forKey: "ls.manualMarks")
        }
    }

    func isMarked(bundleID: String, relativePath: String) -> Bool {
        manualMarks.contains { $0.bundleID == bundleID && $0.relativePath == relativePath }
    }

    func toggleMark(bundleID: String, appName: String, relativePath: String, size: UInt64) {
        if isMarked(bundleID: bundleID, relativePath: relativePath) {
            manualMarks.removeAll { $0.bundleID == bundleID && $0.relativePath == relativePath }
            log("已取消标记：\(relativePath)", .notice)
        } else {
            manualMarks.append(ManualMark(bundleID: bundleID, appName: appName,
                                          relativePath: relativePath, size: size, markedAt: Date()))
            log("已标记为广告：\(appName) · \(relativePath)", .success)
        }
        saveMarks()
    }

    private func marksPayload() -> [[String: Any]] {
        manualMarks.map { mark in
            ["bundleID": mark.bundleID, "app": mark.appName, "path": mark.relativePath,
             "size": mark.size, "markedAt": Format.fullDate(mark.markedAt)]
        }
    }

    // MARK: - 目录补扫（启动时）

    /// 目录自动处理：把已知广告目录里新冒出来的非零文件当场备份、清零
    /// 冻结并存入守护列表；名字带冷开/开屏的新目录也一样自动压。
    /// 范围：有配方的应用＋有文件夹守护的应用＋当前目标＋一键勾选的应用。启动时补扫一遍。
    /// 必须在后台队列调用。
    private func sweepAdDirectories(reason: String, completion: ((Int) -> Void)? = nil) {
        if AppState.sweepInFlight { completion?(0); return }
        AppState.sweepInFlight = true
        guard channel.isAvailable else { AppState.sweepInFlight = false; completion?(0); return }
        var bundleIDs = Set(recipes.map { $0.bundleID })
        bundleIDs.formUnion(directoryGuards.map { $0.bundleID })
        if targetChosen { bundleIDs.insert(target.bundleID) }
        bundleIDs.formUnion(checkedIDs)
        bundleIDs = Set(bundleIDs.filter { !isWhitelisted($0) })
        var cleared = 0
        var newBackups: [BackupRecord] = []
        var newRecipes: [Recipe] = []
        var newGuards: [DirectoryGuard] = []
        for bundleID in bundleIDs {
            guard cleared < 300 else { break }
            guard let info = channel.container(for: bundleID) else {
                log("诊断[守护补扫] 找不到容器，跳过：\(bundleID)", .warning)
                continue
            }
            let files = LocalADBlockRule.targets(container: info.path, channel: channel, splash: nil,
                                             ownerBundleID: info.bundleID, ownerName: info.name)
            log("诊断[守护补扫] \(info.name)：固定规则发现 \(files.count) 个候选")
            for file in files where file.size > 0 {
                guard cleared < 300 else { break }
                // 数据库文件是应用的统计/索引库，常驻占用、清不动，也不是广告素材，跳过。
                if DatabaseFile.matches(relativePath: file.relativePath) { continue }
                if autoClearFile(file, source: file.group, newBackups: &newBackups, newRecipes: &newRecipes, newGuards: &newGuards) {
                    cleared += 1
                    log("\(reason)清掉新文件：\(info.name) · \(file.relativePath)", .success)
                }
            }
            cleared += sweepColdLaunchDirs(info: info, cleared: cleared,
                                           newBackups: &newBackups, newRecipes: &newRecipes,
                                           newGuards: &newGuards)
            // 第 52 条文件夹守护巡查：守护文件夹里新冒出来的非零
            // 文件先一并清掉，清完再把文件夹冻回去（顺序反了，
            // 冻住的文件夹可能挡住清零本身）。
            for guardItem in directoryGuards where guardItem.bundleID == bundleID {
                guard Self.isSafeAdGuardDirectory(guardItem.relativePath) else {
                    log("跳过旧版宽范围目录守护（不在已知广告 SDK 专属目录内）：\(info.name) · \(guardItem.relativePath)", .notice)
                    continue
                }
                guard cleared < 300,
                      let root = channel.rootPath(bundleID: guardItem.bundleID, groupID: guardItem.groupID) else { continue }
                let folderFull = root + "/" + guardItem.relativePath
                // 第 104 条：守护的文件夹整个没了（多半是应用把临时
                // 文件夹删了）——记一行普通提醒跳过，别每轮都当
                // 冻结失败刷警告。
                if !channel.exists(folderFull) {
                    log("守护文件夹已不存在，跳过：\(info.name) · \(guardItem.relativePath)", .info)
                    continue
                }
                do {
                    let items = try channel.walkFiles(at: folderFull, limit: 2000)
                    for item in items where !item.isDirectory && !item.isSymlink && item.size > 0 {
                        guard cleared < 300 else { break }
                        let suffix = item.path.hasPrefix(folderFull + "/")
                            ? String(item.path.dropFirst(folderFull.count + 1)) : item.name
                        let file = TargetFile(path: item.path,
                                              relativePath: guardItem.relativePath + "/" + suffix,
                                              group: "文件夹守护", note: "守护文件夹里新出现的文件",
                                              size: item.size, isSmallConfig: false,
                                              bundleID: bundleID, appName: info.name)
                        if autoClearFile(file, source: "文件夹守护", newBackups: &newBackups, newRecipes: &newRecipes, newGuards: &newGuards) {
                            cleared += 1
                            log("文件夹守护清掉新文件：\(info.name) · \(file.relativePath)", .success)
                        }
                    }
                } catch {
                    log("诊断[守护补扫] 目录遍历失败：\(guardItem.relativePath)：\(error.localizedDescription)", .warning)
                }
                if !channel.isImmutable(folderFull) {
                    do { try channel.setImmutable(folderFull, true) }
                    catch { log("文件夹守护重新冻结失败：\(guardItem.relativePath)：\(error.localizedDescription)", .warning) }
                }
            }
        }
        if cleared > 0 {
            log("\(reason)：共清掉 \(cleared) 个新冒出来的广告文件，" + (fastMode ? "已清除并冻结（极速模式）" : "已备份并冻结"), .notice)
        }
        AppState.sweepInFlight = false
        if !newBackups.isEmpty || !newRecipes.isEmpty || !newGuards.isEmpty {
            let backupsToAdd = newBackups
            let recipesToAdd = newRecipes
            let guardsToAdd = newGuards
            DispatchQueue.main.async {
                var knownRecipes = Set(self.store.file.recipes.map { Self.recipeKey($0) })
                for recipe in recipesToAdd where knownRecipes.insert(Self.recipeKey(recipe)).inserted {
                    self.store.file.recipes.append(recipe)
                }
                var knownGuards = Set(self.store.file.directoryGuards.map { Self.guardKey($0) })
                for guardItem in guardsToAdd where knownGuards.insert(Self.guardKey(guardItem)).inserted {
                    self.store.file.directoryGuards.append(guardItem)
                }
                if !self.store.save() {
                    self.log("自动清理已完成，但守护配方未能保存到本机；请复查守护列表", .warning)
                }
                self.recipes = self.store.file.recipes
                self.directoryGuards = self.store.file.directoryGuards
                self.backups = self.store.file.backups.sorted { $0.createdAt > $1.createdAt }
                completion?(cleared)
            }
        } else {
            if cleared > 0 {
                DispatchQueue.main.async { self.checkRecipes(silent: true) }
            }
            completion?(cleared)
        }
    }

    /// 自动清一个文件：先备份（备份失败就跳过、不动原文件），再清零
    /// 冻结，并登记成配方。成功返回 true。
    private func autoClearFile(_ file: TargetFile, source: String,
                               newBackups: inout [BackupRecord], newRecipes: inout [Recipe],
                               newGuards: inout [DirectoryGuard]) -> Bool {
        let useFastMode = fastMode
        if isWhitelisted(file.bundleID) { return false }
        if DatabaseFile.matches(relativePath: file.relativePath) { return false }
        let ownerID = file.bundleID.isEmpty ? LocalADBlockRule.dynamicSplashBundleID : file.bundleID
        let ownerName = file.appName.isEmpty ? LocalADBlockRule.dynamicSplashDisplayName : file.appName
        let changeKey = ownerID + "\n" + file.path
        let now = Date().timeIntervalSince1970
        if let lastFailure = unstableClearFailureTimes[changeKey], now - lastFailure > unstableClearCooldown {
            unstableClearFailureCounts.removeValue(forKey: changeKey)
            unstableClearFailureTimes.removeValue(forKey: changeKey)
        }
        if (unstableClearFailureCounts[changeKey] ?? 0) >= unstableClearFailureLimit {
            log("应用正在使用中，暂时跳过：\(ownerName) \(file.relativePath)。关闭应用后再试", .notice)
            return false
        }
        let wasImmutable = channel.isImmutable(file.path)
        let located = locateFile(path: file.path, relativePath: file.relativePath, ownerID: ownerID)
        if useFastMode {
            do {
                if wasImmutable { try channel.setImmutable(file.path, false) }
                guard let version = try? channel.fileVersion(file.path) else {
                    throw ChannelFailure("无法读取文件身份")
                }
                try channel.clearAndFreeze(file.path, matching: version)
                if located.isKnown {
                    newRecipes.append(Recipe(id: UUID(), bundleID: ownerID, appName: ownerName,
                                             relativePath: file.relativePath, createdAt: Date(),
                                             frozen: false, placeholder: false, lastCheckedAt: Date(),
                                             lastState: RecipeState.normal.rawValue,
                                             groupID: located.groupID, source: source))
                }
                return true
            } catch {
                try? channel.setImmutable(file.path, true)
                log("极速补扫失败：\(file.relativePath)：\(error.localizedDescription)", .warning)
                return false
            }
        }
        do {
            let current = try channel.inspectItem(at: file.path)
            guard let current, !current.isDirectory, !current.isSymlink, current.size > 0 else {
                throw ChannelFailure("目标不存在、不是普通文件或已经为空")
            }
            let record = try backupManager.backup(path: file.path,
                                                  relativePath: file.relativePath,
                                                  bundleID: ownerID,
                                                  appName: ownerName,
                                                  source: source,
                                                  groupID: located.groupID,
                                                  channel: channel)
            try store.registerBackup(record)
            newBackups.append(record)
            let backedUpVersion = try channel.fileVersion(file.path)
            guard let sourceVersion = record.sourceVersion,
                  backedUpVersion.isSameObject(as: sourceVersion) else {
                throw ChannelFailure("备份后源文件身份或内容发生变化，已取消去除")
            }
            if wasImmutable { try channel.setImmutable(file.path, false) }
            guard let preWriteItem = try channel.inspectItem(at: file.path),
                  !preWriteItem.isDirectory, !preWriteItem.isSymlink,
                  preWriteItem.size == record.originalSize else {
                throw ChannelFailure("备份后目标文件状态发生变化，已取消去除")
            }
            // truncate 会在写入前再核对身份和 MD5，这里不重复整文件读。
            try channel.truncate(file.path, matching: record.sourceVersion, expectedMD5: record.md5.isEmpty ? nil : record.md5)
            var frozen = false
            do {
                try channel.setImmutable(file.path, true)
                frozen = channel.isImmutable(file.path)
            } catch {
                var finalError = error
                if wasImmutable {
                    do {
                        try channel.setImmutable(file.path, true)
                        guard channel.isImmutable(file.path) else { throw ChannelFailure("冻结状态校验失败") }
                        frozen = true
                    } catch {
                        finalError = error
                    }
                }
                if !frozen {
                    log("文件已清零但冻结失败：\(file.relativePath)：\(finalError.localizedDescription)", .warning)
                }
            }
            unstableClearFailureCounts.removeValue(forKey: changeKey)
            unstableClearFailureTimes.removeValue(forKey: changeKey)
            UserDefaults.standard.set(unstableClearFailureCounts, forKey: "ls.unstableClearFailureCounts")
            UserDefaults.standard.set(unstableClearFailureTimes, forKey: "ls.unstableClearFailureTimes")
            if located.isKnown {
                newRecipes.append(Recipe(id: UUID(),
                                         bundleID: ownerID,
                                         appName: ownerName,
                                         relativePath: file.relativePath,
                                         createdAt: Date(),
                                         frozen: frozen,
                                         placeholder: false,
                                         lastCheckedAt: Date(),
                                         lastState: RecipeState.normal.rawValue,
                                         groupID: located.groupID,
                                         source: source))
                // 第 52 条：自动清掉的文件也把所在文件夹登记守护，
                // 后来新落进这个文件夹的文件会被巡查一并处理。
                if let guardItem = makeDirectoryGuard(bundleID: ownerID, appName: ownerName,
                                                      groupID: located.groupID,
                                                      fileRelativePath: file.relativePath),
                   !newGuards.contains(where: { $0.bundleID == guardItem.bundleID && $0.relativePath == guardItem.relativePath && $0.groupID == guardItem.groupID }) {
                    newGuards.append(guardItem)
                }
            }
            return true
        } catch {
            let message = error.localizedDescription
            if wasImmutable, let current = channel.item(at: file.path),
               !current.isDirectory, !current.isSymlink {
                do { try channel.setImmutable(file.path, true) }
                catch { log("恢复原冻结状态失败：\(file.relativePath)：\(error.localizedDescription)", .warning) }
            }
            if message.localizedCaseInsensitiveContains("发生变化") || message.localizedCaseInsensitiveContains("changed") || message.contains("备份校验不一致") {
                let count = (unstableClearFailureCounts[changeKey] ?? 0) + 1
                unstableClearFailureCounts[changeKey] = count
                unstableClearFailureTimes[changeKey] = Date().timeIntervalSince1970
                UserDefaults.standard.set(unstableClearFailureCounts, forKey: "ls.unstableClearFailureCounts")
                UserDefaults.standard.set(unstableClearFailureTimes, forKey: "ls.unstableClearFailureTimes")
                if count >= unstableClearFailureLimit {
                    log("文件连续 \(count) 次在清零期间发生变化，后续 10 分钟暂时跳过：\(ownerName) \(file.relativePath)", .notice)
                }
            }
            log("自动清文件失败：\(file.relativePath)：\(message)", .warning)
            return false
        }
    }

    /// 冷开目录自动压：在缓存区里找名字带 cold_launch/coldlaunch/splash
    /// 的目录（系统 SplashBoard 除外），里面的非零文件逐个自动清掉，
    /// 最后把目录本身也冻上，这一档期的包就回不来。返回清掉的文件数。
    private func sweepColdLaunchDirs(info: ContainerInfo, cleared: Int,
                                     newBackups: inout [BackupRecord], newRecipes: inout [Recipe],
                                     newGuards: inout [DirectoryGuard]) -> Int {
        var count = 0
        var visited = 0
        var matched: [String] = []
        func walk(relative: String, depth: Int) {
            guard depth <= 5, visited < 3000, cleared + count < 300 else { return }
            guard let items = try? channel.children(of: info.path + "/" + relative) else { return }
            for item in items where item.isDirectory && !item.isSymlink {
                visited += 1
                let rel = relative.isEmpty ? item.name : relative + "/" + item.name
                let lower = item.name.lowercased()
                if lower.contains("cold_launch") || lower.contains("coldlaunch") || lower.contains("splash"),
                   !rel.lowercased().contains("splashboard") {
                    matched.append(rel)
                } else {
                    walk(relative: rel, depth: depth + 1)
                }
            }
        }
        for root in ["Library/Caches", "Library/reshub", "Documents"] {
            if let item = channel.item(at: info.path + "/" + root), item.isDirectory, !item.isSymlink {
                walk(relative: root, depth: 1)
            }
        }
        for dir in matched {
            guard cleared + count < 300 else { break }
            var dirCleared = 0
            var skippedActiveInDir = false
            var stack: [(path: String, relative: String)] = [(info.path + "/" + dir, dir)]
            var subdirs: [String] = []
            var fileBudget = 0
            while let current = stack.popLast() {
                guard let items = try? channel.children(of: current.path) else { continue }
                for item in items {
                    let rel = current.relative + "/" + item.name
                    if item.isSymlink {
                        continue
                    } else if item.isDirectory {
                        subdirs.append(item.path)
                        stack.append((path: item.path, relative: rel))
                    } else if item.size > 0, fileBudget < 300, cleared + count < 300 {
                        fileBudget += 1
                        let file = TargetFile(path: item.path, relativePath: rel, group: "冷开广告",
                                              note: "目录名命中冷开/开屏，守护自动压",
                                              size: item.size, isSmallConfig: false,
                                              bundleID: info.bundleID, appName: info.name)
                        if autoClearFile(file, source: "冷开广告", newBackups: &newBackups, newRecipes: &newRecipes, newGuards: &newGuards) {
                            dirCleared += 1
                            count += 1
                        } else {
                            let key = file.bundleID + "\n" + file.path
                            if (unstableClearFailureCounts[key] ?? 0) >= unstableClearFailureLimit {
                                skippedActiveInDir = true
                            }
                        }
                    }
                }
            }
            if !skippedActiveInDir {
                var freezeFailures = 0
                for sub in subdirs.sorted(by: { $0.count > $1.count }) {
                    do {
                        try channel.setImmutable(sub, true)
                        guard channel.isImmutable(sub) else { throw ChannelFailure("冻结状态未能确认") }
                    } catch {
                        freezeFailures += 1
                        log("冷开广告子目录冻结失败：\(sub)：\(error.localizedDescription)", .warning)
                    }
                }
                let directoryPath = info.path + "/" + dir
                do {
                    try channel.setImmutable(directoryPath, true)
                    guard channel.isImmutable(directoryPath) else { throw ChannelFailure("冻结状态未能确认") }
                } catch {
                    freezeFailures += 1
                    log("冷开广告目录冻结失败：\(directoryPath)：\(error.localizedDescription)", .warning)
                }
                if freezeFailures > 0 {
                    log("冷开广告目录已清理，但有 \(freezeFailures) 个目录未能确认冻结", .warning)
                }
            } else {
                log("冷开广告目录有文件仍在变化，本轮不冻结目录：\(info.name) \(dir)", .notice)
            }
            if dirCleared > 0 {
                log("自动压：\(info.name) 冷开广告目录 \(dir) 清了 \(dirCleared) 个文件", .success)
            }
        }
        return count
    }

    // MARK: - 上传与更新

    /// 日志页「导出 → 上传」：把运行日志传到收集箱。
    func uploadLog() {
        var text = exportLogText()
        // 超长时固定保留环境头部，再用剩余预算截取日志尾部。
        // 这样版本、系统、路线、签名方式、共享组和导出时间不会丢。
        let uploadLimit = 1_500_000
        let fullData = Data(text.utf8)
        if fullData.count > uploadLimit {
            let sectionMarker = "\n\n———— 运行日志 ————\n"
            let header = text.components(separatedBy: sectionMarker).first ?? text.components(separatedBy: "\n").prefix(8).joined(separator: "\n")
            let notice = "（日志过长：已保留环境头部和最近日志；中间部分已截断）"
            let tailMarker = "\n\n———— 最近日志尾部 ————\n"
            let budget = max(0, uploadLimit - header.utf8.count - notice.utf8.count - tailMarker.utf8.count - 2)
            var tailData = Data(fullData.suffix(budget))
            if let newline = tailData.firstIndex(of: 0x0A) { tailData.removeSubrange(...newline) }
            let tail = String(data: tailData, encoding: .utf8) ?? ""
            text = header + "\n\n" + notice + tailMarker + tail
        }
        CollectUploader.upload(kind: "log", contentType: "text/plain; charset=utf-8", body: Data(text.utf8)) { [weak self] ok, message in
            guard let self = self else { return }
            self.log(ok ? "日志已上传" : "日志上传失败：\(message)", ok ? .success : .warning)
            self.alertText = ok ? "日志已上传。" : "日志上传失败：\(message)"
        }
    }

    /// 日志页「上传诊断文件」：把系统应用数据库（.csstore）原件传到收集箱，
    /// 只为啃 iOS 26 的库版式（清单第 8 条）。文件读得到、但版式读不懂，
    /// 所以传的是原件字节。用户在确认弹窗里自愿点了才传；文件含这台
    /// 手机装了哪些应用，不含账号和应用里的内容，收集箱只存 7 天。
    func uploadDiagnosticStore() {
        work.async {
            guard let path = self.channel.lsStorePath() else {
                DispatchQueue.main.async {
                    self.alertText = "没找到系统数据库文件，这个系统版本可能取不到。"
                }
                return
            }
            do {
                let data = try self.channel.read(path)
                guard !data.isEmpty else {
                    DispatchQueue.main.async {
                        self.alertText = "系统数据库文件是空的，没法上传。"
                    }
                    return
                }
                guard data.count <= 24 * 1024 * 1024 else {
                    DispatchQueue.main.async {
                        self.alertText = "系统数据库文件太大了，这次先不传。"
                    }
                    return
                }
                self.log("上传诊断文件：\((path as NSString).lastPathComponent)，\(data.count) 字节", .notice)
                CollectUploader.upload(kind: "csstore", contentType: "application/octet-stream", body: data, timeout: 300) { [weak self] ok, message in
                    guard let self = self else { return }
                    self.log(ok ? "诊断文件已上传" : "诊断文件上传失败：\(message)", ok ? .success : .warning)
                    self.alertText = ok ? "诊断文件已上传，谢谢帮忙。" : "诊断文件上传失败：\(message)"
                }
            } catch {
                DispatchQueue.main.async {
                    self.alertText = "读不到系统数据库文件：\(error.localizedDescription)"
                }
            }
        }
    }

    /// 深度采集（上传时现采）：目录树、图片/视频文件清单（带尺寸/时长）、
    /// 小配置文件的键名结构。有了文件级数据才能定位每个应用的广告文件在哪。
    private func collectDeepData(info: ContainerInfo) -> DeepAppData {
        var dirs: [String] = []
        var files: [CollectedFile] = []
        var configs: [CollectedConfig] = []
        let mediaExts: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "mp4", "mov", "m4v", "heic"]
        let imageExts: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic"]
        var visited = 0
        var dimsRead = 0
        var durationsRead = 0
        func walk(_ relative: String, depth: Int) {
            guard depth <= 5, visited < 6000 else { return }
            guard let items = try? channel.children(of: info.path + "/" + relative) else { return }
            for item in items {
                visited += 1
                let rel = relative.isEmpty ? item.name : relative + "/" + item.name
                if item.isSymlink {
                    continue
                } else if item.isDirectory {
                    if dirs.count < 900 { dirs.append(rel) }
                    walk(rel, depth: depth + 1)
                } else {
                    let ext = (item.name as NSString).pathExtension.lowercased()
                    if mediaExts.contains(ext), files.count < 500 {
                        var collected = CollectedFile(path: rel, size: item.size)
                        if imageExts.contains(ext), dimsRead < 40, item.size > 0, item.size < 3_000_000,
                           let data = try? channel.read(item.path),
                           let source = CGImageSourceCreateWithData(data as CFData, nil),
                           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] {
                            collected.width = props[kCGImagePropertyPixelWidth as String] as? Int
                            collected.height = props[kCGImagePropertyPixelHeight as String] as? Int
                            dimsRead += 1
                        }
                        if ["mp4", "mov", "m4v"].contains(ext), durationsRead < 10, item.size > 0 {
                            let asset = AVURLAsset(url: URL(fileURLWithPath: item.path))
                            let seconds = CMTimeGetSeconds(asset.duration)
                            if seconds.isFinite, seconds > 0 {
                                collected.duration = seconds
                                durationsRead += 1
                            }
                        }
                        files.append(collected)
                    }
                    if (ext == "plist" || ext == "json"), item.size > 0, item.size < 65536, configs.count < 30,
                       let data = try? channel.read(item.path) {
                        var keys: [String] = []
                        if ext == "plist",
                           let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                           let dict = object as? [String: Any] {
                            keys = Array(dict.keys)
                        } else if ext == "json",
                                  let object = try? JSONSerialization.jsonObject(with: data),
                                  let dict = object as? [String: Any] {
                            keys = Array(dict.keys)
                        }
                        if !keys.isEmpty {
                            configs.append(CollectedConfig(path: rel, size: item.size, keys: keys.sorted()))
                        }
                    }
                }
            }
        }
        for root in ["Library/Caches", "Library", "tmp", "Documents"] {
            if let item = channel.item(at: info.path + "/" + root), item.isDirectory, !item.isSymlink {
                if dirs.count < 900 { dirs.append(root) }
                walk(root, depth: 1)
            }
        }
        return DeepAppData(bundleID: info.bundleID, name: info.name, dirs: dirs, files: files, configs: configs)
    }

    /// 上传识别数据 v2：分组计数 + 未知目录 + 文件级清单 + 目录树 +
    /// 配置结构 + 用户手动标记 +「清完还出广告」反馈。
    func uploadRecognition(stillSeesAds: Bool, reportWithAlert: Bool = true,
                           completion: ((Bool) -> Void)? = nil) {
        guard !lastRecognition.isEmpty else {
            alertText = "先点一次「扫描」，有了识别结果才能上传。"
            completion?(false)
            return
        }
        let base = lastRecognition
        isBusy = true
        busyText = "正在收集文件数据…"
        work.async {
            var apps: [[String: Any]] = []
            for item in base {
                var entry: [String: Any] = ["bundleID": item.bundleID,
                                            "name": item.name,
                                            "groups": item.groups,
                                            "unknownDirs": item.unknownDirs]
                if let info = self.channel.container(for: item.bundleID) {
                    let deep = self.collectDeepData(info: info)
                    entry["dirs"] = deep.dirs
                    entry["files"] = deep.files.map { file -> [String: Any] in
                        var dict: [String: Any] = ["path": file.path, "size": file.size]
                        if let width = file.width, let height = file.height {
                            dict["width"] = width
                            dict["height"] = height
                        }
                        if let duration = file.duration { dict["duration"] = duration }
                        return dict
                    }
                    entry["configs"] = deep.configs.map { ["path": $0.path, "size": $0.size, "keys": $0.keys] }
                }
                apps.append(entry)
            }
            let payload: [String: Any] = [
                "appVersion": self.appVersionText,
                "system": self.systemText,
                "device": UIDevice.current.model,
                "time": Format.fullDate(Date()),
                "stillSeesAds": stillSeesAds,
                "manualMarks": self.marksPayload(),
                "apps": apps
            ]
            let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted])
            DispatchQueue.main.async {
                self.isBusy = false
                self.busyText = ""
                guard let data else { completion?(false); return }
                CollectUploader.upload(kind: "recognition", contentType: "application/json", body: data) { [weak self] ok, message in
                    guard let self = self else { return }
                    if ok {
                        self.log(stillSeesAds ? "已反馈：清完还出广告（附识别数据 v2）" : "识别数据已上传（v2）", .success)
                        if reportWithAlert {
                            self.alertText = stillSeesAds ? "已反馈，我们会照着这份数据找漏掉的广告商。" : "识别数据已上传，谢谢帮忙攒指纹库。"
                        }
                    } else {
                        self.log("识别数据上传失败：\(message)", .warning)
                        if reportWithAlert {
                            self.alertText = "上传失败：\(message)"
                        }
                    }
                    completion?(ok)
                }
            }
        }
    }

    /// 上传找广告结果：差分候选（是否疑似、是否勾选、是否人工标记）+ 手动标记，
    /// 和识别数据一起攒规则素材。
    func uploadFindings() {
        guard !candidates.isEmpty else {
            alertText = "还没有找广告结果可上传，先拍两次快照比一比。"
            return
        }
        let payload: [String: Any] = [
            "appVersion": appVersionText,
            "system": systemText,
            "device": UIDevice.current.model,
            "time": Format.fullDate(Date()),
            "apps": findAdScope.map { ["bundleID": $0.bundleID, "name": $0.name] },
            "candidates": candidates.map { candidate in
                ["app": candidate.appName,
                 "bundleID": candidate.bundleID,
                 "path": candidate.relativePath,
                 "isNew": candidate.isNew,
                 "reason": candidate.reason,
                 "size": candidate.size,
                 "likelyAd": candidate.likelyAd,
                 "selected": selectedCandidatePaths.contains(candidate.id),
                 "marked": isMarked(bundleID: candidate.bundleID, relativePath: candidate.relativePath)]
            },
            "manualMarks": marksPayload()
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted]) else { return }
        CollectUploader.upload(kind: "findad", contentType: "application/json", body: data) { [weak self] ok, message in
            guard let self = self else { return }
            self.log(ok ? "找广告结果已上传" : "找广告结果上传失败：\(message)", ok ? .success : .warning)
            self.alertText = ok ? "这次找广告的结果已上传。" : "上传失败：\(message)"
        }
    }

    /// 检测应用更新：只查正式版，测试版不算。
    /// 「更新规则」：从服务器下载最新识别规则到本地，扫描随即按新规则走。
    func updateRules() {
        rulesStatus = "正在更新规则…"
        RulesStore.update { [weak self] ok, message in
            guard let self else { return }
            self.rulesStatus = message
            self.log(message, ok ? .success : .warning)
            // 成功失败都弹窗：只写在按钮下面那行小字里，用户容易看不见。
            self.alertText = message
        }
    }

    /// 启动提醒检查（应用更新＋规则更新）串行跑：先应用后规则，
    /// 免得两个弹窗互相顶掉。启动时跑一次；应用回前台时由
    /// recheckRemindersIfStale 按节流补跑——发版时应用正开着、
    /// 进程没重启的情况靠补跑才不会漏掉提醒。
    private func runReminderChecks() {
        lastReminderCheckAt = Date()
        checkUpdateOnLaunch { [weak self] in
            self?.checkRulesOnLaunch()
        }
    }

    /// 回前台补查提醒：距上次检查不到 1 小时就不查，免得频繁打扰
    /// 服务器；同一版本一天最多弹一次的闸门在各检查里把着。
    func recheckRemindersIfStale() {
        if let last = lastReminderCheckAt, Date().timeIntervalSince(last) < 3600 { return }
        runReminderChecks()
    }

    /// 启动时悄悄查一次规则：服务器版本比本地新才提醒（同一个版本一天
    /// 最多提醒一次），弹窗里点「更新规则」直接下载套用；没网、查不到、
    /// 已经是最新都安安静静，不弹窗、不报错。要是应用更新弹窗正占着，
    /// 规则提醒先候着，等那个弹窗关了再补弹，不互相顶掉。
    private func checkRulesOnLaunch() {
        RulesStore.checkLatestVersion { [weak self] latest, latestDisplay in
            guard let self, let latest else { return }
            let current = RulesStore.currentVersion
            guard latest > current else { return }
            let day = DateFormatter()
            day.dateFormat = "yyyy-MM-dd"
            let stamp = "\(latest)@\(day.string(from: Date()))"
            guard UserDefaults.standard.string(forKey: "rules.updateReminded") != stamp else { return }
            UserDefaults.standard.set(stamp, forKey: "rules.updateReminded")
            let serverText = latestDisplay ?? "\(latest)"
            self.rulesStatus = "有新规则（第 \(serverText) 版）"
            self.presentUpdateAlert(.rules)
            self.log("检测规则：服务器第 \(serverText) 版，本地\(current == 0 ? "内置规则" : "第 \(RulesStore.currentDisplayVersion) 版")", .info)
        }
    }

    /// 启动时悄悄查一次正式版：有新版才提醒（同一个版本一天最多提醒
    /// 一次），没有就什么都不说——像 Drift 那样，不用用户自己去点。
    /// 公告跟着本机通道的发行版走：每次拿到本通道最新发行版信息都顺手解析一遍。
    /// 没看过的算未读；同一条公告只自动弹一次（弹没弹单独记，看没看
    /// 在用户点「知道了」时才记）。
    private func processAnnouncement(_ info: GitHubUpdate.VersionInfo) {
        let parsed = Announcement.parse(notes: info.notes, version: info.version, date: info.publishedAt)
        announcement = parsed
        guard let parsed else {
            announcementUnread = false
            return
        }
        announcementUnread = UserDefaults.standard.string(forKey: "ls.announcementSeen") != parsed.stamp
        if announcementUnread,
           UserDefaults.standard.string(forKey: "ls.announcementPopped") != parsed.stamp {
            UserDefaults.standard.set(parsed.stamp, forKey: "ls.announcementPopped")
            announcementPopupReady = true
        }
    }

    func markAnnouncementSeen() {
        guard let current = announcement else { return }
        UserDefaults.standard.set(current.stamp, forKey: "ls.announcementSeen")
        announcementUnread = false
    }

    /// 公告跟本机通道走（清单第 88 条，改自第 31 条）：两条线各读自己
    /// 最新发行版说明里的公告段。更新检查拿到的本来就是本通道的结果，
    /// 直接解析，不再另查正式版。
    private func handleAnnouncement(from info: GitHubUpdate.VersionInfo) {
        processAnnouncement(info)
    }

    private func checkUpdateOnLaunch(completion: @escaping () -> Void = {}) {
        GitHubUpdate.fetchLatestForUpdate(includeKernel: checkKernelUpdates) { [weak self] info, _ in
            guard let self else { completion(); return }
            defer { completion() }
            guard let info else { return }
            self.handleAnnouncement(from: info)
            let current = self.appVersionText.components(separatedBy: "(").first ?? "0.1.0"
            guard Self.isUpdateAvailable(info, currentVersion: current, currentBuild: self.appBuildNumber) else { return }
            let day = DateFormatter()
            day.dateFormat = "yyyy-MM-dd"
            let stamp = "\(info.version)-\(info.build ?? 0)@\(day.string(from: Date()))"
            guard UserDefaults.standard.string(forKey: "app.updateReminded") != stamp else { return }
            UserDefaults.standard.set(stamp, forKey: "app.updateReminded")
            self.availableVersion = info.version
            self.availableDownloadURL = info.downloadURL
            self.updateStatus = "有新版本 \(Self.remoteVersionText(info, currentVersion: current))"
            self.presentUpdateAlert(.app)
            let remoteBuildText = info.build.map { "构建 \($0)" } ?? "构建未知"
            self.log("检测更新：\(Self.editionLabel(info)) \(info.version)（\(remoteBuildText)），当前 \(current)（构建 \(self.appBuildNumber)）", .info)
        }
    }

    func checkForUpdate() {
        updateStatus = "正在检查…"
        availableVersion = nil
        availableDownloadURL = nil
        downloadedIPA = nil
        GitHubUpdate.fetchLatestForUpdate(includeKernel: checkKernelUpdates) { [weak self] info, message in
            guard let self = self else { return }
            guard let info else {
                self.updateStatus = "检查失败"
                self.alertText = "检测更新失败：\(message)"
                return
            }
            self.handleAnnouncement(from: info)
            let current = self.appVersionText.components(separatedBy: "(").first ?? "0.1.0"
            if Self.isUpdateAvailable(info, currentVersion: current, currentBuild: self.appBuildNumber) {
                let remoteText = Self.remoteVersionText(info, currentVersion: current)
                self.updateStatus = "有新版本 \(remoteText)"
                self.availableVersion = info.version
                self.availableDownloadURL = info.downloadURL
                self.alertText = "\(Self.editionLabel(info))有新版本：\(remoteText)。点「下载新版」就能下载，下载完分享出去签名。"
            } else {
                self.updateStatus = "已是最新"
                self.alertText = "已经是最新版本（\(self.appVersionText)）。"
            }
            let remoteBuildText = info.build.map { "构建 \($0)" } ?? "构建未知"
            self.log("检测更新：\(Self.editionLabel(info)) \(info.version)（\(remoteBuildText)），当前 \(current)（构建 \(self.appBuildNumber)）", .info)
        }
    }

    /// 下载新版安装包（带进度），下完存在本应用文稿里，等用户分享出去签名。
    func downloadUpdate() {
        guard availableVersion != nil, let directURL = availableDownloadURL, downloadProgress == nil else { return }
        downloadProgress = 0
        GitHubUpdate.downloadIPA(from: directURL, progress: { [weak self] value in
            self?.downloadProgress = value
        }, completion: { [weak self] url, message in
            guard let self = self else { return }
            self.downloadProgress = nil
            if let url {
                self.downloadedIPA = url
                self.updateStatus = "已下载，去签名"
                self.log("新版安装包已下载：\(url.lastPathComponent)", .success)
                self.alertText = "新版已经下载好了，点「分享」把它存下来，再用签名工具导入安装。"
            } else {
                self.log("下载新版失败：\(message)", .warning)
                self.alertText = "下载失败：\(message)"
            }
        })
    }

    /// 有没有新版：版本号更高算新版；版本号一样时，远端带了构建号
    /// 且比本机大，也算新版（同版本换包能被检测到）。远端没带构建号
    /// （老发行版）就退回只比版本号，不会误报。
    private static func isUpdateAvailable(_ info: GitHubUpdate.VersionInfo,
                                          currentVersion: String,
                                          currentBuild: Int) -> Bool {
        if isVersion(info.version, newerThan: currentVersion) { return true }
        guard info.version == currentVersion, let remoteBuild = info.build else { return false }
        return remoteBuild > currentBuild
    }

    /// 发行版属于哪条线的称呼：内核线的包也是预发行标记，
    /// 得靠目标分支区分，不然会把内核专用版说成预发行。
    static func editionLabel(_ info: GitHubUpdate.VersionInfo) -> String {
        if info.targetBranch == "kernel" { return "内核专用版" }
        return info.isPrerelease ? "预发行" : "正式版"
    }

    /// 展示用的远端版本字样：同版本新构建写成「0.1.6(2)」，
    /// 免得用户看不出跟手里那份有什么区别。
    private static func remoteVersionText(_ info: GitHubUpdate.VersionInfo, currentVersion: String) -> String {
        if info.version == currentVersion, let build = info.build {
            return "\(info.version)(\(build))"
        }
        return info.version
    }

    private static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: - Helpers

    @discardableResult
    private func requireChannel() -> Bool {
        if channel.isAvailable { return true }
        alertText = channel.unavailableReason
        log(channel.unavailableReason, .warning)
        return false
    }
}
