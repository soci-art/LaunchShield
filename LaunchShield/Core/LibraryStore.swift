import Foundation
import Darwin

struct LibraryFile: Codable {
    var recipes: [Recipe] = []
    var backups: [BackupRecord] = []
    var directoryGuards: [DirectoryGuard] = []
}

extension LibraryFile {
    private enum CodingKeys: String, CodingKey {
        case recipes, backups, directoryGuards
    }

    /// Decode every field as if-present. The synthesized decoder ignores
    /// the property defaults above and throws keyNotFound for any key a
    /// library.json written by an older build does not have yet (e.g.
    /// `directoryGuards`, added in build 23) — and that error's message
    /// ("couldn't be read because it is missing") latched the store's
    /// fail-closed lock for the whole session (checklist item 53).
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        recipes = try container.decodeIfPresent([Recipe].self, forKey: .recipes) ?? []
        backups = try container.decodeIfPresent([BackupRecord].self, forKey: .backups) ?? []
        directoryGuards = try container.decodeIfPresent([DirectoryGuard].self, forKey: .directoryGuards) ?? []
    }
}

/// Recipes and the backup index live in Application Support; the original
/// bytes live in a Documents folder so they survive an app update and can be
/// copied out by the user.
final class LibraryStore {
    var file = LibraryFile()

    let root: URL
    let backupRoot: URL
    /// 备份字节的单一存放区：blobs/<两位>/<记录名>。
    /// 清零阶段有意不算 MD5（整读会让 footprint 随文件数线性涨），所以这里
    /// 按记录名而不是内容摘要寻址——同一份内容被多次备份会有多份拷贝，
    /// 但还原时按记录里的名字能直接定位，不再一个记录开一个目录。
    let blobRoot: URL

    private var jsonURL: URL { root.appendingPathComponent("library.json") }
    /// 备份登记用的追加日志：一条记录一行，写完即 fsync。
    /// 以前每登记一条备份就整份 library.json 重写＋读回校验，批量清零
    /// 两万个文件时写入量是 O(n²)，几十 GB 都花在重写索引上；这里
    /// 改成追加一行，收尾或下一次 save 时再合并回 library.json。
    private var journalURL: URL { root.appendingPathComponent("backups.journal") }
    private(set) var loadFailure: String?
    /// 登记（追加日志）和合并（写库＋截断日志）可能来自不同线程：
    /// 清零在 work 队列追加，配方复查/删备份在主线程 save。以前 save
    /// 直接删除日志文件，追加正好打开时会失败（真机清零出现过
    /// “The file couldn't be opened.”把文件跳过）。现在全部串行。
    private let lock = NSRecursiveLock()
    /// 日志文件的常驻 fd：每条记录开一个 FileHandle 在长批量里会留下
    /// 每文件几 MB 的 Foundation 缓冲，改成 POSIX 追加后不再按文件增长。
    private var journalFD: Int32 = -1

