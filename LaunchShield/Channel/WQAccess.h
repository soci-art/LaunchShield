//
//  WQAccess.h
//  WQ Files
//
//  File access outside the sandbox through the worse_query technique by
//  Taj C (forcequit), https://github.com/forcequitOS/worse_query,
//  GPL-3.0-or-later. This reimplementation is GPL-3.0-or-later as well.
//

#import <Foundation/Foundation.h>
#import <sys/stat.h>

NS_ASSUME_NONNULL_BEGIN

// Log shared with the UI.
void wq_log(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
// printf 的替身：内核通道那几个 C 源文件用 `#define printf wq_kernel_printf`
// 把它们的诊断输出同时写进应用日志（控制台输出照旧）。声明必须放在这里，
// 那五个文件都 include 本头。
int wq_kernel_printf(const char *format, ...) __attribute__((format(printf, 1, 2)));
// Recent kernel-panic reports on this device, newest first, one line each;
// nil when there are none. Needs the sandbox gone to read the report folders,
// so it only answers once the kernel channel is up.
NSString *_Nullable wq_recent_panic_summary(void);
NSString *wq_log_text(void);

// Detects signing mode from the app's embedded provisioning profile.
// A profile-provisioned App Group indicates certificate signing; without one,
// the install is treated as free Apple ID signing (including SideStore / LiveContainer).
NSString *wq_detect_sign_method(void);

// Picks a group actually exposed to this process. SecTask is authoritative;
// when it returns no application-groups value, the signed Mach-O entitlements
// are inspected as Erosion-CN does. The embedded profile is diagnostic only.
// Each candidate is checked by opening its container and Library directory.
NSString *_Nullable wq_app_group(void);
// Chinese explanation for the user when wq_app_group() is nil; nil otherwise.
NSString *_Nullable wq_app_group_error(void);
// Legacy diagnostic helper for identifying a host-provided group. Route
// selection does not depend on this distinction: any usable group exposed to
// the current process can be used by worse_query, including Personal Team
// signatures where SideStore supplies the group entitlement.
NSString *_Nullable wq_borrowed_group(void);

// Asks for a sandbox extension covering path (once per path). Returns YES
// when one is held for it.
BOOL wq_grant(NSString *path);
// Real, read-only active-route probe against the app-data container root.
// It obtains a grant and verifies that the directory can actually be listed.
BOOL wq_probe_channel(NSString *_Nullable *_Nullable errorText);
// Repairs the token cache (App Group Library/Caches) when another app sharing
// the App Group, or an interrupted run, left it in a state token requests
// refuse. Renames, never deletes. Logs what it did.
BOOL wq_reset_access_cache(NSString *_Nullable *_Nullable errorText);

// Second-phase locking. chmod changes the mode; the immutable flag uses
// chflags(UF_IMMUTABLE), which survives a rename and makes the file
// unwritable and undeletable until it is cleared again.
BOOL wq_chmod(NSString *path, mode_t mode, NSString *_Nullable *_Nullable errorText);
BOOL wq_set_immutable(NSString *path, BOOL immutable, NSString *_Nullable *_Nullable errorText);
BOOL wq_is_immutable(NSString *path);

// Containers the container manager knows for one class (2 = app data,
// 5 = extension data, 7 = app group). Each item has "identifier" and "path".
// Listing needs no sandbox token; opening a container still needs wq_grant.
NSArray<NSDictionary<NSString *, NSString *> *> *_Nullable wq_list_containers(uint64_t containerClass);

// Directory listing; asks for access when the plain call is refused. On
// failure errno holds the reason (EACCES/EPERM for a refusal).
NSArray<NSString *> *_Nullable wq_list(NSString *dir, NSString *_Nullable *_Nullable errorText);

/// One readdir pass on an opened (and granted) folder: every entry with its
/// stat, so the browser needs a single grant per directory instead of one per
/// file. Keys: name, directory, symlink, size, modified, immutable, mode.
NSArray<NSDictionary<NSString *, id> *> *_Nullable wq_list_detailed(NSString *dir,
                                                                  NSString *_Nullable *_Nullable errorText);

/// Deep-scan bulk walk: recurse a whole subtree in one pass (no symlink
/// following) and return every file as a row with keys path, size,
/// modified. Directories whose lowercase name is in skipDirNames, or
/// contains one of skipDirSubstrings, are pruned whole; when
/// skipFirstLevelAccountDirs is set, first-level directories named like
/// chat-app account folders (all digits, >= 5 chars, or a hex string
/// >= 24 chars) are pruned whole too — the caller guarantees every file
/// under a pruned directory would be classified the same as the
/// directory itself, so pruning changes speed, not results.
/// maxVisited bounds the total entries seen (files + directories);
/// progress (may be NULL) reports the running visited count.
typedef void (^WQWalkProgress)(NSInteger visited);
NSArray<NSDictionary<NSString *, id> *> *_Nullable wq_walk_files(NSString *root,
                                                                  NSInteger maxVisited,
                                                                  NSSet<NSString *> *_Nullable skipDirNames,
                                                                  NSArray<NSString *> *_Nullable skipDirSubstrings,
                                                                  BOOL skipFirstLevelAccountDirs,
                                                                  WQWalkProgress _Nullable progress,
                                                                  NSString *_Nullable *_Nullable errorText);

// Reads a whole file (up to maxBytes; 0 = no limit).
NSData *_Nullable wq_read(NSString *path, NSUInteger maxBytes, NSString *_Nullable *_Nullable errorText);

// A file's identity, size and change timestamps, for optimistic concurrency.
NSDictionary<NSString *, NSNumber *> *_Nullable wq_file_version(NSString *path);

// Overwrites a file in place (same inode, owner and xattrs). The previous
// contents are backed up first, and a failed write attempts to roll back.
// Mutation/backup/rollback use one verified regular-file descriptor and an
// advisory lock where supported. The _if_unchanged forms reject a stale expected
// version before mutation; nil keeps the legacy unconditional behavior. This is
// not an atomic transaction against uncooperative external writers or crashes.
// Backup-storage files cannot be overwritten/deleted through these generic APIs.
BOOL wq_write(NSString *path, NSData *data, NSString *_Nullable *_Nullable errorText);
BOOL wq_write_if_unchanged(NSString *path, NSData *data, NSDictionary<NSString *, NSNumber *> *_Nullable expected,
                           NSString *_Nullable *_Nullable errorText);
// 清零专用截断：不做原生写前快照、不逐文件 fsync（调用方已备份）。
BOOL wq_truncate_if_unchanged_without_backup(NSString *path, NSDictionary<NSString *, NSNumber *> *_Nullable expected,
                                             NSString *_Nullable *_Nullable errorText);
// 极速模式：校验 + 截断 + 冻结一次完成。
BOOL wq_clear_and_freeze_if_unchanged(NSString *path, NSDictionary<NSString *, NSNumber *> *_Nullable expected,
                                      NSString *_Nullable *_Nullable errorText);
// Verifies saved bytes against the intended contents while the descriptor stays
// locked, returning that descriptor's version (never a later pathname sample).
// The returned snapshot still detects later external changes on the next save.
BOOL wq_write_if_unchanged_get_version(NSString *path, NSData *data,
    NSDictionary<NSString *, NSNumber *> *_Nullable expected,
    NSDictionary<NSString *, NSNumber *> *_Nullable *_Nullable savedVersion,
    NSString *_Nullable *_Nullable errorText);

// Same as wq_write / wq_create_file, but streamed from a local file (for large
// files; nothing is held in memory). A failed create leaves no partial file.
BOOL wq_write_from_file(NSString *path, NSString *source, NSString *_Nullable *_Nullable errorText);
// As wq_write_from_file; *backupUnit gets the backup folder (Backups/<stamp>)
// holding the previous contents, so a caller may remove it after success.
BOOL wq_write_from_file_if_unchanged(NSString *path, NSString *source,
                                     NSDictionary<NSString *, NSNumber *> *expected,
                                     NSString *_Nullable *_Nullable errorText);
BOOL wq_write_from_file_with_backup(NSString *path, NSString *source, NSString *_Nullable *_Nullable backupUnit,
                                    NSString *_Nullable *_Nullable errorText);
// Stores the local file `source` in Backups as the previous version of
// `originalPath` (nothing at `originalPath` is touched), inside the unit
// *backupUnit, or a new unit when *backupUnit is nil. For saves whose correct
// "previous version" is not one file's raw bytes: an SQLite database with its
// -wal checkpointed into it, so restoring the unit loses no committed rows.
BOOL wq_backup_local_copy(NSString *originalPath, NSString *source, NSString *_Nullable *_Nonnull backupUnit,
                          NSString *_Nullable *_Nullable errorText);
BOOL wq_create_file_from(NSString *path, NSString *source, NSString *_Nullable *_Nullable errorText);
// Streams a regular file into a staged local path, then replaces the destination.
// Same-file aliases are refused; failed streaming leaves the destination intact.
BOOL wq_copy_to_local(NSString *path, NSString *dest, NSString *_Nullable *_Nullable errorText);

// Clone `source` onto `path` with APFS copy-on-write: no data pages are
// dirtied, so this does not consume the app's disk-write budget.
// 1 = cloned, 0 = this file system cannot clone (caller must stream), -1 = failed.
// `expected`, when given, must still match the target before anything is written.
int wq_clone_from_file(NSString *path, NSString *source,
                       NSDictionary<NSString *, NSNumber *> *_Nullable expected);

// Drops every cached sandbox extension handle, so a suspended process does not
// hold system resources (0xDEAD10CC).
void wq_release_grants(void);
// Sandbox extensions kept as string tokens, so a path granted once stays
// granted after a relaunch even when the daemon that issued it stops answering.
// The escape is still required for a path that was never granted: issuing only
// re-issues what this process already holds.
NSUInteger wq_stored_token_count(void);
void wq_forget_stored_tokens(void);
// 当前还持有多少个沙盒扩展句柄（崩溃排查用）。
NSUInteger wq_grant_count(void);

// When Unix permissions (not the sandbox) keep this app out of `path`: an
// explanation for the user; nil if the owner and mode allow it.
NSString *_Nullable wq_permission_hint(NSString *path, BOOL forWriting);

// Whether the owner, group and mode of `st` let this app (uid, gid and its
// supplementary groups) read the item; for folders, read and search. The
// folder lists use it to dim what can't be opened (issue #57).
BOOL wq_stat_readable(const struct stat *st);

// Reads `length` bytes at `offset` (fewer at the end of the file).
NSData *_Nullable wq_read_range(NSString *path, unsigned long long offset, NSUInteger length,
                                NSString *_Nullable *_Nullable errorText);

// MD5 of a regular file with one reused 1 MB buffer and F_NOCACHE reads.
// The per-file allocation this replaces was showing up as ~2.5 MB of retained
// footprint per cleared file (jetsam per-process-limit).
NSString *_Nullable wq_md5_of_file(NSString *path, NSString *_Nullable *_Nullable errorText);
// Overwrites bytes in place: offset -> replacement bytes. The file keeps its
// size; it is backed up first, and flush/close errors are reported.
BOOL wq_patch(NSString *path, NSDictionary<NSNumber *, NSData *> *runs, NSString *_Nullable *_Nullable errorText);
BOOL wq_patch_if_unchanged(NSString *path, NSDictionary<NSNumber *, NSData *> *runs,
                           NSDictionary<NSString *, NSNumber *> *_Nullable expected, NSString *_Nullable *_Nullable errorText);
BOOL wq_patch_if_unchanged_get_version(NSString *path, NSDictionary<NSNumber *, NSData *> *runs,
    NSDictionary<NSString *, NSNumber *> *_Nullable expected,
    NSDictionary<NSString *, NSNumber *> *_Nullable *_Nullable savedVersion,
    NSString *_Nullable *_Nullable errorText);

// Creates a new file or folder inside dir.
BOOL wq_create_file(NSString *path, NSData *data, NSString *_Nullable *_Nullable errorText);
BOOL wq_create_dir(NSString *path, NSString *_Nullable *_Nullable errorText);

// An item's identity: device, inode and file type, without following a final
// link. Capture it when the user selects an item; the _expecting forms below
// fail with a "changed" error when the path no longer names that object.
NSDictionary<NSString *, NSNumber *> *_Nullable wq_item_identity(NSString *path);
NSDictionary<NSString *, NSNumber *> *wq_identity_for_stat(const struct stat *st);

// Deletes a file (backed up first) or an empty folder.
BOOL wq_delete(NSString *path, NSString *_Nullable *_Nullable errorText);
BOOL wq_delete_expecting(NSString *path, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                         NSString *_Nullable *_Nullable errorText);
// Deletes a file or a whole folder. Every regular file is backed up first, all
// into one backup unit (*backupUnit), so Recently Deleted can restore them;
// links and special files are removed without a backup. The folder is walked
// through pinned descriptors: when the selected folder (or one inside it) is
// moved or replaced meanwhile, deleting stops and the new item is not touched.
// Refuses container roots and the folders above them. Stops at the first error
// (what was deleted stays in Backups). Call off the main thread.
BOOL wq_delete_tree(NSString *path, BOOL (^_Nullable cancelled)(void), void (^_Nullable progress)(NSUInteger deleted),
                    NSUInteger *_Nullable deleted, NSString *_Nullable *_Nullable backupUnit, NSString *_Nullable *_Nullable errorText);
BOOL wq_delete_tree_expecting(NSString *path, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                              BOOL (^_Nullable cancelled)(void), void (^_Nullable progress)(NSUInteger deleted),
                              NSUInteger *_Nullable deleted, NSString *_Nullable *_Nullable backupUnit,
                              NSString *_Nullable *_Nullable errorText);
// Whether a folder delete refuses this path (container roots and above).
BOOL wq_is_protected_folder(NSString *path);
typedef NS_ENUM(NSInteger, WQTreeCountState) {
    WQTreeCountExact,        // everything was counted
    WQTreeCountLimited,      // counting stopped at the limit
    WQTreeCountUnreadable,   // some folder or item could not be read
};
typedef struct {
    NSUInteger regular;          // regular files: backed up before deletion
    NSUInteger other;            // links, pipes, sockets, devices: removed without a backup
    unsigned long long bytes;    // size of the regular files
    WQTreeCountState state;
} WQTreeCount;
// What a delete of path would remove (path itself when it is not a folder;
// folders are not counted). Counting stops at `limit` items.
WQTreeCount wq_tree_count(NSString *path, NSUInteger limit);
// YES for a folder that represents one backup unit: a stamp directly under
// the file backup root, or a bundle/date folder directly under the app backup
// root. Used by the backup browser's multi-selection.
BOOL wq_backup_unit_deletable(NSString *path);
// Explicit, user-confirmed removal of one backup unit. Unlike wq_delete, this
// is allowed inside a backup store and removes the whole subtree. No safety
// copy is made.
BOOL wq_delete_backup(NSString *path, NSString *_Nullable *_Nullable errorText);

// Removes backup units older than maxAgeDays from the channel's write-ahead
// snapshot roots (Documents/Backups, and Documents/AppBackups when it holds
// stamp-named units). The age comes from the stamp in the unit name, not from
// the folder's modification time: a unit that gains another snapshot keeps its
// first time and would never expire that way. A unit is removed through the
// same fd-relative purge as an explicit backup delete, which clears the BSD
// user locks (UF_IMMUTABLE / UF_APPEND) on EPERM - a snapshot cloned from a
// frozen file keeps them and plain unlink fails.
// The walk holds one directory entry at a time and drains an autorelease pool
// per unit; the old subpathsAtPath: list took the app to per-process-limit at
// 5.52 GB of backlog. `report` (may be nil) is called with (freed, total,
// removed) at most about ten times a second and once at the end. When less
// than ~256 MB of jetsam budget is left it stops, sets stopped, and returns.
// Returns a dictionary: units, removed, failed, bytes, totalBytes, stopped
// (NSNumber), and failures (NSArray of up to five "name: reason" strings).
// Always logs one summary line.
NSDictionary<NSString *, id> *wq_purge_stale_backups_reporting(NSInteger maxAgeDays,
    void (^_Nullable report)(unsigned long long freed, unsigned long long total, NSUInteger removed));
NSDictionary<NSString *, id> *wq_purge_stale_backups(NSInteger maxAgeDays);
BOOL wq_rename(NSString *path, NSString *newName, NSString *_Nullable *_Nullable errorText);
BOOL wq_rename_expecting(NSString *path, NSString *newName, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                         NSString *_Nullable *_Nullable errorText);
// Moves a file or folder into destDir (same volume), keeping its name. Never
// replaces an existing item; refuses moves into itself and into backups.
BOOL wq_move(NSString *path, NSString *destDir, NSString *_Nullable *_Nullable errorText);
BOOL wq_move_expecting(NSString *path, NSString *destDir, NSDictionary<NSString *, NSNumber *> *_Nullable identity,
                       NSString *_Nullable *_Nullable errorText);
// Read-only descriptor for a regular file (asks for access when refused), or -1.
int wq_open_for_reading(NSString *path);

// lstat with access retry. Returns NO if the item does not exist.
BOOL wq_stat(NSString *path, struct stat *st);

// Thread-safe cancellation for expensive filesystem scans.
@interface WQScanCancellation : NSObject
@property (atomic, readonly, getter=isCancelled) BOOL cancelled;
- (void)cancel;
@end

// Discovers direct children of dir by brute-forcing inode numbers with
// fsgetpath (not sandbox-gated), the way KAMUI/bad_query_list do. Needs no
// token on dir. maxInode bounds the scan (0 = up to the newest id on the
// volume); progress is called off the main thread, from several threads.
// Returns absolute child paths, sorted, or nil on failure/cancellation, including
// when the dynamic bound cannot be discovered. No implicit fixed-range fallback.
// With maxInode 0, the App Data, Extensions and Internal Daemons parents are
// scanned together in one pass, reused for 10 minutes (or until
// wq_enumerate_invalidate) and saved: later scans only check the ids created
// since the saved one (a full scan runs weekly). The scan keeps running when
// its caller cancels; concurrent callers wait for that one scan.
// Forget the shared container scan (App Data, Extensions, Internal Daemons),
// so the next wq_enumerate of those scans the ids created since. Call on a
// user's refresh.
void wq_enumerate_invalidate(void);
// NO on iOS 26: there worse_query can't reach System Data, the system groups
// or the App Groups parent folder (only the individual containers).
BOOL wq_system_areas_reachable(void);

NSArray<NSString *> *_Nullable wq_enumerate(NSString *dir, int64_t maxInode,
                                            WQScanCancellation *_Nullable cancellation,
                                            void (^_Nullable progress)(int64_t done, int64_t total, NSUInteger found));

typedef NS_ENUM(NSInteger, WQMeasureResult) {
    WQMeasureResultMissing,
    WQMeasureResultKnown,
    WQMeasureResultLimited,
    WQMeasureResultCancelled,
};

// Total byte size of regular files below dir. A missing directory is Missing
// (size 0); an unreadable subtree makes the result Limited instead of silently
// undercounting. Grants access when the root cannot be listed.
WQMeasureResult wq_measure_tree(NSString *dir, WQScanCancellation *_Nullable cancellation,
                                unsigned long long *_Nullable bytes);

// Deletes every item *inside* dir (dir itself stays). No backup — for caches.
// Adds freed bytes to *freed. A missing dir counts as done; NO if dir cannot
// be read or listed, ancestry contains links (except canonical /var), the target
// changes, or some items could not be removed. Child links are not followed.
BOOL wq_purge_contents(NSString *dir, unsigned long long *freed);
// Cancellable variant for long cache cleans; returns NO when cancelled.
BOOL wq_purge_contents_cancellable(NSString *dir, unsigned long long *freed,
                                   WQScanCancellation *_Nullable cancellation);

// Copies every item inside srcDir into dstDir (replacing same-named items).
// Each child is staged/flushed before installation; old children survive failed
// copies. This is not an all-children transaction: callers still own tree rollback.
// Either side may be another app's container. Returns NO if anything failed.
BOOL wq_copy_contents(NSString *srcDir, NSString *dstDir, NSString *_Nullable *_Nullable errorText);
// Creates the new folder dstDir as a copy of srcDir's contents, all or
// nothing: the items are copied into a private sibling first (never replacing
// anything there), which is renamed to dstDir only when complete and never
// over an existing item. `cancelled` (optional) is checked between items and
// right before publication; a failed or cancelled copy removes the sibling and
// leaves nothing at dstDir. Once it returns YES the copy is published.
BOOL wq_copy_tree_new(NSString *srcDir, NSString *dstDir, BOOL (^_Nullable cancelled)(void),
                      NSString *_Nullable *_Nullable errorText);

// MCM container identifier (bundle or group id) of a container folder.
NSString *_Nullable wq_container_label(NSString *dir);
// Extra source for wq_container_label, tried after the identifier attribute and
// the container-manager table: path (/private/var/...) -> identifier or nil.
// iOS 26: where a full scan takes far too long, the App Data and Extensions
// lists come from this provider (the LaunchServices database). storeHint is a
// database path the scan found, or nil for the remembered one.
// Full scans (every file id; minutes on a well-used device) only start after
// `confirm` returns YES; it's called on a background thread with what is being
// listed, the number of ids and a rough duration. `progress` reports a running
// full scan and its end (finished = YES). Without these hooks no full scan runs.
void wq_set_full_scan_ui(BOOL (*_Nullable confirm)(NSString *what, int64_t ids, double seconds),
                         void (*_Nullable progress)(int64_t done, int64_t total, BOOL finished));
// Stops the running full scan (the scan window's Stop button).
void wq_full_scan_stop(void);
// Whether the last listing failed because a full scan wasn't confirmed.
BOOL wq_full_scan_was_declined(void);
void wq_set_container_list_provider(NSArray<NSString *> *_Nullable (*_Nullable provider)(NSString *_Nullable storeHint));
void wq_set_container_label_resolver(NSString *_Nullable (*_Nullable resolver)(NSString *path));
// App Group folder -> group id, consulted after the metadata plist.
void wq_set_group_label_resolver(NSString *_Nullable (*_Nullable resolver)(NSString *path));


// Backups of overwritten or deleted files, mirrored by original path.
NSString *wq_backup_root(void);
// App backups live in Documents/AppBackups, a sibling of file backups.
NSString *wq_app_backup_root(void);
// YES inside either backup store. Generic create/write/delete/rename must be
// refused there so a backup cannot be recursively backed up or silently
// turned into a different restore source.
BOOL wq_is_backup_storage_path(NSString *path);
NSString *_Nullable wq_backup_original_path(NSString *backupPath);



// Durable directory-by-directory measurement for user-started scan tasks.
// scope is stable (Apps/Clean); taskID changes only for an explicit fresh scan.
// performIO serializes one directory with foreground mutations, yielding between
// directories. Restored byte counts describe measurements taken over time.
WQMeasureResult wq_measure_tree_resumable(NSString *dir, NSString *scope, NSString *taskID,
    WQScanCancellation *_Nullable cancellation, unsigned long long *_Nullable bytes,
    void (^performIO)(void (^work)(void)));

// Cooperative suspension at scan boundaries; never waits on the mutation queue.
void wq_scan_set_paused(BOOL paused);
BOOL wq_scan_wait(WQScanCancellation *_Nullable cancellation);

NS_ASSUME_NONNULL_END
