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
    func invalidateContainers() {
        raw.invalidateContainers()
        rootCacheLock.lock()
        rootCache.removeAll()
        rootCacheLock.unlock()
    }

    func containers(force: Bool = false) -> [ContainerInfo] {
        if force { invalidateContainers() }
        return raw.appContainers().map {
            ContainerInfo(bundleID: $0.identifier, path: $0.path, name: $0.name, isSystem: $0.isSystem, category: $0.category ?? "")
        }
    }

    func groupContainers(force: Bool = false) -> [ContainerInfo] {
        if force { invalidateContainers() }
        return raw.groupContainers().map {
            ContainerInfo(bundleID: $0.identifier, path: $0.path, name: $0.name, isSystem: $0.isSystem, category: $0.category ?? "", isGroup: true)
        }
    }

    func container(for bundleID: String) -> ContainerInfo? {
        guard let item = raw.container(forBundleID: bundleID) else { return nil }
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
