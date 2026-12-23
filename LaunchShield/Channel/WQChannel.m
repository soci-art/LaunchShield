//
//  WQChannel.m
//  LaunchShield
//
//  GPL-3.0-or-later. Channel implementation: kolbicz/WQFiles (WQAccess),
//  worse_query by Taj C / forcequit.
//

#import "WQChannel.h"
#import "WQAppCatalog.h"
#import "WQLaunchServices.h"
#import "WQAccess.h"
#import "WQRoute.h"
#import "WQKernel.h"
#import "WQHotd0g.h"
#import "bad_query.h"
#import <CommonCrypto/CommonDigest.h>
#import <sys/stat.h>
#import <errno.h>
#import <sys/sysctl.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <stdlib.h>
#import <unistd.h>
#import <xpc/xpc.h>

@interface WQChannel ()
- (BOOL)isCanonicalBundleIdentifier:(NSString *)bundleID;
- (NSString *)canonicalApplicationDataPath:(NSString *)rawPath;
- (NSString *)rawContainerMetadataIdentifierForPath:(NSString *)path;
- (WQAppContainer *)resolvedContainerForBundleID:(NSString *)bundleID;
@end
@interface MCMRetainedLease : NSObject {
    void *_query;
    void *_activation;
}
@property(nonatomic, copy) NSString *rootPath;
@property(nonatomic) BOOL activated;
+ (nullable instancetype)leaseForClass:(uint64_t)cls
                             identifier:(NSString *)identifier
                                  group:(BOOL)group
                                  error:(NSString **)error;
- (BOOL)activate:(NSString **)error;
@end

static NSMutableDictionary<NSString *, MCMRetainedLease *> *MCMActiveLeases(void);
static void wq_lookup_miss_clear_all(void);

@implementation WQOp

+ (instancetype)ok:(id)value
{
    WQOp *op = [WQOp new];
    op->_ok = YES;
    op->_value = value;
    return op;
}

+ (instancetype)fail:(NSString *)error
{
    WQOp *op = [WQOp new];
    op->_ok = NO;
    op->_error = [error copy] ?: @"操作失败";
    return op;
}

@end

@implementation WQFileItem
@end

@implementation WQAppContainer
@end

// Full-scan confirmation bridge. On systems where the quick container
// queries answer nothing (iOS 26), the scan machinery needs the user's
// OK before a long full scan. The C hooks forward to the app UI via
// notifications; the wait happens on the caller's background thread.
static NSCondition *gFullScanCondition;
static BOOL gFullScanAnswer;
static BOOL gFullScanWaiting;

static BOOL LSFullScanConfirm(NSString *what, int64_t ids, double seconds)
{
    if ([NSThread isMainThread]) return NO;
    if (!gFullScanCondition) gFullScanCondition = [NSCondition new];
    [gFullScanCondition lock];
    gFullScanWaiting = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter
            postNotificationName:@"LSFullScanConfirmRequested" object:nil
            userInfo:@{ @"ids": @(ids), @"seconds": @(seconds) }];
    });
    while (gFullScanWaiting) [gFullScanCondition wait];
    BOOL answer = gFullScanAnswer;
    [gFullScanCondition unlock];
    return answer;
}

static void LSFullScanProgress(int64_t done, int64_t total, BOOL finished)
{
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter
            postNotificationName:@"LSFullScanProgress" object:nil
            userInfo:@{ @"done": @(done), @"total": @(total), @"finished": @(finished) }];
    });
}

@implementation WQChannel {
    NSArray<WQAppContainer *> *_containers;
    NSTimeInterval _containersAt;
    BOOL _containersLoaded;
    NSArray<WQAppContainer *> *_groupContainers;
    NSTimeInterval _groupContainersAt;
    BOOL _groupContainersLoaded;
    NSString *_worseProbeError;
}

+ (instancetype)shared
{
    static WQChannel *channel;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Same wiring as WQ Files: the LaunchServices database backs the
        // container label resolver and the container list provider.
        wq_set_container_label_resolver(wq_bundle_id_for_container);
        wq_set_container_list_provider(wq_ls_container_paths);
        wq_set_full_scan_ui(LSFullScanConfirm, LSFullScanProgress);
        // hotd0g 的桥自带日志回调，接到本应用的运行日志里。
        hd_set_logger(^(NSString *line) {
            if (line.length) wq_log(@"[hotd0g] %@", line);
        });
        channel = [WQChannel new];
    });
    return channel;
}

- (void)answerFullScan:(BOOL)yes
{
    if (!gFullScanCondition) return;
    [gFullScanCondition lock];
    gFullScanAnswer = yes;
    gFullScanWaiting = NO;
    [gFullScanCondition signal];
    [gFullScanCondition unlock];
}

- (void)stopFullScan
{
    wq_full_scan_stop();
}

- (BOOL)badQueryGrantWorks
{
    NSString *probeError = nil;
    BOOL ok = wq_probe_channel(&probeError);
    wq_log(@"route probe: bad_query result=%@ reason=%@",
           ok ? @"available" : @"failed", probeError ?: @"none");
    return ok;
}

- (BOOL)available
{
    WQRouteState state = wq_route_state();
    switch (state) {
        case WQRouteStateBad: {
            BOOL ok = [self badQueryGrantWorks];
            wq_log(@"channel availability: route=bad_query result=%@",
                   ok ? @"available" : @"unavailable");
            return ok;
        }
        case WQRouteStateWorse: {
            // Do not require a sandbox-extension grant for the parent directory.
            // worse_query grants concrete container targets; the parent probe can
            // return -6 even when those individual container grants work.
            BOOL ok = wq_app_group() != nil;
            _worseProbeError = nil;
            wq_log(@"channel availability: route=worse app_group=%@",
                   ok ? @"available" : @"missing");
            return ok;
        }
        case WQRouteStateHotd0g: {
            // hotd0g 的唯一凭据就是那次运行时探测：握手通过才算可用。
            BOOL ok = wq_route_ready();
            wq_log(@"channel availability: route=hotd0g diagnosed=%@",
                   ok ? @"passed" : @"pending");
            return ok;
        }
        case WQRouteStateKernel: {
            BOOL ok = wq_kernel_active();
            wq_log(@"channel availability: route=kernel active=%@",
                   ok ? @"yes" : @"not started");
            return ok;
        }
        case WQRouteStateUnset:
            wq_log(@"channel availability: route=unset");
            return NO;
        case WQRouteStateMissingAppGroup:
            _worseProbeError = wq_app_group_error();
            wq_log(@"channel availability: route=worse app_group=missing");
            return NO;
        case WQRouteStateUnsupported:
            wq_log(@"channel availability: route=unsupported");
            return NO;
    }
    return NO;
}

- (void)releaseLeases
{
    NSMutableDictionary *leases = MCMActiveLeases();
    @synchronized (leases) {
        // 把 MCM 租约全部放掉。长任务（还原/清零）跨几十个容器连续跑时，
        // 这些租约会一直攒着；应用一被挂起，系统会以 0xDEAD10CC
        //（挂起时仍持有文件/容器锁）把进程杀掉。
        [leases removeAllObjects];
    }
}

