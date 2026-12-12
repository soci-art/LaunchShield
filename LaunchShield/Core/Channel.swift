import Foundation

struct ChannelFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// One place for every container operation. The Objective-C layer underneath
/// obtains the sandbox token for each path (WQAccess), so callers never handle
/// paths that the system would refuse.
final class Channel {
    static let shared = Channel()

    private let raw = WQChannel.shared()

    var isAvailable: Bool { raw.available }
    var groupID: String? { raw.groupID }
    var signMethod: String? { raw.signMethod }
    var unavailableReason: String { raw.unavailableReason }

    /// 按用户选的签名方式判出的路线名；没路线时是中文说明（未选择/系统不支持）。
    var routeName: String { raw.routeName }
    var routeDetail: String { raw.routeDetail }
    var groupText: String { raw.groupText }

    /// 系统应用数据库（.csstore）文件本身的路径；找不到时为 nil。
    /// 只给日志页的「上传诊断文件」用：文件读得到，但 iOS 26 的版式还没啃通。
    func lsStorePath() -> String? { wq_ls_store_path() }

    /// 全盘扫描：把界面的答复（开始/先不）递给底层等着的那条线；停止同理。
    func answerFullScan(_ yes: Bool) { raw.answerFullScan(yes) }
    func stopFullScan() { raw.stopFullScan() }

    /// 重新读取签名配置并让底层重判路线。
    func resetRoute() { raw.resetRoute() }

    /// 放掉 MCM 容器租约。长任务分批之间和进后台前调用，避免挂起时
    /// 还握着容器锁被系统以 0xDEAD10CC 杀掉。
    func releaseContainerLeases() {
        raw.releaseLeases()
    }

    func releaseGrants() {
        raw.releaseGrants()
    }

    /// 当前持有的沙盒扩展句柄数量（诊断用）。
    var grantCount: Int {
        Int(raw.grantCount())
    }

    /// 用 APFS clone 把源文件写到目标路径：不产生数据写入（不占
    /// 每天 1 GB 的写入配额）。返回 1 成功、0 不支持、-1 失败。
    func cloneToPath(_ path: String, from source: String, expectingVersion: ChannelFileVersion?) -> Int32 {
        // ObjC 的 cloneFromLocalFile:source:expectingVersion: 导入 Swift
        // 后叫 clone(fromLocalFile:source:expectingVersion:)——和本文件里
        // write(fromLocalFile:)、create(fromLocalFile:) 同一个导入规律。
        raw.clone(fromLocalFile: path, source: source, expectingVersion: expectingVersion?.channelValues)
    }

    /// 丢掉应用/共享组容器缓存（底层 5 分钟 TTL 之外的手动失效点）。
    // MARK: - 通道选择与可用性诊断

    /// 用户选的通道标识："auto" / "bad_query" / "worse_query" / "hotd0g" / "kernel"。
    var selectedChannel: String { raw.chosenIdentifier }
    var selectedChannelTitle: String { raw.chosenTitle }

    /// 存下选择；底层会清掉路线与诊断缓存，随后必须再跑一次诊断。
    func selectChannel(_ identifier: String) {
        raw.chooseIdentifier(identifier)
    }

    /// 这条通道在当前系统/设备上是否存在（只用来标灰）。
    func channelSupported(_ identifier: String) -> Bool {
        raw.supportsIdentifier(identifier)
    }

    /// 真跑一次可用性诊断，返回 (是否通过, 说明)。
    func runDiagnosis() -> (passed: Bool, detail: String) {
        var detail: NSString?
        let passed = raw.probeAvailability(&detail)
        let text = (detail as String?) ?? raw.availabilityDetail ?? (passed ? "可用" : "不可用")
        return (passed, text)
    }

    var diagnosisPassed: Bool { raw.availabilityPassed }
    var diagnosisDetail: String? { raw.availabilityDetail }

    // MARK: - kernel 通道

    var kernelSupported: Bool { raw.kernelSupported }
    var kernelActive: Bool { raw.kernelActive }
    var kernelRunning: Bool { raw.kernelRunning }
    var kernelFailed: Bool { raw.kernelFailed }