    init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? docs
        root = support.appendingPathComponent("LaunchShield", isDirectory: true)
        backupRoot = docs.appendingPathComponent("LaunchShieldBackups", isDirectory: true)
        blobRoot = backupRoot.appendingPathComponent("blobs", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: backupRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: blobRoot, withIntermediateDirectories: true)
        // 日志文件常驻：只追加/截断，不再删了重建。
        if !FileManager.default.fileExists(atPath: journalURL.path) {
            FileManager.default.createFile(atPath: journalURL.path, contents: nil)
        }
        journalFD = open(journalURL.path, O_RDWR | O_CREAT | O_APPEND, 0o644)
        load()
        // 索引读不出来时不要扫 blob：这时 file.backups 是不完整的，按它去判
        // 「谁的字节没人引用」会把还记在损坏索引里的备份一起删掉。
        // 也不能在 init 里做：store 是 AppState 的存储属性，init 跑在主线程，
        // 上万条备份时要遍历上万个 blob 目录，启动会明显变慢。
        guard loadFailure == nil else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.collectGarbageBlobs()
        }
    }

    func load() {
        lock.lock()
        defer { lock.unlock() }
        if FileManager.default.fileExists(atPath: jsonURL.path) {
            do {
                let data = try Data(contentsOf: jsonURL)
                file = try JSONDecoder().decode(LibraryFile.self, from: data)
                loadFailure = nil
            } catch {
                loadFailure = error.localizedDescription
            }
        }
        replayJournal()
    }

    /// 把日志里还没合并进 library.json 的备份记录补回来。崩溃、被杀进程
    /// 之后，这些记录只存在于日志里；半行或坏行直接跳过，不让一行坏数据
    /// 挡住整库。
    private func replayJournal() {
        guard let data = try? Data(contentsOf: journalURL), !data.isEmpty else { return }
        let decoder = JSONDecoder()
        var known = Set(file.backups.map { $0.id })
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let record = try? decoder.decode(BackupRecord.self, from: Data(line)) else { continue }
            if known.insert(record.id).inserted { file.backups.append(record) }
        }
    }

    /// Persist the complete library atomically and verify the bytes on disk.
    /// The throwing form is used before destructive file operations so a
    /// failed index write prevents the target from being truncated.
    func saveOrThrow() throws {
        lock.lock()
        defer { lock.unlock() }
        if let loadFailure {
            throw CocoaError(.fileReadCorruptFile, userInfo: [
                NSLocalizedDescriptionKey: "本机守护库无法读取，为避免覆盖损坏数据，已阻止写入：\(loadFailure)"
            ])
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        let data = try encoder.encode(file)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: jsonURL, options: .atomic)
        let written = try Data(contentsOf: jsonURL)
        guard written == data else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: "备份索引写入后校验不一致"
            ])
        }
        loadFailure = nil
        // 合并已完成：把日志截断为 0，保留文件本身。删除文件会和并发
        // 追加撞车，截断则不会——追加永远能打开同一个 inode。
        if journalFD >= 0 {
            _ = ftruncate(journalFD, 0)
            _ = fsync(journalFD)
        }
    }

    /// Register a backup record durably before its source file is modified.
    /// Appends one journal line and fsyncs it; the full-library rewrite is
    /// deferred to save(). On failure the in-memory index is left unchanged.
    func registerBackup(_ record: BackupRecord) throws {
        lock.lock()
        defer { lock.unlock() }
        if file.backups.contains(where: { $0.id == record.id }) { return }
        do {
            try appendToJournal(record)
        } catch {
            // 记录没落盘，这份备份不作数：删掉刚拷出来的字节，原文件没动。
            // blob 记录不在自己的目录里，删的是 blobs 下那一个文件。
            if record.storageKind == "blob" {
                try? FileManager.default.removeItem(at: blobURL(for: record.localFileName))
            } else {
                try? FileManager.default.removeItem(at: backupDirectoryURL(for: record.id))
            }
            throw error
        }
        file.backups.append(record)
    }

    /// 追加一行并 fsync。这是「先登记、再动原文件」的持久化点，代价恒定，
    /// 不随备份条数增长。
    private func appendToJournal(_ record: BackupRecord) throws {
        let data = try JSONEncoder().encode(record)
        guard !data.contains(UInt8(ascii: "\n")) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: "备份记录含换行，无法写入日志"
            ])
        }
        if journalFD < 0 {
            journalFD = open(journalURL.path, O_RDWR | O_CREAT | O_APPEND, 0o644)
        }
        guard journalFD >= 0 else {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: "备份登记日志无法打开：\(journalURL.path)"
            ])
        }
        let end = lseek(journalFD, 0, SEEK_END)
        if end > 0 {
            var last: UInt8 = 0
            if pread(journalFD, &last, 1, end - 1) == 1, last != 0x0A {
                try JournalWriter.writeAll(Data([0x0A]), to: journalFD)
            }
        }
        try JournalWriter.writeAll(data, to: journalFD)
        try JournalWriter.writeAll(Data([0x0A]), to: journalFD)
        if fsync(journalFD) != 0 {
            throw CocoaError(.fileWriteUnknown, userInfo: [
                NSLocalizedDescriptionKey: "备份登记日志同步失败"
            ])
        }
    }

    /// Best-effort save for non-destructive metadata updates. Critical
    /// backup registration uses registerBackup(_:) and propagates errors.
    @discardableResult
    func save() -> Bool {
        do {
            try saveOrThrow()
            return true
        } catch {
            return false
        }
    }

    /// blob 的目标路径（按记录名，见 blobRoot 的说明）。
    func blobURL(for md5: String) -> URL {
        blobRoot
            .appendingPathComponent(String(md5.prefix(2)), isDirectory: true)
            .appendingPathComponent(md5)
    }

    /// 已存在的 blob；没有就 nil（老备份走「一记录一目录」的路径）。
    func existingBlob(for md5: String) -> URL? {
        let url = blobURL(for: md5)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// 把临时文件落成 blob：同 md5 已存在就丢弃临时文件；否则移动过去
    ///（rename，不产生数据写入）。
    func installBlob(from temp: URL, md5: String) throws {
        let destination = blobURL(for: md5)
        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.removeItem(at: temp)
            return
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            try? FileManager.default.removeItem(at: temp)
            return
        }
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    /// 删掉没有任何记录引用的 blob（启动跑一次）。
    func collectGarbageBlobs() {
        lock.lock()
        let referenced = Set(file.backups.compactMap { record -> String? in
            record.storageKind == "blob" ? record.localFileName : nil
        })
        lock.unlock()
        guard let folders = try? FileManager.default.contentsOfDirectory(at: blobRoot,
                                                                        includingPropertiesForKeys: nil) else { return }
        for folder in folders where (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            guard let files = try? FileManager.default.contentsOfDirectory(at: folder,
                                                                           includingPropertiesForKeys: nil) else { continue }
            for file in files {
                let name = file.lastPathComponent
                if !referenced.contains(name) {
                    try? FileManager.default.removeItem(at: file)
                }
            }
            if (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true {
                try? FileManager.default.removeItem(at: folder)
            }
        }
    }

    /// 备份文件夹顶层里不挂任何现存记录的目录：老版本按份存的目录、
    /// 备份/还原中途被杀留下的 .staging／.restore 暂存目录。它们没有
    /// 记录、备份页看不见，也没有任何清理路径会碰（删备份只删当次
    /// 记录的目录、collectGarbageBlobs 只扫 blobs），只能靠备份页的
    /// 「清理残留备份文件」按钮清。索引没读出来时返回 nil：记录可能
    /// 不完整，宁可不清也不能把活备份当残留删了。
    func orphanedBackupDirectories() -> [URL]? {
        guard loadFailure == nil else { return nil }
        lock.lock()
        let liveIDs = Set(file.backups.map { $0.id.uuidString })
        lock.unlock()
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: backupRoot, includingPropertiesForKeys: [.isDirectoryKey]) else { return [] }
        return children.filter { url in
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return false }
            let name = url.lastPathComponent
            if name == "blobs" { return false }
            return !liveIDs.contains(name)
        }
    }

    /// 先递归清掉目录树上所有 BSD 标志位、再整棵删除。老备份里有克隆
    /// 冻结素材时继承来的 UF_IMMUTABLE：带着它 unlink/rmdir 一律被拒——
    /// 2026-12-09 Grace 真机实测 1,974 个残留文件夹普通删法一个都删不
    /// 掉（与 WQAccess 注释里「还原前快照 1,974 次失败」同一批）。这些
    /// 是自家容器里的自家文件，清标志允许（克隆路径本来就对自己的
    /// 副本清标志）。
    static func removeTreeClearingFlags(_ url: URL) throws {
        let fm = FileManager.default
        // 边走边清，不把整棵树的 URL 攒进数组：残留目录可能有几万个文件，
        // 攒齐再删会在删除开始前就把 footprint 顶上去（2026-12-09 真机
        // 清理时被 jetsam 杀，4 GB）。
        if let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: nil) {
            while let child = enumerator.nextObject() as? URL {
                _ = lchflags(child.path, 0)
            }
        }
        _ = lchflags(url.path, 0)
        try fm.removeItem(at: url)
    }

    /// 目录递归大小（字节）；符号链接不跟随、不计。
    static func directorySize(_ url: URL) -> Int64 {
        let fm = FileManager.default
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey])
        if values?.isSymbolicLink == true { return 0 }
        if values?.isDirectory != true { return Int64(values?.fileSize ?? 0) }
        var total: Int64 = 0
        let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey, .isSymbolicLinkKey])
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

    func backupFileURL(for record: BackupRecord) -> URL {
        backupRoot
            .appendingPathComponent(record.id.uuidString, isDirectory: true)
            .appendingPathComponent(record.localFileName)
    }

    func backupDirectoryURL(for id: UUID) -> URL {
        backupRoot.appendingPathComponent(id.uuidString, isDirectory: true)
    }
}


