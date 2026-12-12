/// AppState 拆分（审查第 8 条）：上传：日志、识别数据、配置快照、LaunchHack 识别结果（审查第 8 条拆分，只搬不改行为）。

import Foundation
import Darwin
import UIKit
import ImageIO
import AVFoundation

extension AppState {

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
            var record: [String: Any] = [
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
            // 用户标记的广告配置文件：带命中信号与键名结构，
            // 不带任何值/原文。
            if let signals = candidate.configSignals {
                record["kind"] = "adConfig"
                record["configSignals"] = signals
                record["configKeyStructure"] = candidate.configKeyStructure as Any? ?? NSNull()
            }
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

}