    /// 启动内核链，通常阻塞 1–3 分钟；调用方放到后台。
    func startKernel() -> Bool { raw.startKernel() }
    /// 刚重启完的冷却秒数；0 表示现在可以启动。
    var kernelBootWaitSeconds: Int { raw.kernelBootWaitSeconds }
    /// 内核链生效后补读上次会话的 panic 报告。
    func logRecentKernelPanics() { raw.logRecentKernelPanics() }

    func invalidateContainers() {
        raw.invalidateContainers()
        // 底层还有两层没人清：共享容器扫描的结果（10 分钟一变）和应用名/
        // 分类目录（进程内只建一次）。只清最外面那层的话，刚装好的 App
        // 要等十分钟或者重启应用才会出现在列表里——wq_enumerate_invalidate
        // 的注释就写着「Call on a user's refresh」，但仓库里一直没人调它。
        wq_app_catalog_invalidate()
        invalidateSharedScan()
        rootCacheLock.lock()
        rootCache.removeAll()
        rootCacheLock.unlock()
    }

    /// 共享扫描一次要跑一阵，清一次就作废一次正在跑的结果，所以 30 秒内
    /// 只清一次；这中间新装的 App 由 containers(force:) 里那次现读兜住。
    private func invalidateSharedScan() {
        let now = Date().timeIntervalSince1970
        sharedScanLock.lock()
        let tooSoon = now - lastSharedScanInvalidation < 30
        if !tooSoon { lastSharedScanInvalidation = now }
        sharedScanLock.unlock()
        guard !tooSoon else { return }
        wq_enumerate_invalidate()
    }

    private let sharedScanLock = NSLock()
    private var lastSharedScanInvalidation: TimeInterval = 0

    func containers(force: Bool = false) -> [ContainerInfo] {
        if force { invalidateContainers() }
        let items = raw.appContainers().map {
            ContainerInfo(bundleID: $0.identifier, path: $0.path, name: $0.name, isSystem: $0.isSystem, category: $0.category ?? "")
        }
        // 手动定位过的应用（映射不到的那些）刷新后要回到列表里，否则勾选
        // 状态还在、容器却没了，扫描会当它不存在。
        let merged = items + rememberedContainers(excluding: items)
        // 容器列表本身是缓存：刚装的 App 不在里面。强制刷新时再补一次现读。
        return force ? merged + newlyInstalledContainers(excluding: merged) : merged
    }

    /// 现读一遍 LaunchServices 数据库，把缓存里还没有的应用容器补进来。
    /// 两个来源：解析出来的路径映射（只覆盖一部分容器），以及直接从数据库
    /// 文件字节里扫出来的容器路径——解析器解不出来的记录（新装的应用最常
    /// 见）在文件里照样是明文路径，扫字节就能捞到。走 worse_query 时容器
    /// 根目录列不出来、MCM 与 LaunchServices API 在 iOS 27.2 上都返回空，
    /// 这里是唯一还能现读的来源。
    private func newlyInstalledContainers(excluding items: [ContainerInfo]) -> [ContainerInfo] {
        let roots = ["/private/var/mobile/Containers/Data/Application",
                     "/private/var/mobile/Containers/Data/PluginKitPlugin"]
        var candidates = Set(wq_ls_container_paths(nil) ?? [])
        candidates.formUnion(containerPathsFromStore(roots: roots))
        let names = wq_app_display_names()
        var seenIDs = Set(items.map(\.bundleID))
        var seenPaths = Set(items.map(\.path))
        var extra: [ContainerInfo] = []
        for entry in candidates {
            var path = (entry as NSString).standardizingPath
            if path.hasPrefix("/var/") { path = "/private" + path }
            guard roots.contains((path as NSString).deletingLastPathComponent),
                  !seenPaths.contains(path) else { continue }
            var st = stat()
            guard wq_stat(path, &st), (st.st_mode & 0o170000) == 0o040000 else { continue }
            guard let bundleID = wq_bundle_id_for_container(path) ?? wq_container_label(path),
                  !bundleID.isEmpty, !bundleID.contains(".."),
                  !seenIDs.contains(bundleID) else { continue }
            extra.append(ContainerInfo(bundleID: bundleID, path: path,
                                       name: names[bundleID] ?? wq_display_name(bundleID) ?? bundleID,
                                       isSystem: bundleID.hasPrefix("com.apple."), category: ""))
            seenIDs.insert(bundleID)
            seenPaths.insert(path)
        }
        return extra
    }