/// 每天的真实流式写入账本（clone 不计）。iOS 对每个应用有约 1 GB/24h 的
/// 写入配额，超了会被 RunningBoard 以 bug_type 145 杀掉；这里把上限压到
/// 300 MB，留足余量，到线就在文件边界暂停、下次继续。
enum WriteBudget {
    // 系统给这台机器的写入上限约 17 GB/24h（diskwrite 报告实测），
    // 300 MB 太低：清零一停下就“写入额度用完”，继续去除也立刻停。
    // 留足余量后取 8 GB，正常清理不会撞线，仍能在极端情况前刹住。
    // 保守默认 1 GB：不同机型/系统实测过 1 GB、4.3 GB、17 GB 三种系统上限，
    // 不能按某一台机器拍大数。到线只暂停、不清清单；用户可在弹窗里显式放行。
    static let dailyLimit = 1024 * 1024 * 1024
    private static let lock = NSLock()

    private static func rollIfNeeded() {
        let day = String(Int(Date().timeIntervalSince1970 / 86400))
        if UserDefaults.standard.string(forKey: "ls.writeBudgetDay") != day {
            UserDefaults.standard.set(day, forKey: "ls.writeBudgetDay")
            UserDefaults.standard.set(0, forKey: "ls.writeBudgetBytes")
        }
    }

