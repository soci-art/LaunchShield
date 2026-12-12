/// AppState 拆分（审查第 8 条）：守护补扫：配方复查、启动补扫、前台复发监测（审查第 8 条拆分，只搬不改行为）。

import Foundation
import Darwin
import UIKit
import ImageIO
import AVFoundation

extension AppState {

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

    /// 目录自动处理：把已知广告目录里新冒出来的非零文件当场备份、清零
    /// 冻结并存入守护列表；名字带冷开/开屏的新目录也一样自动压。
    /// 范围：有配方的应用＋有文件夹守护的应用＋当前目标＋一键勾选的应用。启动时补扫一遍。
    /// 必须在后台队列调用。
    func sweepAdDirectories(reason: String, completion: ((Int) -> Void)? = nil) {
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
        // 已经是合法空配置的 json/plist：冻着就什么都不用做（免得
        // 每轮巡查都备份重写一遍）；没冻上就只补冻结并登记配方。
        if EmptyConfigPayload.isAlreadyEmpty(path: file.path, size: file.size, channel: channel) {
            if wasImmutable { return false }
            do {
                try channel.setImmutable(file.path, true)
                guard channel.isImmutable(file.path) else { return false }
            } catch {
                return false
            }
            if located.isKnown {
                newRecipes.append(Recipe(id: UUID(), bundleID: ownerID, appName: ownerName,
                                         relativePath: file.relativePath, createdAt: Date(),
                                         frozen: true, placeholder: false, lastCheckedAt: Date(),
                                         lastState: RecipeState.frozen.rawValue,
                                         groupID: located.groupID, source: source))
            }
            return true
        }
        if useFastMode {
            do {
                if wasImmutable { try channel.setImmutable(file.path, false) }
                guard let version = try? channel.fileVersion(file.path) else {
                    throw ChannelFailure("无法读取文件身份")
                }
                try clearAndFreezeContents(path: file.path, relativePath: file.relativePath,
                                           matching: version)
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
            guard let current, !current.isDirectory, !current.isSymlink,
                  current.size > 0 || EmptyConfigPayload.isConfigPath(file.relativePath) else {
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
            // clearContents 会在写入前再核对身份，这里不重复整文件读；
            // json/plist 写合法空内容，其余截成 0 字节。
            try clearContents(path: file.path, relativePath: file.relativePath,
                              matching: record.sourceVersion, expectedMD5: record.md5)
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

}
