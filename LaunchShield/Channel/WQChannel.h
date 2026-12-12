//
//  WQChannel.h
//  LaunchShield
//
//  Thin, Swift-friendly façade over the ported WQAccess channel layer
//  (kolbicz/WQFiles, GPL-3.0-or-later). All container access goes through
//  WQAccess; this file only adapts it to typed results.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Result of one channel operation: never throws, carries a Chinese message.
@interface WQOp : NSObject

@property (nonatomic, readonly) BOOL ok;
@property (nonatomic, readonly, copy, nullable) NSString *error;
@property (nonatomic, readonly, strong, nullable) id value;

+ (instancetype)ok:(nullable id)value;
+ (instancetype)fail:(NSString *)error;

@end

/// One directory entry, already stat'ed.
@interface WQFileItem : NSObject

@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *path;
@property (nonatomic) BOOL isDirectory;
@property (nonatomic) BOOL isSymlink;
@property (nonatomic) unsigned long long size;
@property (nonatomic) NSTimeInterval modified;
@property (nonatomic) BOOL isImmutable;
@property (nonatomic) unsigned int posixMode;

@end

/// One app data container found through the container manager.
@interface WQAppContainer : NSObject

@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *category;
@property (nonatomic) BOOL isSystem;

@end

@interface WQChannel : NSObject

+ (instancetype)shared;

/// Full-scan UI bridge: on systems where the quick container queries
/// answer nothing, the scan machinery waits (on a background thread)
/// for the user to OK a long full scan. The app answers with this.
- (void)answerFullScan:(BOOL)yes;
- (void)stopFullScan;

/// Whether the detected signing mode has a working route. When NO, every
/// other call fails and `unavailableReason` says why, in Chinese.
@property (nonatomic, readonly) BOOL available;
@property (nonatomic, readonly, copy, nullable) NSString *groupID;
/// Automatically detected signing mode: @"free" or @"cert".
@property (nonatomic, readonly, copy) NSString *signMethod;
@property (nonatomic, readonly, copy) NSString *unavailableReason;

/// "bad_query" or "worse_query"; a Chinese label when there is no
/// route (the version cannot run any backend).
@property (nonatomic, readonly, copy) NSString *routeName;
/// Chinese one-liner with the detected system version.
@property (nonatomic, readonly, copy) NSString *routeDetail;
/// App Group description for the UI; says so when the route needs none.
@property (nonatomic, readonly, copy) NSString *groupText;
@property (nonatomic, readonly) BOOL usesBadQuery;

/// Forgets the cached route so the next query re-reads the signed profile.
- (void)resetRoute;

#pragma mark - 通道选择与可用性诊断

/// 用户选的通道："auto" / "bad_query" / "worse_query" / "hotd0g" / "kernel"。
@property (nonatomic, readonly, copy) NSString *chosenIdentifier;
@property (nonatomic, readonly, copy) NSString *chosenTitle;
/// 存下选择并清掉已缓存的路线和诊断结论；随后调用 probeAvailability: 才算就绪。
- (void)chooseIdentifier:(NSString *)identifier;
/// 这条通道在当前系统/设备上是否存在（用来标灰，不是可用性结论）。
- (BOOL)supportsIdentifier:(NSString *)identifier;

/// 真跑一次可用性诊断并缓存结论。同步执行，调用方放到后台线程。
- (BOOL)probeAvailability:(NSString *_Nullable *_Nullable)detail;
@property (nonatomic, readonly) BOOL availabilityPassed;
@property (nonatomic, readonly, copy, nullable) NSString *availabilityDetail;

#pragma mark - kernel

@property (nonatomic, readonly) BOOL kernelSupported;
@property (nonatomic, readonly) BOOL kernelActive;
@property (nonatomic, readonly) BOOL kernelRunning;
@property (nonatomic, readonly) BOOL kernelFailed;
/// 启动内核链，通常阻塞 1–3 分钟；失败时应用可能重启。同步，放后台跑。
- (BOOL)startKernel;
/// 刚重启完的冷却秒数；0 表示现在可以启动。
@property (nonatomic, readonly) NSInteger kernelBootWaitSeconds;
/// 内核链生效后补读上次会话的 panic 报告（沙盒放开之前读不到）。
- (void)logRecentKernelPanics;
/// 丢掉内存里的应用/共享组容器列表，下次查询重新枚举。
- (void)invalidateContainers;
/// 放掉所有 MCM 容器租约（长任务分批之间、进后台前调用）。
- (void)releaseLeases;
/// 放掉所有缓存的沙盒扩展句柄（挂起前调用，避免 0xDEAD10CC）。
- (void)releaseGrants;
/// 当前持有的沙盒扩展句柄数量（诊断用）。
- (NSInteger)grantCount;