    /// 直接扫 LaunchServices 数据库文件的字节，取出容器根目录下的所有
    /// UUID 容器路径。文件里这些路径是明文字符串，和解析器的映射无关：
    /// 解析器只映射了其中一部分（日志里 381 / 1799），没被映射的那些
    /// 应用在列表里从来就不存在，新装的、侧载的最容易落进去。
    private func containerPathsFromStore(roots: [String]) -> [String] {
        guard let store = wq_ls_store_path() else { return [] }
        guard let data = try? read(store, maxBytes: 64 * 1024 * 1024), data.count > 64 else { return [] }
        let bytes = [UInt8](data)
        var found: [String] = []
        for root in roots {
            let suffix = root.hasPrefix("/private/var") ? String(root.dropFirst("/private/var".count)) : root
            let needle = [UInt8](suffix.utf8)
            guard !needle.isEmpty, bytes.count > needle.count + 36 else { continue }
            let lastStart = bytes.count - needle.count - 36
            var index = 0
            while index <= lastStart {
                if bytes[index] != needle[0] { index += 1; continue }
                var matched = true
                var offset = 1
                while offset < needle.count {
                    if bytes[index + offset] != needle[offset] { matched = false; break }
                    offset += 1
                }
                let start = index + needle.count
                if !matched { index += 1; continue }
                if let uuid = String(bytes: bytes[start..<(start + 36)], encoding: .ascii),
                   UUID(uuidString: uuid) != nil {
                    found.append(root + "/" + uuid.uppercased())
                    index = start + 36
                } else {
                    index = start
                }
            }
        }
        return Array(Set(found))
    }

    /// 按 Bundle ID 定位成功的容器记一笔。列表来自 .csstore 映射，映射不到的
    /// 应用刷新一次就又不见了：勾选状态还在、容器没了，扫描会当它不存在。
    /// 只记标识和路径，每次刷新按磁盘实际存在复核，应用删掉就自动掉出去。
    private func rememberContainer(bundleID: String, path: String) {
        guard !bundleID.isEmpty, !path.isEmpty else { return }
        var stored = rememberedContainerMap()
        if stored[bundleID] == path { return }
        if stored.count > 256 { stored.removeAll() }
        stored[bundleID] = path
        UserDefaults.standard.set(stored, forKey: Self.rememberedContainersKey)
    }

    private func rememberedContainerMap() -> [String: String] {
        (UserDefaults.standard.dictionary(forKey: Self.rememberedContainersKey) as? [String: String]) ?? [:]
    }

    /// 把记下来的容器补回列表；磁盘上已经不存在的顺手清掉。
    private func rememberedContainers(excluding items: [ContainerInfo]) -> [ContainerInfo] {
        let stored = rememberedContainerMap()
        guard !stored.isEmpty else { return [] }
        let known = Set(items.map(\.bundleID))
        let names = wq_app_display_names()
        var alive: [String: String] = [:]
        var extra: [ContainerInfo] = []
        for (bundleID, path) in stored {
            var st = stat()
            guard wq_stat(path, &st), (st.st_mode & 0o170000) == 0o040000 else { continue }
            alive[bundleID] = path
            guard !known.contains(bundleID) else { continue }
            extra.append(ContainerInfo(bundleID: bundleID, path: path,
                                       name: names[bundleID] ?? wq_display_name(bundleID) ?? bundleID,
                                       isSystem: bundleID.hasPrefix("com.apple."), category: ""))
        }
        if alive.count != stored.count {
            UserDefaults.standard.set(alive, forKey: Self.rememberedContainersKey)
        }
        return extra
    }

    private static let rememberedContainersKey = "ls.rememberedContainers"

    func groupContainers(force: Bool = false) -> [ContainerInfo] {
        if force { invalidateContainers() }
        return raw.groupContainers().map {
            ContainerInfo(bundleID: $0.identifier, path: $0.path, name: $0.name, isSystem: $0.isSystem, category: $0.category ?? "", isGroup: true)
        }
    }

