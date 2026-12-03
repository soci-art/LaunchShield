/// AppState 拆分（审查第 8 条）：应用更新与公告：版本门、更新提醒、公告处理、检测/下载更新（审查第 8 条拆分，只搬不改行为）。

import Foundation
import Darwin
import UIKit
import ImageIO
import AVFoundation

extension AppState {

    /// 跑一次版本确认：启动和每次回前台都跑。
    /// 本次打开还没确认过时，查的过程中界面是锁的；已经确认是最新版后，
    /// 回前台只在后台悄悄复查，不再弹确认界面，查到新版才锁（Grace 2026-11-30 改定）。
    /// 查到新版顺手把下载地址备好，「应用更新」里能直接下载。
    func runVersionGate() {
        guard GitHubUpdate.isPrereleaseChannel, !versionGateInFlight else { return }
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
                    self.log("版本确认失败：没连上，预发行版先锁定，联网后重新检查。", .warning)
                }
                return
            }
            self.handleAnnouncement(from: info)
            let current = self.appVersionText.components(separatedBy: " ").first ?? "0.1.0"
            let remoteBuildText = info.build.map { "构建 \($0)" } ?? "构建未知"
            self.log("检测更新：\(Self.editionLabel(info)) \(info.version)（\(remoteBuildText)），当前 \(current)（构建 \(self.appBuildNumber)）", .info)
            if Self.isUpdateAvailable(info, currentVersion: current, currentBuild: self.appBuildNumber) {
                self.availableVersion = info.version
                self.availableDownloadURL = info.downloadURL
                self.availableDownloadSize = info.assetSize
                self.availableDownloadDigest = info.assetDigest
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

    /// 弹更新提醒：正有别的弹窗占着就先候着，不互相顶掉。
    func presentUpdateAlert(_ kind: UpdateAlertKind) {
        if updateAlert == nil, alertText == nil {
            updateAlert = kind
        } else {
            pendingUpdateAlert = kind
        }
    }

    func promotePendingUpdateAlert() {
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
            let current = self.appVersionText.components(separatedBy: " ").first ?? "0.1.0"
            guard Self.isUpdateAvailable(info, currentVersion: current, currentBuild: self.appBuildNumber) else { return }
            let day = DateFormatter()
            day.dateFormat = "yyyy-MM-dd"
            let stamp = "\(info.version)-\(info.build ?? 0)@\(day.string(from: Date()))"
            guard UserDefaults.standard.string(forKey: "app.updateReminded") != stamp else { return }
            UserDefaults.standard.set(stamp, forKey: "app.updateReminded")
            self.availableVersion = info.version
            self.availableDownloadURL = info.downloadURL
            self.availableDownloadSize = info.assetSize
            self.availableDownloadDigest = info.assetDigest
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
        availableDownloadSize = 0
        availableDownloadDigest = ""
        downloadedIPA = nil
        GitHubUpdate.fetchLatestForUpdate(includeKernel: checkKernelUpdates) { [weak self] info, message in
            guard let self = self else { return }
            guard let info else {
                self.updateStatus = "检查失败"
                self.alertText = "检测更新失败：\(message)"
                return
            }
            self.handleAnnouncement(from: info)
            let current = self.appVersionText.components(separatedBy: " ").first ?? "0.1.0"
            if Self.isUpdateAvailable(info, currentVersion: current, currentBuild: self.appBuildNumber) {
                let remoteText = Self.remoteVersionText(info, currentVersion: current)
                self.updateStatus = "有新版本 \(remoteText)"
                self.availableVersion = info.version
                self.availableDownloadURL = info.downloadURL
                self.availableDownloadSize = info.assetSize
                self.availableDownloadDigest = info.assetDigest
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
        GitHubUpdate.downloadIPA(from: directURL, expectedSize: availableDownloadSize,
                                 expectedDigest: availableDownloadDigest,
                                 progress: { [weak self] value in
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
    static func isUpdateAvailable(_ info: GitHubUpdate.VersionInfo,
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

    /// 展示用的远端版本字样：同版本新构建写成「0.1.6（构建 2）」，
    /// 免得用户看不出跟手里那份有什么区别。
    private static func remoteVersionText(_ info: GitHubUpdate.VersionInfo, currentVersion: String) -> String {
        if info.version == currentVersion, let build = info.build {
            return "\(info.version)（构建 \(build)）"
        }
        return info.version
    }

    /// 内部可见（非 private）是为了让单元测试能直接断言比较口径（审查第 7 条）。
    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

}