/// APFS clone：1 = 已克隆，0 = 本卷不支持（调用方改流式），-1 = 失败。
- (int)cloneFromLocalFile:(NSString *)path
                   source:(NSString *)source
        expectingVersion:(NSDictionary<NSString *, NSNumber *> *_Nullable)version;

/// Every app data container (the container manager's class 2).
- (NSArray<WQAppContainer *> *)appContainers;
- (nullable WQAppContainer *)containerForBundleID:(NSString *)bundleID;

/// Every App Group (shared) container, labelled by its group identifier.
- (NSArray<WQAppContainer *> *)groupContainers;

- (WQOp *)listDirectory:(NSString *)path;
/// Deep-scan bulk walk (see wq_walk_files): one pass over a whole subtree,
/// files only, unsorted. progress may be nil.
- (WQOp *)walkFiles:(NSString *)path
              limit:(NSInteger)limit
      skipDirNames:(nullable NSSet<NSString *> *)skipDirNames
skipDirSubstrings:(nullable NSArray<NSString *> *)skipDirSubstrings
   skipAccountDirs:(BOOL)skipAccountDirs
           progress:(nullable void (^)(NSInteger visited))progress;
- (WQOp *)statPath:(NSString *)path;
- (WQOp *)fileVersion:(NSString *)path;
- (WQOp *)readFile:(NSString *)path maxBytes:(NSUInteger)maxBytes;

/// In-place overwrite of an existing file (backed up by WQAccess first).
- (WQOp *)writeData:(NSString *)path data:(NSData *)data;
/// In-place 0-byte truncation; the 0-byte replacement the app is built around.
- (WQOp *)truncateFile:(NSString *)path;
- (WQOp *)truncateFile:(NSString *)path expectingVersion:(NSDictionary<NSString *, NSNumber *> *)version;
/// 清零专用：调用方已有备份，跳过原生的写前快照与逐文件 fsync。
- (WQOp *)truncateFileWithoutBackup:(NSString *)path expectingVersion:(NSDictionary<NSString *, NSNumber *> *)version;
/// 极速模式：校验 + 截断 + 冻结一次完成。
- (WQOp *)clearAndFreezeFile:(NSString *)path expectingVersion:(NSDictionary<NSString *, NSNumber *> *)version;
/// Streams a local file over the target (restore of an existing file).
- (WQOp *)writeFromLocalFile:(NSString *)path source:(NSString *)source;
- (WQOp *)writeFromLocalFile:(NSString *)path source:(NSString *)source expectingVersion:(NSDictionary<NSString *, NSNumber *> *)version;
/// Creates the target from a local file when it no longer exists (restore
/// after a placeholder or a deletion); leaves no partial file on failure.
- (WQOp *)createFromLocalFile:(NSString *)path source:(NSString *)source;
/// Streams the target to a local path (backup).
- (WQOp *)copyToLocalFile:(NSString *)path destination:(NSString *)destination;

- (WQOp *)deletePath:(NSString *)path;
- (WQOp *)createDirectory:(NSString *)path;
- (WQOp *)renamePath:(NSString *)path newName:(NSString *)newName;

- (WQOp *)setImmutable:(BOOL)immutable forPath:(NSString *)path;
- (WQOp *)setMode:(unsigned int)mode forPath:(NSString *)path;
- (BOOL)isImmutable:(NSString *)path;

/// 清掉通道写前快照库（Documents/Backups）里超过 days 天的 unit。
/// 按 unit 名字里的时间判龄；删除走和「删除备份」同一条 fd 路径，
/// 冻结标志在 EPERM 时逐个清掉。progress 收到真实字节数
///（已腾出 / 要腾出 / 已删 unit 数），内存快见底时底层会自己停下。
/// 返回 counts 字典：units / removed / failed / bytes / totalBytes / stopped / failures。
- (NSDictionary<NSString *, id> *)purgeStaleBackups:(NSInteger)days
                                           progress:(void (^_Nullable)(unsigned long long freed,
                                                                       unsigned long long total,
                                                                       NSUInteger removed))progress;

/// Streaming MD5 (hex, lower case) of a container file.
- (WQOp *)md5OfFile:(NSString *)path;

- (BOOL)fileExists:(NSString *)path;
- (BOOL)isDirectory:(NSString *)path;

@end

NS_ASSUME_NONNULL_END