    func container(for bundleID: String) -> ContainerInfo? {
        guard let item = raw.container(forBundleID: bundleID) else { return nil }
        rememberContainer(bundleID: item.identifier, path: item.path)
        return ContainerInfo(bundleID: item.identifier, path: item.path, name: item.name, isSystem: item.isSystem, category: item.category ?? "")
    }

    func containerPath(for bundleID: String) -> String? {
        raw.container(forBundleID: bundleID)?.path
    }

    /// 配方和备份记录定位用：带组标识的是共享组里的文件，去组容器里找根；
    /// 没有组标识的是应用自己容器里的文件。组容器不在应用容器登记里，
    /// 只能从组容器列表里按组标识对。
    func rootPath(bundleID: String, groupID: String?) -> String? {
        // 配方复查每 5 秒、每条配方都要定位一次；容器列表本身有 5 分钟
        // 缓存，这里再把「标识 → 根路径」记住，免得每次都在几百条里线性找。
        let key = bundleID + "\n" + (groupID ?? "")
        let now = Date().timeIntervalSince1970
        rootCacheLock.lock()
        let cached = rootCache[key]
        rootCacheLock.unlock()
        if let cached, now - cached.at < 300 { return cached.path }

        let value: String?
        if let groupID {
            value = groupContainers().first { $0.bundleID == groupID }?.path
        } else {
            value = containerPath(for: bundleID)
        }
        // 空结果不进缓存：通道刚就绪、组容器还没列全时查到的「没找到」
        // 只是暂时状态，缓存 5 分钟会让这段时间里配方全被误判为文件
        // 不见了（审查第 6 条）。
        if let value {
            rootCacheLock.lock()
            rootCache[key] = (path: value, at: now)
            rootCacheLock.unlock()
        }
        return value
    }

    private let rootCacheLock = NSLock()
    private var rootCache: [String: (path: String?, at: TimeInterval)] = [:]

    func children(of path: String) throws -> [FileItem] {
        let op = raw.listDirectory(path)
        guard op.ok, let items = op.value as? [WQFileItem] else {
            throw ChannelFailure(op.error ?? "打不开这个文件夹")
        }
        return items.map { FileItem($0) }
    }

    /// 一次性批量走访：整个子树在底层一遍走完，只回文件
    /// （不排序）。跳过的目录整棵不走，语义由调用方保证等价。
    /// onVisit 收到的是累计已走条数（文件＋目录）。
    func walkFiles(at path: String, limit: Int,
                   skipDirNames: Set<String> = [],
                   skipDirSubstrings: [String] = [],
                   skipAccountDirs: Bool = false,
                   onVisit: ((Int) -> Void)? = nil) throws -> [FileItem] {
        let op = raw.walkFiles(path, limit: limit,
                               skipDirNames: skipDirNames,
                               skipDirSubstrings: skipDirSubstrings,
                               skipAccountDirs: skipAccountDirs,
                               progress: onVisit.map { callback in { visited in callback(visited) } })
        guard op.ok, let items = op.value as? [WQFileItem] else {
            throw ChannelFailure(op.error ?? "打不开这个文件夹")
        }
        return items.map { FileItem($0) }
    }

    func item(at path: String) -> FileItem? {
        let op = raw.statPath(path)
        guard op.ok, let item = op.value as? WQFileItem else { return nil }
        return FileItem(item)
    }

    /// Safety-critical callers must distinguish a genuinely missing path from
    /// an access/stat failure. Treating both as nil could make restore attempt
    /// a create operation against an existing but unreadable target.
    func inspectItem(at path: String) throws -> FileItem? {
        let op = raw.statPath(path)
        if op.ok, let item = op.value as? WQFileItem {
            return FileItem(item)
        }
        if op.error == "目标不存在" { return nil }
        throw ChannelFailure(op.error ?? "无法检查目标文件")
    }

    func read(_ path: String, maxBytes: Int = 0) throws -> Data {
        let op = raw.readFile(path, maxBytes: UInt(maxBytes))
        guard op.ok, let data = op.value as? Data else {
            throw ChannelFailure(op.error ?? "读不了这个文件")
        }
        return data
    }