- (void)releaseGrants
{
    wq_release_grants();
}

- (NSInteger)grantCount
{
    return (NSInteger)wq_grant_count();
}

- (int)cloneFromLocalFile:(NSString *)path
                   source:(NSString *)source
        expectingVersion:(NSDictionary<NSString *, NSNumber *> *)version
{
    return wq_clone_from_file(path, source, version);
}

- (void)invalidateContainers
{
    _containers = nil;
    _containersAt = 0;
    _containersLoaded = NO;
    _groupContainers = nil;
    _groupContainersAt = 0;
    _groupContainersLoaded = NO;
    wq_lookup_miss_clear_all();
}

- (NSString *)chosenIdentifier
{
    return wq_route_channel_identifier(wq_route_selected_channel());
}

- (NSString *)chosenTitle
{
    return wq_route_channel_title(wq_route_selected_channel());
}

- (void)chooseIdentifier:(NSString *)identifier
{
    wq_route_select_channel(wq_route_channel_from_identifier(identifier));
    [self invalidateContainers];
}

- (BOOL)supportsIdentifier:(NSString *)identifier
{
    WQChannelKind kind = wq_route_channel_from_identifier(identifier);
    switch (kind) {
        case WQChannelAuto: return YES;
        case WQChannelKernel: return wq_kernel_supported();
        case WQChannelHotd0g:
            // 只有下限：15.0 及以上都放行，能不能通由运行时探针决定。
            return NSProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 15;
        case WQChannelBadQuery: {
            NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
            if (v.majorVersion != 26) return NO;
            return v.minorVersion < 6 || (v.minorVersion == 6 && v.patchVersion <= 1);
        }
        case WQChannelWorseQuery: {
            NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
            if (v.majorVersion == 26) return v.minorVersion < 7 || (v.minorVersion == 7 && v.patchVersion <= 2);
            if (v.majorVersion == 27) return v.minorVersion < 3 || (v.minorVersion == 3 && v.patchVersion == 0);
            return NO;
        }
    }
    return NO;
}

- (BOOL)probeAvailability:(NSString **)detail
{
    return wq_route_run_diagnosis(detail);
}

- (BOOL)availabilityPassed
{
    return wq_route_ready();
}

- (NSString *)availabilityDetail
{
    return wq_route_diagnosis_detail();
}

- (BOOL)kernelSupported { return wq_kernel_supported(); }
- (BOOL)kernelActive { return wq_kernel_active(); }
- (BOOL)kernelRunning { return wq_kernel_running(); }
- (BOOL)kernelFailed { return wq_kernel_failed(); }

- (BOOL)startKernel
{
    return wq_kernel_start();
}

- (NSInteger)kernelBootWaitSeconds
{
    return wq_kernel_supported() ? (NSInteger)wq_kernel_boot_wait_seconds() : 0;
}

- (void)logRecentKernelPanics
{
    wq_kernel_log_recent_panics();
}

- (void)resetRoute
{
    wq_route_reset();
    _worseProbeError = nil;
    _containers = nil;
    _containersAt = 0;
    _containersLoaded = NO;
    _groupContainers = nil;
    _groupContainersAt = 0;
    _groupContainersLoaded = NO;
}

- (NSString *)groupID
{
    return wq_app_group();
}

- (NSString *)groupText
{
    switch (wq_route_state()) {
        case WQRouteStateHotd0g:
            return @"不需要（hotd0g 不需要共享组）";
        case WQRouteStateKernel:
            return @"不需要（沙盒已解除）";
        case WQRouteStateBad:
            return @"不需要（bad_query 走系统组）";
        case WQRouteStateWorse:
            return wq_app_group() ?: @"没有拿到";
        case WQRouteStateMissingAppGroup:
            return @"缺少 App Group";
        case WQRouteStateUnset:
            return @"尚未识别访问通道";
        case WQRouteStateUnsupported:
            return @"当前 iOS 版本、构建号或机型组合不在已验证范围内";
    }
    return @"没有拿到";
}

- (NSString *)signMethod
{
    return wq_route_sign_method();
}

- (NSString *)routeName
{
    return wq_route_name();
}

- (NSString *)routeDetail
{
    return wq_route_detail();
}

- (BOOL)usesBadQuery
{
    return wq_route_is_bad_query();
}

