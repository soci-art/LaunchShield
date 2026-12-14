//
//  WQRoute.h
//  LaunchShield
//
//  Picks the sandbox-grant backend. Four backends exist now:
//
//    worse_query  iOS 26.0-26.7.2 / 27.0-27.3 beta 1, needs a usable App Group
//    bad_query    iOS 26.0-26.6.1, no App Group needed
//    hotd0g       iOS 15.0 and up, no App Group needed, needs a runtime probe.
//                 How the build is signed is recorded in the log for diagnosis;
//                 a bundle id that differs from the certificate's App ID is not
//                 a precondition — the 3.5.2(11) field run worked that way.
//    kernel       iOS 17.0-18.7.1, no App Group, has to be started once
//
//  The user picks a channel from the UI; anything the resolved channel cannot
//  do is reported by the availability diagnosis instead of guessed at launch.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// The channel the user can choose from the channel card.
typedef NS_ENUM(NSInteger, WQChannelKind) {
    /// Pick whatever works: kernel, then worse_query, then hotd0g.
    WQChannelAuto = 0,
    WQChannelBadQuery,
    WQChannelWorseQuery,
    WQChannelHotd0g,
    WQChannelKernel,
};

/// The route selected for the chosen channel.
typedef NS_ENUM(NSInteger, WQRouteState) {
    /// Route not resolved yet: the channel stays closed.
    WQRouteStateUnset = 0,
    /// worse_query: the process has any usable App Group entitlement.
    WQRouteStateWorse,
    /// bad_query: no usable App Group, on iOS 26.0-26.6.1.
    WQRouteStateBad,
    /// hotd0g: the VoiceShortcuts bookmark escape.
    WQRouteStateHotd0g,
    /// kernel: iOS 17.0-18.7.1, the kernel chain.
    WQRouteStateKernel,
    /// No usable App Group entitlement where bad_query is not supported.
    WQRouteStateMissingAppGroup,
    /// The system version is outside the chosen channel's range.
    WQRouteStateUnsupported,
};

/// How the last availability diagnosis went.
typedef NS_ENUM(NSInteger, WQChannelDiagnosis) {
    WQChannelDiagnosisUnknown = 0,
    WQChannelDiagnosisPassed,
    WQChannelDiagnosisFailed,
};

/// Automatically detected signing mode: @"free" or @"cert".
NSString *wq_route_sign_method(void);

/// Channel the user picked (persisted). Defaults to WQChannelAuto.
WQChannelKind wq_route_selected_channel(void);

/// Store a new choice, drop the cached route and the cached diagnosis, and
/// let the next query recompute everything. The caller then runs the
/// availability diagnosis before treating the channel as ready.
void wq_route_select_channel(WQChannelKind channel);

/// Channel <-> stable identifier ("bad_query", "worse_query", "hotd0g",
/// "kernel", "auto") and a short Chinese title for the UI.
NSString *wq_route_channel_identifier(WQChannelKind channel);
NSString *wq_route_channel_title(WQChannelKind channel);
WQChannelKind wq_route_channel_from_identifier(NSString *identifier);

/// Current route for the selected channel. Resolved once, then cached until
/// wq_route_select_channel() or wq_route_reset().
WQRouteState wq_route_state(void);

/// Forgets the resolved route so the next query recomputes it.
void wq_route_reset(void);

/// YES only when the current state is bad_query.
BOOL wq_route_is_bad_query(void);

/// YES only when the current state is worse_query.
BOOL wq_route_is_worse_query(void);

/// YES only when the current state is the hotd0g escape.
BOOL wq_route_is_hotd0g(void);

/// YES only when the current state is the kernel chain.
BOOL wq_route_is_kernel(void);

/// One bad_query grant for an absolute path (create=YES: no lstat first).
/// Returns a sandbox extension handle, or a negative error code.
int64_t wq_route_bad_grant(const char *path);

/// "bad_query" / "worse_query" / "hotd0g" / "kernel"; a short Chinese label
/// when there is no route.
NSString *wq_route_name(void);

/// Chinese one-liner for the UI, with the detected system version.
NSString *wq_route_detail(void);

/// Run the availability diagnosis for the selected channel right now and cache
/// the answer. Synchronous and possibly slow (a few hundred milliseconds for
/// hotd0g, a container enumeration for the query channels): call it off the
/// main thread, then read wq_route_ready().
///
/// `detail` receives a Chinese sentence describing what was actually proven,
/// or why it failed.
BOOL wq_route_run_diagnosis(NSString *_Nullable *_Nullable detail);

/// Last diagnosis result; Unknown until the user (or the launch path) ran one.
WQChannelDiagnosis wq_route_diagnosis(void);
NSString *_Nullable wq_route_diagnosis_detail(void);

/// Drop the cached diagnosis: the next wq_route_ready() is NO until a new run.
void wq_route_invalidate_diagnosis(void);

/// YES only when the selected channel passed its diagnosis. Everything the app
/// does to other apps' containers is gated on this.
BOOL wq_route_ready(void);

NS_ASSUME_NONNULL_END