    func write(_ path: String, data: Data) throws {
        let op = raw.writeData(path, data: data)
        guard op.ok else { throw ChannelFailure(op.error ?? "写不进去") }
    }

    /// The 0-byte replacement. WQAccess backs the old bytes up first and
    /// writes through the existing inode, so owner, mode and xattrs stay.
    func truncate(_ path: String) throws {
        let op = raw.truncateFile(path)
        guard op.ok else { throw ChannelFailure(op.error ?? "去除失败") }
    }

    func fileVersion(_ path: String) throws -> ChannelFileVersion {
        let op = raw.fileVersion(path)
        guard op.ok, let values = op.value as? [String: NSNumber],
              let version = ChannelFileVersion(channelValues: values) else {
            throw ChannelFailure(op.error ?? "无法读取文件身份或版本信息")
        }
        return version
    }

    /// 极速模式：校验 + 截断 + 冻结一次完成（一次通道往返）。
    func clearAndFreeze(_ path: String, matching sourceVersion: ChannelFileVersion?) throws {
        guard let sourceVersion else { throw ChannelFailure("缺少文件身份记录，已取消去除") }
        let op = raw.clearAndFreezeFile(path, expectingVersion: sourceVersion.channelValues)
        guard op.ok else { throw ChannelFailure(op.error ?? "目标文件已变化，取消去除") }
    }

    func truncate(_ path: String, matching sourceVersion: ChannelFileVersion?, expectedMD5: String) throws {
        guard let sourceVersion else { throw ChannelFailure("备份缺少文件身份记录，已取消去除") }
        let currentVersion = try fileVersion(path)
        guard currentVersion.isSameObject(as: sourceVersion) else { throw ChannelFailure("目标文件已被替换，已取消去除") }
        // 备份那一步已经把内容按 MD5 核对过；这里再整读一遍整份文件只为
        // 复查内容，清零两千个文件就多 2 GB 的页缓存，得不偿失。身份
        //（inode/大小/mtime/ctime）没变就截断，内容由备份校验兜底。
        _ = expectedMD5
        // 调用方（清零）在备份阶段已经留了一份完整备份，这里不再让原生层
        // 重复做写前快照和逐文件 fsync：长批量里这是每文件固定开销。
        let op = raw.truncateFileWithoutBackup(path, expectingVersion: currentVersion.channelValues)
        guard op.ok else { throw ChannelFailure(op.error ?? "目标文件已变化，取消去除") }
    }


    /// 广告配置文件清除：把内容换成合法空 payload（{} / 空 plist），
    /// 不截成 0 字节。原生 writeData 没有带版本校验的入口，这里先按
    /// truncate(matching:) 同口径核对文件身份（device+inode），写完
    /// 再读回逐字节核对，写错文件或写一半都会被发现。
    func replaceWithPayload(_ path: String, data: Data, matching sourceVersion: ChannelFileVersion?) throws {
        guard let sourceVersion else { throw ChannelFailure("缺少文件身份记录，已取消去除") }
        let currentVersion = try fileVersion(path)
        guard currentVersion.isSameObject(as: sourceVersion) else {
            throw ChannelFailure("目标文件已被替换，已取消去除")
        }
        try write(path, data: data)
        let written = try read(path, maxBytes: data.count + 1)
        guard written == data else {
            throw ChannelFailure("空配置写入后校验不一致，已取消去除")
        }
    }

    func restore(path: String, from localPath: String) throws {
        // Legacy unconditional path retained for rollback of a failed restore transaction.
        let op = raw.fileExists(path)
            ? raw.write(fromLocalFile: path, source: localPath)
            : raw.create(fromLocalFile: path, source: localPath)
        guard op.ok else { throw ChannelFailure(op.error ?? "写回失败") }
    }

    func restore(path: String, from localPath: String, matching sourceVersion: ChannelFileVersion?, expectedMD5: String?) throws {
        let op: WQOp
        if let sourceVersion {
            let currentVersion = try fileVersion(path)
            guard currentVersion.isSameObject(as: sourceVersion), let expectedMD5,
                  (try md5(path)).caseInsensitiveCompare(expectedMD5) == .orderedSame else {
                throw ChannelFailure("恢复目标文件身份或内容已变化，已取消覆盖")
            }
            op = raw.write(fromLocalFile: path, source: localPath, expectingVersion: currentVersion.channelValues)
        } else {
            op = raw.create(fromLocalFile: path, source: localPath)
        }
        guard op.ok else { throw ChannelFailure(op.error ?? "目标文件已变化，取消恢复") }
    }