- (NSString *)unavailableReason
{
    switch (wq_route_state()) {
        case WQRouteStateUnset:
            return @"无法自动识别当前访问通道，请重新打开应用后再试。";
        case WQRouteStateMissingAppGroup:
            return _worseProbeError ?: (wq_app_group_error() ?: @"当前进程没有可用的 App Group；请检查签名实际授予的 application-groups 权限。");
        case WQRouteStateUnsupported: {
            NSOperatingSystemVersion osv = NSProcessInfo.processInfo.operatingSystemVersion;
            if (osv.majorVersion == 17 || osv.majorVersion == 18) {
                return @"正式版不支持 iOS 17/18：请用内核专用版（在下方「应用更新」里打开「内核专用更新」获取）。";
            }
            if (osv.majorVersion < 26) {
                return @"系统不支持：正式版支持 iOS 26/27，你现在的系统用不了。";
            }
            NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
            size_t size = 0;
            char build[128] = {0};
            if (sysctlbyname("kern.osversion", NULL, &size, NULL, 0) == 0 && size > 0 && size <= sizeof(build))
                sysctlbyname("kern.osversion", build, &size, NULL, 0);
            return [NSString stringWithFormat:@"当前系统不在 WQFiles 已验证范围内（iOS %ld.%ld.%ld，构建 %@）。支持范围：iOS 26.0–26.7.2、iOS 27.0–27.3 beta 1（24C5037i）。",
                    (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion,
                    build[0] ? [NSString stringWithUTF8String:build] : @"未知"];
        }
        case WQRouteStateHotd0g:
            return wq_route_diagnosis_detail() ?: @"hotd0g 还没通过可用性诊断：点一下「可用性诊断」跑一次（握手 + 取容器扩展）。如果一直不过，看日志里的 stage 和 attempts——签名与证书 App ID 是否一致只是记录，不是门槛，不用为此重签。";
        case WQRouteStateKernel:
            return wq_kernel_running() ? @"kernel 正在启动，等它跑完再诊断。"
                : (wq_kernel_failed() ? @"上次内核启动失败，重启应用再试。"
                   : @"kernel 还没启动：点「启动内核」跑一次（1–3 分钟）。");
        case WQRouteStateBad:
            return @"bad_query 在这台设备上没有取得访问权限。请检查系统版本、目标容器路径和系统返回的错误日志。";
        case WQRouteStateWorse: {
            if (_worseProbeError.length) return _worseProbeError;
            NSString *reason = wq_app_group_error();
            return reason.length ? reason : @"worse_query 授权验证失败。";
        }
    }
    return @"文件通道不可用。";
}

- (NSString *)messageFor:(NSString *)error fallback:(NSString *)fallback
{
    if (error.length == 0) return fallback;
    // WQAccess reports POSIX reasons in English; keep the detail but lead with
    // plain Chinese so the screen stays readable.
    return [NSString stringWithFormat:@"%@（%@）", fallback, error];
}

// MCM bridge adapted from QuinnTang74's collection (mcm_bridge.m).
typedef void *(*MCMQueryCreate)(void);
typedef void (*MCMQuerySetU64)(void *, uint64_t);
typedef void (*MCMQuerySetXPC)(void *, xpc_object_t);
typedef void *(*MCMQueryGetPointer)(void *);
typedef bool (*MCMQueryIterate)(void *, bool (^)(void *));
typedef char *(*MCMCopyToken)(void *);
typedef const char *(*MCMGetPath)(void *);
typedef const char *(*MCMGetIdentifier)(void *);
typedef void *(*MCMObjectCopy)(void *);
typedef bool (*MCMObjectActivate)(void *, bool);
typedef void (*MCMObjectFree)(void *);
typedef int (*MCMErrorGetInt)(void *);
typedef const char *(*MCMErrorGetString)(void *);
typedef void (*MCMQueryFree)(void *);

typedef struct {
    void *handle;
    MCMQueryCreate queryCreate;
    MCMQuerySetU64 querySetClass;
    MCMQuerySetXPC querySetIdentifiers;
    MCMQuerySetXPC querySetGroupIdentifiers;
    MCMQuerySetU64 querySetFlags;
    MCMQuerySetU64 querySetPart;
    MCMQueryGetPointer queryGetSingle;
    MCMQueryGetPointer queryGetLastError;
    MCMQueryIterate queryIterate;
    MCMQueryFree queryFree;
    MCMGetPath objectGetPath;
    MCMGetIdentifier objectGetIdentifier;
    MCMObjectCopy objectCopy;
    MCMCopyToken objectCopyToken;
    MCMObjectActivate objectActivate;
    MCMObjectFree objectFree;
    MCMErrorGetInt errorGetPOSIX;
    MCMErrorGetString errorGetMessage;
} MCMAPI;

static MCMAPI *MCMSharedAPI(void) {
    static MCMAPI api;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        api.handle = dlopen(
            "/usr/lib/system/libsystem_containermanager.dylib",
            RTLD_NOW | RTLD_LOCAL
        );
        void *handle = api.handle ?: RTLD_DEFAULT;
#define LOAD(field, symbol) api.field = (__typeof(api.field))dlsym(handle, symbol)
        LOAD(queryCreate, "container_query_create");
        LOAD(querySetClass, "container_query_set_class");
        LOAD(querySetIdentifiers, "container_query_set_identifiers");
        LOAD(querySetGroupIdentifiers, "container_query_set_group_identifiers");
        LOAD(querySetFlags, "container_query_operation_set_flags");
        LOAD(querySetPart, "container_query_operation_set_part");
        LOAD(queryGetSingle, "container_query_get_single_result");
        LOAD(queryGetLastError, "container_query_get_last_error");
        LOAD(queryIterate, "container_query_iterate_results_sync");
        LOAD(queryFree, "container_query_free");
        LOAD(objectGetPath, "container_object_get_path");
        LOAD(objectGetIdentifier, "container_object_get_identifier");
        LOAD(objectCopy, "container_object_copy");
        LOAD(objectCopyToken, "container_copy_sandbox_token");
        LOAD(objectActivate, "container_object_sandbox_extension_activate");
        LOAD(objectFree, "container_object_free");
        LOAD(errorGetPOSIX, "container_error_get_posix_errno");
        LOAD(errorGetMessage, "container_error_get_message");
#undef LOAD
    });
    return &api;
}

BOOL MCMBridgeAvailable(void) {
    MCMAPI *api = MCMSharedAPI();
    return api->queryCreate && api->querySetClass &&
        api->querySetIdentifiers && api->querySetGroupIdentifiers &&
        api->querySetFlags && api->queryGetSingle && api->queryFree &&
        api->objectGetPath && api->objectCopy && api->objectCopyToken &&
        api->objectActivate && api->objectFree;
}

NSArray<NSString *> *MCMEnumerateIdentifiersForClass(uint64_t cls, NSUInteger limit, NSString **error) {
    MCMAPI *api = MCMSharedAPI();
    if (!api->queryCreate || !api->querySetClass || !api->querySetFlags ||
        !api->queryIterate || !api->objectGetIdentifier || !api->queryFree ||
        limit == 0) {
        if (error) *error = @"missing symbols";
        return @[];
    }

    void *query = api->queryCreate();
    if (!query) { if (error) *error = @"query create failed"; return @[]; }

    api->querySetClass(query, cls);
    api->querySetFlags(query, 0x100000000ULL);
    if (api->querySetPart) api->querySetPart(query, 0);

    NSMutableOrderedSet<NSString *> *set = [NSMutableOrderedSet orderedSet];
    BOOL iterated = api->queryIterate(query, ^bool(void *object) {
        const char *raw = object ? api->objectGetIdentifier(object) : NULL;
        NSString *identifier = raw ? [NSString stringWithUTF8String:raw] : nil;
        if (identifier.length) [set addObject:identifier];
        return set.count < limit;
    });
    if (!iterated && set.count < limit && error) {
        void *queryError = api->queryGetLastError ? api->queryGetLastError(query) : NULL;
        int posix = queryError && api->errorGetPOSIX ? api->errorGetPOSIX(queryError) : 0;
        const char *message = queryError && api->errorGetMessage
            ? api->errorGetMessage(queryError) : NULL;
        *error = [NSString stringWithFormat:@"enumeration denied posix=%d message=%s",
            posix, message ?: "unknown"];
    }

    api->queryFree(query);
    return set.array;
}

NSString *MCMContainerPathForIdentifier(uint64_t cls, NSString *identifier, BOOL group, NSString **error) {
    MCMAPI *api = MCMSharedAPI();
    MCMQuerySetXPC setIdentifiers = group
        ? api->querySetGroupIdentifiers
        : api->querySetIdentifiers;
    if (!api->queryCreate || identifier.length == 0) {
        if (error) *error = @"lib not loaded or identifier empty";
        return nil;
    }
    if (!api->querySetClass || !setIdentifiers || !api->querySetFlags ||
        !api->queryGetSingle || !api->objectGetPath || !api->queryFree) {
        if (error) *error = @"missing path lookup symbols";
        return nil;
    }

    void *query = api->queryCreate();
    if (!query) { if (error) *error = @"query create failed"; return nil; }

    api->querySetClass(query, cls);
    xpc_object_t value = xpc_string_create(identifier.UTF8String);
    setIdentifiers(query, value);
#if !OS_OBJECT_USE_OBJC
    xpc_release(value);
#endif
    api->querySetFlags(query, 0x100000000ULL);
    if (api->querySetPart) api->querySetPart(query, 0);

    void *result = api->queryGetSingle(query);
    if (!result) {
        if (error) {
            void *queryError = api->queryGetLastError ? api->queryGetLastError(query) : NULL;
            int posix = queryError && api->errorGetPOSIX ? api->errorGetPOSIX(queryError) : 0;
            const char *message = queryError && api->errorGetMessage
                ? api->errorGetMessage(queryError) : NULL;
            *error = [NSString stringWithFormat:@"lookup denied posix=%d message=%s",
                posix, message ?: "unknown"];
        }
        api->queryFree(query);
        return nil;
    }

    const char *rawPath = api->objectGetPath(result);
    NSString *path = rawPath ? [NSString stringWithUTF8String:rawPath] : nil;
    if ([path isEqualToString:@"/var"] || [path hasPrefix:@"/var/"])
        path = [@"/private" stringByAppendingString:path];
    api->queryFree(query);
    return path.length ? path : nil;
}