    static func noteStreamed(_ bytes: Int64) {
        guard bytes > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        rollIfNeeded()
        let used = UserDefaults.standard.integer(forKey: "ls.writeBudgetBytes")
        UserDefaults.standard.set(used + Int(bytes), forKey: "ls.writeBudgetBytes")
    }

    /// 用户点过「继续（本次不再拦写入）」后，当天不再拦。
    static func overrideToday() {
        lock.lock()
        defer { lock.unlock() }
        rollIfNeeded()
        let used = UserDefaults.standard.integer(forKey: "ls.writeBudgetBytes")
        UserDefaults.standard.set(used + 512 * 1024 * 1024, forKey: "ls.writeBudgetOverrideBytes")
        UserDefaults.standard.set(UserDefaults.standard.string(forKey: "ls.writeBudgetDay"), forKey: "ls.writeBudgetOverrideDay")
    }

    static var exhausted: Bool {
        lock.lock()
        defer { lock.unlock() }
        rollIfNeeded()
        let day = UserDefaults.standard.string(forKey: "ls.writeBudgetDay")
        if UserDefaults.standard.string(forKey: "ls.writeBudgetOverrideDay") == day {
            return UserDefaults.standard.integer(forKey: "ls.writeBudgetBytes") >= UserDefaults.standard.integer(forKey: "ls.writeBudgetOverrideBytes")
        }
        return UserDefaults.standard.integer(forKey: "ls.writeBudgetBytes") >= dailyLimit
    }
}


/// 把一段字节完整追加到日志 fd（处理部分写）。
enum JournalWriter {
    static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, base.advanced(by: offset), raw.count - offset)
                if written <= 0 {
                    throw CocoaError(.fileWriteUnknown, userInfo: [
                        NSLocalizedDescriptionKey: "备份登记日志写入失败"
                    ])
                }
                offset += written
            }
        }
    }
}
