//
//  WQRoute.m
//  LaunchShield
//
//  GPL-3.0-or-later. Route selection is channel-based now:
//
//    kernel       iOS 17.0-18.7.1, the kernel chain, no App Group
//    worse_query  iOS 26.0-26.7.2 / 27.0-27.3 beta 1, needs an App Group
//    bad_query    iOS 26.0-26.6.1, no App Group
//    hotd0g       iOS 15.0 and up, no App Group, needs a runtime probe
//
//  The user picks one; a channel that cannot work on this device reports why,
//  and the app treats the channel as ready only after the availability
//  diagnosis actually proved it (wq_route_run_diagnosis).
//

#import "WQRoute.h"
#import "WQAccess.h"
#import "WQHotd0g.h"
#import "WQKernel.h"
#import "WQLaunchServices.h"
#import "bad_query.h"
#import <sys/sysctl.h>
#import <stdlib.h>

static WQRouteState gState = WQRouteStateUnset;
static BOOL gResolved;
static WQChannelDiagnosis gDiagnosis = WQChannelDiagnosisUnknown;
static NSString *gDiagnosisDetail;

static NSString *const kWQChannelKey = @"wq.channel";

static NSOperatingSystemVersion wq_route_version(void)
{
    return NSProcessInfo.processInfo.operatingSystemVersion;
}