static BOOL MCMSafeIdentifier(NSString *identifier) {
    if (identifier.length == 0 || identifier.length > 255) return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"];
    return [identifier rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound &&
        ![identifier isEqualToString:@"."] && ![identifier isEqualToString:@".."];
}


static NSMutableDictionary<NSString *, MCMRetainedLease *> *MCMActiveLeases(void) {
    static NSMutableDictionary<NSString *, MCMRetainedLease *> *leases;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        leases = [NSMutableDictionary dictionary];
    });
    return leases;
}

BOOL MCMHostIsMobileHouseArrest(void) {
    return [NSBundle.mainBundle.bundleIdentifier isEqualToString:@"com.apple.mobile.MobileHouseArrest"];
}

NSString *MCMActivateContainerPath(uint64_t cls, NSString *identifier, BOOL group, NSString **error) {
    // The upstream build is signed with its own bundle identifier, so the old MHA-only
    // guard rejected every lookup in this build. MCM itself does not require
    // the caller to be MobileHouseArrest; keep the check only as a capability
    // hint and always attempt the lookup. Callers fall back to the filesystem
    // and LaunchServices store when the daemon denies it.
    if (!MCMSafeIdentifier(identifier)) {
        if (error) *error = @"identifier contains unsupported characters";
        return nil;
    }

    NSMutableDictionary *leases = MCMActiveLeases();
    NSString *key = [NSString stringWithFormat:@"%llu:%d:%@", cls, group, identifier];
    @synchronized (leases) {
        MCMRetainedLease *existing = leases[key];
        if (existing.rootPath.length) return existing.rootPath;

        NSString *detail = nil;
        MCMRetainedLease *lease = [MCMRetainedLease leaseForClass:cls
            identifier:identifier group:group error:&detail];
        if (!lease) {
            // Some builds hand out a readable container path but refuse the
            // sandbox extension (for example when the caller is not signed as
            // MobileHouseArrest). The path is still useful: the filesystem
            // backend grants access separately.
            NSString *pathOnlyError = nil;
            NSString *pathOnly = MCMContainerPathForIdentifier(cls, identifier, group, &pathOnlyError);
            if (pathOnly.length) {
                int pathOnlyDescriptor = open(
                    pathOnly.fileSystemRepresentation,
                    O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
                );
                if (pathOnlyDescriptor >= 0) {
                    close(pathOnlyDescriptor);
                    if (error) *error = nil;
                    return pathOnly;
                }
                if (error) {
                    *error = [NSString stringWithFormat:
                        @"container path open failed errno=%d (activation: %@)",
                        errno, detail ?: @"unavailable"];
                }
                return nil;
            }
            if (error) *error = detail ?: pathOnlyError ?: @"MCM lookup failed";
            return nil;
        }
        [lease activate:&detail];

        if (!lease.rootPath.length) {
            if (error) *error = detail ?: @"container path unavailable";
            return nil;
        }

        int descriptor = open(
            lease.rootPath.fileSystemRepresentation,
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        );
        if (descriptor < 0) {
            if (error) {
                *error = detail ?: [NSString stringWithFormat:
                    @"container root open failed errno=%d", errno];
            }
            return nil;
        }
        close(descriptor);
        leases[key] = lease;
        return lease.rootPath;
    }
}

int64_t MCMActivateContainer(uint64_t cls, NSString *identifier, BOOL group, NSString **error) {
    return MCMActivateContainerPath(cls, identifier, group, error) ? 1 : -1;
}

#pragma mark - Containers

// Last-resort label: read the container's own metadata plist through the
// channel, without the permission pre-check the shared helper applies (on
// iOS 27.x that pre-check guesses "unreadable" for files the channel can in
// fact read).
- (NSString *)rawContainerMetadataIdentifierForPath:(NSString *)path
{
    NSString *meta = [path stringByAppendingPathComponent:@".com.apple.mobile_container_manager.metadata.plist"];
    // containermanagerd 把这些 plist 写成 root:wheel 600：沙盒扩展改不了
    // POSIX 属主权限，uid 501 永远打不开。先看一眼，跳过注定失败的 open（每次
    // 还要连带两次授权 + 一行 errno 日志；27.3 上一次刷新就刷了 4414 行）。
    struct stat metaStat;
    if (lstat(meta.fileSystemRepresentation, &metaStat) == 0 && metaStat.st_uid == 0 &&
        (metaStat.st_mode & 0044) == 0) {
        return nil;
    }
    NSData *data = wq_read(meta, 64 * 1024, NULL);
    if (!data.length) return nil;
    id plist = [NSPropertyListSerialization propertyListWithData:data options:0 format:NULL error:NULL];
    if (![plist isKindOfClass:NSDictionary.class]) return nil;
    id identifier = plist[@"MCMMetadataIdentifier"];
    if (![identifier isKindOfClass:NSString.class] ||
        [identifier length] == 0 || [identifier length] > 255) return nil;
    return identifier;
}

- (NSString *)metadataLabelForPath:(NSString *)path
{
    NSString *identifier = [self rawContainerMetadataIdentifierForPath:path];
    if (![identifier containsString:@"."] || [identifier hasPrefix:@"com.apple."]) return nil;
    return identifier;
}

- (NSString *)labelForPath:(NSString *)path
{
    if (wq_route_is_hotd0g()) {
        // hotd0g 的授权是一次 XPC 往返，几百个容器逐个读元数据太贵：先查
        // LaunchServices 的映射（纯内存），只有没映射到的才去申请。
        NSString *mapped = wq_bundle_id_for_container(path);
        if (mapped.length) return mapped;
    }
    NSString *label = wq_container_label(path);
    if (label.length) return label;
    return [self metadataLabelForPath:path];
}

// Fallback for systems where the scan machinery returns nothing: walk the
// app-data container folder and resolve each folder's bundle id.
- (NSArray<NSDictionary<NSString *, NSString *> *> *)fallbackContainerRows
{
    wq_load_display_names();
    NSString *parent = @"/private/var/mobile/Containers/Data/Application";
    NSMutableSet<NSString *> *paths = [NSMutableSet set];
    for (NSString *path in wq_ls_container_paths(nil) ?: @[]) {
        if ([path hasPrefix:[parent stringByAppendingString:@"/"]]) [paths addObject:path];
    }
    NSString *error = nil;
    for (NSString *name in wq_list(parent, &error) ?: @[]) {
        if (name.length) [paths addObject:[parent stringByAppendingPathComponent:name]];
    }
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *rows = [NSMutableArray array];
    for (NSString *path in paths) {
        NSString *identifier = [self labelForPath:path];
        if (identifier.length) [rows addObject:@{ @"identifier": identifier, @"path": path }];
    }
    wq_log(@"containers: query empty, fallback resolved %lu of %lu folders",
           (unsigned long)rows.count, (unsigned long)paths.count);
    return rows;
}