    func copyToLocal(path: String, destination: String) throws {
        let op = raw.copy(toLocalFile: path, destination: destination)
        guard op.ok else { throw ChannelFailure(op.error ?? "备份失败") }
    }

    /// 通道写前快照库（Documents/Backups）一次清理的结果。
    struct BackupSweep {
        var units = 0
        var removed = 0
        var failed = 0
        var bytes: UInt64 = 0
        /// 这一轮要删的 unit 的总字节（进度条的分母）。
        var totalBytes: UInt64 = 0
        /// 内存接近单进程上限，底层清到一半主动停下了。
        var stopped = false
        /// 前几个删不掉的 unit：名字＋原因。
        var failures: [String] = []
    }

    /// 清掉通道写前快照库里超过 days 天的 unit。按 unit 名字里的时间判龄，
    /// 不看文件夹时间（再次写入同一 unit 会刷新文件夹时间）。底层一个 unit
    /// 一个 unit 地流式走树、边删边回报真实字节，不拿整棵树的路径列表；
    /// 内存快见底时停下并置 stopped。删除走和「删除备份」同一条 fd 路径，
    /// 冻结标志在 EPERM 时逐个清掉。
    func purgeStaleChannelBackups(olderThanDays days: Int = 2,
                                  progress: ((_ freed: UInt64, _ total: UInt64, _ removed: Int) -> Void)? = nil) -> BackupSweep {
        let counts = raw.purgeStaleBackups(days) { freed, total, removed in
            progress?(freed, total, Int(removed))
        }
        func number(_ key: String) -> UInt64 {
            (counts[key] as? NSNumber)?.uint64Value ?? 0
        }
        var sweep = BackupSweep()
        sweep.units = Int(number("units"))
        sweep.removed = Int(number("removed"))
        sweep.failed = Int(number("failed"))
        sweep.bytes = number("bytes")
        sweep.totalBytes = number("totalBytes")
        sweep.stopped = (counts["stopped"] as? NSNumber)?.boolValue ?? false
        sweep.failures = counts["failures"] as? [String] ?? []
        return sweep
    }

    func delete(_ path: String) throws {
        let op = raw.deletePath(path)
        guard op.ok else { throw ChannelFailure(op.error ?? "删不掉") }
    }

    func createDirectory(_ path: String) throws {
        let op = raw.createDirectory(path)
        guard op.ok else { throw ChannelFailure(op.error ?? "建不了文件夹") }
    }

    func rename(_ path: String, to newName: String) throws {
        let op = raw.renamePath(path, newName: newName)
        guard op.ok else { throw ChannelFailure(op.error ?? "改名失败") }
    }

    func setImmutable(_ path: String, _ frozen: Bool) throws {
        let op = raw.setImmutable(frozen, forPath: path)
        guard op.ok else { throw ChannelFailure(op.error ?? "改不了冻结状态") }
    }

    func setMode(_ path: String, mode: UInt16) throws {
        let op = raw.setMode(UInt32(mode), forPath: path)
        guard op.ok else { throw ChannelFailure(op.error ?? "改不了权限") }
    }

    func isImmutable(_ path: String) -> Bool {
        raw.isImmutable(path)
    }

    func md5(_ path: String) throws -> String {
        let op = raw.md5(ofFile: path)
        guard op.ok, let digest = op.value as? String else {
            throw ChannelFailure(op.error ?? "算不了校验值")
        }
        return digest
    }

    func exists(_ path: String) -> Bool {
        raw.fileExists(path)
    }

    func isDirectory(_ path: String) -> Bool {
        raw.isDirectory(path)
    }
}

private extension FileItem {
    init(_ item: WQFileItem) {
        self.init(name: item.name,
                  path: item.path,
                  isDirectory: item.isDirectory,
                  isSymlink: item.isSymlink,
                  size: item.size,
                  modified: Date(timeIntervalSince1970: item.modified),
                  isImmutable: item.isImmutable)
    }
}