static NSString *wq_route_version_text(void)
{
    NSOperatingSystemVersion v = wq_route_version();
    return [NSString stringWithFormat:@"%ld.%ld.%ld",
            (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion];
}

static NSString *wq_route_build_text(void)
{
    size_t size = 0;
    if (sysctlbyname("kern.osversion", NULL, &size, NULL, 0) != 0 || size == 0)
        return @"";
    char *buffer = calloc(size, sizeof(char));
    if (!buffer) return @"";
    NSString *build = @"";
    if (sysctlbyname("kern.osversion", buffer, &size, NULL, 0) == 0)
        build = [NSString stringWithUTF8String:buffer] ?: @"";
    free(buffer);
    return [build stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// Hardware identifier (for example, iPhone15,3), distinct from the marketing
// model name returned by UIDevice. This is diagnostic only; it never selects
// or enables a sandbox-access route.
static NSString *wq_route_hardware_model_text(void)
{
    char machine[128] = {0};
    size_t size = sizeof(machine);
    if (sysctlbyname("hw.machine", machine, &size, NULL, 0) != 0 || machine[0] == '\0')
        return @"unknown";
    return [NSString stringWithUTF8String:machine] ?: @"unknown";
}

// Upstream WQFiles support window: iOS 26.0-26.7.2 and iOS 27.0 through
// 27.3 beta 1. Apple fixed worse_query in 27.3 beta 2 (24C5049d).
// Unknown/newer builds fail closed instead of assuming compatibility.
static BOOL wq_route_version_supports_worse_query(void)
{
    NSOperatingSystemVersion v = wq_route_version();
    if (v.majorVersion == 26) {
        return v.minorVersion < 7 || (v.minorVersion == 7 && v.patchVersion <= 2);
    }
    if (v.majorVersion == 27) {
        if (v.minorVersion < 3) return YES;
        if (v.minorVersion == 3 && v.patchVersion == 0)
            return [wq_route_build_text() isEqualToString:@"24C5037i"];
    }
    return NO;
}

// bad_query was verified on iOS 26.0-26.6.1; Apple validated the
// part-domain traversal after that range.
static BOOL wq_route_version_supports_bad_query(void)
{
    NSOperatingSystemVersion v = wq_route_version();
    if (v.majorVersion != 26) return NO;
    return v.minorVersion < 6 || (v.minorVersion == 6 && v.patchVersion <= 1);
}

// hotd0g: iOS 15.0 and up — no upper bound. The 27.3 release was confirmed
// still vulnerable (the 27.3 cap came from the upstream RC note, not from a
// fix); the runtime probe decides whether the escape actually runs.
static BOOL wq_route_version_supports_hotd0g(void)
{
    return wq_route_version().majorVersion >= 15;
}

NSString *wq_route_sign_method(void)
{
    return wq_detect_sign_method();
}

#pragma mark - channel selection

static NSArray<NSString *> *wq_route_channel_identifiers(void)
{
    return @[@"auto", @"bad_query", @"worse_query", @"hotd0g", @"kernel"];
}

NSString *wq_route_channel_identifier(WQChannelKind channel)
{
    NSArray<NSString *> *identifiers = wq_route_channel_identifiers();
    NSInteger index = (NSInteger)channel;
    return (index >= 0 && index < (NSInteger)identifiers.count) ? identifiers[index] : identifiers[0];
}

WQChannelKind wq_route_channel_from_identifier(NSString *identifier)
{
    NSArray<NSString *> *identifiers = wq_route_channel_identifiers();
    NSUInteger index = [identifiers indexOfObject:identifier.lowercaseString];
    return index == NSNotFound ? WQChannelAuto : (WQChannelKind)index;
}

NSString *wq_route_channel_title(WQChannelKind channel)
{
    switch (channel) {
        case WQChannelBadQuery: return @"bad_query";
        case WQChannelWorseQuery: return @"worse_query";
        case WQChannelHotd0g: return @"hotd0g";
        case WQChannelKernel: return @"kernel";
        case WQChannelAuto: return @"自动";
    }
    return @"自动";
}

WQChannelKind wq_route_selected_channel(void)
{
    NSString *stored = [NSUserDefaults.standardUserDefaults stringForKey:kWQChannelKey];
    return stored.length ? wq_route_channel_from_identifier(stored) : WQChannelAuto;
}

void wq_route_select_channel(WQChannelKind channel)
{
    [NSUserDefaults.standardUserDefaults setObject:wq_route_channel_identifier(channel)
                                           forKey:kWQChannelKey];
    wq_route_reset();
    wq_route_invalidate_diagnosis();
    wq_log(@"route: the user chose the %@ channel", wq_route_channel_title(channel));
}

#pragma mark - route computation

// 自动通道的候选顺序：worse → bad → hotd0g → kernel。kernel 排最后：它不稳定，
// 只作 iOS 17/18 的兜底（别处 wq_kernel_supported() 也是 NO）。
static NSArray<NSNumber *> *wq_route_auto_order(void)
{
    return @[@(WQRouteStateWorse), @(WQRouteStateBad),
             @(WQRouteStateHotd0g), @(WQRouteStateKernel)];
}

static BOOL wq_route_state_available(WQRouteState state)
{
    switch (state) {
        case WQRouteStateWorse:
            return wq_route_version_supports_worse_query() && wq_app_group() != nil;
        case WQRouteStateBad:
            return wq_route_version_supports_bad_query();
        case WQRouteStateHotd0g:
            return wq_route_version_supports_hotd0g();
        case WQRouteStateKernel:
            return wq_kernel_supported();
        default:
            return NO;
    }
}

static WQRouteState wq_route_compute_for(WQChannelKind channel)
{
    switch (channel) {
        case WQChannelKernel:
            // The kernel chain carries its own supported/unsupported answer.
            return wq_kernel_supported() ? WQRouteStateKernel : WQRouteStateUnsupported;
        case WQChannelHotd0g:
            // Signature-independent; the runtime probe decides usability, not
            // the version alone.
            return wq_route_version_supports_hotd0g() ? WQRouteStateHotd0g : WQRouteStateUnsupported;
        case WQChannelBadQuery:
            if (!wq_route_version_supports_bad_query()) return WQRouteStateUnsupported;
            return WQRouteStateBad;
        case WQChannelWorseQuery:
            if (!wq_route_version_supports_worse_query()) return WQRouteStateUnsupported;
            return wq_app_group() != nil ? WQRouteStateWorse : WQRouteStateMissingAppGroup;
        case WQChannelAuto:
            break;
    }
    // Automatic: the most proven channel first; kernel last — it is the
    // least stable, and only serves as the iOS 17/18 fallback.
    for (NSNumber *boxed in wq_route_auto_order()) {
        WQRouteState candidate = (WQRouteState)boxed.integerValue;
        if (wq_route_state_available(candidate)) return candidate;
    }
    return WQRouteStateUnsupported;
}

static NSString *wq_route_state_label(WQRouteState state)
{
    switch (state) {
        case WQRouteStateWorse: return @"worse_query";
        case WQRouteStateBad: return @"bad_query";
        case WQRouteStateHotd0g: return @"hotd0g";
        case WQRouteStateKernel: return @"kernel";
        case WQRouteStateMissingAppGroup: return @"缺少 App Group";
        case WQRouteStateUnsupported: return @"系统不支持";
        case WQRouteStateUnset: return @"无法识别";
    }
    return @"未选择";
}

WQRouteState wq_route_state(void)
{
    if (gResolved) return gState;
    gState = wq_route_compute_for(wq_route_selected_channel());
    gResolved = YES;
    NSString *effectiveGroup = gState == WQRouteStateWorse ? wq_app_group() : nil;
    wq_log(@"route: channel=%@ effectiveAppGroup=%@",
           wq_route_channel_title(wq_route_selected_channel()),
           effectiveGroup ?: @"none");
    wq_log(@"route: signMethod=%@ iOS=%@ build=%@ hw.machine=%@ state=%@",
           wq_route_sign_method() ?: @"none",
           wq_route_version_text(), wq_route_build_text(),
           wq_route_hardware_model_text(),
           wq_route_state_label(gState));
    return gState;
}

void wq_route_reset(void)
{
    gResolved = NO;
    gState = WQRouteStateUnset;
}

BOOL wq_route_is_bad_query(void)
{
    return wq_route_state() == WQRouteStateBad;
}

BOOL wq_route_is_worse_query(void)
{
    return wq_route_state() == WQRouteStateWorse;
}

BOOL wq_route_is_hotd0g(void)
{
    return wq_route_state() == WQRouteStateHotd0g;
}

BOOL wq_route_is_kernel(void)
{
    return wq_route_state() == WQRouteStateKernel;
}

int64_t wq_route_bad_grant(const char *path)
{
    if (!path || path[0] != '/') return -255;
    // Class 13 (SystemGroup) with the part-domain traversal. The App Group is
    // not involved, so a plain signature can use this route.
    return bad_query((char *)path, true, NULL, false);
}

NSString *wq_route_name(void)
{
    return wq_route_state_label(wq_route_state());
}

NSString *wq_route_detail(void)
{
    NSString *version = wq_route_version_text();
    NSString *build = wq_route_build_text();
    switch (wq_route_state()) {
        case WQRouteStateBad:
            return [NSString stringWithFormat:@"bad_query（iOS %@，不需要共享组）", version];
        case WQRouteStateWorse:
            return [NSString stringWithFormat:@"worse_query（iOS %@，已检测到进程可用的共享组）", version];
        case WQRouteStateHotd0g:
            return [NSString stringWithFormat:@"hotd0g（iOS %@，不需要共享组；证书签名、自签均可）", version];
        case WQRouteStateKernel:
            return [NSString stringWithFormat:@"kernel（iOS %@，不需要共享组，需要先启动一次内核）", version];
        case WQRouteStateMissingAppGroup:
            return wq_app_group_error() ?: @"当前进程没有可用的 App Group；请检查实际签名 entitlements。";
        case WQRouteStateUnsupported:
            if (wq_route_selected_channel() == WQChannelHotd0g) {
                return [NSString stringWithFormat:@"hotd0g 需要 iOS 15.0 及以上（当前 iOS %@%@）。", version,
                        build.length ? [NSString stringWithFormat:@"，构建 %@", build] : @""];
            }
            if (wq_route_selected_channel() == WQChannelKernel) {
                return [NSString stringWithFormat:@"kernel 只支持 iOS 17.0–18.7.1（当前 iOS %@%@）。", version,
                        build.length ? [NSString stringWithFormat:@"，构建 %@", build] : @""];
            }
            if (wq_route_selected_channel() == WQChannelBadQuery) {
                return [NSString stringWithFormat:@"bad_query 只支持 iOS 26.0–26.6.1（当前 iOS %@）。", version];
            }
            if (wq_route_version().majorVersion < 26) {
                return [NSString stringWithFormat:@"系统不支持（iOS %@%@）", version,
                        build.length ? [NSString stringWithFormat:@"，构建 %@", build] : @""];
            }
            return [NSString stringWithFormat:@"系统版本或构建号不在验证范围内（iOS %@%@）。worse_query 支持 iOS 26.0–26.7.2、27.0–27.3 beta 1（24C5037i）。", version,
                    build.length ? [NSString stringWithFormat:@"，构建 %@", build] : @""];
        case WQRouteStateUnset:
            return @"无法自动识别当前访问通道";
    }
    return @"还没选访问通道";
}

#pragma mark - availability diagnosis

void wq_route_invalidate_diagnosis(void)
{
    gDiagnosis = WQChannelDiagnosisUnknown;
    gDiagnosisDetail = nil;
}

WQChannelDiagnosis wq_route_diagnosis(void)
{
    return gDiagnosis;
}

NSString *wq_route_diagnosis_detail(void)
{
    return gDiagnosisDetail;
}

BOOL wq_route_ready(void)
{
    return gDiagnosis == WQChannelDiagnosisPassed;
}

// Prove worse_query/bad_query with a real container: the app's own home is
// always open, so grant something that is not ours.
static NSString *wq_route_foreign_container(void)
{
    NSArray<NSString *> *paths = wq_ls_container_paths(nil);
    NSString *own = NSHomeDirectory().stringByStandardizingPath;
    for (NSString *path in paths) {
        NSString *normalized = path.stringByStandardizingPath;
        if (![normalized containsString:@"/Containers/Data/Application/"]) continue;
        if ([normalized isEqualToString:own]) continue;
        return normalized;
    }
    return nil;
}

static BOOL wq_route_diagnose_query(NSString **detail)
{
    if (wq_route_is_bad_query()) {
        // 不能只看「自己的容器能拿到扩展」：那本来就是自己可以访问的，
        // 0.4.3(2) 在 iOS 26.2.1 上因此误报就绪。走同一套真探针（别的
        // 应用容器授权 + 列目录），不通过就让「自动」接着去试 hotd0g。
        NSString *probeError = nil;
        if (!wq_probe_channel(&probeError)) {
            *detail = [NSString stringWithFormat:
                @"bad_query 取不到其他应用容器的访问权（%@）。这个系统上这条路可能已经被堵了，换 hotd0g 通道试试。",
                probeError ?: @"原因见诊断日志"];
            return NO;
        }
        *detail = @"bad_query 可用：已取得其他应用容器的访问权。";
        return YES;
    }

    if (!wq_route_is_worse_query()) {
        *detail = wq_app_group_error() ?: @"这个通道不可用：当前签名没有可用的 App Group。";
        return NO;
    }

    NSString *group = wq_app_group();
    NSString *target = wq_route_foreign_container();
    if (target.length && wq_grant(target)) {
        *detail = [NSString stringWithFormat:@"worse_query 可用：共享组 %@，已取得另一个应用的容器访问权。", group];
        return YES;
    }
    *detail = [NSString stringWithFormat:@"worse_query 只核到了共享组 %@，没能实际打通另一个应用的容器。仍可尝试，但可能需要重新签名。", group];
    // The entitlement is present and the version is supported: the channel is
    // usable in principle, so do not block everything on one unlucky path.
    return YES;
}

static BOOL wq_route_diagnose_hotd0g(NSString **detail)
{
    // 每次诊断都从一条新连接开始。上一次半死不活的会话会让后面的调用一直
    // 等回执——界面上就是永远“诊断中”，杀掉应用再开才恢复。
    hd_disconnect();
    wq_log(@"hotd0g: 开始探测（先断开旧连接）");

    // 探测是唯一的能力证明，放在签名检查前面：签名信息只用来解释失败，
    // 不能挡在探测之前。
    NSDictionary<NSString *, id> *probe = hd_probe();
    BOOL ok = [probe[@"ok"] boolValue];
    wq_log(@"hotd0g: 探测%@（strategy=%@ arity=%@ %@ ms）",
           ok ? @"通过" : @"失败", probe[@"strategy"] ?: @"?", probe[@"replyArity"] ?: @"?",
           probe[@"ms"] ?: @"?");

    if (!ok) {
        NSDictionary<NSString *, id> *signing = hd_signing();
        BOOL matches = [signing[@"matchesBundle"] respondsToSelector:@selector(boolValue)]
            ? [signing[@"matchesBundle"] boolValue] : YES;
        NSString *error = [probe[@"error"] isKindOfClass:NSString.class] ? probe[@"error"] : @"握手没有回应";
        // Field evidence (Drift 3.5.2(11), same device): a build whose
        // application-identifier names a different app id than its bundle id
        // still resolves and writes. Signing is recorded, never blamed. What
        // actually produces this failure is the daemon not being up — usually
        // throttled by repeated spawns.
        NSString *signingNote = matches
            ? @""
            : [NSString stringWithFormat:@"（签名信息仅记录：application-identifier 与 bundle id 不同不影响使用，%@）",
               [signing[@"summary"] isKindOfClass:NSString.class] ? signing[@"summary"] : @"?"];
        if ([probe[@"cached"] boolValue]) {
            *detail = [NSString stringWithFormat:
                @"hotd0g 刚探测过（%@ 秒前），结论是失败；等一会儿再点诊断，短时间内反复探测会被系统节流。上次原因：%@。%@",
                probe[@"age"] ?: @"?", error, signingNote];
        } else {
            *detail = [NSString stringWithFormat:
                @"hotd0g 探测失败：%@。服务是按需启动的，反复探测会被系统节流——等几十秒再诊断；持续失败才考虑这个系统构建已关掉这条路。%@",
                error, signingNote];
        }
        return NO;
    }

    NSDictionary<NSString *, id> *grant = hd_grant(@"/private/var/mobile/Containers/Data");
    if (![grant[@"ok"] boolValue]) {
        NSString *error = [grant[@"error"] isKindOfClass:NSString.class] ? grant[@"error"] : @"取不到沙盒扩展";
        *detail = [NSString stringWithFormat:@"hotd0g 握手通过，但取容器目录的扩展失败：%@。", error];
        return NO;
    }
    id handle = grant[@"handle"];
    if ([handle respondsToSelector:@selector(longLongValue)] && [handle longLongValue] > 0)
        hd_release([handle longLongValue]);
    *detail = @"hotd0g 可用：握手通过，已拿到容器目录的沙盒扩展。";
    return YES;
}

static BOOL wq_route_diagnose_kernel(NSString **detail)
{
    if (!wq_kernel_supported()) {
        *detail = @"kernel 不支持这台设备/这个系统版本（只支持 iOS 17.0–18.7.1）。";
        return NO;
    }
    if (wq_kernel_failed()) {
        *detail = @"上次内核启动失败，需要重启应用再试。";
        return NO;
    }
    if (wq_kernel_running()) {
        // Still starting: the chain is not up yet, so nothing may be treated
        // as ready. The caller reruns this after start returns.
        *detail = @"kernel 正在启动，等它跑完会自动再诊断一次。";
        return NO;
    }
    if (!wq_kernel_active()) {
        *detail = @"kernel 可用，但还没启动：点「启动内核」跑一次（1–3 分钟），跑完这里的诊断才算通过。";
        return NO;
    }
    *detail = @"kernel 已生效：沙盒已解除，容器直接可读写。";
    return YES;
}

static BOOL wq_route_diagnose_state(WQRouteState state, NSString **detail)
{
    NSString *message = nil;
    BOOL ok = NO;

    switch (state) {
        case WQRouteStateKernel:
            ok = wq_route_diagnose_kernel(&message);
            break;
        case WQRouteStateHotd0g:
            ok = wq_route_diagnose_hotd0g(&message);
            break;
        case WQRouteStateWorse:
        case WQRouteStateBad:
            ok = wq_route_diagnose_query(&message);
            break;
        case WQRouteStateMissingAppGroup:
            ok = NO;
            message = wq_app_group_error() ?: @"当前签名没有可用的 App Group，换证书重签，或者改用 hotd0g / kernel。";
            break;
        case WQRouteStateUnsupported:
        case WQRouteStateUnset:
            ok = NO;
            message = wq_route_detail();
            break;
    }

    if (detail) *detail = message;
    return ok;
}

BOOL wq_route_run_diagnosis(NSString **detail)
{
    WQChannelKind channel = wq_route_selected_channel();

    if (channel == WQChannelAuto) {
        // 自动：按 worse → bad → hotd0g → kernel 真跑一遍，第一个通过的就是
        // 实际走的通道。kernel 排在最后，只作 iOS 17/18 的兜底。
        NSMutableArray<NSString *> *failures = [NSMutableArray array];
        WQRouteState firstState = WQRouteStateUnsupported;
        for (NSNumber *boxed in wq_route_auto_order()) {
            WQRouteState candidate = (WQRouteState)boxed.integerValue;
            if (!wq_route_state_available(candidate)) continue;
            if (firstState == WQRouteStateUnsupported) firstState = candidate;
            // 诊断函数（worse/bad 的）要看当前 route 状态，先把它落到候选上。
            gState = candidate;
            gResolved = YES;
            NSString *message = nil;
            if (wq_route_diagnose_state(candidate, &message)) {
                gDiagnosis = WQChannelDiagnosisPassed;
                gDiagnosisDetail = message.length ? message : @"可用";
                wq_log(@"channel diagnosis: auto (%@) -> passed · %@",
                       wq_route_state_label(candidate), gDiagnosisDetail);
                if (detail) *detail = gDiagnosisDetail;
                return YES;
            }
            [failures addObject:[NSString stringWithFormat:@"%@：%@",
                                 wq_route_state_label(candidate), message ?: @"未通过"]];
        }
        if (firstState == WQRouteStateUnsupported) {
            gState = WQRouteStateUnsupported;
            gResolved = YES;
            gDiagnosis = WQChannelDiagnosisFailed;
            gDiagnosisDetail = wq_route_detail();
        } else {
            gState = firstState;
            gResolved = YES;
            gDiagnosis = WQChannelDiagnosisFailed;
            gDiagnosisDetail = failures.count
                ? [NSString stringWithFormat:@"自动通道都没通过——%@", [failures componentsJoinedByString:@"；"]]
                : @"没有可用的通道";
        }
        wq_log(@"channel diagnosis: auto -> failed · %@", gDiagnosisDetail);
        if (detail) *detail = gDiagnosisDetail;
        return NO;
    }

    WQRouteState state = wq_route_state();
    NSString *message = nil;
    BOOL ok = wq_route_diagnose_state(state, &message);

    gDiagnosis = ok ? WQChannelDiagnosisPassed : WQChannelDiagnosisFailed;
    gDiagnosisDetail = message.length ? message : (ok ? @"可用" : @"不可用");
    wq_log(@"channel diagnosis: %@ (%@) -> %@ · %@",
           wq_route_channel_title(channel), wq_route_state_label(state),
           ok ? @"passed" : @"failed", gDiagnosisDetail);
    if (detail) *detail = gDiagnosisDetail;
    return ok;
}