- (NSArray<WQAppContainer *> *)appContainers
{
    NSTimeInterval now = NSDate.date.timeIntervalSinceReferenceDate;
    if (_containersLoaded && now - _containersAt < 300) return _containers;

    // Primary: the original scan machinery over both container roots (asks
    // the container manager every class, then the LaunchServices database,
    // then a bounded id scan). The single-class query below returns nothing
    // on iOS 27.2, which is why this goes first.
    NSMutableArray<NSDictionary<NSString *, NSString *> *> *rows = [NSMutableArray array];
    wq_load_display_names();
    NSArray<NSString *> *roots = @[@"/private/var/mobile/Containers/Data/Application",
                                   @"/private/var/mobile/Containers/Data/PluginKitPlugin"];
    if (wq_kernel_active()) {
        // Only the kernel chain has no sandbox left, so both roots can be
        // listed directly. bad_query is NOT: like hotd0g it only gets tokens
        // for paths inside a container (upstream: "/Data/Application/*"),
        // never the container parent, so a direct listing of the parent
        // always comes back empty (0.4.3(2) on iOS 26.2.1). Its enumeration
        // comes from the LaunchServices database and the MCM identifier list
        // below, which need no filesystem access at all.
        for (NSString *root in roots) {
            for (NSString *name in wq_list(root, NULL) ?: @[]) {
                if (!name.length || [name hasPrefix:@"."]) continue;
                NSString *path = [root stringByAppendingPathComponent:name];
                NSString *identifier = [self labelForPath:path];
                if (identifier.length) [rows addObject:@{ @"identifier": identifier, @"path": path }];
            }
        }
        wq_log(@"containers: direct listing found %lu", (unsigned long)rows.count);
    }
    for (NSString *root in roots) {
        if (rows.count) break;
        for (NSString *path in wq_enumerate(root, 0, nil, nil) ?: @[]) {
            @autoreleasepool {
                NSString *identifier = [self labelForPath:path];
                if (identifier.length) [rows addObject:@{ @"identifier": identifier, @"path": path }];
            }
        }
    }
    wq_log(@"containers: scan machinery resolved %lu", (unsigned long)rows.count);
    if (!rows.count) rows = [wq_list_containers(2) mutableCopy] ?: [NSMutableArray array];
    if (!rows.count) rows = [[self fallbackContainerRows] mutableCopy];
    // Merge exact MCM class-2 identifiers as a supplemental source.
    // Only resolve identifiers missing from the existing path list. Calls are
    // sequential because containermanagerd concurrency guarantees are undocumented.
    NSString *enumerationError = nil;
    NSArray<NSString *> *identifiers = MCMEnumerateIdentifiersForClass(2, 4096, &enumerationError);
    NSMutableSet<NSString *> *seenIdentifiers = [NSMutableSet set];
    NSMutableSet<NSString *> *seenPaths = [NSMutableSet set];
    for (NSDictionary<NSString *, NSString *> *row in rows) {
        NSString *existingIdentifier = row[@"identifier"];
        NSString *existingPath = row[@"path"];
        if (existingIdentifier.length) [seenIdentifiers addObject:existingIdentifier];
        if (existingPath.length) [seenPaths addObject:existingPath.stringByStandardizingPath];
    }
    NSUInteger mcmAdded = 0;
    for (NSString *identifier in identifiers) {
        if (![self isCanonicalBundleIdentifier:identifier] ||
            [seenIdentifiers containsObject:identifier]) continue;
        NSString *lookupError = nil;
        NSString *resolved = [self canonicalApplicationDataPath:
            MCMActivateContainerPath(2, identifier, NO, &lookupError)];
        if (!resolved.length) continue;
        NSString *metadataIdentifier = [self rawContainerMetadataIdentifierForPath:resolved];
        if (metadataIdentifier.length && ![metadataIdentifier isEqualToString:identifier]) {
            wq_log(@"containers: MCM path identity mismatch for %@; skipped", identifier);
            continue;
        }
        if ([seenPaths containsObject:resolved]) continue;
        [rows addObject:@{ @"identifier": identifier, @"path": resolved }];
        [seenIdentifiers addObject:identifier];
        [seenPaths addObject:resolved];
        mcmAdded++;
    }
    wq_log(@"containers: MCM supplement added %lu apps from %lu identifiers (error=%@)",
           (unsigned long)mcmAdded, (unsigned long)identifiers.count,
           enumerationError ?: @"none");
    NSDictionary<NSString *, NSString *> *names = wq_app_display_names();
    NSDictionary<NSString *, NSString *> *categories = wq_app_categories();
    NSMutableArray<WQAppContainer *> *result = [NSMutableArray array];
    for (NSDictionary<NSString *, NSString *> *row in rows) {
        NSString *identifier = row[@"identifier"];
        NSString *path = row[@"path"];
        if (!identifier.length || !path.length) continue;
        WQAppContainer *container = [WQAppContainer new];
        container.identifier = identifier;
        container.path = path;
        container.name = names[identifier] ?: wq_display_name(identifier) ?: identifier;
        container.category = categories[identifier] ?: @"";
        container.isSystem = [identifier hasPrefix:@"com.apple."];
        [result addObject:container];
    }
    [result sortUsingComparator:^NSComparisonResult(id first, id second) {
        WQAppContainer *a = (WQAppContainer *)first;
        WQAppContainer *b = (WQAppContainer *)second;
        if (a.isSystem != b.isSystem) return a.isSystem ? NSOrderedDescending : NSOrderedAscending;
        return [a.name localizedStandardCompare:b.name];
    }];
    _containers = [result copy];
    _containersAt = now;
    _containersLoaded = YES;
    return _containers;
}

- (NSArray<WQAppContainer *> *)groupContainers
{
    NSTimeInterval now = NSDate.date.timeIntervalSinceReferenceDate;
    if (_groupContainersLoaded && now - _groupContainersAt < 300) return _groupContainers;

    // Shared App Group containers: the metadata plist's identifier IS the
    // group id (e.g. group.com.example.app), which is what we label by.
    // NOTE: wq_enumerate does not serve this root — its inode scan refuses
    // to start for AppGroup (millions of ids), so it returns nothing.
    // List the folder directly and merge in the LaunchServices database
    // paths instead (same trick as the app-container fallback).
    NSMutableArray<WQAppContainer *> *result = [NSMutableArray array];
    NSString *root = @"/private/var/mobile/Containers/Shared/AppGroup";
    NSMutableSet<NSString *> *paths = [NSMutableSet set];
    NSString *error = nil;
    for (NSString *name in wq_list(root, &error) ?: @[]) {
        if (name.length && ![name hasPrefix:@"."]) {
            [paths addObject:[root stringByAppendingPathComponent:name]];
        }
    }
    for (NSString *path in wq_ls_container_paths(nil) ?: @[]) {
        if ([path hasPrefix:[root stringByAppendingString:@"/"]]) [paths addObject:path];
    }
    wq_log(@"containers: shared group folder yielded %lu candidate paths", (unsigned long)paths.count);
    for (NSString *path in paths) {
        // hotd0g 下读 metadata 要一次 XPC 授权：先查映射，查不到才去读。
        NSString *identifier = wq_route_is_hotd0g() ? wq_bundle_id_for_container(path) : nil;
        if (!identifier.length) identifier = [self metadataLabelForPath:path];
        if (!identifier.length) identifier = [self labelForPath:path];
        if (!identifier.length) continue;
        WQAppContainer *container = [WQAppContainer new];
        container.identifier = identifier;
        container.path = path;
        container.name = identifier;
        container.category = @"";
        container.isSystem = NO;
        [result addObject:container];
    }
    [result sortUsingComparator:^NSComparisonResult(id first, id second) {
        WQAppContainer *a = (WQAppContainer *)first;
        WQAppContainer *b = (WQAppContainer *)second;
        return [a.identifier localizedStandardCompare:b.identifier];
    }];
    wq_log(@"containers: resolved %lu shared group containers", (unsigned long)result.count);
    _groupContainers = [result copy];
    _groupContainersAt = now;
    _groupContainersLoaded = YES;
    return _groupContainers;
}

- (BOOL)isCanonicalBundleIdentifier:(NSString *)bundleID
{
    if (![bundleID isKindOfClass:NSString.class] || bundleID.length == 0 || bundleID.length > 255) return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"];
    return [bundleID rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound &&
        ![bundleID hasPrefix:@"."] && ![bundleID hasSuffix:@"."] &&
        ![bundleID containsString:@".."];
}

- (NSString *)canonicalApplicationDataPath:(NSString *)rawPath
{
    if (![rawPath isKindOfClass:NSString.class] || !rawPath.length) return nil;
    NSString *path = rawPath.stringByStandardizingPath;
    if ([path hasPrefix:@"/var/"]) path = [@"/private" stringByAppendingString:path];
    NSString *root = @"/private/var/mobile/Containers/Data/Application";
    NSString *prefix = [root stringByAppendingString:@"/"];
    if (![path hasPrefix:prefix]) return nil;
    NSString *component = [path substringFromIndex:prefix.length];
    if (component.length != 36 || [component containsString:@"/"] ||
        ![[NSUUID alloc] initWithUUIDString:component]) return nil;
    struct stat st;
    if (!wq_stat(path, &st) || !S_ISDIR(st.st_mode)) return nil;
    return path;
}

// container 查找的失败负缓存：LS 版式认不出来时，每一条配方、每一轮复查都会
// 把 containerForBundleID 打一遍，而一次失败的查找要遍历 /Data/Application
// 全部 300 多个 UUID、逐个读 metadata（约 1 秒、339 次 open 失败）。同一个
// bundleID 30 秒内不再重查；刷新容器（invalidateContainers）时清空。
static NSMutableDictionary<NSString *, NSNumber *> *gLookupMissAt;
static const NSTimeInterval kLookupMissTTL = 30.0;

static BOOL wq_lookup_miss_hit(NSString *bundleID)
{
    @synchronized (NSObject.class) {
        NSNumber *at = gLookupMissAt[bundleID];
        return at != nil && NSDate.date.timeIntervalSinceReferenceDate - at.doubleValue < kLookupMissTTL;
    }
}

static void wq_lookup_miss_note(NSString *bundleID)
{
    @synchronized (NSObject.class) {
        if (!gLookupMissAt) gLookupMissAt = [NSMutableDictionary new];
        gLookupMissAt[bundleID] = @(NSDate.date.timeIntervalSinceReferenceDate);
    }
}

static void wq_lookup_miss_clear_all(void)
{
    @synchronized (NSObject.class) { gLookupMissAt = nil; }
}

- (WQAppContainer *)resolvedContainerForBundleID:(NSString *)bundleID
{
    if (![self isCanonicalBundleIdentifier:bundleID]) return nil;
    if (wq_lookup_miss_hit(bundleID)) return nil;

    NSString *lookupError = nil;
    NSString *path = [self canonicalApplicationDataPath:
        MCMActivateContainerPath(2, bundleID, NO, &lookupError)];
    if (path.length) {
        NSString *metadataIdentifier = [self metadataLabelForPath:path];
        if (metadataIdentifier.length && ![metadataIdentifier isEqualToString:bundleID]) {
            wq_log(@"container lookup: MCM identity mismatch for %@; rejecting %@", bundleID, path.lastPathComponent);
            path = nil;
        }
    }

    // If MCM refuses this exact lookup, inspect only UUID children of the
    // known app-data root and compare their metadata identifier. No volume scan.
    if (!path.length) {
        NSString *root = @"/private/var/mobile/Containers/Data/Application";
        NSString *listError = nil;
        NSArray<NSString *> *names = wq_list(root, &listError);
        for (NSString *name in names ?: @[]) {
            // 一趟 300 多个容器：逐个包 autoreleasepool，别让临时字符串攒满
            // 整个长 work 块的池子。
            @autoreleasepool {
                if (name.length != 36 || [name containsString:@"/"] ||
                    ![[NSUUID alloc] initWithUUIDString:name]) continue;
                NSString *candidate = [self canonicalApplicationDataPath:
                    [root stringByAppendingPathComponent:name]];
                if (!candidate.length) continue;
                NSString *metadataIdentifier = [self rawContainerMetadataIdentifierForPath:candidate];
                if ([metadataIdentifier isEqualToString:bundleID]) {
                    path = candidate;
                    break;
                }
            }
        }
        if (!path.length) {
            wq_log(@"container lookup: %@ unresolved (MCM=%@, metadata=%@); not retrying for %d s",
                   bundleID, lookupError ?: @"no path", listError ?: @"not found", (int)kLookupMissTTL);
            wq_lookup_miss_note(bundleID);
            return nil;
        }
        wq_log(@"container lookup: %@ resolved by metadata fallback", bundleID);
    } else {
        wq_log(@"container lookup: %@ resolved by MCM", bundleID);
    }

    @synchronized (NSObject.class) { [gLookupMissAt removeObjectForKey:bundleID]; }
    WQAppContainer *container = [WQAppContainer new];
    container.identifier = bundleID;
    container.path = path;
    NSDictionary<NSString *, NSString *> *names = wq_app_display_names();
    NSDictionary<NSString *, NSString *> *categories = wq_app_categories();
    container.name = names[bundleID] ?: wq_display_name(bundleID) ?: bundleID;
    container.category = categories[bundleID] ?: @"";
    container.isSystem = [bundleID hasPrefix:@"com.apple."];
    return container;
}

- (WQAppContainer *)containerForBundleID:(NSString *)bundleID
{
    for (WQAppContainer *container in [self appContainers]) {
        if ([container.identifier isEqualToString:bundleID]) return container;
    }
    WQAppContainer *resolved = [self resolvedContainerForBundleID:bundleID];
    if (resolved) {
        NSMutableArray<WQAppContainer *> *updated = [_containers mutableCopy] ?: [NSMutableArray array];
        BOOL exists = NO;
        for (WQAppContainer *item in updated) {
            if ([item.identifier isEqualToString:bundleID]) { exists = YES; break; }
        }
        if (!exists) [updated addObject:resolved];
        _containers = [updated copy];
        _containersAt = NSDate.date.timeIntervalSinceReferenceDate;
        _containersLoaded = YES;
    }
    return resolved;
}

#pragma mark - Files

- (WQFileItem *)itemAtPath:(NSString *)path name:(NSString *)name
{
    struct stat st;
    if (!wq_stat(path, &st)) return nil;
    WQFileItem *item = [WQFileItem new];
    item.name = name ?: path.lastPathComponent;
    item.path = path;
    item.isDirectory = S_ISDIR(st.st_mode);
    item.isSymlink = S_ISLNK(st.st_mode);
    item.size = (unsigned long long)st.st_size;
    item.modified = (NSTimeInterval)st.st_mtimespec.tv_sec + (NSTimeInterval)st.st_mtimespec.tv_nsec / 1e9;
    item.isImmutable = (st.st_flags & UF_IMMUTABLE) != 0;
    item.posixMode = (unsigned int)(st.st_mode & 07777);
    return item;
}

- (WQOp *)listDirectory:(NSString *)path
{
    NSString *error = nil;
    NSArray<NSDictionary<NSString *, id> *> *rows = wq_list_detailed(path, &error);
    if (!rows) return [WQOp fail:[self messageFor:error fallback:@"打不开这个文件夹"]];
    if (rows.count == 0) {
        // Safety net: if the single-grant readdir saw entries but could not stat
        // them, fall back to the per-entry path so a folder never looks empty.
        NSArray<NSString *> *names = wq_list(path, &error);
        if (names.count) {
            NSMutableArray<WQFileItem *> *fallback = [NSMutableArray array];
            for (NSString *name in names) {
                if (!name.length || [name isEqualToString:@"."] || [name isEqualToString:@".."]) continue;
                WQFileItem *item = [self itemAtPath:[path stringByAppendingPathComponent:name] name:name];
                if (item) [fallback addObject:item];
            }
            return [WQOp ok:fallback];
        }
    }
    NSMutableArray<WQFileItem *> *items = [NSMutableArray arrayWithCapacity:rows.count];
    for (NSDictionary<NSString *, id> *row in rows) {
        NSString *name = row[@"name"];
        if (!name.length) continue;
        WQFileItem *item = [WQFileItem new];
        item.name = name;
        item.path = [path stringByAppendingPathComponent:name];
        item.isDirectory = [row[@"directory"] boolValue];
        item.isSymlink = [row[@"symlink"] boolValue];
        item.size = [row[@"size"] unsignedLongLongValue];
        item.modified = [row[@"modified"] doubleValue];
        item.isImmutable = [row[@"immutable"] boolValue];
        item.posixMode = [row[@"mode"] unsignedIntValue];
        [items addObject:item];
    }
    [items sortUsingComparator:^NSComparisonResult(id first, id second) {
        WQFileItem *a = (WQFileItem *)first;
        WQFileItem *b = (WQFileItem *)second;
        if (a.isDirectory != b.isDirectory) return a.isDirectory ? NSOrderedAscending : NSOrderedDescending;
        return [a.name localizedStandardCompare:b.name];
    }];
    return [WQOp ok:[items copy]];
}

- (WQOp *)walkFiles:(NSString *)path
              limit:(NSInteger)limit
      skipDirNames:(NSSet<NSString *> *)skipDirNames
skipDirSubstrings:(NSArray<NSString *> *)skipDirSubstrings
   skipAccountDirs:(BOOL)skipAccountDirs
           progress:(void (^)(NSInteger))progress
{
    NSString *error = nil;
    NSArray<NSDictionary<NSString *, id> *> *rows =
        wq_walk_files(path, limit, skipDirNames, skipDirSubstrings,
                      skipAccountDirs, progress, &error);
    if (!rows) return [WQOp fail:[self messageFor:error fallback:@"打不开这个文件夹"]];
    NSMutableArray<WQFileItem *> *items = [NSMutableArray arrayWithCapacity:rows.count];
    for (NSDictionary<NSString *, id> *row in rows) {
        NSString *filePath = row[@"path"];
        if (!filePath.length) continue;
        WQFileItem *item = [WQFileItem new];
        item.name = filePath.lastPathComponent;
        item.path = filePath;
        item.isDirectory = NO;
        item.isSymlink = NO;
        item.size = [row[@"size"] unsignedLongLongValue];
        item.modified = [row[@"modified"] doubleValue];
        item.isImmutable = NO;
        item.posixMode = 0;
        [items addObject:item];
    }
    return [WQOp ok:[items copy]];
}

- (WQOp *)statPath:(NSString *)path
{
    struct stat st;
    if (!wq_stat(path, &st)) {
        int errorCode = errno;
        if (errorCode == ENOENT || errorCode == ENOTDIR) {
            return [WQOp fail:@"目标不存在"];
        }
        return [WQOp fail:[NSString stringWithFormat:@"无法检查目标（errno=%d）", errorCode]];
    }
    WQFileItem *item = [self itemAtPath:path name:path.lastPathComponent];
    if (!item) return [WQOp fail:@"无法读取目标属性"];
    return [WQOp ok:item];
}

- (WQOp *)fileVersion:(NSString *)path
{
    NSDictionary<NSString *, NSNumber *> *version = wq_file_version(path);
    if (!version) return [WQOp fail:@"无法读取普通文件身份或版本信息"];
    return [WQOp ok:version];
}

- (WQOp *)readFile:(NSString *)path maxBytes:(NSUInteger)maxBytes
{
    NSString *error = nil;
    NSData *data = wq_read(path, maxBytes, &error);
    if (!data) return [WQOp fail:[self messageFor:error fallback:@"读不了这个文件"]];
    return [WQOp ok:data];
}

- (WQOp *)writeData:(NSString *)path data:(NSData *)data
{
    NSString *error = nil;
    if (!wq_write(path, data, &error)) {
        return [WQOp fail:[self messageFor:error fallback:@"写不进去"]];
    }
    return [WQOp ok:@(data.length)];
}

- (WQOp *)truncateFile:(NSString *)path
{
    NSString *error = nil;
    if (!wq_write(path, [NSData data], &error)) {
        return [WQOp fail:[self messageFor:error fallback:@"去除失败"]];
    }
    return [WQOp ok:@(0)];
}

- (WQOp *)truncateFile:(NSString *)path expectingVersion:(NSDictionary<NSString *,NSNumber *> *)version
{
    NSString *error = nil;
    if (!version || !wq_write_if_unchanged(path, [NSData data], version, &error))
        return [WQOp fail:[self messageFor:error fallback:@"目标文件身份或内容已变化，已取消去除"]];
    return [WQOp ok:@(0)];
}

- (WQOp *)truncateFileWithoutBackup:(NSString *)path expectingVersion:(NSDictionary<NSString *,NSNumber *> *)version
{
    NSString *error = nil;
    if (!version || !wq_truncate_if_unchanged_without_backup(path, version, &error))
        return [WQOp fail:[self messageFor:error fallback:@"目标文件身份或内容已变化，已取消去除"]];
    return [WQOp ok:@(0)];
}

- (WQOp *)clearAndFreezeFile:(NSString *)path expectingVersion:(NSDictionary<NSString *,NSNumber *> *)version
{
    NSString *error = nil;
    if (!version || !wq_clear_and_freeze_if_unchanged(path, version, &error))
        return [WQOp fail:[self messageFor:error fallback:@"目标文件身份或内容已变化，已取消去除"]];
    return [WQOp ok:@(0)];
}


- (WQOp *)writeFromLocalFile:(NSString *)path source:(NSString *)source
{
    NSString *error = nil;
    if (!wq_write_from_file(path, source, &error)) {
        return [WQOp fail:[self messageFor:error fallback:@"写回失败"]];
    }
    return [WQOp ok:nil];
}

- (WQOp *)writeFromLocalFile:(NSString *)path source:(NSString *)source expectingVersion:(NSDictionary<NSString *,NSNumber *> *)version
{
    NSString *error = nil;
    if (!version || !wq_write_from_file_if_unchanged(path, source, version, &error))
        return [WQOp fail:[self messageFor:error fallback:@"目标文件身份或内容已变化，已取消恢复"]];
    return [WQOp ok:nil];
}

- (WQOp *)createFromLocalFile:(NSString *)path source:(NSString *)source
{
    NSString *error = nil;
    if (!wq_create_file_from(path, source, &error)) {
        return [WQOp fail:[self messageFor:error fallback:@"写回失败"]];
    }
    return [WQOp ok:nil];
}

- (WQOp *)copyToLocalFile:(NSString *)path destination:(NSString *)destination
{
    NSString *error = nil;
    if (!wq_copy_to_local(path, destination, &error)) {
        return [WQOp fail:[self messageFor:error fallback:@"备份失败"]];
    }
    return [WQOp ok:destination];
}

- (WQOp *)deletePath:(NSString *)path
{
    NSString *error = nil;
    if (!wq_delete(path, &error)) {
        return [WQOp fail:[self messageFor:error fallback:@"删不掉"]];
    }
    return [WQOp ok:nil];
}

- (WQOp *)createDirectory:(NSString *)path
{
    NSString *error = nil;
    if (!wq_create_dir(path, &error)) {
        return [WQOp fail:[self messageFor:error fallback:@"建不了文件夹"]];
    }
    return [WQOp ok:nil];
}

- (WQOp *)renamePath:(NSString *)path newName:(NSString *)newName
{
    NSString *error = nil;
    if (!wq_rename(path, newName, &error)) {
        return [WQOp fail:[self messageFor:error fallback:@"改名失败"]];
    }
    return [WQOp ok:nil];
}

- (WQOp *)setImmutable:(BOOL)immutable forPath:(NSString *)path
{
    NSString *error = nil;
    if (!wq_set_immutable(path, immutable, &error)) {
        return [WQOp fail:error.length ? error : @"改不了冻结状态"];
    }
    return [WQOp ok:@(immutable)];
}

- (WQOp *)setMode:(unsigned int)mode forPath:(NSString *)path
{
    NSString *error = nil;
    if (!wq_chmod(path, (mode_t)mode, &error)) {
        return [WQOp fail:error.length ? error : @"改不了权限"];
    }
    return [WQOp ok:@(mode)];
}

- (BOOL)isImmutable:(NSString *)path
{
    return wq_is_immutable(path);
}

- (NSDictionary<NSString *, id> *)purgeStaleBackups:(NSInteger)days
                                           progress:(void (^_Nullable)(unsigned long long, unsigned long long, NSUInteger))progress
{
    return wq_purge_stale_backups_reporting(days, progress);
}

- (WQOp *)md5OfFile:(NSString *)path
{
    NSString *error = nil;
    NSString *digest = wq_md5_of_file(path, &error);
    if (!digest) return [WQOp fail:[self messageFor:error fallback:@"算校验值时读不了这个文件"]];
    return [WQOp ok:digest];
}

- (BOOL)fileExists:(NSString *)path
{
    struct stat st;
    return path.length > 0 && wq_stat(path, &st);
}

- (BOOL)isDirectory:(NSString *)path
{
    struct stat st;
    return path.length > 0 && wq_stat(path, &st) && S_ISDIR(st.st_mode);
}

@end


@implementation MCMRetainedLease

+ (instancetype)leaseForClass:(uint64_t)cls
                    identifier:(NSString *)identifier
                         group:(BOOL)group
                         error:(NSString **)error {
    MCMAPI *api = MCMSharedAPI();
    if (!MCMBridgeAvailable() || !MCMSafeIdentifier(identifier)) {
        if (error) *error = @"MCM unavailable or identifier contains unsupported characters";
        return nil;
    }

    void *query = api->queryCreate();
    if (!query) {
        if (error) *error = @"query create failed";
        return nil;
    }

    api->querySetClass(query, cls);
    xpc_object_t value = xpc_string_create(identifier.UTF8String);
    if (group) api->querySetGroupIdentifiers(query, value);
    else api->querySetIdentifiers(query, value);
#if !OS_OBJECT_USE_OBJC
    xpc_release(value);
#endif
    api->querySetFlags(query, 0x900000000ULL);
    if (api->querySetPart) api->querySetPart(query, 0);

    void *result = api->queryGetSingle(query);
    if (!result) {
        void *queryError = api->queryGetLastError ? api->queryGetLastError(query) : NULL;
        int posix = queryError && api->errorGetPOSIX ? api->errorGetPOSIX(queryError) : 0;
        const char *message = queryError && api->errorGetMessage
            ? api->errorGetMessage(queryError) : NULL;
        if (error) *error = [NSString stringWithFormat:@"lookup denied posix=%d message=%s",
            posix, message ?: "unknown"];
        api->queryFree(query);
        return nil;
    }

    const char *rawPath = api->objectGetPath(result);
    NSString *rootPath = rawPath ? [NSString stringWithUTF8String:rawPath] : nil;
    if (rootPath.length == 0 || !rootPath.isAbsolutePath) {
        if (error) *error = @"MCM returned no absolute container path";
        api->queryFree(query);
        return nil;
    }
    if ([rootPath isEqualToString:@"/var"] || [rootPath hasPrefix:@"/var/"])
        rootPath = [@"/private" stringByAppendingString:rootPath];

    MCMRetainedLease *lease = [MCMRetainedLease new];
    lease->_query = query;
    lease.rootPath = rootPath;
    return lease;
}

- (BOOL)activate:(NSString **)error {
    if (self.activated) return YES;
    if (!_query) {
        if (error) *error = @"lease invalidated";
        return NO;
    }

    MCMAPI *api = MCMSharedAPI();
    void *result = api->queryGetSingle(_query);
    _activation = result ? api->objectCopy(result) : NULL;
    char *token = _activation ? api->objectCopyToken(_activation) : NULL;
    BOOL tokenPresent = token && token[0] != '\0';
    free(token);
    self.activated = tokenPresent && api->objectActivate(_activation, false);
    if (!self.activated && error) {
        *error = tokenPresent
            ? @"sandbox extension activation failed"
            : @"MCM object contained no sandbox token";
    }
    return self.activated;
}

- (void)dealloc {
    MCMAPI *api = MCMSharedAPI();
    if (_activation) api->objectFree(_activation);
    if (_query) api->queryFree(_query);
}

@end
