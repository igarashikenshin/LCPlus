//
//  LCPlus.m
//  LiveContainer 单任务 & 多任务全能侧边栏切换器插件 (Tweak)
//

#import "LCPlus.h"
#import "LCAppMetadata.h"
#import "LCAppLaunch.h"
#import "LGPreferences.h"
#import "LGInstallSupport.h"
#import "LGSourceManager.h"
#import "LGSourceDetail.h"
#import <AVKit/AVKit.h>
#import <AVFoundation/AVFoundation.h>
#import <PhotosUI/PhotosUI.h>
#import <LocalAuthentication/LocalAuthentication.h>
#import <QuartzCore/QuartzCore.h>
#import <ImageIO/ImageIO.h>
#import <CommonCrypto/CommonDigest.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <sys/stat.h>
#import <sys/file.h>
#import <fcntl.h>
#import <errno.h>
#import <signal.h>
#import <unistd.h>

static void LGNotifyPreferencesDidChange(NSString *kind);
static NSUserDefaults *LGSortStore(void);
static NSArray<NSString *> *LGGridPreferenceKeys(void);
static NSSet *LGReferencedIcons(NSDictionary *customizations);
static NSString *LGValidatedSort(NSString *mode);
static NSString *const LGCustomizations;
static NSString *LGPendingReleaseTag;
static NSString *const LGUseGHProxy, *const LGDisableReminder, *const LGSkipRelease, *const LGLastCheck;

@interface UIDocumentPickerViewController (LCModernCompatibility)
- (instancetype)initForOpeningContentTypes:(NSArray *)types;
@end

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"

// MARK: - 私有接口声明

@interface NSUserDefaults (LCPrivate)
+ (nullable NSDictionary<NSString *, id> *)guestAppInfo;
+ (nullable NSBundle *)lcMainBundle;
+ (nullable NSString *)lcGuestAppId;
@end

@protocol LGGuestSigning <NSObject>
- (instancetype)initWithBundlePath:(NSString *)path;
- (void)patchExecAndSignIfNeedWithCompletionHandler:(void (^)(bool, NSString *))completion
                                    progressHandler:(void (^)(NSProgress *))progress forceSign:(BOOL)force;
@end

@class LCPlusOverlayController;
@class LCPlusOverlayWindow;
@class LCPlusBeadView;
@class LCPlusDrawerView;

@interface LCPlus (LCPrivate)
+ (NSArray<LCPlusAppInfo *> *)scanInstalledAppsIncludingBlocked:(BOOL)includeBlocked
                                                  includeHidden:(BOOL)includeHidden
                                            sidebarRunningUUIDs:(nullable NSSet<NSString *> *)runningUUIDs
                                                    singleGuest:(nullable NSString *)singleGuest
                                                   focusedUUID:(nullable NSString *)focusedUUID;
@end

// MARK: - 强制跟随系统旋转 & 画面缩放 Hook 与单应用状态管理

static BOOL gForceAutoRotateEnabled = NO;
static BOOL LGSessionHiddenUnlocked = NO;
static BOOL gOrientationHooksInstalled = NO;
static CGFloat gScreenScale = 1.0;
static BOOL gScaleHooksInstalled = NO;
static BOOL gIsApplyingWindowScale = NO;
static BOOL gIsMultitaskHostMode = NO;
static BOOL gMultitaskHooksInstalled = NO;

static void LCHideLCMultitaskDockWindow(id dockMgr);

static BOOL LCIsMultitaskExtensionProcess(void) {
    const char *exePath = _dyld_get_image_name(0);
    if (exePath && strstr(exePath, ".appex/")) {
        return YES;
    }
    NSString *procName = [NSProcessInfo processInfo].processName;
    if ([procName containsString:@"LiveProcess"] || [procName containsString:@"Multitask"]) {
        return YES;
    }
    if ([[NSBundle mainBundle].bundlePath hasSuffix:@".appex"]) {
        return YES;
    }
    return NO;
}

static Class LCFindHostClass(NSString *baseName) {
    if (!baseName.length) return Nil;
    Class c = NSClassFromString(baseName);
    if (c) return c;
    c = NSClassFromString([@"LiveContainer." stringByAppendingString:baseName]);
    if (c) return c;
    c = NSClassFromString([@"LiveContainerSwiftUI." stringByAppendingString:baseName]);
    if (c) return c;
    return Nil;
}

// Collect attached view controllers of a given class from every connected window.
// Used for both LC's virtual-window controller and the direct AppSceneViewController
// used by the native multi-window mode.
static NSArray<UIViewController *> *LCActiveViewControllersOfClass(Class cls) {
    if (!cls) return @[];
    NSMutableArray<UIViewController *> *result = [NSMutableArray array];
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *win in ((UIWindowScene *)scene).windows) {
            if (!win.rootViewController) continue;
            NSMutableArray<UIViewController *> *queue = [NSMutableArray arrayWithObject:win.rootViewController];
            while (queue.count > 0) {
                UIViewController *vc = queue.firstObject;
                [queue removeObjectAtIndex:0];
                if ([vc isKindOfClass:cls] && vc.view.superview != nil && vc.view.window != nil) {
                    [result addObject:vc];
                }
                if (vc.presentedViewController) [queue addObject:vc.presentedViewController];
                [queue addObjectsFromArray:vc.childViewControllers];
            }
        }
    }
    return result;
}

// DecoratedAppSceneViewController owns an AppSceneViewController; the direct
// multi-window mode uses AppSceneViewController itself. Both expose the guest's
// real liveness through -isAppRunning. A retained terminated-screen controller must
// not keep showing up as a running session.
static BOOL LCGuestSceneIsRunning(UIViewController *vc) {
    if (!vc) return NO;
    UIViewController *sceneVC = vc;
    if ([vc respondsToSelector:NSSelectorFromString(@"appSceneVC")]) {
        @try {
            id child = [vc valueForKey:@"appSceneVC"];
            if ([child isKindOfClass:[UIViewController class]]) sceneVC = (UIViewController *)child;
        } @catch (__unused NSException *e) {}
    }
    SEL runningSel = NSSelectorFromString(@"isAppRunning");
    if (![sceneVC respondsToSelector:runningSel]) return YES;
    @try {
        return ((BOOL (*)(id, SEL))objc_msgSend)(sceneVC, runningSel);
    } @catch (__unused NSException *e) {
        return YES;
    }
}

static void LCAddRunningUUIDFromController(id candidate,
                                           Class decoratedClass,
                                           Class appSceneClass,
                                           NSMutableSet<NSString *> *result) {
    if (![candidate isKindOfClass:[UIViewController class]]) return;
    UIViewController *vc = candidate;
    BOOL isGuestController = (decoratedClass && [vc isKindOfClass:decoratedClass]) ||
                             (appSceneClass && [vc isKindOfClass:appSceneClass]);
    if (!isGuestController || !LCGuestSceneIsRunning(vc)) return;
    @try {
        id uuid = [vc valueForKey:@"dataUUID"];
        if ([uuid isKindOfClass:[NSString class]] && [uuid length] > 0) [result addObject:uuid];
    } @catch (__unused NSException *e) {}
}

static NSSet<NSString *> *LCRunningMultitaskDataUUIDs(void) {
    NSMutableSet<NSString *> *result = [NSMutableSet set];
    Class dvcCls = LCFindHostClass(@"DecoratedAppSceneViewController");
    Class appSceneCls = LCFindHostClass(@"AppSceneViewController");
    if (dvcCls) {
        for (UIViewController *vc in LCActiveViewControllersOfClass(dvcCls)) {
            LCAddRunningUUIDFromController(vc, dvcCls, appSceneCls, result);
        }
    }
    if (appSceneCls) {
        for (UIViewController *vc in LCActiveViewControllersOfClass(appSceneCls)) {
            LCAddRunningUUIDFromController(vc, dvcCls, appSceneCls, result);
        }
    }

    // LC's virtual windows are hosted by MultitaskDockManager and may not be
    // reachable through UIWindow.rootViewController childViewControllers.
    Class dockMgrCls = LCFindHostClass(@"MultitaskDockManager");
    if (dockMgrCls && [dockMgrCls respondsToSelector:@selector(shared)]) {
        id dockMgr = [dockMgrCls valueForKey:@"shared"];
        @try {
            UIView *hostView = [dockMgr valueForKey:@"windowHostingView"];
            for (UIView *windowView in [hostView.subviews copy]) {
                UIResponder *responder = windowView.nextResponder;
                NSUInteger depth = 0;
                while (responder && depth++ < 24) {
                    BOOL isGuestController = [responder isKindOfClass:[UIViewController class]] &&
                        ((dvcCls && [responder isKindOfClass:dvcCls]) ||
                         (appSceneCls && [responder isKindOfClass:appSceneCls]));
                    if (isGuestController) {
                        LCAddRunningUUIDFromController(responder, dvcCls, appSceneCls, result);
                        break;
                    }
                    responder = responder.nextResponder;
                }
            }
        } @catch (__unused NSException *e) {}
    }
    return [result copy];
}

static BOOL LCIsLiveContainerHostProcess(void) {
    if (LCIsMultitaskExtensionProcess()) return NO;
    NSString *bundlePath = [NSBundle mainBundle].bundlePath ?: @"";
    if ([bundlePath containsString:@"/Documents/Applications/"]) {
        return NO;
    }
    // LC_HOME_PATH exists in both processes. Prefer the host's own identity.
    Class defaults = NSUserDefaults.class;
    if ([defaults respondsToSelector:@selector(lcGuestAppId)] &&
        [defaults respondsToSelector:@selector(lcMainBundle)]) {
        if ([NSUserDefaults lcGuestAppId]) return NO;
        if ([NSUserDefaults lcMainBundle] == NSBundle.mainBundle) return YES;
    }
    return LCFindHostClass(@"DecoratedAppSceneViewController") ||
           LCFindHostClass(@"PiPManager") || LCFindHostClass(@"LCMultitaskSceneViewController");
}

static CFMutableDictionaryRef gOrigShouldAutorotateIMPs = NULL;
static CFMutableDictionaryRef gOrigSupportedOrientationsIMPs = NULL;
static void (*orig_VC_viewWillAppear)(id, SEL, BOOL) = NULL;
static UIInterfaceOrientationMask (*orig_App_supportedInterfaceOrientationsForWindow)(id, SEL, UIWindow *) = NULL;
static UIInterfaceOrientationMask (*orig_Delegate_supportedInterfaceOrientationsForWindow)(id, SEL, UIApplication *, UIWindow *) = NULL;
static void (*orig_Window_setFrame)(id, SEL, CGRect) = NULL;

static UIInterfaceOrientationMask LCDesiredAutoRotateMask(void) {
    if ([UIDevice currentDevice].userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        return UIInterfaceOrientationMaskAll;
    }
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

static NSString *LCForceAutoRotateKeyForFolder(NSString *folderName) {
    if (!folderName.length) {
        return @"LCPlus_ForceAutoRotate_default";
    }
    return [NSString stringWithFormat:@"LCPlus_ForceAutoRotate_%@", folderName];
}

static NSString *const LCPlusConfigDidChangeNotification = @"LCPlusConfigDidChangeNotification";
static NSString *const LCPlusSharedConfigUDKey = @"LCPlus_SharedConfigDict_v1";
static NSString *const LCPlusLegacySharedConfigUDKey = @"LCSwitcher_SharedConfigDict_v1";

static id LGGet(id object, NSString *selector);

// Shared preferences keep their read priority. Only launch selection uses the legacy suite.
static NSArray<NSUserDefaults *> *LCDefaultsStores(BOOL launch) {
    NSMutableOrderedSet *stores = [NSMutableOrderedSet new];
    NSArray *names = launch ? @[@"lcUserDefaults", @"lcSharedDefaults"] : @[@"lcSharedDefaults", @"lcUserDefaults"];
    for (NSString *name in names) {
        id store = LGGet(NSUserDefaults.class, name);
        if ([store isKindOfClass:NSUserDefaults.class]) [stores addObject:store];
    }
    NSString *legacy = @"group.com.kdt.livecontainer.shared";
    id group = LGGet(NSClassFromString(@"LCSharedUtils"), @"appGroupID");
    if (launch) {
        NSUserDefaults *store = [[NSUserDefaults alloc] initWithSuiteName:legacy];
        if (store) [stores addObject:store];
    }
    if ([group isKindOfClass:NSString.class] && [group length] && !(launch && [group isEqual:legacy])) {
        NSUserDefaults *store = [[NSUserDefaults alloc] initWithSuiteName:group];
        if (store) [stores addObject:store];
    }
    [stores addObject:NSUserDefaults.standardUserDefaults];
    return stores.array;
}

static NSArray<NSUserDefaults *> *LCPersistentDefaultsStores(void) {
    return LCDefaultsStores(NO);
}

static NSString *LCSharedConfigPathWithFileName(NSString *fileName) {
    NSString *docs = [LCPlus realHostDocumentsDirectory];
    if (!docs.length || !fileName.length) return nil;
    return [[docs stringByAppendingPathComponent:@"MultitaskControl"] stringByAppendingPathComponent:fileName];
}
static NSString *LCSharedConfigPath(void) {
    return LCSharedConfigPathWithFileName(@"lcplus_config.plist");
}
static NSString *LCSharedConfigLegacyPath(void) {
    return LCSharedConfigPathWithFileName(@"lcswitcher_config.plist");
}
static void LCEnsureSharedConfigDirectory(void) {
    NSString *docs = [LCPlus realHostDocumentsDirectory];
    if (!docs.length) return;
    NSString *dir = [docs stringByAppendingPathComponent:@"MultitaskControl"];
    // 使用 POSIX mkdir 避免被客态 NSFileManager 沙盒路径 Hook 重定向到临时目录
    mkdir(dir.fileSystemRepresentation, 0755);
}

static NSRecursiveLock *LCSharedConfigLock(void) {
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSRecursiveLock new]; });
    return lock;
}

static NSDictionary *sLCSharedConfigCache;
static NSSet<NSString *> *sLCHiddenFoldersCache;
static CFAbsoluteTime sLCSharedConfigCacheTime;
static const CFTimeInterval LCSharedConfigCacheTTL = 0.5;

static void LCInvalidateSharedConfigCache(void) {
    @synchronized (LCSharedConfigLock()) {
        sLCSharedConfigCache = nil;
        sLCSharedConfigCacheTime = 0;
        sLCHiddenFoldersCache = nil;
    }
}

static NSDictionary *LCLoadSharedConfig(void) {
    @synchronized (LCSharedConfigLock()) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (sLCSharedConfigCache && now - sLCSharedConfigCacheTime < LCSharedConfigCacheTTL) {
            return sLCSharedConfigCache;
        }

        NSDictionary *result = nil;
        // 新文件名优先；若来自旧 LCSwitcher 安装则读取旧配置文件，下次保存会写入新文件
        NSArray<NSString *> *paths = @[LCSharedConfigPath() ?: @"", LCSharedConfigLegacyPath() ?: @""];
        for (NSString *path in paths) {
            if (!path.length) continue;
            NSData *raw = [NSData dataWithContentsOfFile:path];
            if (raw.length > 0) {
                id plist = [NSPropertyListSerialization propertyListWithData:raw options:NSPropertyListImmutable format:NULL error:nil];
                if ([plist isKindOfClass:[NSDictionary class]] && ((NSDictionary *)plist).count > 0) {
                    result = (NSDictionary *)plist;
                    break;
                }
            }
        }
        if (!result) {
            // 兜底：从 LiveContainer 共享 UserDefaults 读取，防止客态沙盒路径差异导致重启重置
            for (NSUserDefaults *ud in LCPersistentDefaultsStores()) {
                id stored = [ud objectForKey:LCPlusSharedConfigUDKey];
                if (![stored isKindOfClass:[NSDictionary class]]) {
                    stored = [ud objectForKey:LCPlusLegacySharedConfigUDKey];
                }
                if ([stored isKindOfClass:[NSDictionary class]] && ((NSDictionary *)stored).count > 0) {
                    result = (NSDictionary *)stored;
                    break;
                }
            }
        }
        sLCSharedConfigCache = result ?: @{};
        sLCSharedConfigCacheTime = now;
        sLCHiddenFoldersCache = nil;
        return sLCSharedConfigCache;
    }
}

// A separate lock survives replacement of the actual configuration file.
static BOOL LCWriteConfig(BOOL notify, BOOL reset, void (^edit)(NSMutableDictionary *)) {
    @synchronized (LCSharedConfigLock()) {
        LCEnsureSharedConfigDirectory();
        NSString *path = LCSharedConfigPath();
        if (!path.length) return NO;
        NSString *lockPath = [path stringByAppendingString:@".lock"];
        int lockFD = open(lockPath.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
        if (lockFD < 0) { NSLog(@"[LCPlus] Config lock unavailable: %d", errno); return NO; }
        @try {
            // A suspended LC process can keep this file locked indefinitely.
            for (unsigned retry = 0; flock(lockFD, LOCK_EX | LOCK_NB) != 0; retry++) {
                if ((errno != EINTR && errno != EWOULDBLOCK) || retry >= 20) {
                    NSLog(@"[LCPlus] Config lock busy, keeping existing settings");
                    return NO;
                }
                usleep(1000);
            }
            LCInvalidateSharedConfigCache();
            NSDictionary *latest = reset ? @{} : [NSDictionary dictionaryWithContentsOfFile:path];
            if (!latest) {
                struct stat st;
                if (stat(path.fileSystemRepresentation, &st) == 0 || errno != ENOENT) {
                    NSLog(@"[LCPlus] Cannot read current settings, preserving file");
                    return NO;
                }
                latest = LCLoadSharedConfig();
            }
            NSMutableDictionary *merged = [latest mutableCopy];
            edit(merged);
            if ([latest isEqualToDictionary:merged]) return YES;
            NSData *data = [NSPropertyListSerialization dataWithPropertyList:merged
                format:NSPropertyListBinaryFormat_v1_0 options:0 error:nil];
            if (!data.length) return NO;
            NSString *tmp = [path stringByAppendingFormat:@".%@.tmp", NSUUID.UUID.UUIDString];
            int fd = open(tmp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
            if (fd < 0) return NO;
            const uint8_t *bytes = data.bytes;
            size_t left = data.length;
            while (left) {
                ssize_t n = write(fd, bytes, left);
                if (n < 0 && errno == EINTR) continue;
                if (n <= 0) break;
                bytes += n;
                left -= (size_t)n;
            }
            if (close(fd) != 0 || left || rename(tmp.fileSystemRepresentation, path.fileSystemRepresentation) != 0) {
                NSLog(@"[LCPlus] Config write failed: %d", errno);
                unlink(tmp.fileSystemRepresentation);
                return NO;
            }
            LCInvalidateSharedConfigCache();
            for (NSUserDefaults *ud in LCPersistentDefaultsStores()) {
                if (reset) {
                    [ud removeObjectForKey:LCPlusLegacySharedConfigUDKey];
                    for (NSString *key in ud.dictionaryRepresentation) {
                        if (![key hasPrefix:@"LCPlus_"] && ![key hasPrefix:@"LCSwitcher_"]) continue;
                        NSString *suffix = [key substringFromIndex:[key rangeOfString:@"_"].location + 1];
                        if ([suffix hasPrefix:@"ScreenScale_"] || [suffix hasPrefix:@"ForceAutoRotate_"] ||
                            [suffix isEqual:@"BeadPinnedRight"] || [suffix isEqual:@"BeadCenterYRatio"])
                            [ud removeObjectForKey:key];
                    }
                }
                [ud setObject:merged forKey:LCPlusSharedConfigUDKey];
            }
            if (reset) {
                NSString *legacy = LCSharedConfigLegacyPath();
                if (legacy.length && unlink(legacy.fileSystemRepresentation) && errno != ENOENT) {
                    // The new configuration is committed and takes precedence over the legacy file.
                    if (!notify) return NO;
                    NSLog(@"[LCPlus] Legacy config cleanup failed: %d", errno);
                }
            }
        } @finally {
            close(lockFD);
        }
    }
    if (notify) [[NSNotificationCenter defaultCenter] postNotificationName:LCPlusConfigDidChangeNotification object:nil];
    return YES;
}

static BOOL LCCommitConfig(BOOL notify, void (^edit)(NSMutableDictionary *)) {
    return LCWriteConfig(notify, NO, edit);
}

static BOOL LCReplaceSharedSettings(NSDictionary *saved) {
    // Guest sandboxes can still carry standalone LCPlus or LCSwitcher defaults.
    // A durable marker prevents stale values from being imported again.
    return LCWriteConfig(saved != nil, YES, ^(NSMutableDictionary *config) {
        if (saved) [config addEntriesFromDictionary:saved];
        config[@"skipLegacyImport"] = @YES;
    });
}

static BOOL LCSaveSharedConfigDictWithNotify(NSDictionary *updates, BOOL notify) {
    return LCCommitConfig(notify, ^(NSMutableDictionary *config) {
        [config addEntriesFromDictionary:updates];
    });
}

static void LCSaveSharedConfigDict(NSDictionary *updates) {
    LCSaveSharedConfigDictWithNotify(updates, YES);
}

static void LCUpdateFolder(NSMutableDictionary *config, NSString *key, NSString *folder,
                           NSNumber *value, BOOL onlyIfMissing) {
    if (!folder.length || !value) return;
    NSMutableDictionary *map = [config[key] isKindOfClass:NSDictionary.class] ?
        [config[key] mutableCopy] : [NSMutableDictionary new];
    if (onlyIfMissing && [map[folder] isKindOfClass:NSNumber.class]) return;
    map[folder] = value;
    config[key] = map;
}

static BOOL LCSharedPreferMultitaskFullscreen(void) {
    NSNumber *n = LCLoadSharedConfig()[@"preferMultitaskFullscreen"];
    if ([n isKindOfClass:[NSNumber class]]) {
        return n.boolValue;
    }
    return NO;
}

static NSArray<NSString *> *LCSharedPinnedFolders(void) {
    NSArray *arr = LCLoadSharedConfig()[@"pinnedFolders"];
    return [arr isKindOfClass:[NSArray class]] ? arr : @[];
}

// MARK: - 屏蔽/隐藏应用配置

static NSSet<NSString *> *LCSharedHiddenFoldersSet(void) {
    @synchronized (LCSharedConfigLock()) {
        NSDictionary *config = LCLoadSharedConfig();
        if (!sLCHiddenFoldersCache) {
            id arr = config[@"hiddenFolders"];
            NSMutableSet<NSString *> *set = [NSMutableSet set];
            if ([arr isKindOfClass:NSArray.class]) {
                for (id item in (NSArray *)arr) {
                    if ([item isKindOfClass:NSString.class] && ((NSString *)item).length > 0) {
                        [set addObject:item];
                    }
                }
            }
            sLCHiddenFoldersCache = [set copy];
        }
        return sLCHiddenFoldersCache;
    }
}

static BOOL LCSharedFolderIsHidden(NSString *folderName) {
    if (!folderName.length) return NO;
    return [LCSharedHiddenFoldersSet() containsObject:folderName];
}

// One atomic update for the entire selection, preserving concurrent edits to other apps.
static BOOL LCSetBlockedApps(NSArray<NSString *> *names, BOOL blocked) {
    if (!names.count) return NO;
    return LCCommitConfig(YES, ^(NSMutableDictionary *config) {
        NSArray *saved = [config[@"hiddenFolders"] isKindOfClass:NSArray.class] ? config[@"hiddenFolders"] : @[];
        NSMutableOrderedSet *folders = [NSMutableOrderedSet orderedSetWithArray:saved];
        if (blocked) [folders addObjectsFromArray:names];
        else [folders removeObjectsInArray:names];
        config[@"hiddenFolders"] = folders.array;
    });
}

// Prefer the active window's container over the app's default container.
static NSString *LCSidebarContainer(NSDictionary *meta, NSString *preferred, NSSet *sessions, NSString *focused) {
    if (!sessions.count || (preferred.length && [preferred isEqual:focused] && [sessions containsObject:preferred])) return preferred;
    NSString *active = preferred.length && [sessions containsObject:preferred] ? preferred : nil;
    id list = meta[@"LCContainers"];
    if ([list isKindOfClass:NSArray.class]) {
        for (id row in list) {
            if (![row isKindOfClass:NSDictionary.class]) continue;
            id folder = row[@"folderName"];
            if (![folder isKindOfClass:NSString.class] || ![folder length] || ![sessions containsObject:folder]) continue;
            if ([folder isEqual:focused]) return folder;
            if (!active) active = folder;
        }
    }
    return active ?: preferred;
}

static BOOL LCSidebarRunning(NSString *app, NSString *singleGuest, NSString *container, NSSet *sessions) {
    if (singleGuest.length) return [app isEqual:singleGuest];
    return container.length && [sessions containsObject:container];
}

// lcGuestAppId is a bundle identifier, shared by every installed copy.
// Resolve once before filtering hidden rows, never once per visible row.
static NSString *LCSidebarGuestFolder(NSArray<LCInstalledAppRecord *> *records, NSString *identity, NSString *container) {
    NSString *guest = identity.lastPathComponent;
    if (!guest.length) return nil;
    NSString *match = nil, *owner = nil;
    NSUInteger matches = 0, owners = 0;
    for (LCInstalledAppRecord *record in records) {
        if (record.ambiguous) continue;
        NSString *folder = record.folderName;
        if ([folder isEqual:guest]) return folder;
        if (container.length && [LCContainerNames(record.metadata) containsObject:container]) {
            owner = folder;
            owners++;
        }
        if ([record.info[@"CFBundleIdentifier"] isEqual:guest] ||
            [record.metadata[@"LCOrignalBundleIdentifier"] isEqual:guest] ||
            [folder.stringByDeletingPathExtension isEqual:guest]) {
            match = folder;
            matches++;
        }
    }
    if (owners == 1) return owner;
    return matches == 1 ? match : nil;
}

static BOOL LCShowInSidebar(BOOL hidden, BOOL blocked, BOOL running) {
    // Running apps stay reachable from the sidebar even when normally hidden or blocked.
    if (running) return YES;
    return !hidden && !blocked;
}

// 多任务模式下是否隐藏每个虚拟窗口的顶部标题栏（默认开启）
static BOOL LCSharedHideMultitaskWindowBar(void) {
    NSNumber *n = LCLoadSharedConfig()[@"hideMultitaskWindowBar"];
    if ([n isKindOfClass:[NSNumber class]]) {
        return n.boolValue;
    }
    return YES;
}

// 遍历宿主中所有 DecoratedAppSceneViewController 并刷新其窗口栏布局
static void LCInstallHideMultitaskWindowBarHooksIfNeeded(void);

static void LCRefreshMultitaskWindowBarAppearance(void) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LCRefreshMultitaskWindowBarAppearance();
        });
        return;
    }
    SEL updateSel = NSSelectorFromString(@"updateVerticalConstraints");
    for (UIViewController *vc in LCActiveViewControllersOfClass(LCFindHostClass(@"DecoratedAppSceneViewController"))) {
        if ([vc respondsToSelector:updateSel]) ((void (*)(id, SEL))objc_msgSend)(vc, updateSel);
    }
}

static NSString *LCSharedSidebarStyle(void) {
    NSString *s = LCLoadSharedConfig()[@"sidebarStyle"];
    if ([s isEqual:@"edgeSwipe"]) return @"edgeSwipe";
    return @"floatingBead";
}

static const CGFloat LCMinimumBeadOpacity = 0.20;

static CGFloat LCSharedCollapsedOpacity(void) {
    NSNumber *n = LCLoadSharedConfig()[@"collapsedOpacity"];
    if ([n isKindOfClass:[NSNumber class]]) {
        return (CGFloat)fmin(fmax(n.doubleValue, LCMinimumBeadOpacity), 1.0);
    }
    return 0.80;
}

static BOOL LCSharedDefaultFollowSystemOrientation(void) {
    NSNumber *n = LCLoadSharedConfig()[@"defaultFollowSystemOrientation"];
    if ([n isKindOfClass:[NSNumber class]]) {
        return n.boolValue;
    }
    return YES;
}

static id LCPreferenceValueWithLegacyKey(NSUserDefaults *ud, NSString *key) {
    if ([LCLoadSharedConfig()[@"skipLegacyImport"] boolValue]) return nil;
    id value = [ud objectForKey:key];
    if (!value && [key hasPrefix:@"LCPlus_"]) {
        NSString *legacyKey = [@"LCSwitcher_" stringByAppendingString:[key substringFromIndex:@"LCPlus_".length]];
        value = [ud objectForKey:legacyKey];
    }
    return value;
}

static NSDictionary<NSString *, NSNumber *> *LCSharedFolderNumberMap(NSString *configKey) {
    id value = LCLoadSharedConfig()[configKey];
    return [value isKindOfClass:NSDictionary.class] ? (NSDictionary<NSString *, NSNumber *> *)value : @{};
}

static BOOL LCLoadForceAutoRotateForFolder(NSString *folderName) {
    // 主页网格在宿主进程，抽屉在客态进程；按应用设置必须走共享配置。
    NSNumber *shared = LCSharedFolderNumberMap(@"forceAutoRotateFolders")[folderName ?: @""];
    if ([shared isKindOfClass:NSNumber.class]) return shared.boolValue;
    NSString *key = LCForceAutoRotateKeyForFolder(folderName);
    id val = LCPreferenceValueWithLegacyKey([NSUserDefaults standardUserDefaults], key);
    return val ? [val boolValue] : LCSharedDefaultFollowSystemOrientation();
}

static void LCSaveForceAutoRotateSettingForFolder(NSString *folderName, BOOL enabled) {
    if (!folderName.length) return;
    if (!LCCommitConfig(NO, ^(NSMutableDictionary *config) {
        LCUpdateFolder(config, @"forceAutoRotateFolders", folderName, @(enabled), NO);
    })) return;
    NSString *key = LCForceAutoRotateKeyForFolder(folderName);
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:enabled forKey:key];
    [ud synchronize];
}

static void LCSaveForceAutoRotateForFolder(NSString *folderName, BOOL enabled) {
    LCSaveForceAutoRotateSettingForFolder(folderName, enabled);
    gForceAutoRotateEnabled = enabled;
}

static BOOL hook_VC_shouldAutorotate(id self, SEL _cmd) {
    if (gForceAutoRotateEnabled) {
        return YES;
    }
    if (gOrigShouldAutorotateIMPs) {
        Method m = class_getInstanceMethod(object_getClass(self), _cmd);
        IMP orig = m ? (IMP)CFDictionaryGetValue(gOrigShouldAutorotateIMPs, m) : NULL;
        if (orig) {
            return ((BOOL (*)(id, SEL))orig)(self, _cmd);
        }
    }
    return YES;
}

static UIInterfaceOrientationMask hook_VC_supportedInterfaceOrientations(id self, SEL _cmd) {
    if (gForceAutoRotateEnabled) {
        return LCDesiredAutoRotateMask();
    }
    if (gOrigSupportedOrientationsIMPs) {
        Method m = class_getInstanceMethod(object_getClass(self), _cmd);
        IMP orig = m ? (IMP)CFDictionaryGetValue(gOrigSupportedOrientationsIMPs, m) : NULL;
        if (orig) {
            return ((UIInterfaceOrientationMask (*)(id, SEL))orig)(self, _cmd);
        }
    }
    return UIInterfaceOrientationMaskAllButUpsideDown;
}

static UIInterfaceOrientationMask hook_App_supportedInterfaceOrientationsForWindow(id self, SEL _cmd, UIWindow *window) {
    if (gForceAutoRotateEnabled) {
        return LCDesiredAutoRotateMask();
    }
    return orig_App_supportedInterfaceOrientationsForWindow ? orig_App_supportedInterfaceOrientationsForWindow(self, _cmd, window) : UIInterfaceOrientationMaskAllButUpsideDown;
}

static UIInterfaceOrientationMask hook_Delegate_supportedInterfaceOrientationsForWindow(id self, SEL _cmd, UIApplication *application, UIWindow *window) {
    if (gForceAutoRotateEnabled) {
        return LCDesiredAutoRotateMask();
    }
    return orig_Delegate_supportedInterfaceOrientationsForWindow ? orig_Delegate_supportedInterfaceOrientationsForWindow(self, _cmd, application, window) : UIInterfaceOrientationMaskAllButUpsideDown;
}

static void LCHookVCClassIfNeeded(Class cls) {
    Class overlayCls = NSClassFromString(@"LCPlusOverlayController");
    if (!cls || cls == overlayCls) return;
    if (!gOrigShouldAutorotateIMPs) {
        gOrigShouldAutorotateIMPs = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, NULL, NULL);
    }
    if (!gOrigSupportedOrientationsIMPs) {
        gOrigSupportedOrientationsIMPs = CFDictionaryCreateMutable(kCFAllocatorDefault, 0, NULL, NULL);
    }

    for (Class c = cls; c && [c isSubclassOfClass:[UIViewController class]]; c = class_getSuperclass(c)) {
        if (c == overlayCls) continue;

        Method mShouldRotate = class_getInstanceMethod(c, @selector(shouldAutorotate));
        if (mShouldRotate && method_getImplementation(mShouldRotate) != (IMP)hook_VC_shouldAutorotate) {
            IMP orig = method_setImplementation(mShouldRotate, (IMP)hook_VC_shouldAutorotate);
            if (orig && !CFDictionaryContainsKey(gOrigShouldAutorotateIMPs, mShouldRotate)) {
                CFDictionarySetValue(gOrigShouldAutorotateIMPs, mShouldRotate, orig);
            }
        }

        Method mSupported = class_getInstanceMethod(c, @selector(supportedInterfaceOrientations));
        if (mSupported && method_getImplementation(mSupported) != (IMP)hook_VC_supportedInterfaceOrientations) {
            IMP orig = method_setImplementation(mSupported, (IMP)hook_VC_supportedInterfaceOrientations);
            if (orig && !CFDictionaryContainsKey(gOrigSupportedOrientationsIMPs, mSupported)) {
                CFDictionarySetValue(gOrigSupportedOrientationsIMPs, mSupported, orig);
            }
        }
    }
}

static void hook_VC_viewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (gForceAutoRotateEnabled) {
        LCHookVCClassIfNeeded(object_getClass(self));
    }
    if (orig_VC_viewWillAppear) {
        orig_VC_viewWillAppear(self, _cmd, animated);
    }
}

static void LCHookAllActiveViewControllers(void) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        for (UIWindow *win in windowScene.windows) {
            NSMutableArray<UIViewController *> *queue = [NSMutableArray array];
            if (win.rootViewController) [queue addObject:win.rootViewController];
            while (queue.count > 0) {
                UIViewController *vc = queue.firstObject;
                [queue removeObjectAtIndex:0];
                LCHookVCClassIfNeeded(object_getClass(vc));
                if (vc.presentedViewController) [queue addObject:vc.presentedViewController];
                for (UIViewController *child in vc.childViewControllers) {
                    [queue addObject:child];
                }
            }
        }
    }
}

static void LCRestoreOrientationMethodEntry(const void *key, const void *value, void *context) {
    Method m = (Method)key;
    IMP orig = (IMP)value;
    if (m && orig) {
        method_setImplementation(m, orig);
    }
}

static void LCRestoreOrientationHooks(void) {
    if (gOrigShouldAutorotateIMPs) {
        CFDictionaryApplyFunction(gOrigShouldAutorotateIMPs, LCRestoreOrientationMethodEntry, NULL);
        CFDictionaryRemoveAllValues(gOrigShouldAutorotateIMPs);
    }
    if (gOrigSupportedOrientationsIMPs) {
        CFDictionaryApplyFunction(gOrigSupportedOrientationsIMPs, LCRestoreOrientationMethodEntry, NULL);
        CFDictionaryRemoveAllValues(gOrigSupportedOrientationsIMPs);
    }
}

static void LCInstallOrientationHooksIfNeeded(void) {
    if (!gForceAutoRotateEnabled) {
        LCRestoreOrientationHooks();
        return;
    }

    if (!gOrientationHooksInstalled) {
        gOrientationHooksInstalled = YES;

        Method mViewWillAppear = class_getInstanceMethod([UIViewController class], @selector(viewWillAppear:));
        if (mViewWillAppear && method_getImplementation(mViewWillAppear) != (IMP)hook_VC_viewWillAppear) {
            orig_VC_viewWillAppear = (void (*)(id, SEL, BOOL))method_setImplementation(mViewWillAppear, (IMP)hook_VC_viewWillAppear);
        }

        Class appClass = [UIApplication class];
        Method mAppSupported = class_getInstanceMethod(appClass, @selector(supportedInterfaceOrientationsForWindow:));
        if (mAppSupported && method_getImplementation(mAppSupported) != (IMP)hook_App_supportedInterfaceOrientationsForWindow) {
            orig_App_supportedInterfaceOrientationsForWindow = (UIInterfaceOrientationMask (*)(id, SEL, UIWindow *))method_setImplementation(mAppSupported, (IMP)hook_App_supportedInterfaceOrientationsForWindow);
        }

        id<UIApplicationDelegate> appDelegate = [UIApplication sharedApplication].delegate;
        if (appDelegate) {
            Class delClass = object_getClass(appDelegate);
            Method mDelSupported = class_getInstanceMethod(delClass, @selector(application:supportedInterfaceOrientationsForWindow:));
            if (mDelSupported && method_getImplementation(mDelSupported) != (IMP)hook_Delegate_supportedInterfaceOrientationsForWindow) {
                orig_Delegate_supportedInterfaceOrientationsForWindow = (UIInterfaceOrientationMask (*)(id, SEL, UIApplication *, UIWindow *))method_setImplementation(mDelSupported, (IMP)hook_Delegate_supportedInterfaceOrientationsForWindow);
            }
        }
    }

    LCHookVCClassIfNeeded([UIViewController class]);
    LCHookVCClassIfNeeded([UINavigationController class]);
    LCHookVCClassIfNeeded([UITabBarController class]);
    LCHookAllActiveViewControllers();
}

static void LCRefreshInterfaceOrientationsNow(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gForceAutoRotateEnabled) {
            LCHookAllActiveViewControllers();
        } else {
            LCRestoreOrientationHooks();
        }
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *win in windowScene.windows) {
                UIViewController *vc = win.rootViewController;
                while (vc) {
                    if ([vc respondsToSelector:@selector(setNeedsUpdateOfSupportedInterfaceOrientations)]) {
                        [vc setNeedsUpdateOfSupportedInterfaceOrientations];
                    }
                    vc = vc.presentedViewController;
                }
            }
        }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [UIViewController attemptRotationToDeviceOrientation];
#pragma clang diagnostic pop
    });
}

static NSString *LCScreenScaleKeyForFolder(NSString *folderName) {
    if (!folderName.length) {
        return @"LCPlus_ScreenScale_default";
    }
    return [NSString stringWithFormat:@"LCPlus_ScreenScale_%@", folderName];
}

static CGFloat LCLoadScreenScaleForFolder(NSString *folderName) {
    NSNumber *shared = LCSharedFolderNumberMap(@"screenScaleFolders")[folderName ?: @""];
    if (![shared isKindOfClass:NSNumber.class]) {
        shared = LCPreferenceValueWithLegacyKey([NSUserDefaults standardUserDefaults], LCScreenScaleKeyForFolder(folderName));
    }
    if (![shared isKindOfClass:NSNumber.class]) return 1.0;
    CGFloat s = (CGFloat)shared.doubleValue;
    if (s < 0.5 || s > 2.0) return 1.0;
    return s;
}

static void LCSaveScreenScaleSettingForFolder(NSString *folderName, CGFloat scale) {
    CGFloat clamped = MIN(MAX(scale, 0.5), 2.0);
    if (!folderName.length) return;
    if (!LCCommitConfig(NO, ^(NSMutableDictionary *config) {
        LCUpdateFolder(config, @"screenScaleFolders", folderName, @(clamped), NO);
    })) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setDouble:(double)clamped forKey:LCScreenScaleKeyForFolder(folderName)];
    [ud synchronize];
}

static void LCMigratePerAppSettingsForFolderToShared(NSString *folderName) {
    if (!folderName.length) return;
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSNumber *rotate = LCPreferenceValueWithLegacyKey(ud, LCForceAutoRotateKeyForFolder(folderName));
    NSNumber *scale = LCPreferenceValueWithLegacyKey(ud, LCScreenScaleKeyForFolder(folderName));
    if (!rotate && !scale) return;
    LCCommitConfig(NO, ^(NSMutableDictionary *config) {
        if ([config[@"skipLegacyImport"] boolValue]) return;
        if (rotate) LCUpdateFolder(config, @"forceAutoRotateFolders", folderName, @(rotate.boolValue), YES);
        if (scale.doubleValue >= 0.5 && scale.doubleValue <= 2.0)
            LCUpdateFolder(config, @"screenScaleFolders", folderName, @(scale.doubleValue), YES);
    });
}

static BOOL LCShouldScaleWindow(UIWindow *win) {
    if (!win) return NO;
    Class overlayWinCls = NSClassFromString(@"LCPlusOverlayWindow");
    if (overlayWinCls && [win isKindOfClass:overlayWinCls]) return NO;
    NSString *clsName = NSStringFromClass([win class]);
    if ([clsName containsString:@"Keyboard"] || [clsName containsString:@"TextEffects"] || [clsName containsString:@"StatusBar"]) {
        return NO;
    }
    return YES;
}

static void LCApplyScaleToWindow(UIWindow *win) {
    if (!LCShouldScaleWindow(win)) return;
    UIWindowScene *ws = win.windowScene;
    CGRect sceneBounds = ws ? ws.coordinateSpace.bounds : [UIScreen mainScreen].bounds;
    if (sceneBounds.size.width <= 0 || sceneBounds.size.height <= 0) return;

    gIsApplyingWindowScale = YES;
    if (fabs(gScreenScale - 1.0) < 0.01) {
        win.transform = CGAffineTransformIdentity;
        win.bounds = CGRectMake(0, 0, sceneBounds.size.width, sceneBounds.size.height);
        win.center = CGPointMake(CGRectGetMidX(sceneBounds), CGRectGetMidY(sceneBounds));
    } else {
        CGFloat scaledW = sceneBounds.size.width / gScreenScale;
        CGFloat scaledH = sceneBounds.size.height / gScreenScale;
        win.bounds = CGRectMake(0, 0, scaledW, scaledH);
        win.center = CGPointMake(CGRectGetMidX(sceneBounds), CGRectGetMidY(sceneBounds));
        win.transform = CGAffineTransformMakeScale(gScreenScale, gScreenScale);
    }
    gIsApplyingWindowScale = NO;
}

static void hook_Window_setFrame(id self, SEL _cmd, CGRect frame) {
    if (orig_Window_setFrame) {
        orig_Window_setFrame(self, _cmd, frame);
    }
    if (!gIsApplyingWindowScale && fabs(gScreenScale - 1.0) >= 0.01 && [self isKindOfClass:[UIWindow class]]) {
        LCApplyScaleToWindow((UIWindow *)self);
    }
}

static void LCInstallScaleHooksIfNeeded(void) {
    if (gScaleHooksInstalled) return;
    gScaleHooksInstalled = YES;
    Method mSetFrame = class_getInstanceMethod([UIWindow class], @selector(setFrame:));
    if (mSetFrame && method_getImplementation(mSetFrame) != (IMP)hook_Window_setFrame) {
        orig_Window_setFrame = (void (*)(id, SEL, CGRect))method_setImplementation(mSetFrame, (IMP)hook_Window_setFrame);
    }
}

static char LCScaleOwner;

static BOOL LCFrontWindowVisible(UIView *view) {
    for (UIView *sibling in view.superview.subviews.reverseObjectEnumerator) {
        if (!sibling.hidden && sibling.alpha > 0.1) return sibling == view;
    }
    return NO;
}

static NSString *LCWindowUUID(UIViewController *vc) {
    @try {
        id uuid = [vc valueForKey:@"dataUUID"];
        if ([uuid isKindOfClass:NSString.class] && [uuid length]) return uuid;
    } @catch (__unused NSException *e) {}
    return nil;
}

static void LCApplyGuestScale(UIViewController *window, NSString *uuid, CGFloat scale) {
    if (!window || !uuid.length || ![LCWindowUUID(window) isEqual:uuid] || scale < 0.5 || scale > 2.0) return;
    @try {
        id scene = [window valueForKey:@"appSceneVC"];
        if (!scene) return;
        [window setValue:@(scale) forKey:@"scaleRatio"];
        [scene setValue:@(scale) forKey:@"scaleRatio"];
        UIView *view = [scene valueForKey:@"contentView"];
        if (!view) return;
        if ([[scene valueForKey:@"usesHostingControllerAPI"] boolValue])
            view.transform = CGAffineTransformMakeScale(scale, scale);
        else view.layer.sublayerTransform = CATransform3DMakeScale(scale, scale, 1);
        SEL update = NSSelectorFromString(@"updateFrameWithSettingsBlock:");
        if ([scene respondsToSelector:update]) ((void (*)(id, SEL, id))objc_msgSend)(scene, update, nil);
        objc_setAssociatedObject(window, &LCScaleOwner, uuid, OBJC_ASSOCIATION_COPY_NONATOMIC);
    } @catch (__unused NSException *e) {}
}

static void LCRestoreGuestScale(UIViewController *window, NSString *uuid) {
    if (!window || !uuid.length || [objc_getAssociatedObject(window, &LCScaleOwner) isEqual:uuid]) return;
    NSNumber *saved = LCSharedFolderNumberMap(@"multitaskScales")[uuid];
    if ([saved isKindOfClass:NSNumber.class]) LCApplyGuestScale(window, uuid, saved.doubleValue);
    else objc_setAssociatedObject(window, &LCScaleOwner, uuid, OBJC_ASSOCIATION_COPY_NONATOMIC);
}

static void LCApplyScreenScaleNow(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gIsMultitaskHostMode) return;
        LCInstallScaleHooksIfNeeded();
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            for (UIWindow *win in windowScene.windows) {
                LCApplyScaleToWindow(win);
            }
        }
    });
}

// MARK: - LCPlusAppInfo 实现

@interface LCPlusAppInfo ()
@property(nonatomic, strong) NSURL *bundleURL;
@property(nonatomic) BOOL singleGuestActive;
@property(nonatomic, copy) NSString *gridKey;
@property(nonatomic) BOOL lcHidden;
@end

@implementation LCPlusAppInfo

- (instancetype)initWithName:(NSString *)name
                  folderName:(NSString *)folderName
                    dataUUID:(NSString *)dataUUID
                        icon:(nullable UIImage *)icon
                isJITEnabled:(BOOL)isJITEnabled {
    self = [super init];
    if (self) {
        _name = [name copy] ?: @"";
        _folderName = [folderName copy] ?: @"";
        _dataUUID = [dataUUID copy] ?: @"";
        _icon = icon;
        _isJITEnabled = isJITEnabled;
    }
    return self;
}

@end

// The scan already provides natural name order. Only idle pins need a different order.
static NSArray *LCSidebarGroups(NSArray<LCPlusAppInfo *> *apps, NSOrderedSet *pins, BOOL multitask,
                                 NSString *focused, NSSet *running) {
    NSMutableArray *front = [NSMutableArray new], *back = [NSMutableArray new];
    NSMutableArray *pinned = [NSMutableArray new], *others = [NSMutableArray new];
    NSMutableDictionary *idlePins = pins.count ? [NSMutableDictionary new] : nil;
    for (LCPlusAppInfo *app in apps) {
        NSString *uuid = app.dataUUID;
        if (multitask ? (uuid.length && [uuid isEqual:focused]) : app.singleGuestActive)
            [front addObject:app];
        else if (multitask && uuid.length && [running containsObject:uuid])
            [back addObject:app];
        else if ([pins containsObject:app.folderName])
            idlePins[app.folderName] = app;
        else [others addObject:app];
    }
    for (NSString *folder in pins) {
        LCPlusAppInfo *app = idlePins[folder];
        if (app) [pinned addObject:app];
    }
    return @[front, back, pinned, others];
}

static BOOL LCSameSidebarApp(LCPlusAppInfo *a, LCPlusAppInfo *b) {
    return a.icon == b.icon && a.isJITEnabled == b.isJITEnabled && [a.name isEqual:b.name] &&
        [a.folderName isEqual:b.folderName] && [a.dataUUID isEqual:b.dataUUID] &&
        [a.bundleIdentifier isEqual:b.bundleIdentifier] && [a.bundleURL isEqual:b.bundleURL];
}

// MARK: - 单任务悬浮微珠视图 (LCPlusBeadView)

static CGPoint LCBeadDragCenter(CGPoint origin, CGPoint start, CGPoint touch, CGSize canvas) {
    CGFloat x = origin.x + (touch.x - start.x);
    CGFloat y = origin.y + (touch.y - start.y);
    return CGPointMake(MIN(MAX(15, x), canvas.width - 15), MIN(MAX(21, y), canvas.height - 21));
}

static BOOL LCShouldOpenDrawer(CGPoint translation, BOOL right) {
    CGFloat inward = right ? -translation.x : translation.x;
    return inward >= 15 && inward > fabs(translation.y);
}

@interface LCPlusBeadView : UIView

@property (nonatomic, assign) BOOL isPinnedRight;
@property (nonatomic, copy, nullable) void (^onSwipeToOpen)(void);
@property (nonatomic, readonly) BOOL movingBead;
@property (nonatomic, copy, nullable) void (^onPanEnded)(CGPoint center);


@end

@implementation LCPlusBeadView {
    UIView *_grabberBarView;
    BOOL _didTriggerSwipeOpen;
    CGPoint _dragStart;
    CGPoint _dragOrigin;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _isPinnedRight = YES;
        [self setupUI];
    }
    return self;
}

- (void)setIsPinnedRight:(BOOL)isPinnedRight {
    if (_isPinnedRight != isPinnedRight) {
        _isPinnedRight = isPinnedRight;
        [self setNeedsLayout];
    }
}

- (void)setupUI {
    self.clipsToBounds = NO;
    self.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.004];
    self.autoresizingMask = UIViewAutoresizingNone;

    _grabberBarView = [UIView new];
    _grabberBarView.userInteractionEnabled = NO;
    [self addSubview:_grabberBarView];

    // 普通轻滑仅用于向内呼出抽屉，绝不位移微珠
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    [self addGestureRecognizer:pan];

    // 按住 0.5 秒后解锁拖动位移
    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPressMove:)];
    longPress.minimumPressDuration = 0.5;
    longPress.cancelsTouchesInView = YES;
    [self addGestureRecognizer:longPress];
}

// Both shapes run clockwise from the top, with four matching cubic segments.
// The same path drives the blur mask, shadow, tint and highlights during a drag.
- (UIBezierPath *)bezelBulgePathForSize:(CGSize)size depth:(CGFloat)depth pinnedRight:(BOOL)right openCurveOnly:(BOOL)openOnly {
    CGFloat x = size.width / 2, y = size.height / 2;
    CGFloat edge = x + (right ? 15 : -15);
    CGFloat r = 21, k = r * 0.55228475;
    CGFloat top = _movingBead ? y - r : 0;
    CGFloat bottom = _movingBead ? y + r : size.height;
    CGFloat mid = _movingBead ? x : edge;
    CGFloat left = _movingBead ? x - r : edge - (right ? depth : 0);
    CGFloat rightX = _movingBead ? x + r : edge + (right ? 0 : depth);
    CGFloat dx = _movingBead ? k : 0;
    CGFloat dy = _movingBead ? 0 : size.height * 0.22;
    CGFloat tangent = _movingBead ? k : size.height * 0.16;
    UIBezierPath *path = [UIBezierPath bezierPath];
    [path moveToPoint:CGPointMake(mid, top)];
    [path addCurveToPoint:CGPointMake(rightX, y) controlPoint1:CGPointMake(mid+dx, top+dy) controlPoint2:CGPointMake(rightX, y-tangent)];
    [path addCurveToPoint:CGPointMake(mid, bottom) controlPoint1:CGPointMake(rightX, y+tangent) controlPoint2:CGPointMake(mid+dx, bottom-dy)];
    [path addCurveToPoint:CGPointMake(left, y) controlPoint1:CGPointMake(mid-dx, bottom-dy) controlPoint2:CGPointMake(left, y+tangent)];
    [path addCurveToPoint:CGPointMake(mid, top) controlPoint1:CGPointMake(left, y-tangent) controlPoint2:CGPointMake(mid-dx, top+dy)];
    if (!openOnly) [path closePath];
    return path;
}

- (void)animateBezelBulgeDepth:(CGFloat)depth duration:(CFTimeInterval)duration {
    CGSize sz = _grabberBarView.bounds.size;
    if (sz.width <= 0 || sz.height <= 0) return;
    if (UIAccessibilityIsReduceMotionEnabled()) duration = 0;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    UIBezierPath *fillPath = [self bezelBulgePathForSize:sz depth:depth pinnedRight:self.isPinnedRight openCurveOnly:NO];
    UIBezierPath *rimPath = [self bezelBulgePathForSize:sz depth:depth pinnedRight:self.isPinnedRight openCurveOnly:YES];

    void (^morphShape)(CAShapeLayer *, CGPathRef, NSString *) = ^(CAShapeLayer *shape, CGPathRef targetPath, NSString *key) {
        if (!shape) return;
        CGPathRef source = ((CAShapeLayer *)shape.presentationLayer).path ?: shape.path;
        if (duration > 0 && source) {
            CABasicAnimation *anim = [CABasicAnimation animationWithKeyPath:@"path"];
            anim.fromValue = (__bridge id)source;
            anim.toValue = (__bridge id)targetPath;
            anim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            anim.duration = duration;
            [shape addAnimation:anim forKey:key];
        } else [shape removeAnimationForKey:key];
        shape.path = targetPath;
    };

    UIView *glassHost = [_grabberBarView viewWithTag:9093];
    if (glassHost && [glassHost.layer.mask isKindOfClass:[CAShapeLayer class]]) {
        morphShape((CAShapeLayer *)glassHost.layer.mask, fillPath.CGPath, @"bezelGlassMask");
    }
    for (CALayer *sub in _grabberBarView.layer.sublayers) {
        if ([sub.name isEqualToString:@"lcBezelShadow"] && [sub isKindOfClass:[CAShapeLayer class]]) {
            morphShape((CAShapeLayer *)sub, fillPath.CGPath, @"bezelShadow");
        } else if ([sub.name isEqualToString:@"lcBezelBody"] && [sub.mask isKindOfClass:[CAShapeLayer class]]) {
            morphShape((CAShapeLayer *)sub.mask, fillPath.CGPath, @"bezelBodyMask");
        } else if ([sub.name isEqualToString:@"lcBezelDarkRim"] && [sub isKindOfClass:[CAShapeLayer class]]) {
            morphShape((CAShapeLayer *)sub, rimPath.CGPath, @"bezelDarkRim");
        } else if ([sub.name isEqualToString:@"lcBezelRimGrad"] && [sub.mask isKindOfClass:[CAShapeLayer class]]) {
            morphShape((CAShapeLayer *)sub.mask, rimPath.CGPath, @"bezelRimGrad");
        }
    }
    [CATransaction commit];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    CGFloat w = MAX(46, self.bounds.size.width);
    CGFloat h = self.bounds.size.height;
    CGFloat screenScale = [UIScreen mainScreen].scale;

    _grabberBarView.frame = CGRectMake((self.bounds.size.width-w)/2, 0, w, h);
    _grabberBarView.backgroundColor = [UIColor clearColor];
    _grabberBarView.layer.cornerRadius = 0.0;

    CAShapeLayer *bezelShadow = nil;
    CAGradientLayer *bezelBody = nil;
    CAShapeLayer *bezelDarkRim = nil;
    CAGradientLayer *bezelRimGrad = nil;
    for (CALayer *sub in _grabberBarView.layer.sublayers) {
        if ([sub.name isEqualToString:@"lcBezelShadow"]) {
            bezelShadow = (CAShapeLayer *)sub;
        } else if ([sub.name isEqualToString:@"lcBezelBody"]) {
            bezelBody = (CAGradientLayer *)sub;
        } else if ([sub.name isEqualToString:@"lcBezelDarkRim"]) {
            bezelDarkRim = (CAShapeLayer *)sub;
        } else if ([sub.name isEqualToString:@"lcBezelRimGrad"]) {
            bezelRimGrad = (CAGradientLayer *)sub;
        }
    }
    CGFloat restDepth = 10.5;
    UIBezierPath *fillPath = [self bezelBulgePathForSize:CGSizeMake(w, h) depth:restDepth pinnedRight:self.isPinnedRight openCurveOnly:NO];
    UIBezierPath *rimPath = [self bezelBulgePathForSize:CGSizeMake(w, h) depth:restDepth pinnedRight:self.isPinnedRight openCurveOnly:YES];

    NSArray *bodyColors = @[
        (__bridge id)[UIColor colorWithWhite:0.50 alpha:0.10].CGColor,
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.04].CGColor
    ];
    UIColor *darkRimColor = [UIColor colorWithWhite:0.0 alpha:0.20];
    NSArray *rimGradColors = @[
        (__bridge id)[UIColor clearColor].CGColor,
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.65].CGColor,
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.96].CGColor,
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.65].CGColor,
        (__bridge id)[UIColor clearColor].CGColor
    ];

    // Layer 1: 贴边接触微影（极紧致 2pt 阴影，白底托出玻璃立体厚度）
    if (!bezelShadow) {
        bezelShadow = [CAShapeLayer layer];
        bezelShadow.name = @"lcBezelShadow";
        bezelShadow.contentsScale = screenScale;
        bezelShadow.fillColor = [UIColor colorWithWhite:0.0 alpha:0.04].CGColor;
        bezelShadow.shadowColor = [UIColor blackColor].CGColor;
        bezelShadow.shadowOpacity = 0.22;
        bezelShadow.shadowRadius = 2.4;
        bezelShadow.shadowOffset = CGSizeZero;
        [_grabberBarView.layer insertSublayer:bezelShadow atIndex:0];
    }
    bezelShadow.frame = CGRectMake(0, 0, w, h);
    bezelShadow.path = fillPath.CGPath;

    // Layer 2: 真实实时光学毛玻璃折射容器（父容器由精确贝塞尔 CAShapeLayer 裁剪，零矩形痕迹）
    UIView *glassHost = [_grabberBarView viewWithTag:9093];
    if (!glassHost) {
        glassHost = [[UIView alloc] initWithFrame:CGRectMake(0, 0, w, h)];
        glassHost.tag = 9093;
        glassHost.userInteractionEnabled = NO;
        glassHost.backgroundColor = [UIColor clearColor];
        UIVisualEffectView *blurV = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial]];
        blurV.frame = glassHost.bounds;
        blurV.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [glassHost addSubview:blurV];
        CAShapeLayer *glassMask = [CAShapeLayer layer];
        glassMask.contentsScale = screenScale;
        glassMask.fillColor = [UIColor whiteColor].CGColor;
        glassHost.layer.mask = glassMask;
        [_grabberBarView addSubview:glassHost];
    }
    glassHost.frame = CGRectMake(0, 0, w, h);
    glassHost.layer.mask.frame = glassHost.bounds;
    ((CAShapeLayer *)glassHost.layer.mask).path = fillPath.CGPath;

    // Layer 3: 轻透表面光泽渐变（叠加于真实毛玻璃之上）
    if (!bezelBody) {
        bezelBody = [CAGradientLayer layer];
        bezelBody.name = @"lcBezelBody";
        bezelBody.contentsScale = screenScale;
        CAShapeLayer *bodyMask = [CAShapeLayer layer];
        bodyMask.contentsScale = screenScale;
        bodyMask.fillColor = [UIColor whiteColor].CGColor;
        bezelBody.mask = bodyMask;
        [_grabberBarView.layer addSublayer:bezelBody];
    }
    bezelBody.frame = CGRectMake(0, 0, w, h);
    bezelBody.colors = bodyColors;
    bezelBody.startPoint = self.isPinnedRight ? CGPointMake(1.0, 0.5) : CGPointMake(0.0, 0.5);
    bezelBody.endPoint = self.isPinnedRight ? CGPointMake(0.0, 0.5) : CGPointMake(1.0, 0.5);
    bezelBody.mask.frame = bezelBody.bounds;
    ((CAShapeLayer *)bezelBody.mask).path = fillPath.CGPath;

    // Layer 4: 1.0pt 锐利暗色蚀刻细边（白底勾勒利落玻璃切面，黑底自动隐形）
    if (!bezelDarkRim) {
        bezelDarkRim = [CAShapeLayer layer];
        bezelDarkRim.name = @"lcBezelDarkRim";
        bezelDarkRim.contentsScale = screenScale;
        bezelDarkRim.fillColor = [UIColor clearColor].CGColor;
        bezelDarkRim.lineWidth = 1.05;
        bezelDarkRim.lineCap = kCALineCapRound;
        CAGradientLayer *darkFade = [CAGradientLayer layer];
        darkFade.contentsScale = screenScale;
        darkFade.colors = @[
            (__bridge id)[UIColor clearColor].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.65].CGColor,
            (__bridge id)[UIColor whiteColor].CGColor,
            (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.65].CGColor,
            (__bridge id)[UIColor clearColor].CGColor
        ];
        darkFade.locations = @[@0.04, @0.22, @0.50, @0.78, @0.96];
        darkFade.startPoint = CGPointMake(0.5, 0.0);
        darkFade.endPoint = CGPointMake(0.5, 1.0);
        bezelDarkRim.mask = darkFade;
        [_grabberBarView.layer addSublayer:bezelDarkRim];
    }
    bezelDarkRim.strokeColor = darkRimColor.CGColor;
    bezelDarkRim.frame = CGRectMake(0, 0, w, h);
    bezelDarkRim.mask.frame = bezelDarkRim.bounds;
    bezelDarkRim.path = rimPath.CGPath;

    // Layer 5: 0.9pt Retina 晶体高光棱边（黑底亮白/极光流光，白底与暗边构成双层玻璃倒角）
    if (!bezelRimGrad) {
        bezelRimGrad = [CAGradientLayer layer];
        bezelRimGrad.name = @"lcBezelRimGrad";
        bezelRimGrad.contentsScale = screenScale;
        bezelRimGrad.locations = @[@0.04, @0.24, @0.50, @0.76, @0.96];
        bezelRimGrad.startPoint = CGPointMake(0.5, 0.0);
        bezelRimGrad.endPoint = CGPointMake(0.5, 1.0);
        CAShapeLayer *rimMask = [CAShapeLayer layer];
        rimMask.contentsScale = screenScale;
        rimMask.fillColor = [UIColor clearColor].CGColor;
        rimMask.strokeColor = [UIColor whiteColor].CGColor;
        rimMask.lineWidth = 0.9;
        rimMask.lineCap = kCALineCapRound;
        bezelRimGrad.mask = rimMask;
        [_grabberBarView.layer addSublayer:bezelRimGrad];
    }
    bezelRimGrad.colors = rimGradColors;
    bezelRimGrad.frame = CGRectMake(0, 0, w, h);
    bezelRimGrad.mask.frame = bezelRimGrad.bounds;
    ((CAShapeLayer *)bezelRimGrad.mask).path = rimPath.CGPath;
    [CATransaction commit];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    [self animateBezelBulgeDepth:18.0 duration:0.26];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    if (!_movingBead) [self animateBezelBulgeDepth:10.5 duration:0.36];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    if (!_movingBead) [self animateBezelBulgeDepth:10.5 duration:0.36];
}

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    // 扩展微珠触摸热区，便于单手贴边快速侧滑呼出
    return CGRectContainsPoint(CGRectInset(self.bounds, -24.0, -16.0), point);
}

- (void)handlePan:(UIPanGestureRecognizer *)gesture {
    UIView *superview = self.superview;
    if (!superview) return;

    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
            _didTriggerSwipeOpen = NO;
            [self animateBezelBulgeDepth:15.0 duration:0.22];
            break;
        case UIGestureRecognizerStateChanged: {
            if (_didTriggerSwipeOpen) return;
            CGPoint translation = [gesture translationInView:superview];
            CGFloat pull = self.isPinnedRight ? MAX(0.0, -translation.x) : MAX(0.0, translation.x);
            CGFloat dynamicDepth = MIN(10.5 + pull * 0.78, 26.0);
            [self animateBezelBulgeDepth:dynamicDepth duration:0.0];
            if (LCShouldOpenDrawer(translation, self.isPinnedRight)) {
                _didTriggerSwipeOpen = YES;
                [self animateBezelBulgeDepth:10.5 duration:0.32];
                if (self.onSwipeToOpen) self.onSwipeToOpen();
            }
            break;
        }
        case UIGestureRecognizerStateEnded:
            if (!_didTriggerSwipeOpen && LCShouldOpenDrawer([gesture translationInView:superview], self.isPinnedRight))
                if (self.onSwipeToOpen) self.onSwipeToOpen();
            __attribute__((fallthrough));
        case UIGestureRecognizerStateCancelled:
            _didTriggerSwipeOpen = NO;
            [self animateBezelBulgeDepth:10.5 duration:0.36];
            break;
        default:
            break;
    }
}

- (void)handleLongPressMove:(UILongPressGestureRecognizer *)gesture {
    UIView *superview = self.superview;
    if (!superview) return;
    CGPoint loc = [gesture locationInView:superview];

    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
            _dragOrigin = self.center;
            _dragStart = loc;
            _movingBead = YES;
            [self animateBezelBulgeDepth:21 duration:0.24];
            // Keep the original contact offset until the finger actually moves.
            break;
        }
        case UIGestureRecognizerStateChanged:
            self.center = LCBeadDragCenter(_dragOrigin, _dragStart, loc, superview.bounds.size);
            break;
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled:
        case UIGestureRecognizerStateFailed: {
            if (!_movingBead) break;

            CGPoint target = gesture.state == UIGestureRecognizerStateEnded ? self.center : _dragOrigin;
            if (self.onPanEnded) self.onPanEnded(target);
            _movingBead = NO;
            [self animateBezelBulgeDepth:10.5 duration:0.32];
            break;
        }
        default:
            break;
    }
}

@end

// MARK: - 画中画管理器 (LCPictureInPictureManager)

@interface LCPictureInPictureManager : NSObject <AVPictureInPictureControllerDelegate>

@property (nonatomic, strong, nullable) AVPictureInPictureController *pipController;
@property (nonatomic, strong, nullable) AVPictureInPictureVideoCallViewController *videoCallVC;
@property (nonatomic, strong, nullable) UIView *wrapperView;
@property (nonatomic, weak, nullable) UIWindow *sourceWindow;
@property (nonatomic, weak, nullable) UIView *capturedView;
@property (nonatomic, weak) UIView *originalParent;
@property (nonatomic) NSUInteger originalIndex;
@property (nonatomic) CGRect savedBounds;
@property (nonatomic) CGRect parentBounds;
@property (nonatomic) CGPoint savedCenter;
@property (nonatomic, copy) NSString *oldCategory;
@property (nonatomic, copy) NSString *oldMode;
@property (nonatomic) AVAudioSessionCategoryOptions oldOptions;
@property (nonatomic, copy) void (^startupCompletion)(BOOL, NSString *);
@property (nonatomic, assign) UIViewAutoresizing savedAutoresizingMask;
@property (nonatomic, assign) CGAffineTransform savedTransform;
@property (nonatomic, copy, nullable) void (^onPiPStateChanged)(BOOL active);
// LiveContainer 的 PiPManager +shared 初始化时会设置并激活 Playback 音频会话。
// 未主动使用画中画时不能为了刷新按钮状态去访问它。
@property (nonatomic, assign) BOOL hostPiPManagerLoaded;

+ (instancetype)sharedManager;
- (BOOL)isPiPActive;
- (void)togglePiPWithCompletion:(nullable void (^)(BOOL active, NSString * _Nullable errorMessage))completion;
- (void)stopPiP;

@end

@implementation LCPictureInPictureManager

+ (instancetype)sharedManager {
    static LCPictureInPictureManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[LCPictureInPictureManager alloc] init];
    });
    return instance;
}

- (BOOL)isPiPActive {
    if (gIsMultitaskHostMode) {
        // 访问 PiPManager.shared 会执行其 -init（切到 Playback 并激活音频会话），
        // 不能在打开侧边栏时为了刷新按钮状态而触发。只有用户主动用过画中画后才查询。
        if (!self.hostPiPManagerLoaded) return NO;
        Class pipCls = NSClassFromString(@"PiPManager");
        if (pipCls && [pipCls respondsToSelector:@selector(shared)]) {
            id pipMgr = [pipCls valueForKey:@"shared"];
            if (pipMgr) {
                @try {
                    return [[pipMgr valueForKey:@"isPiP"] boolValue];
                } @catch (__unused NSException *e) {}
            }
        }
        return NO;
    }
    return self.pipController && self.pipController.isPictureInPictureActive;
}

- (nullable UIWindow *)findPrimaryTargetWindow {
    Class overlayWinCls = NSClassFromString(@"LCPlusOverlayWindow");
    UIWindow *fallback = nil;
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        for (UIWindow *win in ws.windows) {
            if (overlayWinCls && [win isKindOfClass:overlayWinCls]) continue;
            if (win.hidden || !win.rootViewController) continue;
            NSString *clsName = NSStringFromClass([win class]);
            if ([clsName containsString:@"Keyboard"] || [clsName containsString:@"TextEffects"] || [clsName containsString:@"StatusBar"]) continue;
            if (win.isKeyWindow) return win;
            if (!fallback) fallback = win;
        }
    }
    return fallback;
}

- (void)togglePiPWithCompletion:(nullable void (^)(BOOL active, NSString * _Nullable errorMessage))completion {
    if (gIsMultitaskHostMode) {
        Class pipCls = NSClassFromString(@"PiPManager");
        if (pipCls && [pipCls respondsToSelector:@selector(shared)]) {
            self.hostPiPManagerLoaded = YES;
            id pipMgr = [pipCls valueForKey:@"shared"];
            if (pipMgr) {
                BOOL activeNow = NO;
                @try { activeNow = [[pipMgr valueForKey:@"isPiP"] boolValue]; } @catch (__unused NSException *e) {}
                if (activeNow) {
                    [pipMgr performSelector:NSSelectorFromString(@"stopPiP")];
                    if (completion) completion(NO, nil);
                    return;
                }
                Class dvcCls = NSClassFromString(@"DecoratedAppSceneViewController");
                UIViewController *activeDVC = nil;
                for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                    if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                    for (UIWindow *win in ((UIWindowScene *)scene).windows) {
                        if (win.hidden || !win.rootViewController || !dvcCls) continue;
                        NSMutableArray<UIViewController *> *q = [NSMutableArray arrayWithObject:win.rootViewController];
                        while (q.count > 0) {
                            UIViewController *vc = q.firstObject;
                            [q removeObjectAtIndex:0];
                            if ([vc isKindOfClass:dvcCls] && !vc.view.hidden && vc.view.window) activeDVC = vc;
                            if (vc.presentedViewController) [q addObject:vc.presentedViewController];
                            [q addObjectsFromArray:vc.childViewControllers];
                        }
                    }
                }
                if (activeDVC) {
                    id appSceneVC = [activeDVC valueForKey:@"appSceneVC"];
                    if (appSceneVC && [pipMgr respondsToSelector:NSSelectorFromString(@"startPiPWithVC:")]) {
                        [pipMgr performSelector:NSSelectorFromString(@"startPiPWithVC:") withObject:appSceneVC];
                        if (completion) completion(YES, nil);
                        return;
                    }
                }
            }
        }
        // 多任务宿主模式下绝不回退截取宿主 LC 的 UIWindow！
        if (completion) completion(NO, @"未找到活跃的多任务子进程窗口");
        return;
    }

    if ([self isPiPActive]) {
        [self stopPiP];
        if (completion) completion(NO, nil);
        return;
    }

    if (self.pipController) {
        if (completion) completion(NO, @"画中画正在切换，请稍候");
        return;
    }
    if (![AVPictureInPictureController isPictureInPictureSupported]) {
        if (completion) completion(NO, @"当前设备或容器不支持画中画");
        return;
    }

    UIWindow *targetWin = [self findPrimaryTargetWindow];
    if (!targetWin || !targetWin.rootViewController.view) {
        if (completion) completion(NO, @"未找到可投屏的应用窗口");
        return;
    }

    AVAudioSession *audio = AVAudioSession.sharedInstance;
    NSError *audioErr = nil;
    // Keep existing recording and media sessions intact.
    if ([audio.category isEqual:AVAudioSessionCategoryAmbient] || [audio.category isEqual:AVAudioSessionCategorySoloAmbient]) {
        self.oldCategory = audio.category;
        self.oldMode = audio.mode;
        self.oldOptions = audio.categoryOptions;
        if (![audio setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault
                        options:AVAudioSessionCategoryOptionMixWithOthers error:&audioErr] ||
            ![audio setActive:YES error:&audioErr]) {
            [self cleanupAndRestore];
            if (completion) completion(NO, audioErr.localizedDescription ?: @"无法启用画中画音频");
            return;
        }
    }

    CGSize sourceSize = targetWin.bounds.size;
    if (sourceSize.width < 10 || sourceSize.height < 10) {
        sourceSize = CGSizeMake(320.0, 480.0);
    }

    AVPictureInPictureVideoCallViewController *vc = [[AVPictureInPictureVideoCallViewController alloc] init];
    vc.preferredContentSize = sourceSize;

    UIView *wrapper = [[UIView alloc] initWithFrame:CGRectMake(0, 0, sourceSize.width, sourceSize.height)];
    wrapper.layer.anchorPoint = CGPointZero;
    wrapper.layer.position = CGPointZero;
    [vc.view addSubview:wrapper];

    AVPictureInPictureControllerContentSource *contentSource = [[AVPictureInPictureControllerContentSource alloc] initWithActiveVideoCallSourceView:targetWin contentViewController:vc];
    AVPictureInPictureController *controller = [[AVPictureInPictureController alloc] initWithContentSource:contentSource];
    if (!controller) {
        [self cleanupAndRestore];
        if (completion) completion(NO, @"无法创建画中画控制器");
        return;
    }
    self.startupCompletion = completion ?: ^(BOOL active, NSString *message) {};
    controller.canStartPictureInPictureAutomaticallyFromInline = YES;
    controller.delegate = self;
    SEL controlsSel = NSSelectorFromString(@"setControlsStyle:");
    if ([controller respondsToSelector:controlsSel]) {
        @try {
            [controller setValue:@(1) forKey:@"controlsStyle"];
        } @catch (__unused NSException *e) {}
    }

    self.sourceWindow = targetWin;
    self.videoCallVC = vc;
    self.wrapperView = wrapper;
    self.pipController = controller;

    [vc.view addObserver:self forKeyPath:@"bounds" options:NSKeyValueObservingOptionNew | NSKeyValueObservingOptionInitial context:nil];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.pipController != controller) return;
        [controller startPictureInPicture];
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self.pipController != controller || controller.isPictureInPictureActive || !self.startupCompletion) return;
        void (^callback)(BOOL, NSString *) = self.startupCompletion;
        [controller stopPictureInPicture];
        [self cleanupAndRestore];
        if (callback) callback(NO, @"画中画启动超时");
    });
}

- (void)stopPiP {
    if (self.pipController && self.pipController.isPictureInPictureActive) {
        [self.pipController stopPictureInPicture];
    } else {
        [self cleanupAndRestore];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary<NSKeyValueChangeKey,id> *)change context:(void *)context {
    if ([keyPath isEqualToString:@"bounds"] && object == self.videoCallVC.view && self.wrapperView) {
        CGRect rect = self.videoCallVC.view.bounds;
        if (rect.size.width > 1.0 && rect.size.height > 1.0) {
            CGFloat baseW = MAX(self.wrapperView.bounds.size.width, 1.0);
            CGFloat baseH = MAX(self.wrapperView.bounds.size.height, 1.0);
            UIView *currentWrapper = self.wrapperView;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (currentWrapper != self.wrapperView) return;
                self.wrapperView.transform = CGAffineTransformMakeScale(rect.size.width / baseW, rect.size.height / baseH);
            });
        }
    }
}

- (void)cleanupAndRestore {
    if (self.videoCallVC && self.videoCallVC.isViewLoaded) {
        @try {
            [self.videoCallVC.view removeObserver:self forKeyPath:@"bounds"];
        } @catch (__unused NSException *e) {}
    }

    UIWindow *win = self.sourceWindow;
    UIView *view = self.capturedView;
    UIView *parent = self.originalParent ?: win;
    if (self.originalParent && self.originalParent.window != win) parent = win;
    if (parent && view && view.superview == self.wrapperView && win.rootViewController.viewIfLoaded == view) {
        view.transform = CGAffineTransformIdentity;
        view.autoresizingMask = self.savedAutoresizingMask;
        [parent insertSubview:view atIndex:MIN(self.originalIndex, parent.subviews.count)];
        if (CGRectEqualToRect(parent.bounds, self.parentBounds)) {
            view.bounds = self.savedBounds;
            view.center = self.savedCenter;
        } else {
            view.frame = parent.bounds;
        }
        view.transform = self.savedTransform;
        [parent setNeedsLayout];
    }
    self.originalParent = nil;
    self.pipController.delegate = nil;
    self.startupCompletion = nil;
    if (self.oldCategory) {
        AVAudioSession *audio = AVAudioSession.sharedInstance;
        if ([audio.category isEqual:AVAudioSessionCategoryPlayback] && [audio.mode isEqual:AVAudioSessionModeDefault] &&
            audio.categoryOptions == AVAudioSessionCategoryOptionMixWithOthers) {
            [audio setCategory:self.oldCategory mode:self.oldMode options:self.oldOptions error:nil];
        }
        self.oldCategory = nil;
        self.oldMode = nil;
    }

    self.wrapperView.transform = CGAffineTransformIdentity;
    self.wrapperView = nil;
    self.videoCallVC = nil;
    self.pipController = nil;
    self.capturedView = nil;
    self.sourceWindow = nil;

    if (self.onPiPStateChanged) {
        self.onPiPStateChanged(NO);
    }
}

- (void)pictureInPictureControllerWillStartPictureInPicture:(AVPictureInPictureController *)pictureInPictureController {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.pipController != pictureInPictureController || self.capturedView) return;
        UIWindow *win = self.sourceWindow;
        UIView *contentView = win.rootViewController.view;
        if (!win || !contentView || !self.wrapperView || !self.videoCallVC) return;

        self.capturedView = contentView;
        self.originalParent = contentView.superview;
        self.originalIndex = [self.originalParent.subviews indexOfObject:contentView];
        self.parentBounds = self.originalParent.bounds;
        self.savedBounds = contentView.bounds;
        self.savedCenter = contentView.center;
        self.savedAutoresizingMask = contentView.autoresizingMask;
        self.savedTransform = contentView.transform;

        CGSize size = win.bounds.size;
        if (size.width < 10 || size.height < 10) size = CGSizeMake(320.0, 480.0);
        self.wrapperView.frame = CGRectMake(0, 0, size.width, size.height);
        contentView.transform = CGAffineTransformIdentity;
        contentView.frame = CGRectMake(0, 0, size.width, size.height);
        [self.wrapperView addSubview:contentView];
        self.videoCallVC.preferredContentSize = size;

    });
}

- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)controller {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (controller != self.pipController) return;
        void (^callback)(BOOL, NSString *) = self.startupCompletion;
        self.startupCompletion = nil;
        if (callback) callback(YES, nil);
        if (self.onPiPStateChanged) self.onPiPStateChanged(YES);
    });
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)controller {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (controller == self.pipController) [self cleanupAndRestore];
    });
}

- (void)pictureInPictureController:(AVPictureInPictureController *)controller failedToStartPictureInPictureWithError:(NSError *)error {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (controller != self.pipController) return;
        void (^callback)(BOOL, NSString *) = self.startupCompletion;
        [self cleanupAndRestore];
        if (callback) callback(NO, error.localizedDescription ?: @"画中画启动失败");
    });
}

@end

// MARK: - 单任务侧边抽屉面板视图 (LCPlusDrawerView)

@interface LCPlusDrawerView : UIView

@property (nonatomic, copy, nullable) void (^onSelectApp)(LCPlusAppInfo *app);
@property (nonatomic, copy, nullable) void (^onLongPressApp)(LCPlusAppInfo *app);
@property (nonatomic, copy, nullable) void (^onCloseApp)(LCPlusAppInfo *app);
@property (nonatomic, copy, nullable) void (^onReturnHome)(void);
@property (nonatomic, copy, nullable) void (^onLongPressHome)(void);
@property (nonatomic, copy, nullable) void (^onToggleAutoRotate)(BOOL enabled);
@property (nonatomic, copy, nullable) void (^onChangeScreenScale)(CGFloat scale);
@property (nonatomic, copy, nullable) void (^onCommitScreenScale)(CGFloat scale);
@property (nonatomic, copy, nullable) void (^onTogglePiP)(void);
@property (nonatomic, copy, nullable) void (^onToggleTrueFullscreen)(void);
@property (nonatomic, copy, nullable) void (^onOpenSettings)(void);

- (void)reloadWithApps:(NSArray<LCPlusAppInfo *> *)apps foregroundUUID:(nullable NSString *)foregroundUUID runningUUIDs:(nullable NSSet<NSString *> *)runningUUIDs;
- (void)setAutoRotateEnabled:(BOOL)enabled;
- (void)setAutoRotateRowHidden:(BOOL)hidden;
- (void)setScreenScale:(CGFloat)scale;
- (void)setPiPActive:(BOOL)active;
- (void)setTrueFullscreenActive:(BOOL)active;

@end

@implementation LCPlusDrawerView {
    UIView *_contentContainerView;
    UIVisualEffectView *_blurView;
    CAGradientLayer *_glassSheenLayer;
    CAGradientLayer *_borderGradientLayer;
    CAShapeLayer *_borderMaskLayer;
    UIView *_controlsPanel;
    UIStackView *_controlsStack;
    UIView *_scalePopoverBar;
    BOOL _isScalePopoverOpen;
    UIView *_bottomDockContainer;
    UIStackView *_bottomButtonsStack;
    UIButton *_homeActionButton;
    UIButton *_scaleActionButton;
    UILabel *_scaleActionTitleLabel;
    UIButton *_pipActionButton;
    UILabel *_pipActionTitleLabel;
    UIButton *_fullscreenActionButton;
    UILabel *_fullscreenActionTitleLabel;
    UIButton *_rotateActionButton;
    UILabel *_rotateActionTitleLabel;
    UIButton *_settingsActionButton;
    BOOL _isAutoRotateOn;
    UIButton *_scaleValueBadge;
    UISlider *_scaleSlider;
    CGFloat _lastPreviewScale;
    UIScrollView *_scrollView;
    UIStackView *_stackView;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        [self setupUI];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _contentContainerView.frame = self.bounds;
    _glassSheenLayer.frame = _contentContainerView.bounds;
    _borderGradientLayer.frame = _contentContainerView.bounds;
    CGRect borderRect = CGRectInset(_contentContainerView.bounds, 0.5, 0.5);
    _borderMaskLayer.path = [UIBezierPath bezierPathWithRoundedRect:borderRect cornerRadius:31.5].CGPath;
    self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:32.0].CGPath;
    [CATransaction commit];
}

- (void)setupUI {
    // 外层不裁剪以完整渲染浮动柔影；所有内容放入内层 32pt 连续圆角玻璃容器
    self.clipsToBounds = NO;
    self.backgroundColor = [UIColor clearColor];
    self.autoresizingMask = UIViewAutoresizingNone;
    self.layer.shadowColor = [UIColor blackColor].CGColor;
    self.layer.shadowOpacity = 0.42;
    self.layer.shadowRadius = 32.0;
    self.layer.shadowOffset = CGSizeMake(0, 14);

    _contentContainerView = [[UIView alloc] initWithFrame:self.bounds];
    _contentContainerView.clipsToBounds = YES;
    _contentContainerView.backgroundColor = [UIColor colorWithRed:0.06 green:0.07 blue:0.11 alpha:0.24];
    _contentContainerView.layer.cornerRadius = 32.0;
    _contentContainerView.layer.cornerCurve = kCACornerCurveContinuous;
    [self addSubview:_contentContainerView];

    UIBlurEffect *blurEffect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemChromeMaterialDark];
    _blurView = [[UIVisualEffectView alloc] initWithEffect:blurEffect];
    _blurView.frame = _contentContainerView.bounds;
    _blurView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_contentContainerView addSubview:_blurView];

    // Liquid Glass 顶部斜向漫反射高光层
    _glassSheenLayer = [CAGradientLayer layer];
    _glassSheenLayer.colors = @[
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.14].CGColor,
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.03].CGColor,
        (__bridge id)[UIColor clearColor].CGColor
    ];
    _glassSheenLayer.locations = @[@0.0, @0.32, @1.0];
    _glassSheenLayer.startPoint = CGPointMake(0.05, 0.0);
    _glassSheenLayer.endPoint = CGPointMake(0.95, 1.0);
    [_contentContainerView.layer addSublayer:_glassSheenLayer];

    // 1. 全出血通透滚动列表：上下直接以外层 32pt 玻璃边界裁剪，绝无任何内部横线截断边界
    _scrollView = [[UIScrollView alloc] init];
    _scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    _scrollView.showsVerticalScrollIndicator = NO;
    _scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    _scrollView.alwaysBounceVertical = YES;
    _scrollView.contentInset = UIEdgeInsetsMake(14.0, 0.0, 76.0, 0.0);
    [_contentContainerView addSubview:_scrollView];

    _stackView = [[UIStackView alloc] init];
    _stackView.translatesAutoresizingMaskIntoConstraints = NO;
    _stackView.axis = UILayoutConstraintAxisVertical;
    _stackView.spacing = 7.0;
    _stackView.alignment = UIStackViewAlignmentFill;
    _stackView.distribution = UIStackViewDistributionFill;
    [_scrollView addSubview:_stackView];

    [self setupControlsPanel];
    [_contentContainerView addSubview:_controlsPanel];

    // 外圈方向性高光折射边框（左上受光最亮，右下柔和回光，置于最顶层）
    _borderGradientLayer = [CAGradientLayer layer];
    _borderGradientLayer.colors = @[
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.42].CGColor,
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.10].CGColor,
        (__bridge id)[UIColor colorWithWhite:1.0 alpha:0.24].CGColor
    ];
    _borderGradientLayer.locations = @[@0.0, @0.48, @1.0];
    _borderGradientLayer.startPoint = CGPointMake(0.0, 0.0);
    _borderGradientLayer.endPoint = CGPointMake(1.0, 1.0);
    _borderMaskLayer = [CAShapeLayer layer];
    _borderMaskLayer.fillColor = [UIColor clearColor].CGColor;
    _borderMaskLayer.strokeColor = [UIColor whiteColor].CGColor;
    _borderMaskLayer.lineWidth = 1.0;
    _borderGradientLayer.mask = _borderMaskLayer;
    [_contentContainerView.layer addSublayer:_borderGradientLayer];

    [NSLayoutConstraint activateConstraints:@[
        [_scrollView.topAnchor constraintEqualToAnchor:_contentContainerView.topAnchor],
        [_scrollView.leadingAnchor constraintEqualToAnchor:_contentContainerView.leadingAnchor],
        [_scrollView.trailingAnchor constraintEqualToAnchor:_contentContainerView.trailingAnchor],
        [_scrollView.bottomAnchor constraintEqualToAnchor:_contentContainerView.bottomAnchor],

        [_controlsPanel.leadingAnchor constraintEqualToAnchor:_contentContainerView.leadingAnchor constant:11.0],
        [_controlsPanel.trailingAnchor constraintEqualToAnchor:_contentContainerView.trailingAnchor constant:-11.0],
        [_controlsPanel.bottomAnchor constraintEqualToAnchor:_contentContainerView.bottomAnchor constant:-11.0],

        [_stackView.topAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.topAnchor],
        [_stackView.leadingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.leadingAnchor constant:12.0],
        [_stackView.trailingAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.trailingAnchor constant:-12.0],
        [_stackView.bottomAnchor constraintEqualToAnchor:_scrollView.contentLayoutGuide.bottomAnchor],
        [_stackView.widthAnchor constraintEqualToAnchor:_scrollView.frameLayoutGuide.widthAnchor constant:-24.0]
    ]];
}

- (void)handleReturnHome {
    if (self.onReturnHome) self.onReturnHome();
}

- (UIButton *)createBottomActionButtonWithSymbol:(NSString *)symbolName
                                           title:(NSString *)title
                                           tint:(UIColor *)tintColor
                                      titleLabel:(UILabel * __strong *)outTitleLabel
                                          action:(SEL)action {
    UIButton *btn = [UIButton buttonWithType:UIButtonTypeCustom];
    btn.translatesAutoresizingMaskIntoConstraints = NO;
    btn.backgroundColor = [UIColor clearColor];
    btn.layer.cornerRadius = 15.0;
    btn.layer.cornerCurve = kCACornerCurveContinuous;
    btn.layer.borderWidth = 0.0;
    btn.accessibilityLabel = title;
    [btn addTarget:self action:@selector(handleTileTouchDown:) forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
    [btn addTarget:self action:@selector(handleTileTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];
    [btn addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];

    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:16.0 weight:UIImageSymbolWeightSemibold];
    UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbolName withConfiguration:cfg]];
    iv.translatesAutoresizingMaskIntoConstraints = NO;
    iv.userInteractionEnabled = NO;
    iv.tintColor = tintColor;
    iv.contentMode = UIViewContentModeScaleAspectFit;
    [btn addSubview:iv];

    if (outTitleLabel) *outTitleLabel = nil;

    [NSLayoutConstraint activateConstraints:@[
        [btn.heightAnchor constraintEqualToConstant:38.0],
        [iv.centerXAnchor constraintEqualToAnchor:btn.centerXAnchor],
        [iv.centerYAnchor constraintEqualToAnchor:btn.centerYAnchor],
        [iv.widthAnchor constraintEqualToConstant:19.0],
        [iv.heightAnchor constraintEqualToConstant:19.0]
    ]];
    return btn;
}

- (void)setupControlsPanel {
    _isScalePopoverOpen = NO;

    _controlsPanel = [[UIView alloc] init];
    _controlsPanel.translatesAutoresizingMaskIntoConstraints = NO;
    _controlsPanel.backgroundColor = [UIColor clearColor];

    _controlsStack = [[UIStackView alloc] init];
    _controlsStack.translatesAutoresizingMaskIntoConstraints = NO;
    _controlsStack.axis = UILayoutConstraintAxisVertical;
    _controlsStack.spacing = 8.0;
    _controlsStack.alignment = UIStackViewAlignmentFill;
    _controlsStack.distribution = UIStackViewDistributionFill;
    [_controlsPanel addSubview:_controlsStack];

    [NSLayoutConstraint activateConstraints:@[
        [_controlsStack.topAnchor constraintEqualToAnchor:_controlsPanel.topAnchor],
        [_controlsStack.leadingAnchor constraintEqualToAnchor:_controlsPanel.leadingAnchor],
        [_controlsStack.trailingAnchor constraintEqualToAnchor:_controlsPanel.trailingAnchor],
        [_controlsStack.bottomAnchor constraintEqualToAnchor:_controlsPanel.bottomAnchor]
    ]];

    // 1. 悬浮液态玻璃缩放胶囊（默认隐藏，点击底部“缩放”按钮后轻盈弹开）
    _scalePopoverBar = [[UIView alloc] init];
    _scalePopoverBar.translatesAutoresizingMaskIntoConstraints = NO;
    _scalePopoverBar.backgroundColor = [UIColor colorWithRed:0.08 green:0.09 blue:0.14 alpha:0.68];
    _scalePopoverBar.layer.cornerRadius = 18.0;
    _scalePopoverBar.layer.cornerCurve = kCACornerCurveContinuous;
    _scalePopoverBar.layer.borderWidth = 0.6;
    _scalePopoverBar.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    _scalePopoverBar.clipsToBounds = YES;
    _scalePopoverBar.hidden = YES;
    _scalePopoverBar.alpha = 0.0;
    UIVisualEffectView *scaleBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
    scaleBlur.frame = _scalePopoverBar.bounds;
    scaleBlur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_scalePopoverBar addSubview:scaleBlur];
    [_controlsStack addArrangedSubview:_scalePopoverBar];

    UILabel *minLbl = [[UILabel alloc] init];
    minLbl.translatesAutoresizingMaskIntoConstraints = NO;
    minLbl.text = @"50%";
    minLbl.font = [UIFont monospacedDigitSystemFontOfSize:9.5 weight:UIFontWeightMedium];
    minLbl.textColor = [UIColor colorWithWhite:1.0 alpha:0.5];
    [_scalePopoverBar addSubview:minLbl];

    _scaleSlider = [[UISlider alloc] init];
    _scaleSlider.translatesAutoresizingMaskIntoConstraints = NO;
    _scaleSlider.minimumValue = 0.50f;
    _scaleSlider.maximumValue = 2.00f;
    _scaleSlider.value = 1.00f;
    _scaleSlider.continuous = YES;
    _scaleSlider.minimumTrackTintColor = [UIColor colorWithRed:0.55 green:0.62 blue:1.0 alpha:1.0];
    _scaleSlider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.22];
    [_scaleSlider addTarget:self action:@selector(handleScaleSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [_scaleSlider addTarget:self action:@selector(handleScaleSliderTouchEnded:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    [_scalePopoverBar addSubview:_scaleSlider];

    _scaleValueBadge = [UIButton buttonWithType:UIButtonTypeSystem];
    _scaleValueBadge.translatesAutoresizingMaskIntoConstraints = NO;
    [_scaleValueBadge setTitle:@"100%" forState:UIControlStateNormal];
    [_scaleValueBadge setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _scaleValueBadge.titleLabel.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
    _scaleValueBadge.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.15];
    _scaleValueBadge.layer.cornerRadius = 7.0;
    _scaleValueBadge.layer.cornerCurve = kCACornerCurveContinuous;
    [_scaleValueBadge addTarget:self action:@selector(handleResetScaleTapped) forControlEvents:UIControlEventTouchUpInside];
    [_scalePopoverBar addSubview:_scaleValueBadge];

    // 快捷缩放预设胶囊（75% · 85% · 100% · 125%）
    UIStackView *presetStack = [[UIStackView alloc] init];
    presetStack.translatesAutoresizingMaskIntoConstraints = NO;
    presetStack.axis = UILayoutConstraintAxisHorizontal;
    presetStack.spacing = 6.0;
    presetStack.distribution = UIStackViewDistributionFillEqually;
    [_scalePopoverBar addSubview:presetStack];

    NSArray<NSNumber *> *presets = @[@(0.75), @(0.85), @(1.00), @(1.25)];
    for (NSNumber *p in presets) {
        UIButton *pBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        pBtn.tag = (NSInteger)llround(p.doubleValue * 100.0);
        [pBtn setTitle:[NSString stringWithFormat:@"%ld%%", (long)pBtn.tag] forState:UIControlStateNormal];
        [pBtn setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.90] forState:UIControlStateNormal];
        pBtn.titleLabel.font = [UIFont monospacedDigitSystemFontOfSize:10.5 weight:UIFontWeightSemibold];
        pBtn.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
        pBtn.layer.cornerRadius = 7.0;
        pBtn.layer.cornerCurve = kCACornerCurveContinuous;
        [pBtn addTarget:self action:@selector(handleScalePresetTapped:) forControlEvents:UIControlEventTouchUpInside];
        [presetStack addArrangedSubview:pBtn];
    }

    [NSLayoutConstraint activateConstraints:@[
        [_scalePopoverBar.heightAnchor constraintEqualToConstant:70.0],
        [minLbl.leadingAnchor constraintEqualToAnchor:_scalePopoverBar.leadingAnchor constant:10.0],
        [minLbl.topAnchor constraintEqualToAnchor:_scalePopoverBar.topAnchor constant:12.0],
        [_scaleValueBadge.trailingAnchor constraintEqualToAnchor:_scalePopoverBar.trailingAnchor constant:-8.0],
        [_scaleValueBadge.centerYAnchor constraintEqualToAnchor:minLbl.centerYAnchor],
        [_scaleValueBadge.widthAnchor constraintEqualToConstant:44.0],
        [_scaleValueBadge.heightAnchor constraintEqualToConstant:22.0],
        [_scaleSlider.leadingAnchor constraintEqualToAnchor:minLbl.trailingAnchor constant:6.0],
        [_scaleSlider.trailingAnchor constraintEqualToAnchor:_scaleValueBadge.leadingAnchor constant:-8.0],
        [_scaleSlider.centerYAnchor constraintEqualToAnchor:minLbl.centerYAnchor],

        [presetStack.leadingAnchor constraintEqualToAnchor:_scalePopoverBar.leadingAnchor constant:8.0],
        [presetStack.trailingAnchor constraintEqualToAnchor:_scalePopoverBar.trailingAnchor constant:-8.0],
        [presetStack.bottomAnchor constraintEqualToAnchor:_scalePopoverBar.bottomAnchor constant:-7.0],
        [presetStack.heightAnchor constraintEqualToConstant:24.0]
    ]];

    // 2. 悬浮液态玻璃胶囊底部 Dock（主页 · 缩放 · 画中画 · 全屏/旋转 · 设置）
    _bottomDockContainer = [[UIView alloc] init];
    _bottomDockContainer.translatesAutoresizingMaskIntoConstraints = NO;
    _bottomDockContainer.backgroundColor = [UIColor colorWithRed:0.07 green:0.08 blue:0.12 alpha:0.62];
    _bottomDockContainer.layer.cornerRadius = 22.0;
    _bottomDockContainer.layer.cornerCurve = kCACornerCurveContinuous;
    _bottomDockContainer.layer.borderWidth = 0.65;
    _bottomDockContainer.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.18].CGColor;
    _bottomDockContainer.clipsToBounds = YES;
    UIVisualEffectView *dockBlur = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];
    dockBlur.frame = _bottomDockContainer.bounds;
    dockBlur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_bottomDockContainer addSubview:dockBlur];
    [_controlsStack addArrangedSubview:_bottomDockContainer];

    _bottomButtonsStack = [[UIStackView alloc] init];
    _bottomButtonsStack.translatesAutoresizingMaskIntoConstraints = NO;
    _bottomButtonsStack.axis = UILayoutConstraintAxisHorizontal;
    _bottomButtonsStack.spacing = 4.0;
    _bottomButtonsStack.alignment = UIStackViewAlignmentCenter;
    _bottomButtonsStack.distribution = UIStackViewDistributionFillEqually;
    [_bottomDockContainer addSubview:_bottomButtonsStack];

    [NSLayoutConstraint activateConstraints:@[
        [_bottomDockContainer.heightAnchor constraintEqualToConstant:48.0],
        [_bottomButtonsStack.leadingAnchor constraintEqualToAnchor:_bottomDockContainer.leadingAnchor constant:6.0],
        [_bottomButtonsStack.trailingAnchor constraintEqualToAnchor:_bottomDockContainer.trailingAnchor constant:-6.0],
        [_bottomButtonsStack.topAnchor constraintEqualToAnchor:_bottomDockContainer.topAnchor constant:5.0],
        [_bottomButtonsStack.bottomAnchor constraintEqualToAnchor:_bottomDockContainer.bottomAnchor constant:-5.0]
    ]];

    _homeActionButton = [self createBottomActionButtonWithSymbol:@"house.fill"
                                                           title:@"主页"
                                                           tint:[UIColor colorWithRed:0.45 green:0.78 blue:1.0 alpha:1.0]
                                                      titleLabel:nil
                                                          action:@selector(handleReturnHome)];
    UILongPressGestureRecognizer *homeLP = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleHomeLongPress:)];
    homeLP.minimumPressDuration = 0.5;
    [_homeActionButton addGestureRecognizer:homeLP];
    [_bottomButtonsStack addArrangedSubview:_homeActionButton];

    _scaleActionButton = [self createBottomActionButtonWithSymbol:@"arrow.up.left.and.arrow.down.right"
                                                            title:@"缩放"
                                                            tint:[UIColor colorWithRed:0.68 green:0.65 blue:1.0 alpha:1.0]
                                                       titleLabel:&_scaleActionTitleLabel
                                                           action:@selector(handleToggleScalePopover)];
    [_bottomButtonsStack addArrangedSubview:_scaleActionButton];

    _pipActionButton = [self createBottomActionButtonWithSymbol:@"pip.enter"
                                                          title:@"画中画"
                                                          tint:[UIColor colorWithRed:0.42 green:0.90 blue:0.92 alpha:1.0]
                                                     titleLabel:&_pipActionTitleLabel
                                                         action:@selector(handlePiPRowTapped)];
    [_bottomButtonsStack addArrangedSubview:_pipActionButton];

    _fullscreenActionButton = [self createBottomActionButtonWithSymbol:@"viewfinder"
                                                                 title:@"全屏"
                                                                 tint:[UIColor colorWithRed:1.0 green:0.76 blue:0.35 alpha:1.0]
                                                            titleLabel:&_fullscreenActionTitleLabel
                                                                action:@selector(handleTrueFullscreenTapped)];
    [_bottomButtonsStack addArrangedSubview:_fullscreenActionButton];

    _rotateActionButton = [self createBottomActionButtonWithSymbol:@"rotate.right.fill"
                                                             title:@"旋转"
                                                             tint:[UIColor colorWithRed:0.50 green:0.90 blue:0.62 alpha:1.0]
                                                        titleLabel:&_rotateActionTitleLabel
                                                            action:@selector(handleRotateButtonTapped)];
    [_bottomButtonsStack addArrangedSubview:_rotateActionButton];

    _settingsActionButton = [self createBottomActionButtonWithSymbol:@"slider.horizontal.3"
                                                               title:@"微珠"
                                                               tint:[UIColor colorWithRed:0.78 green:0.84 blue:1.0 alpha:1.0]
                                                          titleLabel:nil
                                                              action:@selector(handleOpenSettingsTapped)];
    [_bottomButtonsStack addArrangedSubview:_settingsActionButton];
}

- (void)handleOpenSettingsTapped {
    if (self.onOpenSettings) self.onOpenSettings();
}

- (void)handleToggleScalePopover {
    UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [feedback impactOccurred];
    _isScalePopoverOpen = !_isScalePopoverOpen;
    BOOL expand = _isScalePopoverOpen;
    if (expand) _scalePopoverBar.hidden = NO;
    [UIView animateWithDuration:UIAccessibilityIsReduceMotionEnabled() ? 0 : 0.24 delay:0
                       options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction animations:^{
        self->_scalePopoverBar.alpha = expand ? 1.0 : 0.0;
        self->_scaleActionButton.backgroundColor = expand ? [[UIColor systemIndigoColor] colorWithAlphaComponent:0.35] : [UIColor clearColor];
        self->_scrollView.contentInset = UIEdgeInsetsMake(14.0, 0.0, expand ? 154.0 : 76.0, 0.0);
        [self layoutIfNeeded];
    } completion:^(BOOL finished) {
        if (!self->_isScalePopoverOpen) {
            self->_scalePopoverBar.hidden = YES;
        }
    }];
}

- (void)handleRotateButtonTapped {
    _isAutoRotateOn = !_isAutoRotateOn;
    [self setAutoRotateEnabled:_isAutoRotateOn];
    if (self.onToggleAutoRotate) {
        self.onToggleAutoRotate(_isAutoRotateOn);
    }
}

- (void)setAutoRotateEnabled:(BOOL)enabled {
    _isAutoRotateOn = enabled;
    _rotateActionButton.backgroundColor = enabled ? [[UIColor systemGreenColor] colorWithAlphaComponent:0.30] : [UIColor clearColor];
    _rotateActionTitleLabel.text = enabled ? @"旋转中" : @"旋转";
}

- (void)setAutoRotateRowHidden:(BOOL)hidden {
    _rotateActionButton.hidden = hidden;
    _fullscreenActionButton.hidden = !hidden;
    _pipActionButton.hidden = !hidden;
}

- (void)handleHomeLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    if (self.onLongPressHome) self.onLongPressHome();
}

- (void)handleTrueFullscreenTapped {
    if (self.onToggleTrueFullscreen) self.onToggleTrueFullscreen();
}

- (void)setTrueFullscreenActive:(BOOL)active {
    _fullscreenActionButton.backgroundColor = active ? [[UIColor systemOrangeColor] colorWithAlphaComponent:0.30] : [UIColor clearColor];
    _fullscreenActionTitleLabel.text = active ? @"退出全屏" : @"全屏";
}

- (void)handleScaleSliderChanged:(UISlider *)sender {
    CGFloat stepped = round((double)sender.value * 20.0) / 20.0;
    if (fabs(stepped - 1.0) < 0.03) stepped = 1.0;
    if (fabs(_lastPreviewScale - stepped) < 0.001) return;
    _lastPreviewScale = stepped;
    [self updateScaleBadge:stepped];
    if (self.onChangeScreenScale) {
        self.onChangeScreenScale(stepped);
    }
}

- (void)handleScaleSliderTouchEnded:(UISlider *)sender {
    CGFloat stepped = round((double)sender.value * 20.0) / 20.0;
    if (fabs(stepped - 1.0) < 0.03) stepped = 1.0;
    sender.value = (float)stepped;
    [self updateScaleBadge:stepped];
    if (self.onChangeScreenScale && fabs(_lastPreviewScale - stepped) > 0.001) self.onChangeScreenScale(stepped);
    _lastPreviewScale = stepped;
    if (self.onCommitScreenScale) {
        self.onCommitScreenScale(stepped);
    }
}

- (void)handleScalePresetTapped:(UIButton *)sender {
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    CGFloat val = (CGFloat)sender.tag / 100.0;
    _lastPreviewScale = val;
    _scaleSlider.value = (float)val;
    [self updateScaleBadge:val];
    if (self.onChangeScreenScale) {
        self.onChangeScreenScale(val);
    }
    if (self.onCommitScreenScale) {
        self.onCommitScreenScale(val);
    }
}

- (void)handleResetScaleTapped {
    _lastPreviewScale = 1.0;
    _scaleSlider.value = 1.0f;
    [self updateScaleBadge:1.0];
    if (self.onChangeScreenScale) {
        self.onChangeScreenScale(1.0);
    }
    if (self.onCommitScreenScale) {
        self.onCommitScreenScale(1.0);
    }
}

- (void)setScreenScale:(CGFloat)scale {
    CGFloat clamped = MIN(MAX(scale, 0.5), 2.0);
    _lastPreviewScale = clamped;
    _scaleSlider.value = (float)clamped;
    [self updateScaleBadge:clamped];
}

- (void)updateScaleBadge:(CGFloat)scale {
    NSInteger pct = (NSInteger)llround(scale * 100.0);
    NSString *pctStr = [NSString stringWithFormat:@"%ld%%", (long)pct];
    [_scaleValueBadge setTitle:pctStr forState:UIControlStateNormal];
    BOOL isDefault = (pct == 100);
    _scaleActionTitleLabel.text = isDefault ? @"缩放" : pctStr;
    _scaleValueBadge.backgroundColor = isDefault ? [UIColor colorWithWhite:1.0 alpha:0.15] : [[UIColor systemIndigoColor] colorWithAlphaComponent:0.45];
}

- (void)handlePiPRowTapped {
    if (self.onTogglePiP) self.onTogglePiP();
}

- (void)setPiPActive:(BOOL)active {
    _pipActionButton.backgroundColor = active ? [[UIColor systemTealColor] colorWithAlphaComponent:0.32] : [UIColor clearColor];
    _pipActionTitleLabel.text = active ? @"退出画中画" : @"画中画";
}

- (void)reloadWithApps:(NSArray<LCPlusAppInfo *> *)apps foregroundUUID:(nullable NSString *)foregroundUUID runningUUIDs:(nullable NSSet<NSString *> *)runningUUIDs {
    NSOrderedSet *pins = [NSOrderedSet orderedSetWithArray:LCSharedPinnedFolders()];
    NSArray *groups = LCSidebarGroups(apps, pins, gIsMultitaskHostMode, foregroundUUID, runningUUIDs);
    NSArray<UIView *> *rows = _stackView.arrangedSubviews;
    NSUInteger index = 0;
    for (NSUInteger section = 0; section < groups.count; section++) {
        for (LCPlusAppInfo *app in groups[section]) {
            UIView *row = index < rows.count ? rows[index] : nil;
            LCPlusAppInfo *old = row ? objc_getAssociatedObject(row, "LCAppInfoObject") : nil;
            // Both buttons resolve their action from the containing row.
            NSInteger style = section + (gIsMultitaskHostMode ? 4 : 0);
            if (!old || row.tag != style || !LCSameSidebarApp(old, app)) {
                [row removeFromSuperview];
                row = [self createGlassListRowWithApp:app isForeground:section == 0
                    isRunning:section < 2 isPinned:section == 2];
                row.tag = style;
                [_stackView insertArrangedSubview:row atIndex:index];
            }
            index++;
        }
    }
    while (index < rows.count) [rows[index++] removeFromSuperview];
}

- (UIView *)createGlassListRowWithApp:(LCPlusAppInfo *)app isForeground:(BOOL)isForeground isRunning:(BOOL)isRunning isPinned:(BOOL)isPinned {
    UIView *card = [UIView new];
    UIButton *select = [UIButton buttonWithType:UIButtonTypeCustom];
    select.translatesAutoresizingMaskIntoConstraints = NO;
    select.accessibilityLabel = app.name;
    [card addSubview:select];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.layer.borderWidth = 0.55;
    if (isForeground) {
        card.backgroundColor = [UIColor colorWithRed:0.14 green:0.80 blue:0.44 alpha:0.16];
        card.layer.borderColor = [UIColor colorWithRed:0.30 green:0.94 blue:0.56 alpha:0.36].CGColor;
    } else if (isRunning) {
        card.backgroundColor = [UIColor colorWithRed:0.22 green:0.66 blue:1.0 alpha:0.12];
        card.layer.borderColor = [UIColor colorWithRed:0.44 green:0.82 blue:1.0 alpha:0.26].CGColor;
    } else {
        card.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
        card.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.09].CGColor;
    }
    card.layer.cornerRadius = 18.0;
    card.layer.cornerCurve = kCACornerCurveContinuous;

    UIImage *rawIcon = app.icon ?: [UIImage systemImageNamed:@"app.fill"];
    UIImageView *iconView = [[UIImageView alloc] initWithImage:rawIcon];
    iconView.alpha = isRunning ? 1.0 : 0.92;
    iconView.contentMode = UIViewContentModeScaleAspectFill;
    iconView.layer.cornerRadius = 10.5;
    iconView.layer.cornerCurve = kCACornerCurveContinuous;
    iconView.clipsToBounds = YES;
    iconView.layer.borderWidth = 0.5;
    iconView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.userInteractionEnabled = NO;
    [select addSubview:iconView];

    UIStackView *textStack = [[UIStackView alloc] init];
    textStack.axis = UILayoutConstraintAxisVertical;
    textStack.spacing = 2.0;
    textStack.translatesAutoresizingMaskIntoConstraints = NO;
    textStack.userInteractionEnabled = NO;

    UILabel *nameLabel = [[UILabel alloc] init];
    nameLabel.text = app.name;
    nameLabel.font = [UIFont systemFontOfSize:14.0 weight:(isForeground ? UIFontWeightBold : UIFontWeightSemibold)];
    nameLabel.textColor = isRunning ? [UIColor whiteColor] : [UIColor colorWithWhite:1.0 alpha:0.90];
    nameLabel.numberOfLines = 1;
    nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;

    UILabel *subLabel = [[UILabel alloc] init];
    if (isForeground) {
        subLabel.text = @"前台运行中";
        subLabel.textColor = [UIColor colorWithRed:0.35 green:0.95 blue:0.56 alpha:0.95];
    } else if (isRunning) {
        subLabel.text = @"后台运行中";
        subLabel.textColor = [UIColor colorWithRed:0.46 green:0.84 blue:1.0 alpha:0.92];
    } else if (isPinned) {
        subLabel.text = @"已置顶";
        subLabel.textColor = [UIColor colorWithRed:1.0 green:0.80 blue:0.36 alpha:0.88];
    } else {
        // 未运行应用不显示“轻点启动”提示，保持列表简洁
        subLabel.hidden = YES;
    }
    subLabel.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightMedium];
    subLabel.numberOfLines = 1;

    [textStack addArrangedSubview:nameLabel];
    [textStack addArrangedSubview:subLabel];
    [select addSubview:textStack];
    select.accessibilityValue = subLabel.text;

    UIView *trailingView = nil;
    // Disjoint controls: the close target cannot dispatch the foreground row's minimize action.
    BOOL closable = isRunning && gIsMultitaskHostMode;
    if (closable) {
        UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
        closeButton.translatesAutoresizingMaskIntoConstraints = NO;
        UIImageSymbolConfiguration *closeCfg = [UIImageSymbolConfiguration configurationWithPointSize:17.0 weight:UIImageSymbolWeightSemibold];
        [closeButton setImage:[UIImage systemImageNamed:@"xmark.circle.fill" withConfiguration:closeCfg] forState:UIControlStateNormal];
        closeButton.tintColor = [UIColor colorWithRed:1.0 green:0.32 blue:0.28 alpha:0.95];
        closeButton.accessibilityLabel = [NSString stringWithFormat:@"关闭 %@", app.name];
        closeButton.accessibilityHint = @"关闭这个正在运行的应用";
        [closeButton addTarget:self action:@selector(handleListCloseTapped:) forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:closeButton];
        [NSLayoutConstraint activateConstraints:@[
            [closeButton.widthAnchor constraintEqualToConstant:54],
            [closeButton.heightAnchor constraintEqualToAnchor:card.heightAnchor]
        ]];
        trailingView = closeButton;
    } else if (isForeground || isRunning) {
        UIView *dot = [[UIView alloc] init];
        dot.translatesAutoresizingMaskIntoConstraints = NO;
        dot.userInteractionEnabled = NO;
        UIColor *dotColor = isForeground
            ? [UIColor colorWithRed:0.24 green:0.94 blue:0.48 alpha:1.0]
            : [UIColor colorWithRed:0.36 green:0.80 blue:1.0 alpha:1.0];
        dot.backgroundColor = dotColor;
        dot.layer.cornerRadius = 4.5;
        dot.layer.shadowColor = dotColor.CGColor;
        dot.layer.shadowRadius = 5.0;
        dot.layer.shadowOpacity = 0.9;
        dot.layer.shadowOffset = CGSizeZero;
        [card addSubview:dot];
        [NSLayoutConstraint activateConstraints:@[
            [dot.widthAnchor constraintEqualToConstant:9.0],
            [dot.heightAnchor constraintEqualToConstant:9.0]
        ]];
        trailingView = dot;
    } else if (isPinned) {
        UIImageSymbolConfiguration *pinCfg = [UIImageSymbolConfiguration configurationWithPointSize:11.0 weight:UIImageSymbolWeightSemibold];
        UIImageView *pinIv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"pin.fill" withConfiguration:pinCfg]];
        pinIv.translatesAutoresizingMaskIntoConstraints = NO;
        pinIv.userInteractionEnabled = NO;
        pinIv.tintColor = [UIColor colorWithRed:1.0 green:0.80 blue:0.34 alpha:0.90];
        [card addSubview:pinIv];
        trailingView = pinIv;
    } else {
        UIImageSymbolConfiguration *chevCfg = [UIImageSymbolConfiguration configurationWithPointSize:11.0 weight:UIImageSymbolWeightSemibold];
        UIImageView *chev = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right" withConfiguration:chevCfg]];
        chev.translatesAutoresizingMaskIntoConstraints = NO;
        chev.userInteractionEnabled = NO;
        chev.tintColor = [UIColor colorWithWhite:1.0 alpha:0.30];
        [card addSubview:chev];
        trailingView = chev;
    }

    [NSLayoutConstraint activateConstraints:@[
        [card.heightAnchor constraintEqualToConstant:56.0],
        [select.topAnchor constraintEqualToAnchor:card.topAnchor],
        [select.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
        [select.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
        [select.trailingAnchor constraintEqualToAnchor:closable ? trailingView.leadingAnchor : card.trailingAnchor],
        [iconView.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:10.0],
        [iconView.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:38.0],
        [iconView.heightAnchor constraintEqualToConstant:38.0],

        [textStack.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:11.0],
        [textStack.centerYAnchor constraintEqualToAnchor:card.centerYAnchor],
        [textStack.trailingAnchor constraintLessThanOrEqualToAnchor:trailingView.leadingAnchor constant:closable ? 0 : -8.0],

        [trailingView.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:closable ? 0 : -13.0],
        [trailingView.centerYAnchor constraintEqualToAnchor:card.centerYAnchor]
    ]];

    objc_setAssociatedObject(card, "LCAppInfoObject", app, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [select addTarget:self action:@selector(handleTileTouchDown:) forControlEvents:UIControlEventTouchDown | UIControlEventTouchDragEnter];
    [select addTarget:self action:@selector(handleTileTouchUp:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel | UIControlEventTouchDragExit];
    [select addTarget:self action:@selector(handleAppCardTapped:) forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *cardLP = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleAppCardLongPressed:)];
    cardLP.minimumPressDuration = 0.35;
    [select addGestureRecognizer:cardLP];
    return card;
}

- (void)handleTileTouchDown:(UIButton *)sender {
    if (UIAccessibilityIsReduceMotionEnabled()) return;
    [UIView animateWithDuration:0.10 delay:0 options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{ sender.transform = CGAffineTransformMakeScale(0.97, 0.97); } completion:nil];
}

- (void)handleTileTouchUp:(UIButton *)sender {
    if (CGAffineTransformIsIdentity(sender.transform)) return;
    [UIView animateWithDuration:0.20 delay:0 usingSpringWithDamping:0.94 initialSpringVelocity:0
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ sender.transform = CGAffineTransformIdentity; } completion:nil];
}

- (void)handleAppCardTapped:(UIButton *)sender {
    LCPlusAppInfo *app = objc_getAssociatedObject(sender.superview, "LCAppInfoObject");
    if (app && self.onSelectApp) {
        self.onSelectApp(app);
    }
}

- (void)handleAppCardLongPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    LCPlusAppInfo *app = objc_getAssociatedObject(gesture.view.superview, "LCAppInfoObject");
    if (app && self.onLongPressApp) {
        self.onLongPressApp(app);
    }
}

- (void)handleListCloseTapped:(UIButton *)sender {
    LCPlusAppInfo *app = objc_getAssociatedObject(sender.superview, "LCAppInfoObject");
    if (app && self.onCloseApp) {
        self.onCloseApp(app);
    }
}

@end

// MARK: - 可勾选应用列表 Cell

/// 手动屏蔽选择页使用的应用列表 Cell。
/// 固定图标尺寸和文本区域，避免默认 UITableViewCellStyleSubtitle 在大图标/不同
/// 字体配置下把文字和开关挤在一起。
@interface LCPlusSelectableAppCell : UITableViewCell
@property(nonatomic, strong) UIImageView *appIconView;
@property(nonatomic, strong) UILabel *appNameLabel;
@property(nonatomic, strong) UILabel *appFolderLabel;
@property(nonatomic, strong) UISwitch *appSwitch;
@property(nonatomic, copy) void (^onToggle)(BOOL on);
- (void)configureWithApp:(LCPlusAppInfo *)app selected:(BOOL)selected;
@end

@implementation LCPlusSelectableAppCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)reuseIdentifier {
    self = [super initWithStyle:UITableViewCellStyleDefault reuseIdentifier:reuseIdentifier];
    if (!self) return nil;
    self.selectionStyle = UITableViewCellSelectionStyleNone;

    self.appIconView = [UIImageView new];
    self.appIconView.translatesAutoresizingMaskIntoConstraints = NO;
    self.appIconView.contentMode = UIViewContentModeScaleAspectFill;
    self.appIconView.clipsToBounds = YES;
    self.appIconView.layer.cornerRadius = 10.0;
    self.appIconView.layer.cornerCurve = kCACornerCurveContinuous;
    self.appIconView.backgroundColor = UIColor.tertiarySystemFillColor;
    self.appIconView.tintColor = UIColor.secondaryLabelColor;
    [self.contentView addSubview:self.appIconView];

    self.appNameLabel = [UILabel new];
    self.appNameLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.appNameLabel.adjustsFontForContentSizeCategory = YES;
    self.appNameLabel.textColor = UIColor.labelColor;
    self.appNameLabel.numberOfLines = 1;
    self.appNameLabel.lineBreakMode = NSLineBreakByTruncatingTail;

    self.appFolderLabel = [UILabel new];
    self.appFolderLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.appFolderLabel.adjustsFontForContentSizeCategory = YES;
    self.appFolderLabel.textColor = UIColor.secondaryLabelColor;
    self.appFolderLabel.numberOfLines = 1;
    self.appFolderLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;

    UIStackView *textStack = [[UIStackView alloc] initWithArrangedSubviews:@[self.appNameLabel, self.appFolderLabel]];
    textStack.axis = UILayoutConstraintAxisVertical;
    textStack.alignment = UIStackViewAlignmentFill;
    textStack.spacing = 2.0;
    textStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.contentView addSubview:textStack];

    self.appSwitch = [UISwitch new];
    self.appSwitch.translatesAutoresizingMaskIntoConstraints = NO;
    [self.appSwitch addTarget:self action:@selector(handleSwitchChanged) forControlEvents:UIControlEventValueChanged];
    [self.contentView addSubview:self.appSwitch];

    UILayoutGuide *margins = self.contentView.layoutMarginsGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.appIconView.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [self.appIconView.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [self.appIconView.widthAnchor constraintEqualToConstant:44.0],
        [self.appIconView.heightAnchor constraintEqualToConstant:44.0],
        [textStack.leadingAnchor constraintEqualToAnchor:self.appIconView.trailingAnchor constant:12.0],
        [textStack.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
        [textStack.trailingAnchor constraintLessThanOrEqualToAnchor:self.appSwitch.leadingAnchor constant:-12.0],
        [self.appSwitch.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
        [self.appSwitch.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
    ]];
    return self;
}

- (void)configureWithApp:(LCPlusAppInfo *)app selected:(BOOL)selected {
    self.appIconView.image = app.icon ?: [UIImage systemImageNamed:@"square.grid.2x2.fill"];
    self.appNameLabel.text = app.name.length ? app.name : app.folderName;
    self.appFolderLabel.text = app.folderName;
    self.appSwitch.on = selected;
    self.appSwitch.accessibilityLabel = self.appNameLabel.text;
    self.onToggle = nil;
}

- (void)handleSwitchChanged {
    void (^toggle)(BOOL) = self.onToggle;
    if (toggle) toggle(self.appSwitch.isOn);
}

- (void)prepareForReuse {
    [super prepareForReuse];
    self.onToggle = nil;
}

@end

// MARK: - 手动屏蔽应用管理面板 (LCPlusBlockedAppsViewController)

static NSArray *LCBlockingSections(NSArray<LCPlusAppInfo *> *apps, NSArray *groups) {
    NSMutableDictionary *byKey = [NSMutableDictionary new];
    NSMutableArray *sections = [NSMutableArray new], *other = [NSMutableArray new];
    for (LCPlusAppInfo *app in apps) byKey[app.gridKey] = app;
    for (NSDictionary *group in groups) {
        NSMutableArray *members = [NSMutableArray new];
        for (NSString *key in group[@"apps"]) {
            LCPlusAppInfo *app = byKey[key];
            if (!app) continue;
            [members addObject:app];
            [byKey removeObjectForKey:key];
        }
        if (members.count) [sections addObject:@{@"name":group[@"name"], @"apps":members}];
    }
    for (LCPlusAppInfo *app in apps) if (byKey[app.gridKey] && !app.lcHidden) [other addObject:app];
    if (other.count) [sections addObject:@{@"apps":other}];
    return sections;
}

@interface LCPlusBlockedAppsViewController : UITableViewController
@property(nonatomic, copy) NSArray<NSDictionary *> *sections;
@end

@implementation LCPlusBlockedAppsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"手动屏蔽应用";
    self.tableView.rowHeight = 68.0;
    [self.tableView registerClass:LCPlusSelectableAppCell.class forCellReuseIdentifier:@"app"];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(reloadGroups:) name:LGHiddenVisibilityChanged object:nil];
    [self reloadGroups:nil];
}

- (void)reloadGroups:(NSNotification *)notification {
    NSArray *apps = [LCPlus scanInstalledAppsIncludingBlocked:YES];
    NSMutableArray *hidden = [NSMutableArray new];
    for (LCPlusAppInfo *app in apps) if (app.lcHidden) [hidden addObject:app.gridKey];
    self.sections = LCBlockingSections(apps, LGBlockingFolders(hidden));
    [self.tableView reloadData];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.sections.count;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    NSDictionary *group = self.sections[section];
    return [group[@"apps"] count] + (group[@"name"] ? 1 : 0);
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    NSDictionary *group = self.sections[section];
    return group[@"name"] ?: (self.sections.count > 1 ? @"未分组" : @"已安装应用");
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section != (NSInteger)self.sections.count - 1) return nil;
    return @"文件夹开关只更改当前成员的侧边栏显示。普通应用在多任务运行时仍会显示，已屏蔽的隐藏应用始终不显示。";
}

- (void)setBlocked:(BOOL)blocked names:(NSArray *)names section:(NSInteger)section {
    BOOL saved = LCSetBlockedApps(names, blocked);
    [UIView performWithoutAnimation:^{
        [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:section] withRowAnimation:UITableViewRowAnimationNone];
    }];
    if (saved) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"未能保存屏蔽设置" message:@"请稍后重试。" preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    NSDictionary *group = self.sections[path.section];
    NSArray<LCPlusAppInfo *> *apps = group[@"apps"];
    LCPlusSelectableAppCell *cell = [tableView dequeueReusableCellWithIdentifier:@"app" forIndexPath:path];
    NSArray *names;
    if (group[@"name"] && path.row == 0) {
        names = [apps valueForKey:@"folderName"];
        NSSet *blocked = LCSharedHiddenFoldersSet();
        NSUInteger count = 0;
        for (NSString *name in names) if ([blocked containsObject:name]) count++;
        cell.appIconView.image = [UIImage systemImageNamed:@"folder.fill"];
        cell.appIconView.contentMode = UIViewContentModeCenter;
        cell.appNameLabel.text = @"屏蔽整个文件夹";
        cell.appFolderLabel.text = [NSString stringWithFormat:@"已屏蔽 %lu / %lu", (unsigned long)count, (unsigned long)names.count];
        cell.appSwitch.on = count == names.count;
        cell.appSwitch.accessibilityLabel = [NSString stringWithFormat:@"屏蔽%@，%@", group[@"name"], cell.appFolderLabel.text];
    } else {
        LCPlusAppInfo *app = apps[path.row - (group[@"name"] ? 1 : 0)];
        names = @[app.folderName];
        cell.appIconView.contentMode = UIViewContentModeScaleAspectFill;
        [cell configureWithApp:app selected:LCSharedFolderIsHidden(app.folderName)];
    }
    __weak typeof(self) weakSelf = self;
    cell.onToggle = ^(BOOL on) { [weakSelf setBlocked:on names:names section:path.section]; };
    return cell;
}

@end

// MARK: - 原生微珠设置面板 (LCPlusSettingsViewController)

static NSCache<NSString *, UIImage *> *s_tweakIconCache;
static void LCPrepareSidebarIconCache(void) {
    static dispatch_once_t cacheOnce;
    dispatch_once(&cacheOnce, ^{
        s_tweakIconCache = [[NSCache alloc] init];
        s_tweakIconCache.countLimit = 256;
    });
}
static NSDictionary *LGHostCustomizations(void);
static NSString *LGAppKey(BOOL shared, NSString *bundleId, NSString *folder);
static NSURL *LGIconURLUnderSupport(NSURL *support, id filename);
static BOOL LGValidCustomName(id name);
static NSURL *LGCustomIconURL(id filename);

static BOOL LCBeadPinnedRight(void) {
    id value = LCLoadSharedConfig()[@"beadPinnedRight"];
    if (![value isKindOfClass:NSNumber.class])
        value = LCPreferenceValueWithLegacyKey(NSUserDefaults.standardUserDefaults, @"LCPlus_BeadPinnedRight");
    return ![value isKindOfClass:NSNumber.class] || [value boolValue];
}


@interface LCPlusSettingsViewController : UITableViewController <UIDocumentPickerDelegate>
@end

static void LCReleaseModalHostWindowIfUnused(void);

@implementation LCPlusSettingsViewController {
    NSString *_sidebarStyle;
    CGFloat _collapsedOpacity;
    BOOL _defaultFollowRotate;
    BOOL _hideMultitaskWindowBar;
    UILabel *_opacityValueLabel;
}

- (instancetype)init {
    return [super initWithStyle:UITableViewStyleInsetGrouped];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"LCPlus 设置";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"完成"
                                                                              style:UIBarButtonItemStyleDone
                                                                             target:self
                                                                             action:@selector(handleDone)];
    [self readCurrentPreferences];
}

- (void)readCurrentPreferences {
    _sidebarStyle = LCSharedSidebarStyle();
    _collapsedOpacity = LCSharedCollapsedOpacity();
    _defaultFollowRotate = LCSharedDefaultFollowSystemOrientation();
    _hideMultitaskWindowBar = LCSharedHideMultitaskWindowBar();
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self readCurrentPreferences];
    [self.tableView reloadData];
}

- (void)handleDone {
    [self dismissViewControllerAnimated:YES completion:^{
        LCReleaseModalHostWindowIfUnused();
    }];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed || self.navigationController.isBeingDismissed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LCReleaseModalHostWindowIfUnused();
        });
    }
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 5;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 3 || section == 4) return 3;
    if (section == 1) return LGPreferencesUIAvailable() ? 3 : 1;
    return 2;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @[@"侧边栏", @"应用与显示", @"窗口行为", @"数据管理", @"关于"][section];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return [_sidebarStyle isEqual:@"edgeSwipe"]
        ? @"从选定边缘向内滑动，列表会在起滑位置展开。"
        : @"从液态边框向内滑动打开列表。长按半秒拖动冰晶球，松手后自动贴边。";
    if (section == 1 && LGPreferencesUIAvailable()) return @"默认直连。选择 GHProxy 后，公开的 GitHub 安装包链接会发送到 ghproxy.net，代理失败时自动直连重试一次。其他来源保持直连。";
    if (section == 1) return @"屏蔽仅影响侧边栏，运行中的应用仍可切换。";
    if (section == 2) return @"单开时可在侧边栏为各应用单独设置旋转。隐藏标题栏仅对多任务虚拟窗口生效。";
    if (section == 3) return @"备份包含网格布局、文件夹、屏蔽名单、自定义名称和图标。";
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    if (indexPath.section == 0) {
        if (indexPath.row == 0) {
            cell.textLabel.text = @"唤出方式";
            UISegmentedControl *seg = [[UISegmentedControl alloc] initWithItems:@[@"液态边框", @"边缘手势"]];
            seg.selectedSegmentIndex = [_sidebarStyle isEqualToString:@"edgeSwipe"] ? 1 : 0;
            [seg addTarget:self action:@selector(handleSidebarStyleChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = seg;
        } else if ([_sidebarStyle isEqual:@"edgeSwipe"]) {
            cell.textLabel.text = @"起滑边缘";
            UISegmentedControl *side = [[UISegmentedControl alloc] initWithItems:@[@"左侧", @"右侧"]];
            side.selectedSegmentIndex = LCBeadPinnedRight() ? 1 : 0;
            [side addTarget:self action:@selector(edgeSideChanged:) forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = side;
        } else {
            UIStackView *vStack = [[UIStackView alloc] init];
            vStack.axis = UILayoutConstraintAxisVertical;
            vStack.spacing = 6.0;
            vStack.translatesAutoresizingMaskIntoConstraints = NO;

            UIStackView *hStack = [[UIStackView alloc] init];
            hStack.axis = UILayoutConstraintAxisHorizontal;
            UILabel *titleLbl = [[UILabel alloc] init];
            titleLbl.text = @"贴边时不透明度";
            titleLbl.font = [UIFont systemFontOfSize:16.0];
            UILabel *valLbl = [[UILabel alloc] init];
            valLbl.text = [NSString stringWithFormat:@"%d%%", (int)lroundf((float)_collapsedOpacity * 100.0f)];
            valLbl.font = [UIFont monospacedDigitSystemFontOfSize:14.0 weight:UIFontWeightSemibold];
            valLbl.textColor = [UIColor secondaryLabelColor];
            _opacityValueLabel = valLbl;
            [hStack addArrangedSubview:titleLbl];
            [hStack addArrangedSubview:valLbl];

            UISlider *slider = [[UISlider alloc] init];
            slider.minimumValue = LCMinimumBeadOpacity;
            slider.maximumValue = 1.00f;
            slider.value = (float)_collapsedOpacity;
            slider.continuous = YES;
            [slider addTarget:self action:@selector(handleOpacityChanged:) forControlEvents:UIControlEventValueChanged];

            [vStack addArrangedSubview:hStack];
            [vStack addArrangedSubview:slider];
            [cell.contentView addSubview:vStack];
            [NSLayoutConstraint activateConstraints:@[
                [vStack.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10.0],
                [vStack.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-10.0],
                [vStack.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16.0],
                [vStack.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16.0]
            ]];
        }
    } else if (indexPath.section == 2 && indexPath.row == 0) {
        cell.textLabel.text = @"单开默认随系统旋转";
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = _defaultFollowRotate;
        [sw addTarget:self action:@selector(handleRotateDefaultChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    } else if (indexPath.section == 1 && indexPath.row == 2) {
        cell.textLabel.text = @"GitHub 下载";
        cell.imageView.image = [UIImage systemImageNamed:@"arrow.down.circle"];
        UISegmentedControl *route = [[UISegmentedControl alloc] initWithItems:@[@"直连", @"GHProxy"]];
        route.accessibilityLabel = @"GitHub 安装包下载方式";
        route.selectedSegmentIndex = [NSUserDefaults.standardUserDefaults boolForKey:LGUseGHProxy] ? 1 : 0;
        [route addAction:[UIAction actionWithHandler:^(UIAction *action) {
            BOOL enabled = [(UISegmentedControl *)action.sender selectedSegmentIndex] == 1;
            [NSUserDefaults.standardUserDefaults setBool:enabled forKey:LGUseGHProxy];
        }] forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = route;
    } else if (indexPath.section == 1 && indexPath.row == 0) {
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.textLabel.text = @"侧边栏屏蔽名单";
        cell.imageView.image = [UIImage systemImageNamed:@"eye.slash"];
        NSUInteger count = LCSharedHiddenFoldersSet().count;
        cell.detailTextLabel.text = count ? [NSString stringWithFormat:@"%lu", (unsigned long)count] : @"未屏蔽";
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else if (indexPath.section == 2) {
        cell.textLabel.text = @"隐藏多任务窗口栏";
        UISwitch *sw = [[UISwitch alloc] init];
        sw.on = _hideMultitaskWindowBar;
        [sw addTarget:self action:@selector(handleHideMultitaskWindowBarChanged:) forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = sw;
    } else if (indexPath.section == 4 && indexPath.row == 0) {
        cell.textLabel.text = @"插件版本";
        cell.detailTextLabel.text = @LCPLUS_VERSION;
        cell.imageView.image = [UIImage systemImageNamed:@"info.circle"];
    } else if (indexPath.section == 4 && indexPath.row == 2) {
        cell.textLabel.text = @"LCPlus 更新提醒";
        cell.imageView.image = [UIImage systemImageNamed:@"bell"];
        UISwitch *toggle = [UISwitch new];
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        toggle.on = ![defaults boolForKey:LGDisableReminder];
        [toggle addAction:[UIAction actionWithHandler:^(UIAction *action) {
            BOOL enabled = [(UISwitch *)action.sender isOn];
            LGPendingReleaseTag = nil;
            [defaults setBool:!enabled forKey:LGDisableReminder];
            if (enabled) {
                [defaults removeObjectForKey:LGSkipRelease];
                [defaults removeObjectForKey:LGLastCheck];
            }
        }] forControlEvents:UIControlEventValueChanged];
        cell.accessoryView = toggle;
    } else if (indexPath.section == 4) {
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.textLabel.text = @"项目仓库";
        cell.detailTextLabel.text = @"GitHub";
        cell.imageView.image = [UIImage systemImageNamed:@"chevron.left.forwardslash.chevron.right"];
        cell.accessoryView = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"arrow.up.right"]];
        cell.accessibilityTraits |= UIAccessibilityTraitLink;
        cell.accessibilityHint = @"打开 igarashikenshin 的 LCPlus 仓库";
    } else if (indexPath.section == 3) {
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        NSArray *titles = @[@"备份 LCPlus 设置", @"恢复 LCPlus 设置", @"清除设置与缓存"];
        NSArray *icons = @[@"square.and.arrow.up", @"arrow.down.doc", @"trash"];
        cell.textLabel.text = titles[indexPath.row];
        cell.imageView.image = [UIImage systemImageNamed:icons[indexPath.row]];
        cell.accessibilityTraits |= UIAccessibilityTraitButton;
        if (indexPath.row == 2) cell.accessibilityIdentifier = @"LCPlusClearStorage";
    } else {
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        cell.textLabel.text = @"网格设置";
        cell.imageView.image = [UIImage systemImageNamed:@"square.grid.2x2"];
        cell.detailTextLabel.text = @"列数、外观、背景";
        cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    }

    return cell;
}

- (void)handleHideMultitaskWindowBarChanged:(UISwitch *)sw {
    _hideMultitaskWindowBar = sw.isOn;
    LCSaveSharedConfigDict(@{@"hideMultitaskWindowBar": @(_hideMultitaskWindowBar)});
    LCRefreshMultitaskWindowBarAppearance();
}

- (NSIndexPath *)tableView:(UITableView *)tableView willSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 4) return indexPath.row == 1 ? indexPath : nil;
    return (indexPath.section == 1 && indexPath.row < 2) || indexPath.section == 3 ? indexPath : nil;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section == 4) {
        if (indexPath.row != 1) return;
        NSURL *url = [NSURL URLWithString:@"https://github.com/igarashikenshin/LCPlus"];
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL opened) {
            if (opened || !self.viewIfLoaded.window || self.presentedViewController) return;
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法打开项目仓库"
                message:url.absoluteString preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"复制链接" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                UIPasteboard.generalPasteboard.string = url.absoluteString;
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        }];
    } else if (indexPath.section == 3) {
        if (indexPath.row == 0) [self exportBackup];
        else if (indexPath.row == 1) [self importBackup];
        else [self presentCleanupChoices];
    } else if (indexPath.section == 1) {
        UIViewController *vc = indexPath.row == 0
            ? [[LCPlusBlockedAppsViewController alloc] initWithStyle:UITableViewStyleInsetGrouped]
            : LGCreateGridSettingsViewController();
        if (vc) [self.navigationController pushViewController:vc animated:YES];
    }
}

- (void)edgeSideChanged:(UISegmentedControl *)control {
    LCSaveSharedConfigDict(@{@"beadPinnedRight": @(control.selectedSegmentIndex == 1)});
}

// UIAlertController can still be dismissing when its action handler fires.
- (void)afterCleanupAlert:(void (^)(void))next {
    UIViewController *alert = self.presentedViewController;
    if ([alert isKindOfClass:UIAlertController.class]) {
        [alert dismissViewControllerAnimated:YES completion:next];
    } else {
        next();
    }
}

- (void)showAlertTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
static BOOL LGBackupFilesValid(NSDictionary *files, NSSet *icons, NSURL *support) {
    if (![files isKindOfClass:NSDictionary.class]) return NO;
    for (NSString *name in icons) {
        id data = files[name];
        if (!LGIconURLUnderSupport(support, name) || ![data isKindOfClass:NSData.class] || ![data length]) return NO;
    }
    id background = files[@"__background.jpg"];
    return !background || ([background isKindOfClass:NSData.class] && [background length]);
}

// Swap only the two owned paths. The same operation reverses each completed step.
static BOOL LGSwapRestoreItem(NSURL *current, NSURL *staged) {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL old = [fm fileExistsAtPath:current.path], replacement = [fm fileExistsAtPath:staged.path];
    if (old && replacement)
        return renamex_np(current.fileSystemRepresentation, staged.fileSystemRepresentation, RENAME_SWAP) == 0;
    if (!old && !replacement) return YES;
    return [fm moveItemAtURL:old ? current : staged toURL:old ? staged : current error:nil];
}

static NSString *LGRestoreFiles(NSURL *root, NSSet *icons, NSDictionary *files, NSDictionary *shared) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *stage = [root URLByAppendingPathComponent:NSUUID.UUID.UUIDString isDirectory:YES];
    NSURL *dir = [stage URLByAppendingPathComponent:@"Icons" isDirectory:YES];
    NSURL *background = [stage URLByAppendingPathComponent:@"background.jpg"];
    NSURL *oldIcons = [root URLByAppendingPathComponent:@"Icons" isDirectory:YES];
    NSURL *oldBackground = [root URLByAppendingPathComponent:@"background.jpg"];
    NSError *error = nil;
    if (![fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:&error]) return error.localizedDescription;
    for (NSString *name in icons)
        if (![files[name] writeToURL:[dir URLByAppendingPathComponent:name] options:0 error:&error]) break;
    if (!error && files[@"__background.jpg"])
        [files[@"__background.jpg"] writeToURL:background options:0 error:&error];
    BOOL swappedIcons = !error && LGSwapRestoreItem(oldIcons, dir);
    BOOL swappedBackground = swappedIcons && LGSwapRestoreItem(oldBackground, background);
    BOOL committed = swappedBackground && (!shared || LCReplaceSharedSettings(shared));
    if (!committed) {
        BOOL restored = !swappedBackground || LGSwapRestoreItem(oldBackground, background);
        if (swappedIcons && !LGSwapRestoreItem(oldIcons, dir)) restored = NO;
        if (!restored) return [@"回滚失败，已保留恢复文件：" stringByAppendingString:stage.path];
    }
    [fm removeItemAtURL:stage error:nil];
    return committed ? nil : (error.localizedDescription ?: @"无法写入图片或共享设置，已保留原设置。");
}

- (NSDictionary *)backupPayload {
    NSMutableDictionary *defaults = [NSMutableDictionary new];
    for (NSString *key in LGGridPreferenceKeys()) {
        id value = [NSUserDefaults.standardUserDefaults objectForKey:key];
        if (value) defaults[key] = value;
    }
    NSMutableDictionary *files = [NSMutableDictionary new];
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    NSSet *referenced = LGReferencedIcons(defaults[LGCustomizations]);
    for (NSString *name in referenced) {
        NSURL *url = LGIconURLUnderSupport(support, name);
        NSData *data = url ? [NSData dataWithContentsOfURL:url] : nil;
        if (data) files[name] = data;
    }
    NSURL *background = [support URLByAppendingPathComponent:@"LCGridLayout/background.jpg"];
    NSData *backgroundData = [NSData dataWithContentsOfURL:background];
    if (backgroundData) files[@"__background.jpg"] = backgroundData;
    else if ([NSFileManager.defaultManager fileExistsAtPath:background.path]) return nil;
    if (!LGBackupFilesValid(files, referenced, support)) return nil;
    NSMutableDictionary *payload = [@{@"format":@"LCPlusBackup", @"version":@LCPLUS_VERSION,
                                      @"defaults":defaults, @"icons":files} mutableCopy];
    NSDictionary *shared = LCLoadSharedConfig();
    if (shared) payload[@"shared"] = shared;
    // LCAppSortType lives in LiveContainer's app group defaults, outside the
    // plugin defaults copied above. Without it, LC immediately takes control
    // of the restored pages on the next refresh.
    NSUserDefaults *lcSort = LGSortStore();
    NSString *sortType = [lcSort stringForKey:@"LCAppSortType"];
    payload[@"lcAppSortType"] = LGValidatedSort(sortType);
    return payload;
}
- (void)exportBackup {
    NSURL *file = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"LCPlus-Backup.plist"]];
    if (![[self backupPayload] writeToURL:file atomically:YES]) {
        [self showAlertTitle:@"备份失败" message:@"请检查自定义图片是否完整，以及是否有足够的存储空间。"]; return;
    }
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForExportingURLs:@[file]];
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)importBackup {
    // iOS 18+ removed initForOpeningDocumentTypes:. Build the modern UTType
    // object dynamically so the tweak remains link-safe across SDK versions.
    Class typeClass = NSClassFromString(@"UTType");
    SEL typeSelector = NSSelectorFromString(@"typeWithIdentifier:");
    id dataType = typeClass && [typeClass respondsToSelector:typeSelector]
        ? ((id (*)(id, SEL, id))objc_msgSend)(typeClass, typeSelector, @"public.data") : nil;
    if (!dataType) {
        [self showAlertTitle:@"无法恢复" message:@"当前系统不支持选择备份文件。"];
        return;
    }
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[dataType]];
    picker.allowsMultipleSelection = NO;
    picker.delegate = (id<UIDocumentPickerDelegate>)self;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSDictionary *payload = [NSDictionary dictionaryWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    NSDictionary *shared = payload[@"shared"];
    if (![payload[@"format"] isEqual:@"LCPlusBackup"] || ![payload[@"defaults"] isKindOfClass:NSDictionary.class] ||
        (shared && ![shared isKindOfClass:NSDictionary.class])) {
        [self showAlertTitle:@"恢复失败" message:@"这不是有效的 LCPlus 设置备份。"]; return;
    }
    // Restore is a replacement, not a merge. Leaving keys that are absent from
    // the backup makes old layout and sorting state leak into the restored grid.
    NSDictionary *savedDefaults = payload[@"defaults"];
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *pluginRoot = [support URLByAppendingPathComponent:@"LCGridLayout" isDirectory:YES];
    NSDictionary *savedFiles = payload[@"icons"] ?: @{};
    id custom = savedDefaults[LGCustomizations];
    NSSet *referenced = LGReferencedIcons(custom);
    if ((custom && ![custom isKindOfClass:NSDictionary.class]) || !LGBackupFilesValid(savedFiles, referenced, support)) {
        [self showAlertTitle:@"恢复失败" message:@"备份中的自定义设置或图片不完整，已保留当前设置。"];
        return;
    }
    NSString *failure = LGRestoreFiles(pluginRoot, referenced, savedFiles, shared);
    if (failure) {
        [self showAlertTitle:@"恢复失败" message:failure];
        return;
    }
    for (NSString *key in LGGridPreferenceKeys()) {
        id value = savedDefaults[key];
        if (value) [NSUserDefaults.standardUserDefaults setObject:value forKey:key];
        else [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
    }
    NSString *lcSortType = payload[@"lcAppSortType"];
    if ([lcSortType isKindOfClass:NSString.class] && [LGValidatedSort(lcSortType) isEqual:lcSortType]) {
        [LGSortStore() setObject:lcSortType forKey:@"LCAppSortType"];
    }
    // The normal grid refresh prunes unreferenced icons after these settings take effect.
    [s_tweakIconCache removeAllObjects];
    [self readCurrentPreferences];
    [self.tableView reloadData];
    LGNotifyPreferencesDidChange(@"restore");
    [self showAlertTitle:@"恢复完成" message:@"LCPlus 设置已恢复，网格顺序和文件夹会立即更新。"];
}
- (void)presentCleanupChoices {
    BOOL grid = LGPreferencesUIAvailable();
    NSString *message = grid
        ? @"仅清除缓存会移除图标缓存和调试日志，保留布局与个性化设置。"
        : @"仅清除缓存会释放当前进程的侧边栏图标和应用信息缓存。";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"清除设置与缓存"
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"仅清除缓存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self afterCleanupAlert:^{ [self performCleanup:NO]; }];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:grid ? @"重置全部设置并清除缓存" : @"重置侧边栏并清除缓存"
        style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [self afterCleanupAlert:^{ [self confirmReset]; }];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)confirmReset {
    NSString *message = LGPreferencesUIAvailable()
        ? @"将重置微珠、屏蔽列表、各应用缩放与旋转、网格布局和排序，并移除自定义名称、图标、背景及缓存。已安装应用、应用数据和应用源将保留。此操作无法撤销。"
        : @"将重置所有应用共用的微珠、屏蔽列表、缩放与旋转等设置，并清除当前侧边栏缓存。网格和应用数据将保留。此操作无法撤销。";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"恢复 LCPlus 默认设置？"
        message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"确认重置" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [self afterCleanupAlert:^{ [self performCleanup:YES]; }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)performCleanup:(BOOL)reset {
    self.tableView.userInteractionEnabled = NO;
    self.navigationItem.rightBarButtonItem.enabled = NO;
    BOOL previousModal = self.navigationController.modalInPresentation;
    self.navigationController.modalInPresentation = YES;
    BOOL saved = !reset || LCReplaceSharedSettings(nil);
    [s_tweakIconCache removeAllObjects];
    LCClearMetadataCache();
    LCInvalidateSharedConfigCache();
    LGClearPluginStorage(reset && saved, ^(BOOL cleared) {
        if (reset) {
            [self readCurrentPreferences];
            [self.tableView reloadData];
            [[NSNotificationCenter defaultCenter] postNotificationName:LCPlusConfigDidChangeNotification object:nil];
            if (saved && [LCPlus isContainerGuestRunning]) {
                gForceAutoRotateEnabled = LCSharedDefaultFollowSystemOrientation();
                LCInstallOrientationHooksIfNeeded();
                LCRefreshInterfaceOrientationsNow();
                if (fabs(gScreenScale - 1.0) >= 0.01) {
                    gScreenScale = 1;
                    LCApplyScreenScaleNow();
                }
            }
        }
        self.tableView.userInteractionEnabled = YES;
        self.navigationItem.rightBarButtonItem.enabled = YES;
        self.navigationController.modalInPresentation = previousModal;
        NSString *result = !saved ? @"共享设置未能全部清除，已保留网格设置。请稍后重试。" :
            !cleared ? @"部分文件未能清除，请稍后重试。" :
            reset ? @"已恢复默认设置并清除缓存。正在运行的多任务窗口将在重新打开后应用默认值。" :
                    @"已清除缓存。图标等内容将在使用时重新生成。";
        if (!self.view.window) return;
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:cleared && saved ? @"清理完成" : @"清理未完成"
            message:result preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    });
}

- (void)handleSidebarStyleChanged:(UISegmentedControl *)seg {
    _sidebarStyle = (seg.selectedSegmentIndex == 1) ? @"edgeSwipe" : @"floatingBead";
    LCSaveSharedConfigDict(@{@"sidebarStyle": _sidebarStyle});
    [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:0] withRowAnimation:UITableViewRowAnimationFade];
}

- (void)handleOpacityChanged:(UISlider *)slider {
    CGFloat stepped = roundf(slider.value * 20.0f) / 20.0f;
    if (fabs(_collapsedOpacity - stepped) < 0.001) return;
    _collapsedOpacity = stepped;
    _opacityValueLabel.text = [NSString stringWithFormat:@"%d%%", (int)lroundf((float)stepped * 100.0f)];
    LCSaveSharedConfigDict(@{@"collapsedOpacity": @(_collapsedOpacity)});
}

- (void)handleRotateDefaultChanged:(UISwitch *)sw {
    _defaultFollowRotate = sw.isOn;
    LCSaveSharedConfigDict(@{@"defaultFollowSystemOrientation": @(_defaultFollowRotate)});
}

@end

static UIWindow *gLCModalHostWindow = nil;

static void LCReleaseModalHostWindowIfUnused(void) {
    if (!gLCModalHostWindow) return;
    UIViewController *root = gLCModalHostWindow.rootViewController;
    if (!root.presentedViewController || root.presentedViewController.isBeingDismissed) {
        gLCModalHostWindow.hidden = YES;
        gLCModalHostWindow.rootViewController = nil;
        gLCModalHostWindow = nil;
    }
}

static UIViewController *LCEnsureTopLevelModalHostController(void) {
    UIWindowScene *activeScene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            if (s.activationState == UISceneActivationStateForegroundActive) {
                activeScene = (UIWindowScene *)s;
                break;
            }
            if (!activeScene) activeScene = (UIWindowScene *)s;
        }
    }
    if (!activeScene) return nil;

    if (!gLCModalHostWindow) {
        UIWindow *win = [[UIWindow alloc] initWithWindowScene:activeScene];
        win.windowLevel = UIWindowLevelAlert + 80.0;
        win.backgroundColor = [UIColor clearColor];
        UIViewController *root = [[UIViewController alloc] init];
        root.view.backgroundColor = [UIColor clearColor];
        win.rootViewController = root;
        gLCModalHostWindow = win;
    }
    gLCModalHostWindow.hidden = NO;
    [gLCModalHostWindow makeKeyAndVisible];
    UIViewController *top = gLCModalHostWindow.rootViewController;
    while (top.presentedViewController && !top.presentedViewController.isBeingDismissed) {
        top = top.presentedViewController;
    }
    return top;
}

static void LCPresentSettingsSheet(Class type, UIViewController *(^makeController)(void)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *presenter = LCEnsureTopLevelModalHostController();
        if (!presenter) return;
        if ([presenter isKindOfClass:UINavigationController.class] &&
            [((UINavigationController *)presenter).topViewController isKindOfClass:type]) return;
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:makeController()];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        [presenter presentViewController:nav animated:YES completion:nil];
    });
}

static void LCPresentBeadSettingsSheet(void) {
    LCPresentSettingsSheet(LCPlusSettingsViewController.class, ^{
        return [LCPlusSettingsViewController new];
    });
}

// MARK: - 单应用设置页

@interface LCPlusAppSettingsViewController : UITableViewController
@property (nonatomic, copy) NSString *folderName;
@property (nonatomic, copy, nullable) NSString *bundleId;
@property (nonatomic, copy, nullable) NSString *appName;
- (instancetype)initWithFolderName:(NSString *)folderName
                          bundleId:(nullable NSString *)bundleId
                           appName:(nullable NSString *)appName;
@end

@implementation LCPlusAppSettingsViewController {
    BOOL _autoRotate;
    CGFloat _screenScale;
    BOOL _scaleDirty;
    UILabel *_scaleValueLabel;
    UISlider *_scaleSlider;
}

- (instancetype)initWithFolderName:(NSString *)folderName
                          bundleId:(nullable NSString *)bundleId
                           appName:(nullable NSString *)appName {
    self = [super initWithStyle:UITableViewStyleInsetGrouped];
    if (!self) return nil;
    _folderName = [folderName copy];
    _bundleId = [bundleId copy];
    _appName = [appName copy];
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.appName.length ? self.appName : @"应用设置";
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 58.0;
    _autoRotate = LCLoadForceAutoRotateForFolder(self.folderName);
    _screenScale = LCLoadScreenScaleForFolder(self.folderName);
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                                                           target:self
                                                                                           action:@selector(handleDone)];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (_scaleDirty) {
        LCSaveScreenScaleSettingForFolder(self.folderName, _screenScale);
        _scaleDirty = NO;
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed || self.navigationController.isBeingDismissed) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LCReleaseModalHostWindowIfUnused();
        });
    }
}

- (void)handleDone {
    [self dismissViewControllerAnimated:YES completion:^{
        LCReleaseModalHostWindowIfUnused();
    }];
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 2 : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"启动";
    return @"侧边栏";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return @"自动旋转与缩放下次启动生效。";
    return @"仅影响侧边栏，主页仍显示。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == 0 && indexPath.row == 1) {
        return [self scaleCell];
    }

    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    UISwitch *sw = [[UISwitch alloc] init];
    if (indexPath.section == 0) {
        cell.textLabel.text = @"自动旋转";
        sw.on = _autoRotate;
        [sw addTarget:self action:@selector(handleAutoRotateChanged:) forControlEvents:UIControlEventValueChanged];
    } else {
        cell.textLabel.text = @"手动屏蔽";
        sw.on = LCSharedFolderIsHidden(self.folderName);
        [sw addTarget:self action:@selector(handleSidebarChanged:) forControlEvents:UIControlEventValueChanged];
    }
    cell.accessoryView = sw;
    return cell;
}

- (UITableViewCell *)scaleCell {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;

    UILabel *title = [[UILabel alloc] init];
    title.text = @"屏幕缩放";
    title.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    title.adjustsFontForContentSizeCategory = YES;

    UILabel *value = [[UILabel alloc] init];
    value.font = [UIFont monospacedDigitSystemFontOfSize:14.0 weight:UIFontWeightSemibold];
    value.textColor = [UIColor secondaryLabelColor];
    _scaleValueLabel = value;

    UIStackView *head = [[UIStackView alloc] initWithArrangedSubviews:@[title, value]];
    head.axis = UILayoutConstraintAxisHorizontal;
    head.alignment = UIStackViewAlignmentCenter;
    head.distribution = UIStackViewDistributionEqualSpacing;

    UISlider *slider = [[UISlider alloc] init];
    slider.minimumValue = 0.50f;
    slider.maximumValue = 2.00f;
    slider.value = (float)_screenScale;
    slider.continuous = YES;
    [slider addTarget:self action:@selector(handleScaleChanged:) forControlEvents:UIControlEventValueChanged];
    [slider addTarget:self action:@selector(handleScaleTouchEnded:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    _scaleSlider = slider;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[head, slider]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 6.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [cell.contentView addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:10.0],
        [stack.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-10.0],
        [stack.leadingAnchor constraintEqualToAnchor:cell.contentView.leadingAnchor constant:16.0],
        [stack.trailingAnchor constraintEqualToAnchor:cell.contentView.trailingAnchor constant:-16.0],
    ]];
    [self updateScaleLabel];
    return cell;
}

- (void)updateScaleLabel {
    _scaleValueLabel.text = [NSString stringWithFormat:@"%d%%", (int)lround(_screenScale * 100.0)];
}

- (CGFloat)steppedScale:(CGFloat)value {
    CGFloat stepped = round(value * 20.0) / 20.0;
    if (fabs(stepped - 1.0) < 0.03) stepped = 1.0;
    return MIN(MAX(stepped, 0.5), 2.0);
}

- (void)handleScaleChanged:(UISlider *)slider {
    _screenScale = [self steppedScale:slider.value];
    _scaleDirty = YES;
    [self updateScaleLabel];
}

- (void)handleScaleTouchEnded:(UISlider *)slider {
    _screenScale = [self steppedScale:slider.value];
    slider.value = (float)_screenScale;
    [self updateScaleLabel];
    LCSaveScreenScaleSettingForFolder(self.folderName, _screenScale);
    _scaleDirty = NO;
}

- (void)handleAutoRotateChanged:(UISwitch *)sw {
    _autoRotate = sw.isOn;
    LCSaveForceAutoRotateSettingForFolder(self.folderName, sw.isOn);
}

- (void)handleSidebarChanged:(UISwitch *)sw {
    if (!LCSetBlockedApps(@[self.folderName], sw.isOn)) sw.on = LCSharedFolderIsHidden(self.folderName);
}

@end

static void LCPresentAppSettingsSheet(NSString *folderName, NSString *bundleId, NSString *appName) {
    if (!folderName.length) return;
    LCPresentSettingsSheet(LCPlusAppSettingsViewController.class, ^{
        return [[LCPlusAppSettingsViewController alloc] initWithFolderName:folderName bundleId:bundleId appName:appName];
    });
}

@interface LCPlusNavBarActionTarget : NSObject
+ (instancetype)sharedTarget;
- (void)openBeadSettings;
@end

@implementation LCPlusNavBarActionTarget
+ (instancetype)sharedTarget {
    static LCPlusNavBarActionTarget *s = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ s = [[self alloc] init]; });
    return s;
}
- (void)openBeadSettings {
    LCPresentBeadSettingsSheet();
}
@end

static void LCInspectAndAttachNavBarSettingsButtonInVC(UIViewController *vc) {
    if (!vc) return;
    if ([vc isKindOfClass:[UINavigationController class]]) {
        UIViewController *top = ((UINavigationController *)vc).topViewController;
        NSString *t = top.navigationItem.title.length ? top.navigationItem.title : (top.title ?: @"");
        NSString *lower = t.lowercaseString;
        if ([lower containsString:@"multitask"] || [t containsString:@"多任务"]) {
            BOOL alreadyAdded = NO;
            for (UIBarButtonItem *item in top.navigationItem.rightBarButtonItems) {
                if ([item.accessibilityIdentifier isEqualToString:@"LCPlusSettingsBarButton"]) {
                    alreadyAdded = YES;
                    break;
                }
            }
            if (!alreadyAdded) {
                UIBarButtonItem *btn = [[UIBarButtonItem alloc] initWithTitle:@"边框设置"
                                                                        style:UIBarButtonItemStylePlain
                                                                       target:[LCPlusNavBarActionTarget sharedTarget]
                                                                       action:@selector(openBeadSettings)];
                btn.accessibilityIdentifier = @"LCPlusSettingsBarButton";
                NSMutableArray<UIBarButtonItem *> *items = [NSMutableArray arrayWithArray:top.navigationItem.rightBarButtonItems ?: @[]];
                [items addObject:btn];
                top.navigationItem.rightBarButtonItems = items;
            }
        }
    }
    if (vc.presentedViewController) {
        LCInspectAndAttachNavBarSettingsButtonInVC(vc.presentedViewController);
    }
    for (UIViewController *child in vc.childViewControllers) {
        LCInspectAndAttachNavBarSettingsButtonInVC(child);
    }
}

static void LCAttachBeadSettingsButtonToMultitaskNavBarIfNeeded(void) {
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)s;
        for (UIWindow *w in ws.windows) {
            if (w.hidden || !w.rootViewController) continue;
            if ([NSStringFromClass([w class]) isEqualToString:@"LCPlusOverlayWindow"]) continue;
            LCInspectAndAttachNavBarSettingsButtonInVC(w.rootViewController);
        }
    }
}

// MARK: - 单任务透明穿透悬浮窗口 (LCPlusOverlayWindow)

static NSMutableSet<NSString *> *LGClosingGuests(void);
static void LGTrackGuestClose(NSString *uuid);
static void LGLog(NSString *message);

@interface LCPlusOverlayController : UIViewController

@property (nonatomic, strong) LCPlusBeadView *beadView;
@property (nonatomic, strong) LCPlusDrawerView *drawerView;
@property (nonatomic, strong) UIView *dimmingMaskView;

@property (nonatomic, assign) BOOL isDrawerOpen;

- (UIView *)resolveHitTestAtPoint:(CGPoint)point inWindow:(UIWindow *)window withEvent:(UIEvent *)event;
- (void)setDrawerOpen:(BOOL)open animated:(BOOL)animated;
- (void)updateLayoutForCanvasSize:(CGSize)size;

@end

@interface LCPlusOverlayWindow : UIWindow
@property (nonatomic, weak) LCPlusOverlayController *overlayController;
@end

@implementation LCPlusOverlayWindow

- (instancetype)initWithWindowScene:(UIWindowScene *)windowScene {
    self = [super initWithWindowScene:windowScene];
    if (self) {
        self.accessibilityIdentifier = @"LCPlusOverlayWindow";
    }
    return self;
}

// iOS 14.2+ 会在触摸自定义窗口时自动把它设为 key window。悬浮窗只负责
// 微珠/侧边栏输入，不需要键盘焦点；一旦它抢走 key window，部分正在播放
// 音频的应用会暂停播放。始终让宿主应用窗口保持 key window。
- (BOOL)canBecomeKeyWindow {
    return NO;
}

- (BOOL)canBecomeKey {
    return NO;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (!self.overlayController) return nil;
    return [self.overlayController resolveHitTestAtPoint:point inWindow:self withEvent:event];
}

@end

// MARK: - 单任务悬浮窗口根控制器实现 (LCPlusOverlayController)

static CGRect LCDrawerFrame(CGSize size, CGFloat top, CGFloat bottom, CGFloat beadY, BOOL right) {
    CGFloat available = MAX(0, size.height - top - bottom);
    CGFloat height = MIN(404, MIN(available, MAX(240, available - 36)));
    CGFloat width = MIN(260, MAX(0, size.width - 28));
    CGFloat y = MIN(MAX(top, beadY - height / 2), top + available - height);
    return CGRectMake(right ? size.width - width - 10 : 10, y, width, height);
}

static CGFloat LCEdgeOriginRatio(CGFloat current, CGFloat translation, CGFloat height) {
    if (height <= 0) return 0.5;
    return MIN(1, MAX(0, (current - translation) / height));
}

static CGFloat LCDrawerDismissProgress(CGPoint drag, CGFloat width, BOOL right) {
    CGFloat outward = right ? drag.x : -drag.x;
    return width > 0 && outward > fabs(drag.y) ? MIN(1, outward / width) : 0;
}

static BOOL LCDrawerShouldDismiss(CGFloat progress, CGFloat velocity, CGFloat width) {
    return progress > 0 && width > 0 && velocity > -250 &&
        progress + MAX(0, velocity) * 0.12 / width >= 0.32;
}

@implementation LCPlusOverlayController {
    BOOL _isBeadPinnedRight;
    CGFloat _beadCenterYRatio;
    UIView *_edgeSwipeView;
    NSString *_sharedSidebarStyle;
    CGFloat _edgeOriginRatio;
    CGFloat _sharedCollapsedOpacity;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor clearColor];
    _beadCenterYRatio = 0.45;
    _isBeadPinnedRight = YES;
    _sharedSidebarStyle = @"floatingBead";
    _edgeOriginRatio = 0.5;
    _sharedCollapsedOpacity = 0.80;

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(reloadSharedConfig)
                                                 name:LCPlusConfigDidChangeNotification
                                               object:nil];

    [self setupComponents];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self updateLayoutForCanvasSize:self.view.bounds.size];
}

- (BOOL)shouldAutorotate {
    return YES;
}

- (UIInterfaceOrientationMask)supportedInterfaceOrientations {
    return UIInterfaceOrientationMaskAll;
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    __weak typeof(self) weakSelf = self;
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext>  _Nonnull context) {
        [weakSelf updateLayoutForCanvasSize:size];
    } completion:nil];
}

- (UIView *)resolveHitTestAtPoint:(CGPoint)point inWindow:(UIWindow *)window withEvent:(UIEvent *)event {
    CGPoint viewPoint = [self.view convertPoint:point fromView:window];
    if (self.isDrawerOpen) {
        if (CGRectContainsPoint(self.drawerView.frame, viewPoint)) {
            CGPoint p = [self.drawerView convertPoint:point fromView:window];
            return [self.drawerView hitTest:p withEvent:event] ?: self.dimmingMaskView;
        }
        if (CGRectContainsPoint(self.dimmingMaskView.frame, viewPoint)) {
            return self.dimmingMaskView;
        }
    }

    if ([_sharedSidebarStyle isEqualToString:@"edgeSwipe"]) {
        if (!_edgeSwipeView.hidden && CGRectContainsPoint(_edgeSwipeView.frame, viewPoint)) {
            return _edgeSwipeView;
        }
        return nil;
    }

    CGRect beadHitFrame = CGRectInset(self.beadView.frame, -24.0, -16.0);
    if (!self.beadView.hidden && CGRectContainsPoint(beadHitFrame, viewPoint)) {
        CGPoint p = [self.beadView convertPoint:point fromView:window];
        return [self.beadView hitTest:p withEvent:event] ?: self.beadView;
    }

    // 透传给沙盒客态界面
    return nil;
}

- (void)setupComponents {
    // 1. 半透明遮罩（点击或滑动外部任意位置自动关闭侧边栏）
    self.dimmingMaskView = [[UIView alloc] initWithFrame:self.view.bounds];
    self.dimmingMaskView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.dimmingMaskView.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.4];
    self.dimmingMaskView.alpha = 0.0;
    UITapGestureRecognizer *maskTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleMaskTap)];
    [self.dimmingMaskView addGestureRecognizer:maskTap];
    UIPanGestureRecognizer *maskPan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleMaskPan:)];
    [self.dimmingMaskView addGestureRecognizer:maskPan];
    [self.view addSubview:self.dimmingMaskView];

    // 2. 侧边抽屉面板（默认隐藏收起，避免多任务首次拉起时自动展开）
    self.drawerView = [[LCPlusDrawerView alloc] initWithFrame:CGRectZero];
    self.drawerView.alpha = 0.0;
    __weak typeof(self) weakSelf = self;
    self.drawerView.onReturnHome = ^{
        [weakSelf setDrawerOpen:NO animated:YES];
        [LCPlus presentTransitionAndReturnHomeWithCompletion:nil];
    };
    self.drawerView.onLongPressHome = ^{
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleHeavy];
        [feedback impactOccurred];
        [weakSelf setDrawerOpen:NO animated:YES];
        [weakSelf closeAllMultitaskProcesses];
    };
    self.drawerView.onToggleTrueFullscreen = ^{
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
        BOOL active = [weakSelf toggleActiveMultitaskTrueFullscreen];
        [weakSelf.drawerView setTrueFullscreenActive:active];
    };
    self.drawerView.onOpenSettings = ^{
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
        [weakSelf setDrawerOpen:NO animated:YES];
        LCPresentBeadSettingsSheet();
    };
    self.drawerView.onLongPressApp = ^(LCPlusAppInfo *app) {
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleHeavy];
        [feedback impactOccurred];
        if (gIsMultitaskHostMode) {
            [weakSelf closeMultitaskProcessForApp:app];
        }
    };
    self.drawerView.onCloseApp = ^(LCPlusAppInfo *app) {
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
        [feedback impactOccurred];
        if (gIsMultitaskHostMode) {
            [weakSelf closeMultitaskProcessForApp:app];
        }
    };
    self.drawerView.onToggleAutoRotate = ^(BOOL enabled) {
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
        NSString *runningFolder = [LCPlus currentGuestFolderName];
        LCSaveForceAutoRotateForFolder(runningFolder, enabled);
        LCInstallOrientationHooksIfNeeded();
        LCRefreshInterfaceOrientationsNow();
    };
    self.drawerView.onChangeScreenScale = ^(CGFloat scale) {
        if (gIsMultitaskHostMode) {
            UIViewController *window = [weakSelf topmostVisibleDecoratedSceneVC];
            LCApplyGuestScale(window, LCWindowUUID(window), scale);
            return;
        }
        gScreenScale = MIN(2.0, MAX(0.5, scale));
        LCApplyScreenScaleNow();
    };
    self.drawerView.onCommitScreenScale = ^(CGFloat scale) {
        if (gIsMultitaskHostMode) {
            UIViewController *window = [weakSelf topmostVisibleDecoratedSceneVC];
            NSString *uuid = LCWindowUUID(window);
            if (!uuid.length || ![objc_getAssociatedObject(window, &LCScaleOwner) isEqual:uuid]) return;
            LCCommitConfig(NO, ^(NSMutableDictionary *config) {
                LCUpdateFolder(config, @"multitaskScales", uuid, @(scale), NO);
            });
            return;
        }
        LCSaveScreenScaleSettingForFolder([LCPlus currentGuestFolderName], scale);
    };
    self.drawerView.onTogglePiP = ^{
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
        [weakSelf setDrawerOpen:NO animated:YES];
        [[LCPictureInPictureManager sharedManager] togglePiPWithCompletion:^(BOOL active, NSString * _Nullable errorMessage) {
            [weakSelf.drawerView setPiPActive:active];
            if (errorMessage.length) {
                NSLog(@"[LCPlus] ⚠️ %@", errorMessage);
                if (weakSelf.viewIfLoaded.window && !weakSelf.presentedViewController) {
                    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"画中画"
                        message:errorMessage preferredStyle:UIAlertControllerStyleAlert];
                    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
                    [weakSelf presentViewController:alert animated:YES completion:nil];
                }
            }
        }];
    };
    [LCPictureInPictureManager sharedManager].onPiPStateChanged = ^(BOOL active) {
        [weakSelf.drawerView setPiPActive:active];
    };
    self.drawerView.onSelectApp = ^(LCPlusAppInfo *app) {
        [weakSelf handleAppSelected:app];
    };
    [self.view addSubview:self.drawerView];

    // 3. 贴边悬浮微珠（胶囊微珠形状，向内侧滑呼出抽屉）
    self.beadView = [[LCPlusBeadView alloc] initWithFrame:CGRectMake(0, 0, 10.0, 60.0)];
    self.beadView.onSwipeToOpen = ^{
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
        [feedback impactOccurred];
        [weakSelf setDrawerOpen:YES animated:YES];
    };
    self.beadView.onPanEnded = ^(CGPoint center) {
        [weakSelf handleBeadPanEnded:center];
    };
    [self.view addSubview:self.beadView];

    // 3.5 边缘手势隐形热区（唤出方式切为「边缘手势」时生效）
    _edgeSwipeView = [[UIView alloc] initWithFrame:CGRectZero];
    _edgeSwipeView.backgroundColor = [UIColor colorWithWhite:0.5 alpha:0.004];
    _edgeSwipeView.userInteractionEnabled = YES;
    UIPanGestureRecognizer *edgePan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handleEdgeSwipePan:)];
    [_edgeSwipeView addGestureRecognizer:edgePan];
    edgePan.maximumNumberOfTouches = 1;
    [self.view addSubview:_edgeSwipeView];

    [self reloadSharedConfig];
}

- (void)reloadSharedConfig {
    [self loadSavedBeadPosition];
    _sharedSidebarStyle = LCSharedSidebarStyle();
    _sharedCollapsedOpacity = LCSharedCollapsedOpacity();
    BOOL isEdge = [_sharedSidebarStyle isEqualToString:@"edgeSwipe"];
    self.beadView.hidden = isEdge;
    _edgeSwipeView.hidden = !isEdge;
    if (!self.isDrawerOpen && !isEdge) {
        [self.beadView.layer removeAnimationForKey:@"opacity"];
        self.beadView.alpha = _sharedCollapsedOpacity;
    }
    CGSize canvasSize = (self.view.bounds.size.width > 0 && self.view.bounds.size.height > 0) ? self.view.bounds.size : [UIScreen mainScreen].bounds.size;
    [self updateLayoutForCanvasSize:canvasSize];
    if (self.isDrawerOpen) {
        [self refreshAppList];
    }
}

- (void)handleEdgeSwipePan:(UIPanGestureRecognizer *)gesture {
    if (![_sharedSidebarStyle isEqualToString:@"edgeSwipe"] || self.isDrawerOpen) return;
    if (gesture.state == UIGestureRecognizerStateBegan) {
        _edgeOriginRatio = LCEdgeOriginRatio([gesture locationInView:self.view].y,
            [gesture translationInView:self.view].y, self.view.bounds.size.height);
    }
    if (gesture.state == UIGestureRecognizerStateBegan || gesture.state == UIGestureRecognizerStateChanged ||
        gesture.state == UIGestureRecognizerStateEnded) {
        CGPoint trans = [gesture translationInView:self.view];
        if (LCShouldOpenDrawer(trans, _isBeadPinnedRight)) {
            [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
            [self setDrawerOpen:YES animated:YES];
        }
    }
}

- (void)loadSavedBeadPosition {
    _beadCenterYRatio = 0.45;
    _isBeadPinnedRight = YES;
    // 优先读取全局共享配置（所有单开/多任务应用共用最新微珠位置）
    NSDictionary *sharedCfg = LCLoadSharedConfig();
    NSNumber *sharedRatio = sharedCfg[@"beadCenterYRatio"];
    if ([sharedRatio isKindOfClass:[NSNumber class]]) {
        double v = sharedRatio.doubleValue;
        if (v >= 0.0 && v <= 1.0) {
            _beadCenterYRatio = (CGFloat)v;
        }
    } else {
        NSNumber *savedRat = LCPreferenceValueWithLegacyKey([NSUserDefaults standardUserDefaults], @"LCPlus_BeadCenterYRatio");
        double savedRatio = [savedRat isKindOfClass:NSNumber.class] ? savedRat.doubleValue : 0;
        if (savedRatio > 0.1 && savedRatio < 0.9) {
            _beadCenterYRatio = (CGFloat)savedRatio;
        }
    }
    _isBeadPinnedRight = LCBeadPinnedRight();
}

- (void)saveBeadPosition {
    // 写入全局共享配置，确保所有应用切入时统一记住最新位置
    LCSaveSharedConfigDict(@{
        @"beadCenterYRatio": @((double)_beadCenterYRatio),
        @"beadPinnedRight": @(_isBeadPinnedRight)
    });
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setDouble:(double)_beadCenterYRatio forKey:@"LCPlus_BeadCenterYRatio"];
    [ud setBool:_isBeadPinnedRight forKey:@"LCPlus_BeadPinnedRight"];
}

- (CGFloat)drawerAnchorYForSize:(CGSize)size {
    return [_sharedSidebarStyle isEqual:@"edgeSwipe"] ? _edgeOriginRatio * size.height : self.beadView.center.y;
}

- (void)updateLayoutForCanvasSize:(CGSize)size {
    if (size.width <= 0 || size.height <= 0) return;

    UIEdgeInsets insets = self.view.safeAreaInsets;
    CGFloat safeTop = insets.top > 0 ? insets.top : 44.0;
    CGFloat safeBottom = insets.bottom > 0 ? insets.bottom : 34.0;
    CGFloat beadW = 30.0;
    CGFloat beadH = 96.0;
    CGFloat usableHeight = MAX(size.height - safeTop - safeBottom - beadH, 1.0);

    CGFloat targetY = safeTop + usableHeight * _beadCenterYRatio;
    CGFloat targetX = _isBeadPinnedRight ? size.width - beadW / 2 : beadW / 2;

    self.beadView.isPinnedRight = _isBeadPinnedRight;
    if (!self.beadView.movingBead) {
        self.beadView.bounds = CGRectMake(0, 0, beadW, beadH);
        self.beadView.center = CGPointMake(targetX, targetY + beadH / 2);
    }

    CGFloat edgeW = 24.0;
    CGFloat edgeX = _isBeadPinnedRight ? (size.width - edgeW) : 0.0;
    _edgeSwipeView.frame = CGRectMake(edgeX, safeTop, edgeW, MAX(size.height - safeTop - safeBottom, 0));

    if (CGAffineTransformIsIdentity(self.drawerView.transform)) {
        CGRect drawer = LCDrawerFrame(size, safeTop, safeBottom, [self drawerAnchorYForSize:size], _isBeadPinnedRight);
        if (!self.isDrawerOpen) drawer.origin.x = _isBeadPinnedRight ? size.width + 24 : -drawer.size.width - 24;
        self.drawerView.frame = drawer;
    }
}

- (void)handleBeadPanEnded:(CGPoint)center {
    CGSize size = self.view.bounds.size;
    UIEdgeInsets insets = self.view.safeAreaInsets;
    CGFloat safeTop = insets.top > 0 ? insets.top : 44.0;
    CGFloat safeBottom = insets.bottom > 0 ? insets.bottom : 34.0;
    CGFloat beadW = 30.0;
    CGFloat beadH = 96.0;
    CGFloat usableHeight = MAX(size.height - safeTop - safeBottom - beadH, 1.0);

    CGFloat clampedY = MIN(MAX(center.y, safeTop + beadH / 2.0), size.height - safeBottom - beadH / 2.0);
    _beadCenterYRatio = MIN(MAX((clampedY - safeTop - beadH / 2.0) / usableHeight, 0.0), 1.0);

    _isBeadPinnedRight = (center.x >= size.width / 2.0);
    // Set the new side while the path is still a symmetric circle.
    self.beadView.isPinnedRight = _isBeadPinnedRight;
    [self.beadView layoutIfNeeded];

    CGFloat targetX = _isBeadPinnedRight ? size.width - beadW / 2 : beadW / 2;

    __weak typeof(self) weakSelf = self;
    [UIView animateWithDuration:UIAccessibilityIsReduceMotionEnabled() ? 0 : 0.32 delay:0
        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction |
                UIViewAnimationOptionCurveEaseInOut animations:^{
        weakSelf.beadView.center = CGPointMake(targetX, clampedY);
    } completion:nil];
    // Saving posts a synchronous layout notification. Set the animation target first.
    [self saveBeadPosition];
}

- (void)handleMaskTap {
    [self setDrawerOpen:NO animated:YES];
}

- (void)handleMaskPan:(UIPanGestureRecognizer *)gesture {
    if (!self.isDrawerOpen) return;
    CGPoint drag = [gesture translationInView:self.view];
    CGFloat width = MAX(1, CGRectGetWidth(self.drawerView.bounds));
    CGFloat progress = LCDrawerDismissProgress(drag, width, _isBeadPinnedRight);
    if (gesture.state == UIGestureRecognizerStateBegan || gesture.state == UIGestureRecognizerStateChanged) {
        if (progress == 0 && self.dimmingMaskView.alpha == 1) return;
        if (!UIAccessibilityIsReduceMotionEnabled())
            self.drawerView.transform = CGAffineTransformMakeTranslation((_isBeadPinnedRight ? 1 : -1) * progress * width * 0.55, 0);
        self.dimmingMaskView.alpha = 1 - progress * 0.8;
        return;
    }
    CGFloat speed = [gesture velocityInView:self.view].x * (_isBeadPinnedRight ? 1 : -1);
    if (gesture.state == UIGestureRecognizerStateEnded && LCDrawerShouldDismiss(progress, speed, width)) {
        [self setDrawerOpen:NO animated:YES];
    } else if (self.dimmingMaskView.alpha < 1) {
        [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:1 initialSpringVelocity:0
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self.drawerView.transform = CGAffineTransformIdentity;
            self.dimmingMaskView.alpha = 1;
        } completion:nil];
    }
}

- (BOOL)accessibilityPerformEscape {
    if (!self.isDrawerOpen) return [super accessibilityPerformEscape];
    [self setDrawerOpen:NO animated:YES];
    return YES;
}

- (void)setDrawerOpen:(BOOL)open animated:(BOOL)animated {
    if (_isDrawerOpen == open) return;
    _isDrawerOpen = open;
    BOOL reduce = UIAccessibilityIsReduceMotionEnabled();
    BOOL edge = [_sharedSidebarStyle isEqual:@"edgeSwipe"];
    UIView *drawer = self.drawerView;
    if (open) {
        [self refreshAppList];
        drawer.transform = CGAffineTransformIdentity;
        [self updateLayoutForCanvasSize:self.view.bounds.size];
        [drawer layoutIfNeeded];
    }

    CGAffineTransform collapsed = CGAffineTransformIdentity;
    if (!reduce) {
        CGFloat x = self.beadView.center.x - drawer.center.x;
        CGFloat y = [self drawerAnchorYForSize:self.view.bounds.size] - drawer.center.y;
        collapsed = edge ? CGAffineTransformMakeTranslation((_isBeadPinnedRight ? 1 : -1) * (drawer.bounds.size.width + 10), 0)
                         : CGAffineTransformMake(0.22, 0, 0, 0.24, x, y);
    }
    // Keep the list together. A reversal continues from the current presentation.
    if (open && ![drawer.layer animationForKey:@"transform"]) drawer.transform = collapsed;
    drawer.accessibilityViewIsModal = open;
    NSTimeInterval duration = !animated ? 0 : reduce ? 0.15 : open ? 0.34 : 0.24;
    [UIView animateWithDuration:duration delay:0 usingSpringWithDamping:open && !reduce ? 0.94 : 1
          initialSpringVelocity:0 options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
        self.dimmingMaskView.alpha = drawer.alpha = open ? 1 : 0;
        drawer.transform = open ? CGAffineTransformIdentity : collapsed;
        self.beadView.alpha = open ? 0 : self->_sharedCollapsedOpacity;
    } completion:^(BOOL finished) {
        if (self.isDrawerOpen != open) return;
        if (!open) {
            drawer.transform = CGAffineTransformIdentity;
            [self updateLayoutForCanvasSize:self.view.bounds.size];
        }
        if (finished && UIAccessibilityIsVoiceOverRunning())
            UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, open ? drawer : nil);
    }];
}

- (void)refreshAppList {
    NSString *runningFolder = [LCPlus currentGuestFolderName].lastPathComponent;
    UIViewController *window = gIsMultitaskHostMode ? [self topmostVisibleDecoratedSceneVC] : nil;
    NSString *foregroundUUID = LCWindowUUID(window);
    NSMutableSet<NSString *> *runningUUIDs = gIsMultitaskHostMode ?
        [[LCPlus runningMultitaskDataUUIDs] mutableCopy] : [NSMutableSet set];
    // 已发起关闭的窗口会短暂残留，先隐藏其运行态，避免关闭按钮点第二次才消失。
    [runningUUIDs minusSet:LGClosingGuests()];
    if (foregroundUUID.length && ![runningUUIDs containsObject:foregroundUUID]) foregroundUUID = nil;

    // 运行中的应用仍可从侧边栏切回。
    NSArray<LCPlusAppInfo *> *apps = [LCPlus scanInstalledAppsIncludingBlocked:YES includeHidden:YES
        sidebarRunningUUIDs:runningUUIDs singleGuest:gIsMultitaskHostMode ? nil : runningFolder focusedUUID:foregroundUUID];
    [self.drawerView setAutoRotateRowHidden:gIsMultitaskHostMode];
    [self.drawerView setAutoRotateEnabled:LCLoadForceAutoRotateForFolder(runningFolder)];
    CGFloat currentScale = gIsMultitaskHostMode ? 1.0 : LCLoadScreenScaleForFolder(runningFolder);
    if (foregroundUUID.length) {
        LCRestoreGuestScale(window, foregroundUUID);
        NSNumber *value = LCSharedFolderNumberMap(@"multitaskScales")[foregroundUUID];
        @try { value = [window valueForKey:@"scaleRatio"] ?: value; } @catch (__unused NSException *e) {}
        if (value.doubleValue >= 0.5 && value.doubleValue <= 2) currentScale = value.doubleValue;
    }
    [self.drawerView setScreenScale:currentScale];
    [self.drawerView setPiPActive:[[LCPictureInPictureManager sharedManager] isPiPActive]];
    [self.drawerView setTrueFullscreenActive:[self isActiveMultitaskTrueFullscreen]];
    [self.drawerView reloadWithApps:apps foregroundUUID:foregroundUUID runningUUIDs:runningUUIDs];
}

- (NSArray<UIViewController *> *)allActiveDecoratedSceneVCs {
    return LCActiveViewControllersOfClass(LCFindHostClass(@"DecoratedAppSceneViewController"));
}

- (nullable UIViewController *)topmostVisibleDecoratedSceneVC {
    Class dvcCls = LCFindHostClass(@"DecoratedAppSceneViewController");
    Class dockMgrCls = LCFindHostClass(@"MultitaskDockManager");
    if (dockMgrCls && [dockMgrCls respondsToSelector:@selector(shared)]) {
        id dockMgr = [dockMgrCls valueForKey:@"shared"];
        @try {
            UIView *hostView = [dockMgr valueForKey:@"windowHostingView"];
            for (UIView *sub in [hostView.subviews reverseObjectEnumerator]) {
                if (sub.hidden || sub.alpha < 0.1) continue;
                UIResponder *r = sub.nextResponder;
                if ([r isKindOfClass:[UIViewController class]] && (!dvcCls || [r isKindOfClass:dvcCls])) {
                    return (UIViewController *)r;
                }
            }
        } @catch (__unused NSException *e) {}
    }
    for (UIViewController *vc in [[self allActiveDecoratedSceneVCs] reverseObjectEnumerator]) {
        if (!vc.view.hidden && vc.view.alpha > 0.1) return vc;
    }
    return nil;
}

- (void)closeAllMultitaskProcesses {
    if (!gIsMultitaskHostMode) {
        [LCPlus presentTransitionAndReturnHomeWithCompletion:nil];
        return;
    }
    SEL closeSel = NSSelectorFromString(@"closeWindow");
    for (UIViewController *vc in [self allActiveDecoratedSceneVCs]) {
        if ([vc respondsToSelector:closeSel]) {
            [vc performSelector:closeSel];
        }
    }
}

- (void)closeMultitaskProcessForApp:(LCPlusAppInfo *)app {
    if (!gIsMultitaskHostMode || !app) return;
    NSString *targetUUID = app.dataUUID ?: @"";
    if (!targetUUID.length) {
        NSString *docs = [LCPlus realHostDocumentsDirectory];
        NSString *plistPath = [[docs stringByAppendingPathComponent:@"Applications"] stringByAppendingPathComponent:[app.folderName stringByAppendingPathComponent:@"LCAppInfo.plist"]];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
        targetUUID = LCAppContainer(info);
    }
    if (!targetUUID.length || ![LCPlus closeRunningGuestWithDataUUID:targetUUID]) {
        [self refreshAppList];
        if (!self.presentedViewController) {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法关闭应用"
                message:@"没有找到可关闭的窗口，请检查应用运行状态。" preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        }
        return;
    }
    LGLog(@"Sidebar close requested");
    LGTrackGuestClose(targetUUID);
    [self refreshAppList];
}

- (BOOL)isActiveMultitaskTrueFullscreen {
    if (!gIsMultitaskHostMode) return NO;
    Class dockMgrCls = LCFindHostClass(@"MultitaskDockManager");
    if (dockMgrCls && [dockMgrCls respondsToSelector:@selector(shared)]) {
        id dockMgr = [dockMgrCls valueForKey:@"shared"];
        @try {
            return [[dockMgr valueForKey:@"isCollapsed"] boolValue];
        } @catch (__unused NSException *e) {}
    }
    return NO;
}

- (BOOL)toggleActiveMultitaskTrueFullscreen {
    if (!gIsMultitaskHostMode) return NO;
    Class dockMgrCls = LCFindHostClass(@"MultitaskDockManager");
    if (!dockMgrCls || ![dockMgrCls respondsToSelector:@selector(shared)]) return NO;
    id dockMgr = [dockMgrCls valueForKey:@"shared"];
    if (!dockMgr) return NO;

    BOOL wasCollapsed = NO;
    @try {
        wasCollapsed = [[dockMgr valueForKey:@"isCollapsed"] boolValue];
    } @catch (__unused NSException *e) {}

    BOOL targetCollapsed = !wasCollapsed;
    // 持久化用户的全屏偏好，避免关闭 LiveContainer 重开后丢失全屏状态
    LCSaveSharedConfigDict(@{@"preferMultitaskFullscreen": @(targetCollapsed)});
    NSArray<UIViewController *> *allDVCs = [self allActiveDecoratedSceneVCs];
    if (targetCollapsed) {
        // 对所有已启动子进程统一最大化，确保 LC 在 isCollapsed && isMaximized 下对全部子进程隐藏顶栏并铺满全屏
        for (UIViewController *dvc in allDVCs) {
            @try {
                BOOL isMax = [[dvc valueForKey:@"isMaximized"] boolValue];
                if (!isMax && [dvc respondsToSelector:NSSelectorFromString(@"maximizeWindow")]) {
                    [dvc performSelector:NSSelectorFromString(@"maximizeWindow")];
                }
            } @catch (__unused NSException *e) {}
        }
    }

    SEL toggleSel = NSSelectorFromString(@"toggleDockCollapse");
    if ([dockMgr respondsToSelector:toggleSel]) {
        [dockMgr performSelector:toggleSel];
        // 确保原版 Dock 在 updateDockFrame 后仍保持隐藏，并同步刷新所有子进程约束
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            LCHideLCMultitaskDockWindow(dockMgr);
            SEL updateVertSel = NSSelectorFromString(@"updateVerticalConstraints");
            for (UIViewController *dvc in [self allActiveDecoratedSceneVCs]) {
                if ([dvc respondsToSelector:updateVertSel]) {
                    [dvc performSelector:updateVertSel];
                }
            }
        });
    }
    return targetCollapsed;
}

// Only explicit LCContainers entries are selectable. LCDataUUID can be stale.
static UIAlertController *LCContainerPicker(NSDictionary *meta, NSString *name, void (^select)(NSString *)) {
    NSArray *names = LCExplicitContainerNames(meta);
    if (names && names.count <= 1) return nil;
    UIAlertController *picker = [UIAlertController alertControllerWithTitle:names ? @"选择数据容器" : @"容器列表不完整"
        message:names ? name : @"请在 LC 原生应用设置中检查数据容器。" preferredStyle:UIAlertControllerStyleAlert];
    NSMutableSet *seen = [NSMutableSet new];
    for (NSDictionary *row in names ? meta[@"LCContainers"] : nil) {
        NSString *folder = row[@"folderName"];
        if ([seen containsObject:folder]) continue;
        [seen addObject:folder];
        NSString *label = row[@"name"];
        NSString *title = [label isKindOfClass:NSString.class] && label.length && ![label isEqual:folder]
            ? [NSString stringWithFormat:@"%@ · %@", label, folder] : folder;
        [picker addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *action) { select(folder); }]];
    }
    [picker addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    return picker;
}

- (void)handleAppSelected:(LCPlusAppInfo *)app {
    if (!gIsMultitaskHostMode) {
        NSString *runningFolder = [LCPlus currentGuestFolderName];
        if (runningFolder.length && [app.folderName isEqualToString:runningFolder]) {
            UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [feedback impactOccurred];
            [self setDrawerOpen:NO animated:YES];
            return;
        }
    }

    if (app.bundleURL) {
        NSURL *url = [app.bundleURL URLByAppendingPathComponent:@"LCAppInfo.plist"];
        BOOL exists = NO;
        NSDictionary *meta = LCAppPlist(url, &exists);
        if ((exists && !meta) || !LCAppPlist([app.bundleURL URLByAppendingPathComponent:@"Info.plist"], NULL)) {
            [self refreshAppList];
            return;
        }
        if (!app.dataUUID.length || ![LCExplicitContainerNames(meta) containsObject:app.dataUUID])
            app.dataUUID = LCAppContainer(meta) ?: @"";
        if (!app.dataUUID.length) {
            __weak typeof(self) weakSelf = self;
            UIAlertController *picker = LCContainerPicker(meta, app.name, ^(NSString *folder) {
                NSDictionary *current = LCAppPlist(url, NULL);
                if (![LCExplicitContainerNames(current) containsObject:folder]) { [weakSelf refreshAppList]; return; }
                app.dataUUID = folder;
                [weakSelf handleAppSelected:app];
            });
            if (picker) { [self presentViewController:picker animated:YES completion:nil]; return; }
        }
    }
    [self setDrawerOpen:NO animated:YES];
    __weak typeof(self) weakSelf = self;
    [LCPlus presentTransitionAndSwitchToApp:app completion:^(BOOL finished) {
        if (finished || !weakSelf || weakSelf.presentedViewController) return;
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法切换应用"
            message:@"无法确认数据容器，请在 LC 中检查应用设置后重试。" preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [weakSelf presentViewController:alert animated:YES completion:nil];
    }];
}

@end

// MARK: - 宿主窗口直挂透传容器视图 (多任务宿主模式专用，绝不新建 UIWindow 抢占 keyWindow / rootVC)

@interface LCPlusPassthroughView : UIView
@property (nonatomic, weak, nullable) LCPlusOverlayController *overlayController;
@end

@implementation LCPlusPassthroughView

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || self.alpha < 0.01 || !self.window || !self.overlayController) return nil;
    CGPoint winPoint = [self convertPoint:point toView:self.window];
    return [self.overlayController resolveHitTestAtPoint:winPoint inWindow:self.window withEvent:event];
}

@end

// MARK: - LCPlus 核心中枢实现

@interface LCPlus ()
@property (nonatomic, strong, nullable) LCPlusOverlayWindow *overlayWindow;
@property (nonatomic, strong, nullable) LCPlusPassthroughView *hostOverlayView;
@property (nonatomic, strong) LCPlusOverlayController *overlayController;
@property (nonatomic, assign) BOOL isSetup;
@end

// Mirror LCUtils.launchMultitaskGuestApp. A stored mode alone is not enough on iPhone.
static BOOL LCUsesNativeWindows(void) {
    if (@available(iOS 16.1, *)) {
        if (!UIApplication.sharedApplication.supportsMultipleScenes) return NO;
        NSUserDefaults *shared = LGGet(NSUserDefaults.class, @"lcSharedDefaults");
        return [shared integerForKey:@"LCMultitaskMode"] == 1;
    }
    return NO;
}

@implementation LCPlus

+ (instancetype)sharedManager {
    static LCPlus *s_instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_instance = [[LCPlus alloc] init];
    });
    return s_instance;
}

+ (void)presentSettingsFromTopViewController {
    LCPresentBeadSettingsSheet();
}

+ (BOOL)launchGuestInMultitaskWithFolderName:(NSString *)folderName
                                      appName:(NSString *)appName
                                     dataUUID:(nullable NSString *)dataUUID
                                        isJIT:(BOOL)isJIT {
    if (!folderName.length || !dataUUID.length) return NO;

    Class lcUtilsCls = LCFindHostClass(@"LCUtils");
    SEL launchSel = NSSelectorFromString(@"launchMultitaskGuestApp:completionHandler:");
    if (!lcUtilsCls || ![lcUtilsCls respondsToSelector:launchSel]) return NO;

    [self syncLaunchSelectionToHost:folderName
                           dataUUID:dataUUID
                              isJIT:isJIT];
    void (^cb)(NSNumber *, NSError *) = ^(NSNumber *pid, NSError *error) {
        if (error) NSLog(@"[LCPlus] ⚠️ 多任务启动失败: %@", error.localizedDescription);
    };
    ((void (*)(id, SEL, NSString *, id))objc_msgSend)(lcUtilsCls, launchSel,
                                                      appName.length ? appName : folderName, cb);
    return YES;
}

+ (void)presentAppSettingsForFolder:(NSString *)folderName
                           bundleId:(nullable NSString *)bundleId
                            appName:(nullable NSString *)appName {
    LCPresentAppSettingsSheet(folderName, bundleId, appName);
}

+ (void)setHiddenAppsUnlocked:(BOOL)unlocked {
    if (LGSessionHiddenUnlocked == unlocked) return;
    LGSessionHiddenUnlocked = unlocked;
    [NSNotificationCenter.defaultCenter postNotificationName:LGHiddenVisibilityChanged object:nil];
}

+ (BOOL)hiddenAppsUnlocked {
    return LGSessionHiddenUnlocked;
}

+ (NSSet<NSString *> *)runningMultitaskDataUUIDs {
    return LCRunningMultitaskDataUUIDs();
}

// MARK: - 生命周期安装与门禁检查

+ (void)setupIfNeeded {
    // 门禁 1：绝不在多任务子进程扩展 (.appex) 中运行
    if (LCIsMultitaskExtensionProcess()) return;

    // 门禁 2：必须在沙盒客态运行环境下，或宿主多任务模式接管下
    if (![self isContainerGuestRunning] && !gIsMultitaskHostMode) return;

    // 仅在单任务模式下安装旋转/窗口缩放 Hook（多任务宿主模式绝不干涉 LC 自身窗口与方向）
    if (!gIsMultitaskHostMode) {
        NSString *runningFolder = [self currentGuestFolderName];
        LCMigratePerAppSettingsForFolderToShared(runningFolder);
        gForceAutoRotateEnabled = LCLoadForceAutoRotateForFolder(runningFolder);
        LCInstallOrientationHooksIfNeeded();
        if (gForceAutoRotateEnabled) {
            LCRefreshInterfaceOrientationsNow();
        }

        gScreenScale = LCLoadScreenScaleForFolder(runningFolder);
        LCInstallScaleHooksIfNeeded();
        if (fabs(gScreenScale - 1.0) >= 0.01) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                LCApplyScreenScaleNow();
            });
        }
    }

    // 宿主多任务模式下立即挂载，单任务模式下轻量延时 0.2 秒极速挂载微珠
    if (gIsMultitaskHostMode) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[self sharedManager] performSetup];
        });
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [[self sharedManager] performSetup];
        });
    }
}

static UIWindow *LCSidebarHostWindow(void) {
    if (LCUsesNativeWindows()) return nil;
    // The dock's window can differ from the key window during a presentation.
    id dock = LGGet(LCFindHostClass(@"MultitaskDockManager"), @"shared");
    UIView *host = LGGet(dock, @"windowHostingView");
    UIWindow *window = [host isKindOfClass:UIView.class] ? host.window : nil;
    if (window && !window.hidden && window.windowScene.activationState == UISceneActivationStateForegroundActive)
        return window;
    // Another foreground scene may be a native guest, not the LC host.
    if (UIApplication.sharedApplication.supportsMultipleScenes && [host isKindOfClass:UIView.class]) return nil;
    UIWindow *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *candidate in ((UIWindowScene *)scene).windows) {
            if (candidate.hidden || !candidate.rootViewController || candidate.windowLevel != UIWindowLevelNormal) continue;
            if (candidate.isKeyWindow) return candidate;
            if (!fallback) fallback = candidate;
        }
    }
    return fallback;
}

- (void)performSetup {
    // A delayed setup can outlive the last virtual window.
    if (!gIsMultitaskHostMode && ![LCPlus isContainerGuestRunning]) return;
    if (self.isSetup) {
        [self ensureWindowAttached];
        return;
    }

    UIWindowScene *scene = nil;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) {
            if (s.activationState == UISceneActivationStateForegroundActive) {
                scene = (UIWindowScene *)s;
                break;
            }
            if (!scene) {
                scene = (UIWindowScene *)s;
            }
        }
    }

    if (!scene) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf performSetup];
        });
        return;
    }

    // 多任务宿主模式：直接挂载在最高层非系统窗口上，避免创建覆盖 LC 原生窗口的独立 UIWindow。
    if (gIsMultitaskHostMode) {
        UIWindow *hostWin = LCSidebarHostWindow();
        if (!hostWin) return;

        LCPlusOverlayController *controller = [[LCPlusOverlayController alloc] init];
        LCPlusPassthroughView *container = [[LCPlusPassthroughView alloc] initWithFrame:hostWin.bounds];
        container.backgroundColor = [UIColor clearColor];
        container.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        container.overlayController = controller;

        controller.view.frame = container.bounds;
        controller.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [container addSubview:controller.view];
        [hostWin addSubview:container];
        [hostWin bringSubviewToFront:container];

        self.hostOverlayView = container;
        self.overlayController = controller;
        self.isSetup = YES;
        return;
    }

    LCPlusOverlayWindow *window = [[LCPlusOverlayWindow alloc] initWithWindowScene:scene];
    window.windowLevel = UIWindowLevelStatusBar + 120.0;
    window.backgroundColor = [UIColor clearColor];

    LCPlusOverlayController *controller = [[LCPlusOverlayController alloc] init];
    window.overlayController = controller;
    window.rootViewController = controller;
    window.hidden = NO;

    self.overlayWindow = window;
    self.overlayController = controller;
    self.isSetup = YES;

    NSLog(@"[LCPlus] ⚡ 单任务侧边快速切换微珠已就绪挂载 (Scene: %@)", scene);
}

- (void)ensureWindowAttached {
    if (self.hostOverlayView) {
        UIWindow *targetWin = gIsMultitaskHostMode ? LCSidebarHostWindow() : nil;
        self.hostOverlayView.hidden = !targetWin;
        if (!targetWin) return;
        if (self.hostOverlayView.superview != targetWin) {
            [self.hostOverlayView removeFromSuperview];
            self.hostOverlayView.frame = targetWin.bounds;
            [targetWin addSubview:self.hostOverlayView];
        }
        if (self.hostOverlayView.superview) {
            self.hostOverlayView.frame = self.hostOverlayView.superview.bounds;
            [self.hostOverlayView.superview bringSubviewToFront:self.hostOverlayView];
        }
        return;
    }
    if (!self.overlayWindow) return;
    for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]] && s.activationState == UISceneActivationStateForegroundActive) {
            if (self.overlayWindow.windowScene != s) {
                self.overlayWindow.windowScene = (UIWindowScene *)s;
            }
            break;
        }
    }
    self.overlayWindow.hidden = NO;
}

// MARK: - 扫描已安装沙盒应用

// includeBlocked = YES 时包含已手动屏蔽的应用；若网格会话已解锁隐藏应用，也包含 LiveContainer 隐藏应用。
+ (NSArray<LCPlusAppInfo *> *)scanInstalledAppsIncludingBlocked:(BOOL)includeBlocked {
    BOOL includeHidden = includeBlocked && [self hiddenAppsUnlocked];
    return [self scanInstalledAppsIncludingBlocked:includeBlocked includeHidden:includeHidden sidebarRunningUUIDs:nil singleGuest:nil focusedUUID:nil];
}

+ (NSArray<LCPlusAppInfo *> *)scanInstalledAppsIncludingBlocked:(BOOL)includeBlocked
                                                  includeHidden:(BOOL)includeHidden
                                            sidebarRunningUUIDs:(nullable NSSet<NSString *> *)runningUUIDs
                                                    singleGuest:(nullable NSString *)singleGuest
                                                   focusedUUID:(nullable NSString *)focusedUUID {
    NSString *docs = [self realHostDocumentsDirectory];
    if (!docs.length) return @[];

    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *primary = [NSURL fileURLWithPath:docs isDirectory:YES];
    if (![LCPlus isContainerGuestRunning]) {
        primary = [fm URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject ?: primary;
    }
    NSArray<NSURL *> *roots = LCAppsRoots(primary);
    NSDictionary *customizations = LGHostCustomizations();
    if (customizations.count) LCPrepareSidebarIconCache();
    NSURL *support = [primary.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Library/Application Support" isDirectory:YES];
    NSArray<LCInstalledAppRecord *> *records = LCEnumerateInstalledApps(roots, NULL);
    NSMutableArray<LCPlusAppInfo *> *results = [NSMutableArray array];
    NSSet<NSString *> *manualHidden = LCSharedHiddenFoldersSet();
    NSString *activeFolder = singleGuest.length
        ? LCSidebarGuestFolder(records, singleGuest, NSHomeDirectory().lastPathComponent) : nil;

    for (LCInstalledAppRecord *record in records) {
        if (record.ambiguous) continue;
        NSString *item = record.folderName;
        NSURL *url = record.url;
        NSString *fullPath = url.path;
        BOOL exists = record.metadataExists;
        NSDictionary *plist = record.info;
        NSDictionary *lcInfo = record.metadata;
        if (!plist || (exists && !lcInfo)) continue;
        NSString *name = plist[@"CFBundleDisplayName"] ?: plist[@"CFBundleName"] ?: [item stringByReplacingOccurrencesOfString:@".app" withString:@""];
        NSString *dataUUID = LCAppContainer(lcInfo) ?: @"";
        BOOL isJIT = [lcInfo[@"isJITNeeded"] boolValue] || [lcInfo[@"isJITEnabled"] boolValue];

        BOOL lcHidden = [lcInfo[@"isHidden"] boolValue] || [plist[@"isHidden"] boolValue];
        BOOL manualBlocked = [manualHidden containsObject:item];
        BOOL include = YES;
        if (runningUUIDs) {
            dataUUID = LCSidebarContainer(lcInfo, dataUUID, runningUUIDs, focusedUUID);
            BOOL running = LCSidebarRunning(item, activeFolder, dataUUID, runningUUIDs);
            include = LCShowInSidebar(lcHidden, manualBlocked, running);
        } else {
            if (lcHidden && !includeHidden) include = NO;
            if (manualBlocked && !includeBlocked) include = NO;
        }
        if (!include) continue;

        NSString *key = (customizations.count || (includeBlocked && !runningUUIDs))
            ? LGAppKey(record.shared, plist[@"CFBundleIdentifier"], item) : nil;
        id custom = key ? customizations[key] : nil;
        if (![custom isKindOfClass:NSDictionary.class]) custom = nil;
        NSString *override = custom[@"name"];
        if (LGValidCustomName(override)) name = override;
        NSURL *customURL = LGIconURLUnderSupport(support, custom[@"icon"]);
        // Custom icons get a new UUID filename on every edit.
        UIImage *icon = customURL ? [s_tweakIconCache objectForKey:customURL.path] : nil;
        if (customURL && !icon) {
            UIImage *image = [UIImage imageWithContentsOfFile:customURL.path];
            icon = [image imageByPreparingThumbnailOfSize:CGSizeMake(144, 144)] ?: image;
            if (icon) [s_tweakIconCache setObject:icon forKey:customURL.path];
        }
        if (!icon) icon = [self extractAppIconFromAppPath:fullPath plist:plist];

        LCPlusAppInfo *info = [[LCPlusAppInfo alloc] initWithName:name ?: item ?: @""
                                                                    folderName:item
                                                                      dataUUID:dataUUID
                                                                          icon:icon
                                                                  isJITEnabled:isJIT];
        info.bundleURL = record.url;
        info.singleGuestActive = [item isEqual:activeFolder];
        info.bundleIdentifier = [plist[@"CFBundleIdentifier"] isKindOfClass:[NSString class]] ? plist[@"CFBundleIdentifier"] : @"";
        if (includeBlocked && !runningUUIDs) {
            info.gridKey = key;
            info.lcHidden = lcHidden;
        }
        [results addObject:info];
    }

    [results sortUsingComparator:^NSComparisonResult(LCPlusAppInfo *obj1, LCPlusAppInfo *obj2) {
        return [obj1.name localizedStandardCompare:obj2.name];
    }];

    return results;
}

+ (nullable UIImage *)extractAppIconFromAppPath:(NSString *)appPath plist:(NSDictionary *)plist {
    if (!appPath.length) return nil;

    LCPrepareSidebarIconCache();
    NSString *iconKey = [NSString stringWithFormat:@"%@|%@|%@", appPath, plist[@"CFBundleVersion"], plist[@"CFBundleShortVersionString"]];
    UIImage *cached = [s_tweakIconCache objectForKey:iconKey];
    if (cached) return cached;

    NSURL *bundleURL = [NSURL fileURLWithPath:appPath];

    // 尝试 LiveContainer 原生 +[UIImage(LiveContainer) generateIconForBundleURL:style:hasBorder:]
    static dispatch_once_t fwLoadOnce;
    dispatch_once(&fwLoadOnce, ^{
        NSBundle *mainBundle = [NSBundle mainBundle];
        NSURL *fwURL = [mainBundle.bundleURL URLByAppendingPathComponent:@"Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI"];
        if (![[NSFileManager defaultManager] fileExistsAtPath:fwURL.path]) {
            fwURL = [mainBundle.privateFrameworksURL URLByAppendingPathComponent:@"LiveContainerSwiftUI.framework/LiveContainerSwiftUI"];
        }
        if (fwURL && [[NSFileManager defaultManager] fileExistsAtPath:fwURL.path]) {
            dlopen(fwURL.path.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
        } else {
            const char *execName = _dyld_get_image_name(0);
            if (execName) {
                NSString *bundleDir = [[NSString stringWithUTF8String:execName] stringByDeletingLastPathComponent];
                NSString *fwPath = [bundleDir stringByAppendingPathComponent:@"Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI"];
                if ([[NSFileManager defaultManager] fileExistsAtPath:fwPath]) {
                    dlopen(fwPath.fileSystemRepresentation, RTLD_NOW | RTLD_GLOBAL);
                }
            }
        }
    });

    SEL lcSel = NSSelectorFromString(@"generateIconForBundleURL:style:hasBorder:");
    if ([UIImage respondsToSelector:lcSel]) {
        @try {
            typedef UIImage * (*LCGenIconFunc)(id, SEL, NSURL *, NSInteger, BOOL);
            Method method = class_getClassMethod([UIImage class], lcSel);
            if (method) {
                LCGenIconFunc func = (LCGenIconFunc)method_getImplementation(method);
                UIImage *icon = func([UIImage class], lcSel, bundleURL, 0, YES);
                if (icon && icon.size.width > 0) {
                    [s_tweakIconCache setObject:icon forKey:iconKey];
                    return icon;
                }
            }
        } @catch (NSException *e) {}
    }

    // 阶段 2: 尝试系统私有框架 IconServices.framework
    static dispatch_once_t isToken;
    static BOOL isAvailable = NO;
    dispatch_once(&isToken, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/IconServices.framework/IconServices", RTLD_NOW);
        if (h) isAvailable = YES;
    });

    if (isAvailable) {
        Class ISBundleIconCls = NSClassFromString(@"ISBundleIcon");
        Class ISImageDescriptorCls = NSClassFromString(@"ISImageDescriptor");
        Class ISGenRequestCls = NSClassFromString(@"ISGenerationRequest");
        if (ISBundleIconCls && ISImageDescriptorCls && ISGenRequestCls) {
            @try {
                id bundleIcon = [[ISBundleIconCls alloc] performSelector:NSSelectorFromString(@"initWithBundleURL:") withObject:bundleURL];
                id descriptor = [ISImageDescriptorCls performSelector:NSSelectorFromString(@"imageDescriptorNamed:") withObject:@"com.apple.IconServices.ImageDescriptor.HomeScreen"];
                if (bundleIcon && descriptor) {
                    CGFloat scale = [UIScreen mainScreen].scale;
                    if ([descriptor respondsToSelector:NSSelectorFromString(@"setScale:")]) {
                        ((void (*)(id, SEL, CGFloat))objc_msgSend)(descriptor, NSSelectorFromString(@"setScale:"), scale);
                    }
                    if ([descriptor respondsToSelector:NSSelectorFromString(@"setAppearance:")]) {
                        ((void (*)(id, SEL, NSInteger))objc_msgSend)(descriptor, NSSelectorFromString(@"setAppearance:"), 0);
                    }
                    if ([descriptor respondsToSelector:NSSelectorFromString(@"setDrawBorder:")]) {
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(descriptor, NSSelectorFromString(@"setDrawBorder:"), YES);
                    }
                    if ([descriptor respondsToSelector:NSSelectorFromString(@"setShouldApplyMask:")]) {
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(descriptor, NSSelectorFromString(@"setShouldApplyMask:"), YES);
                    }
                    id request = [[ISGenRequestCls alloc] init];
                    if ([request respondsToSelector:NSSelectorFromString(@"setIcon:")]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(request, NSSelectorFromString(@"setIcon:"), bundleIcon);
                    }
                    if ([request respondsToSelector:NSSelectorFromString(@"setImageDescriptor:")]) {
                        ((void (*)(id, SEL, id))objc_msgSend)(request, NSSelectorFromString(@"setImageDescriptor:"), descriptor);
                    }
                    if ([request respondsToSelector:NSSelectorFromString(@"setIgnoreCache:")]) {
                        ((void (*)(id, SEL, BOOL))objc_msgSend)(request, NSSelectorFromString(@"setIgnoreCache:"), YES);
                    }
                    if ([request respondsToSelector:NSSelectorFromString(@"generateImageReturningRecordIdentifiers:")]) {
                        id isImage = ((id (*)(id, SEL, id))objc_msgSend)(request, NSSelectorFromString(@"generateImageReturningRecordIdentifiers:"), nil);
                        if (isImage && [isImage respondsToSelector:NSSelectorFromString(@"CGImage")]) {
                            CGImageRef cgImage = ((CGImageRef (*)(id, SEL))objc_msgSend)(isImage, NSSelectorFromString(@"CGImage"));
                            if (cgImage) {
                                UIImage *icon = [UIImage imageWithCGImage:cgImage scale:scale orientation:UIImageOrientationUp];
                                if (icon && icon.size.width > 0) {
                                    [s_tweakIconCache setObject:icon forKey:iconKey];
                                    return icon;
                                }
                            }
                        }
                    }
                }
            } @catch (NSException *e) {}
        }
    }

    // 阶段 3: 提取候选图标名列表
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    for (NSString *field in @[@"CFBundleIcons", @"CFBundleIcons~ipad"]) {
        id icons = plist[field];
        if (![icons isKindOfClass:NSDictionary.class]) continue;
        id primary = icons[@"CFBundlePrimaryIcon"];
        if (![primary isKindOfClass:NSDictionary.class]) continue;
        id files = primary[@"CFBundleIconFiles"];
        if ([files isKindOfClass:NSArray.class]) {
            for (id f in [files reverseObjectEnumerator])
                if ([f isKindOfClass:NSString.class] && [f length]) [candidates addObject:f];
        }
        id name = primary[@"CFBundleIconName"];
        if ([name isKindOfClass:NSString.class] && [name length]) [candidates addObject:name];
    }
    id iconFile = plist[@"CFBundleIconFile"];
    if ([iconFile isKindOfClass:[NSString class]] && [iconFile length] > 0) [candidates addObject:iconFile];
    id iconFiles = plist[@"CFBundleIconFiles"];
    if ([iconFiles isKindOfClass:[NSArray class]]) {
        for (id f in [iconFiles reverseObjectEnumerator]) {
            if ([f isKindOfClass:[NSString class]] && [f length] > 0) [candidates addObject:f];
        }
    }
    [candidates addObjectsFromArray:@[@"AppIcon60x60", @"AppIcon76x76", @"AppIcon", @"icon", @"Icon"]];

    // 阶段 4: 从客态 NSBundle 解压提取 Assets.car (支持 Lanerc/Flutter/现代 Xcode 打包)
    NSBundle *guestBundle = [NSBundle bundleWithPath:appPath];
    if (guestBundle) {
        for (NSString *name in candidates) {
            UIImage *img = [UIImage imageNamed:name inBundle:guestBundle compatibleWithTraitCollection:nil];
            if (img && img.size.width > 0) {
                [s_tweakIconCache setObject:img forKey:iconKey];
                return img;
            }
        }
    }

    // 阶段 5: 磁盘文件精准与多倍率扫描
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *suffixes = @[@"@3x.png", @"@2x.png", @".png", @""];
    for (NSString *base in candidates) {
        for (NSString *sfx in suffixes) {
            NSString *fullName = [base hasSuffix:@".png"] ? base : [base stringByAppendingString:sfx];
            NSString *fullFilePath = [appPath stringByAppendingPathComponent:fullName];
            if ([fm fileExistsAtPath:fullFilePath]) {
                UIImage *img = [UIImage imageWithContentsOfFile:fullFilePath];
                if (img && img.size.width > 0) {
                    [s_tweakIconCache setObject:img forKey:iconKey];
                    return img;
                }
            }
        }
    }

    // 阶段 6: 磁盘文件模糊枚举兜底 (按体积降序)
    NSArray<NSString *> *subpaths = [fm contentsOfDirectoryAtPath:appPath error:nil];
    if (subpaths) {
        NSMutableArray<NSString *> *fuzzyCandidates = [NSMutableArray array];
        for (NSString *sub in subpaths) {
            NSString *lower = [sub lowercaseString];
            if ([lower containsString:@"icon"] && [lower hasSuffix:@".png"]) {
                [fuzzyCandidates addObject:sub];
            } else if ([lower isEqualToString:@"itunesartwork"] || [lower isEqualToString:@"itunesartwork@2x"]) {
                [fuzzyCandidates addObject:sub];
            }
        }
        [fuzzyCandidates sortUsingComparator:^NSComparisonResult(NSString *f1, NSString *f2) {
            NSString *p1 = [appPath stringByAppendingPathComponent:f1];
            NSString *p2 = [appPath stringByAppendingPathComponent:f2];
            NSDictionary *a1 = [fm attributesOfItemAtPath:p1 error:nil];
            NSDictionary *a2 = [fm attributesOfItemAtPath:p2 error:nil];
            NSNumber *s1 = a1[NSFileSize] ?: @0;
            NSNumber *s2 = a2[NSFileSize] ?: @0;
            return [s2 compare:s1];
        }];
        for (NSString *cand in fuzzyCandidates) {
            NSString *candPath = [appPath stringByAppendingPathComponent:cand];
            UIImage *img = [UIImage imageWithContentsOfFile:candPath];
            if (img && img.size.width > 0) {
                [s_tweakIconCache setObject:img forKey:iconKey];
                return img;
            }
        }
    }

    return nil;
}

// MARK: - 供网格调用：运行中多任务窗口前置 / 关闭

static UIViewController *LCFindRunningDecoratedSceneVC(NSString *dataUUID) {
    if (!dataUUID.length) return nil;
    for (UIViewController *vc in LCActiveViewControllersOfClass(LCFindHostClass(@"DecoratedAppSceneViewController"))) {
        if ([LCWindowUUID(vc) isEqual:dataUUID] && LCGuestSceneIsRunning(vc)) return vc;
    }
    return nil;
}

static UIViewController *LCFindRunningAppSceneVC(NSString *dataUUID) {
    if (!dataUUID.length) return nil;
    for (UIViewController *vc in LCActiveViewControllersOfClass(LCFindHostClass(@"AppSceneViewController"))) {
        if (!LCGuestSceneIsRunning(vc)) continue;
        if ([LCWindowUUID(vc) isEqual:dataUUID]) return vc;
    }
    return nil;
}

static void LCActivateGuestWindow(UIViewController *vc) {
    id manager = LGGet(LCFindHostClass(@"PiPManager"), @"shared");
    SEL contains = NSSelectorFromString(@"isPiPWithDecoratedVC:");
    SEL stop = NSSelectorFromString(@"stopPiP");
    if ([manager respondsToSelector:contains] && [manager respondsToSelector:stop] &&
        ((BOOL (*)(id, SEL, id))objc_msgSend)(manager, contains, vc)) {
        ((void (*)(id, SEL))objc_msgSend)(manager, stop);
    }
    vc.view.hidden = NO;
    vc.view.alpha = 1;
    vc.view.transform = CGAffineTransformIdentity;
    [vc.view.superview bringSubviewToFront:vc.view];
    [[LCPlus sharedManager] ensureWindowAttached];
}

+ (BOOL)bringRunningGuestToFrontWithDataUUID:(NSString *)dataUUID {
    UIViewController *vc = LCFindRunningDecoratedSceneVC(dataUUID);
    if (!vc) {
        UIViewController *appSceneVC = LCFindRunningAppSceneVC(dataUUID);
        if (!appSceneVC) return NO;
        UIWindowScene *windowScene = appSceneVC.view.window.windowScene;
        if (!windowScene.session) return NO;
        [UIApplication.sharedApplication requestSceneSessionActivation:windowScene.session
                                                          userActivity:nil
                                                               options:nil
                                                         errorHandler:nil];
        return YES;
    }

    LCActivateGuestWindow(vc);
    return YES;
}

+ (BOOL)closeRunningGuestWithDataUUID:(NSString *)dataUUID {
    UIViewController *vc = LCFindRunningDecoratedSceneVC(dataUUID);
    if (vc) {
        SEL closeSel = NSSelectorFromString(@"closeWindow");
        if (![vc respondsToSelector:closeSel]) return NO;
        [vc performSelector:closeSel];
        return YES;
    }
    UIViewController *appSceneVC = LCFindRunningAppSceneVC(dataUUID);
    if (!appSceneVC) return NO;
    SEL terminateSel = NSSelectorFromString(@"terminate");
    if (![appSceneVC respondsToSelector:terminateSel]) return NO;
    [appSceneVC performSelector:terminateSel];
    return YES;
}

// MARK: - 平滑无缝切入其他沙盒应用

+ (void)presentTransitionAndSwitchToApp:(LCPlusAppInfo *)app completion:(nullable void (^)(BOOL finished))completion {
    [self setupIfNeeded];

    UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleRigid];
    [feedback impactOccurred];

    if (gIsMultitaskHostMode) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *docs = [self realHostDocumentsDirectory];
            NSFileManager *fm = [NSFileManager defaultManager];
            NSString *appsDir = docs.length ? [docs stringByAppendingPathComponent:@"Applications"] : @"";
            NSString *resolvedFolder = app.folderName ?: @"";
            NSString *appPath = appsDir.length ? [appsDir stringByAppendingPathComponent:resolvedFolder] : @"";
            if (appPath.length && ![fm fileExistsAtPath:appPath] && [fm fileExistsAtPath:[appPath stringByAppendingString:@".app"]]) {
                resolvedFolder = [resolvedFolder stringByAppendingString:@".app"];
            }
            // The sidebar already resolved the active container, including shared apps.
            // Never resurrect a stale LCDataUUID when the host explicitly has no containers.
            NSString *finalUUID = app.dataUUID;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (completion) completion(YES);
                // 1. 若多任务舞台中已存在该应用窗口，完整恢复（含 alpha/transform/PiP）并置顶
                Class dvcCls = LCFindHostClass(@"DecoratedAppSceneViewController");
                if (dvcCls && finalUUID.length) {
                    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
                        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                        for (UIWindow *win in ((UIWindowScene *)scene).windows) {
                            if (!win.rootViewController) continue;
                            NSMutableArray<UIViewController *> *q = [NSMutableArray arrayWithObject:win.rootViewController];
                            while (q.count > 0) {
                                UIViewController *vc = q.firstObject;
                                [q removeObjectAtIndex:0];
                                if ([vc isKindOfClass:dvcCls] && vc.view.superview != nil && vc.view.window != nil) {
                                    @try {
                                        NSString *uuid = [vc valueForKey:@"dataUUID"];
                                        BOOL stillUsing = YES;
                                        Class mmCls = LCFindHostClass(@"MultitaskManager");
                                        SEL isUsingSel = NSSelectorFromString(@"isUsingWithContainer:");
                                        if (mmCls && [mmCls respondsToSelector:isUsingSel]) {
                                            stillUsing = ((BOOL (*)(id, SEL, NSString *))objc_msgSend)(mmCls, isUsingSel, finalUUID);
                                        }
                                        if (stillUsing && [uuid isEqualToString:finalUUID]) {
                                            if (LCFrontWindowVisible(vc.view)) {
                                                // 已在最前台：点击切换到后台（最小化）
                                                LGLog(@"Sidebar minimize requested");
                                                SEL minSel = NSSelectorFromString(@"minimizeWindow");
                                                if ([vc respondsToSelector:minSel]) {
                                                    [vc performSelector:minSel];
                                                } else {
                                                    vc.view.hidden = YES;
                                                }
                                                return;
                                            }
                                            // 在后台或被遮挡：点击切回前台并置顶
                                            LCActivateGuestWindow(vc);
                                            return;
                                        }
                                    } @catch (__unused NSException *e) {}
                                }
                                if (vc.presentedViewController) [q addObject:vc.presentedViewController];
                                [q addObjectsFromArray:vc.childViewControllers];
                            }
                        }
                    }
                }
                // 1b. 多窗口模式：AppSceneViewController 直接挂在独立 scene，激活对应 scene 即可。
                if (finalUUID.length) {
                    UIViewController *appSceneVC = LCFindRunningAppSceneVC(finalUUID);
                    if (appSceneVC) {
                        UIWindowScene *windowScene = appSceneVC.view.window.windowScene;
                        if (windowScene.session) {
                            [UIApplication.sharedApplication requestSceneSessionActivation:windowScene.session
                                                                              userActivity:nil
                                                                                   options:nil
                                                                             errorHandler:nil];
                            return;
                        }
                    }
                }
                if ([self launchGuestInMultitaskWithFolderName:resolvedFolder appName:app.name
                                                     dataUUID:finalUUID isJIT:app.isJITEnabled]) return;
                // Only LC's runApp creates and registers the first container.
                NSString *scheme = LGGet(NSClassFromString(@"LCUtils"), @"appUrlScheme") ?: @"livecontainer";
                NSURL *url = LCGuestLaunchURL(scheme, resolvedFolder, finalUUID, NO);
                if (url) {
                    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
                }
            });
        });
        return;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *docs = [self realHostDocumentsDirectory];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *appsDir = docs.length ? [docs stringByAppendingPathComponent:@"Applications"] : @"";
        NSString *appPath = appsDir.length ? [appsDir stringByAppendingPathComponent:app.folderName] : @"";
        NSString *resolvedFolder = app.folderName;

        if (appPath.length && ![fm fileExistsAtPath:appPath] && [fm fileExistsAtPath:[appPath stringByAppendingString:@".app"]]) {
            appPath = [appPath stringByAppendingString:@".app"];
            resolvedFolder = [resolvedFolder stringByAppendingString:@".app"];
        }

        NSString *finalUUID = app.dataUUID;
        if (!finalUUID.length) {
            NSURL *bundle = app.bundleURL ?: (appPath.length ? [NSURL fileURLWithPath:appPath] : nil);
            NSURL *url = [bundle URLByAppendingPathComponent:@"LCAppInfo.plist"];
            BOOL exists = NO;
            if (!url) {
                if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
                return;
            }
            NSDictionary *meta = LCAppPlist(url, &exists);
            finalUUID = LCAppContainer(meta);
            if (!finalUUID.length) {
                // A guest cannot call the host's runApp. Keep the legacy first-launch
                // path only for a genuinely new profile; never overwrite unreadable metadata.
                NSArray *names = LCExplicitContainerNames(meta);
                if (!bundle || ![fm fileExistsAtPath:bundle.path] || (exists && !meta) || !names || names.count) {
                    if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
                    return;
                }
                finalUUID = NSUUID.UUID.UUIDString;
                NSMutableDictionary *updated = meta.mutableCopy ?: [NSMutableDictionary new];
                // LC migrates a legacy UUID only when its container array is absent.
                // The checks above exclude malformed and non-empty arrays.
                [updated removeObjectForKey:@"LCContainers"];
                updated[@"LCDataUUID"] = finalUUID;
                if (![updated writeToURL:url atomically:YES]) {
                    if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(NO); });
                    return;
                }
            }
        }

        // 预先确保目标独立沙盒应用数据目录结构完整
        if (docs.length) {
            NSString *dataRoot = [[docs stringByAppendingPathComponent:@"Data/Application"] stringByAppendingPathComponent:finalUUID];
            [fm createDirectoryAtPath:dataRoot withIntermediateDirectories:YES attributes:nil error:nil];
            [fm createDirectoryAtPath:[dataRoot stringByAppendingPathComponent:@"Documents"] withIntermediateDirectories:YES attributes:nil error:nil];
            [fm createDirectoryAtPath:[dataRoot stringByAppendingPathComponent:@"Library/Preferences"] withIntermediateDirectories:YES attributes:nil error:nil];
            [fm createDirectoryAtPath:[dataRoot stringByAppendingPathComponent:@"tmp"] withIntermediateDirectories:YES attributes:nil error:nil];
        }

        // 核心同步：向 LiveContainer 宿主写入切换目标，跳过过渡画面以获得丝滑切换体验
        [self syncLaunchSelectionToHost:resolvedFolder dataUUID:finalUUID isJIT:app.isJITEnabled];

        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(YES);
            [self dispatchSwitchToApp:resolvedFolder dataUUID:finalUUID];
        });
    });
}

// MARK: - 平滑退出沙盒返回宿主主页

+ (void)presentTransitionAndReturnHomeWithCompletion:(nullable void (^)(BOOL finished))completion {
    [self setupIfNeeded];

    UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [feedback impactOccurred];

    if (gIsMultitaskHostMode) {
        dispatch_async(dispatch_get_main_queue(), ^{
            Class dockMgrCls = LCFindHostClass(@"MultitaskDockManager");
            if (dockMgrCls && [dockMgrCls respondsToSelector:@selector(shared)]) {
                id dockMgr = [dockMgrCls valueForKey:@"shared"];
                SEL minSel = NSSelectorFromString(@"minimizeAllWindowsWithExcept:");
                if ([dockMgr respondsToSelector:minSel]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(dockMgr, minSel, nil);
                }
            }
            if (completion) completion(YES);
        });
        return;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self clearLaunchSelectionFromHost];

        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(YES);
            [self dispatchReturnHome];
        });
    });
}

// MARK: - 跨沙盒同步启动凭据至 LiveContainer 宿主

+ (void)syncLaunchSelectionToHost:(NSString *)folderName
                         dataUUID:(NSString *)dataUUID
                            isJIT:(BOOL)isJIT {
    for (NSUserDefaults *store in LCDefaultsStores(YES)) {
        [store setObject:folderName forKey:@"selected"];
        [store setObject:dataUUID forKey:@"selectedContainer"];
        [store setObject:dataUUID forKey:@"lastLaunchDataUUID"];
        [store setBool:NO forKey:@"LCKeepSelectedWhenQuit"];
        [store setBool:!isJIT forKey:@"LCIgnoreJITOnLaunch"];
        [store synchronize];
    }

    NSString *docs = [self realHostDocumentsDirectory];
    if (docs.length) {
        NSString *nextLaunchPath = [docs stringByAppendingPathComponent:@"next_launch_container.plist"];
        NSDictionary *payload = @{
            @"selected": folderName,
            @"selectedContainer": dataUUID ?: @"",
            @"lastLaunchDataUUID": dataUUID ?: @"",
            @"LCIgnoreJITOnLaunch": @(!isJIT)
        };
        [payload writeToFile:nextLaunchPath atomically:YES];

        // 关键安全清理：提前移除 container_launch_in_progress.flag，防止新进程被 CrashGuard 判定为异常强杀
        NSString *flagPath = [docs stringByAppendingPathComponent:@"container_launch_in_progress.flag"];
        [[NSFileManager defaultManager] removeItemAtPath:flagPath error:nil];
    }
}

// MARK: - 清理启动凭据以安全返回宿主

+ (void)clearLaunchSelectionFromHost {
    for (NSUserDefaults *store in LCDefaultsStores(YES)) {
        [store removeObjectForKey:@"selected"];
        [store removeObjectForKey:@"selectedContainer"];
        [store removeObjectForKey:@"lastLaunchDataUUID"];
        [store synchronize];
    }

    NSString *docs = [self realHostDocumentsDirectory];
    if (docs.length) {
        NSString *nextLaunchPath = [docs stringByAppendingPathComponent:@"next_launch_container.plist"];
        [[NSFileManager defaultManager] removeItemAtPath:nextLaunchPath error:nil];
        NSString *flagPath = [docs stringByAppendingPathComponent:@"container_launch_in_progress.flag"];
        [[NSFileManager defaultManager] removeItemAtPath:flagPath error:nil];
    }
}

// MARK: - 调度交接重启至新应用

+ (void)finishGuestAfterMilliseconds:(int64_t)delay {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        NSString *docs = [self realHostDocumentsDirectory];
        if (docs.length) {
            NSString *flag = [docs stringByAppendingPathComponent:@"container_launch_in_progress.flag"];
            [NSFileManager.defaultManager removeItemAtPath:flag error:nil];
        }
        kill(getpid(), SIGKILL);
    });
}

+ (void)dispatchSwitchToApp:(NSString *)folderName dataUUID:(NSString *)dataUUID {
    Class sharedUtils = NSClassFromString(@"LCSharedUtils");

    NSString *primaryScheme = @"livecontainer";
    // 通过 LiveContainer 原生启动 URL 唤醒目标客态。
    NSURL *primaryLaunchURL = LCGuestLaunchURL(primaryScheme, folderName, dataUUID, YES);
    NSString *primaryUrlStr = primaryLaunchURL.absoluteString ?: @"";

    NSLog(@"[LCPlus] 🚀 正在执行应用切入调度: target=%@, URL=%@", folderName, primaryUrlStr);

    // 核心通道 1：调用 LiveContainer 原生 launchToGuestAppWithURL: (由官方库完成参数解析、写入配置与冷启动接管)
    SEL launchWithURLSel = NSSelectorFromString(@"launchToGuestAppWithURL:");
    if (sharedUtils && [sharedUtils respondsToSelector:launchWithURLSel]) {
        BOOL ok = ((BOOL (*)(id, SEL, id))[sharedUtils methodForSelector:launchWithURLSel])(sharedUtils, launchWithURLSel, primaryLaunchURL);
        if (ok) {
            NSLog(@"[LCPlus] ✅ LCSharedUtils launchToGuestAppWithURL 调度成功");
            [self finishGuestAfterMilliseconds:150];
            return;
        }
    }

    NSMutableArray<NSString *> *schemes = [NSMutableArray array];
    if (sharedUtils && [sharedUtils respondsToSelector:NSSelectorFromString(@"lcUrlSchemes")]) {
        NSArray *lcSchemes = [sharedUtils performSelector:NSSelectorFromString(@"lcUrlSchemes")];
        if ([lcSchemes isKindOfClass:[NSArray class]]) {
            for (id s in lcSchemes) {
                if ([s isKindOfClass:[NSString class]] && [s length] > 0) {
                    [schemes addObject:s];
                }
            }
        }
    }
    if (![schemes containsObject:@"livecontainer"]) [schemes addObject:@"livecontainer"];

    // 核心通道 2：UIApplication openURL 触发 livecontainer-launch Scheme 唤醒
    UIApplication *app = [UIApplication sharedApplication];
    for (NSString *sch in schemes) {
        NSURL *u = LCGuestLaunchURL(sch, folderName, dataUUID, YES);
        if (u && [app respondsToSelector:@selector(openURL:options:completionHandler:)]) {
            [app openURL:u options:@{} completionHandler:nil];
        }
    }

    // 核心通道 3：LSApplicationWorkspace 原生拉起
    NSString *bundleId = [self hostBundleIdentifier];
    Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
    id workspace = (wsClass && [wsClass respondsToSelector:@selector(defaultWorkspace)]) ? [wsClass performSelector:@selector(defaultWorkspace)] : nil;
    if (workspace) {
        Class configClass = NSClassFromString(@"_LSOpenConfiguration") ?: objc_lookUpClass("_LSOpenConfiguration");
        id config = configClass ? [[configClass alloc] init] : nil;
        if (config && primaryLaunchURL && [config respondsToSelector:@selector(setFrontBoardOptions:)]) {
            NSDictionary *opts = @{@"__URL__": primaryLaunchURL.absoluteString};
            [config performSelector:@selector(setFrontBoardOptions:) withObject:opts];
        }
        SEL openSel = @selector(openApplicationWithBundleIdentifier:configuration:completionHandler:);
        if (![workspace respondsToSelector:openSel]) {
            openSel = NSSelectorFromString(@"openApplicationWithBundleIdentifier:usingConfiguration:completionHandler:");
        }
        if ([workspace respondsToSelector:openSel]) {
            typedef void (*OpenAppFunc)(id, SEL, NSString *, id, void (^)(BOOL, NSError *));
            OpenAppFunc openFunc = (OpenAppFunc)[workspace methodForSelector:openSel];
            openFunc(workspace, openSel, bundleId, config, ^(BOOL ok, NSError *err) {
                [self finishGuestAfterMilliseconds:150];
            });
        }
    }

    // 核心通道 4：兜底调用 launchToGuestAppWithClassicMode:
    SEL classicSel = NSSelectorFromString(@"launchToGuestAppWithClassicMode:");
    if (sharedUtils && [sharedUtils respondsToSelector:classicSel]) {
        ((BOOL (*)(id, SEL, NSUInteger))[sharedUtils methodForSelector:classicSel])(sharedUtils, classicSel, 0);
    }

    [self finishGuestAfterMilliseconds:350];
}

// MARK: - 调度安全返回宿主主页

+ (void)dispatchReturnHome {
    [self clearLaunchSelectionFromHost];

    Class sharedUtils = NSClassFromString(@"LCSharedUtils");
    SEL classicSel = NSSelectorFromString(@"launchToGuestAppWithClassicMode:");
    if (sharedUtils && [sharedUtils respondsToSelector:classicSel]) {
        BOOL ok = ((BOOL (*)(id, SEL, NSUInteger))[sharedUtils methodForSelector:classicSel])(sharedUtils, classicSel, 0);
        if (ok) {
            NSLog(@"[LCPlus] ✅ 返回宿主：LCSharedUtils launchToGuestAppWithClassicMode 调度成功");
            [self finishGuestAfterMilliseconds:150];
            return;
        }
    }

    UIApplication *app = [UIApplication sharedApplication];
    NSURL *url = [NSURL URLWithString:@"livecontainer://livecontainer-relaunch"];
    if (url && [app respondsToSelector:@selector(openURL:options:completionHandler:)]) {
        [app openURL:url options:@{} completionHandler:nil];
    }

    [self finishGuestAfterMilliseconds:350];
}

// MARK: - 真实环境路径推导与沙盒探测

+ (NSString *)realHostDocumentsDirectory {
    // 从 LiveContainer 的 LC_HOME_PATH 推导。
    const char *lcHome = getenv("LC_HOME_PATH");
    if (lcHome && strlen(lcHome) > 0) {
        NSString *path = [[NSString stringWithUTF8String:lcHome] stringByAppendingPathComponent:@"Documents"];
        struct stat st;
        if (stat(path.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
            return path;
        }
    }

    // 3. 从 HOME 环境变量向上推导（客态私有 Documents/Data/Application/<UUID>）
    const char *home = getenv("HOME");
    if (home && strlen(home) > 0) {
        NSString *homeStr = [NSString stringWithUTF8String:home];
        NSRange r = [homeStr rangeOfString:@"/Documents/Data/Application/"];
        if (r.location != NSNotFound) {
            NSString *docs = [homeStr substringToIndex:r.location + @"/Documents".length];
            struct stat st;
            if (stat(docs.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
                return docs;
            }
        }
        NSRange rData = [homeStr rangeOfString:@"/Data/Application/"];
        if (rData.location != NSNotFound) {
            NSString *hostHome = [homeStr substringToIndex:rData.location];
            NSString *docs = [hostHome stringByAppendingPathComponent:@"Documents"];
            struct stat st;
            if (stat(docs.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
                return docs;
            }
            // 原版 LiveContainer App Group 容器（.../LiveContainer/Data/Application/<UUID>）下直接是 Applications/，无 Documents/ 子目录
            NSString *apps = [hostHome stringByAppendingPathComponent:@"Applications"];
            if (stat(apps.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
                return hostHome;
            }
        }
        // 尝试从 LCSharedUtils.appGroupPath 定位原版 LiveContainer 共享根目录
        Class sharedUtils = NSClassFromString(@"LCSharedUtils");
        if (sharedUtils && [sharedUtils respondsToSelector:NSSelectorFromString(@"appGroupPath")]) {
            id grpPath = ((id (*)(id, SEL))objc_msgSend)(sharedUtils, NSSelectorFromString(@"appGroupPath"));
            if ([grpPath isKindOfClass:[NSString class]] && ((NSString *)grpPath).length > 0) {
                NSString *lcRoot = [(NSString *)grpPath stringByAppendingPathComponent:@"LiveContainer"];
                struct stat st;
                if (stat(lcRoot.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
                    return lcRoot;
                }
            }
        }
        NSString *docs = [homeStr stringByAppendingPathComponent:@"Documents"];
        struct stat st;
        if (stat(docs.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
            return docs;
        }
    }

    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
}

+ (NSString *)currentGuestFolderName {
    // LC installs both local and shared copies under Applications/<folder>.app.
    NSString *bundle = NSBundle.mainBundle.bundlePath;
    if ([bundle.pathExtension isEqual:@"app"] &&
        [bundle.stringByDeletingLastPathComponent.lastPathComponent isEqual:@"Applications"]) {
        return bundle.lastPathComponent;
    }

    // 1. 环境变量
    const char *envAppId = getenv("LC_APP_ID");
    if (envAppId && strlen(envAppId) > 0) {
        return [NSString stringWithUTF8String:envAppId];
    }

    // 2. LiveContainer 注入的客态标识 lcGuestAppId
    if ([NSUserDefaults respondsToSelector:NSSelectorFromString(@"lcGuestAppId")]) {
        NSString *gid = [NSUserDefaults performSelector:NSSelectorFromString(@"lcGuestAppId")];
        if (gid.length > 0) {
            return gid;
        }
    }

    // 3. lcUserDefaults selected
    if ([NSUserDefaults respondsToSelector:NSSelectorFromString(@"lcUserDefaults")]) {
        NSUserDefaults *lcUD = [NSUserDefaults performSelector:NSSelectorFromString(@"lcUserDefaults")];
        NSString *sel = [lcUD stringForKey:@"selected"];
        if (sel.length > 0) {
            return sel;
        }
    }

    // 4. guestAppInfo
    if ([NSUserDefaults respondsToSelector:@selector(guestAppInfo)]) {
        NSDictionary *info = [NSUserDefaults guestAppInfo];
        NSString *bundlePath = info[@"bundlePath"];
        if (bundlePath.length > 0) {
            return [bundlePath lastPathComponent];
        }
    }

    // 5. standardUserDefaults selected
    NSString *selected = [[NSUserDefaults standardUserDefaults] stringForKey:@"selected"];
    if (selected.length > 0) {
        return selected;
    }

    // 6. fallback mainBundle
    NSString *path = [NSBundle mainBundle].bundlePath;
    if ([path hasSuffix:@".app"]) {
        return [path lastPathComponent];
    }

    return @"";
}

+ (NSString *)hostBundleIdentifier {
    if ([NSUserDefaults respondsToSelector:@selector(lcMainBundle)]) {
        NSBundle *b = [NSUserDefaults lcMainBundle];
        if (b.bundleIdentifier.length > 0) return b.bundleIdentifier;
    }

    const char *envHostBid = getenv("LC_HOST_BUNDLE_ID");
    if (envHostBid && strlen(envHostBid) > 0) {
        return [NSString stringWithUTF8String:envHostBid];
    }

    return @"com.kdt.livecontainer";
}

+ (BOOL)isContainerGuestRunning {
    // 门禁 1：插件扩展 (.appex) 子进程不加载侧边栏
    if (LCIsMultitaskExtensionProcess()) return NO;

    // 门禁 2：LiveContainer 宿主自身进程（未加载单任务客体 App 时）绝不当作单任务客体。
    if (LCIsLiveContainerHostProcess()) return NO;

    if ([NSUserDefaults respondsToSelector:@selector(lcGuestAppId)] && [NSUserDefaults lcGuestAppId].length) return YES;
    // 环境变量特征
    if (getenv("LC_APP_ID") || getenv("LC_HOME_PATH")) {
        return YES;
    }

    // Bundle 路径特征
    if ([[NSBundle mainBundle].bundlePath containsString:@"/Documents/Applications/"]) {
        return YES;
    }

    return NO;
}

@end

// MARK: - LiveContainer 宿主多任务侧边栏接管

static void LCActivateMultitaskHostSwitcherIfNeeded(BOOL active) {
    if (active) {
        LCInstallHideMultitaskWindowBarHooksIfNeeded();
        if (!gIsMultitaskHostMode) {
            gIsMultitaskHostMode = YES;
            [LCPlus setupIfNeeded];
            // 每次从主页新启动多任务时强制保持收起态（只露微珠，不自动展开侧边栏）
            LCPlus *mgr = [LCPlus sharedManager];
            if (mgr.overlayController.isDrawerOpen) {
                [mgr.overlayController setDrawerOpen:NO animated:NO];
            }
        } else {
            [[LCPlus sharedManager] performSetup];
        }
    } else if (gIsMultitaskHostMode && ![LCPlus isContainerGuestRunning]) {
        gIsMultitaskHostMode = NO;
        LCPlus *mgr = [LCPlus sharedManager];
        if (mgr.overlayController.isDrawerOpen) {
            [mgr.overlayController setDrawerOpen:NO animated:NO];
        }
        if (mgr.hostOverlayView) {
            mgr.hostOverlayView.hidden = YES;
        }
        if (mgr.overlayWindow) {
            mgr.overlayWindow.hidden = YES;
        }
    }
}

static void LCHideLCMultitaskDockWindow(id dockMgr) {
    if (LCUsesNativeWindows()) return;
    UIView *windowHostingView = nil;
    if (dockMgr) {
        @try {
            windowHostingView = [dockMgr valueForKey:@"windowHostingView"];
        } @catch (__unused NSException *e) {}
    }

    // 原版 LiveContainer 3.8.x 把 MultitaskDockSwiftView (UIHostingController.view) 直接 addSubview 到 keyWindow 上
    // 注意 hostingController 在 Swift 中不是 @objc 属性，不能用 KVC，直接遍历宿主 keyWindow.subviews 精准隐藏！
    Class overlayWinCls = NSClassFromString(@"LCPlusOverlayWindow");
    Class virtualHostCls = NSClassFromString(@"VirtualWindowsHostView");
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *win in ((UIWindowScene *)scene).windows) {
            if (overlayWinCls && [win isKindOfClass:overlayWinCls]) continue;
            if (win.hidden) continue;
            UIView *rootView = win.rootViewController.view;
            for (UIView *sub in win.subviews) {
                if (sub == rootView) continue;
                if ([sub isKindOfClass:[LCPlusPassthroughView class]]) continue;
                if (windowHostingView && sub == windowHostingView) continue;
                if (virtualHostCls && [sub isKindOfClass:virtualHostCls]) continue;
                NSString *subClsName = NSStringFromClass([sub class]);
                BOOL isSwiftUIHostingDock = [subClsName containsString:@"UIHostingView"];
                BOOL isChildHostingControllerView = ([sub.nextResponder isKindOfClass:[UIViewController class]] &&
                                                     sub.nextResponder != win.rootViewController &&
                                                     [NSStringFromClass([sub.nextResponder class]) containsString:@"UIHostingController"]);
                if (isSwiftUIHostingDock || isChildHostingControllerView) {
                    // 仅隐藏侧边栏尺寸的浮层（避免误伤全屏内容）
                    CGFloat screenW = MAX(win.bounds.size.width, 1.0);
                    if (sub.bounds.size.width <= screenW * 0.55) {
                        sub.hidden = YES;
                        sub.alpha = 0.0;
                        sub.userInteractionEnabled = NO;
                    }
                }
            }
        }
    }
}

static BOOL LCIsHostCurrentlyMultitasking(id *outDockMgr) {
    Class dockMgrCls = LCFindHostClass(@"MultitaskDockManager");
    Class multitaskMgrCls = LCFindHostClass(@"MultitaskManager");

    id dockMgr = nil;
    if (dockMgrCls && [dockMgrCls respondsToSelector:@selector(shared)]) {
        dockMgr = [dockMgrCls valueForKey:@"shared"];
    }
    if (outDockMgr) *outDockMgr = dockMgr;

    // 1. 检查 @objc public var windowHostingView (VirtualWindowsHostView) 是否有运行中的多任务子窗口
    if (dockMgr) {
        @try {
            UIView *hostView = [dockMgr valueForKey:@"windowHostingView"];
            if ([hostView isKindOfClass:UIView.class]) {
                if (hostView.subviews.count) return YES;
                // isMultitasking also counts native sessions left open after switching modes.
                if (UIApplication.sharedApplication.supportsMultipleScenes) return NO;
            }
        } @catch (__unused NSException *e) {}
    }

    // 2. 检查 @objc class func MultitaskManager.isMultitasking()
    SEL isMultiSel = NSSelectorFromString(@"isMultitasking");
    if (multitaskMgrCls && [multitaskMgrCls respondsToSelector:isMultiSel]) {
        BOOL (*fn)(id, SEL) = (BOOL (*)(id, SEL))objc_msgSend;
        if (fn(multitaskMgrCls, isMultiSel)) {
            return YES;
        }
    }

    return NO;
}

static void (*orig_Window_didAddSubview)(id, SEL, UIView *) = NULL;

static void hook_Window_didAddSubview(UIWindow *self, SEL _cmd, UIView *subview) {
    if (orig_Window_didAddSubview) {
        orig_Window_didAddSubview(self, _cmd, subview);
    } else {
        struct objc_super sup = { self, [UIView class] };
        ((void (*)(struct objc_super *, SEL, UIView *))objc_msgSendSuper)(&sup, _cmd, subview);
    }
    if (!LCIsLiveContainerHostProcess() || !subview) return;
    if ([subview isKindOfClass:[LCPlusPassthroughView class]]) return;
    if (subview == self.rootViewController.view) return;
    Class virtualHostCls = NSClassFromString(@"VirtualWindowsHostView");
    if (virtualHostCls && [subview isKindOfClass:virtualHostCls]) return;

    NSString *subClsName = NSStringFromClass([subview class]);
    if ([subClsName containsString:@"UIHostingView"] && !LCUsesNativeWindows()) {
        CGFloat screenW = MAX(self.bounds.size.width, 1.0);
        if (subview.bounds.size.width <= screenW * 0.55) {
            // 第一时间同步隐藏，避免原生多任务 Dock 闪现
            subview.hidden = YES;
            subview.alpha = 0.0;
            subview.userInteractionEnabled = NO;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (LCUsesNativeWindows()) return;
                subview.hidden = YES;
                subview.alpha = 0.0;
                subview.userInteractionEnabled = NO;
            });
        }
    }
}

// MARK: - 多任务窗口标题栏隐藏

static BOOL gHideMultitaskWindowBarHooksInstalled = NO;
static void (*orig_DecoratedVC_updateVerticalConstraints)(id, SEL) = NULL;

static void LCApplyHiddenMultitaskWindowBarToDVC(id dvc) {
    if (!LCSharedHideMultitaskWindowBar()) return;

    UIView *navBar = nil;
    UIViewController *appSceneVC = nil;
    @try {
        id n = [dvc valueForKey:@"navigationBar"];
        if ([n isKindOfClass:[UIView class]]) navBar = (UIView *)n;
        id a = [dvc valueForKey:@"appSceneVC"];
        if ([a isKindOfClass:[UIViewController class]]) appSceneVC = (UIViewController *)a;
    } @catch (__unused NSException *e) {}
    if (!navBar || !appSceneVC) return;

    navBar.hidden = YES;
    navBar.alpha = 0.0;
    navBar.userInteractionEnabled = NO;

    // LiveContainer 的 updateVerticalConstraints 会按 navBarHeight=44 建约束；
    // 隐藏标题栏后把导航栏高度与内容区顶部/底部偏移都归零，让内容铺满窗口。
    UIView *rootView = ((UIViewController *)dvc).view;
    UIView *sceneView = appSceneVC.view;
    if (!rootView || !sceneView) return;
    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithArray:rootView.constraints];
    @try {
        id stored = [dvc valueForKey:@"activatedVerticalConstraints"];
        if ([stored isKindOfClass:[NSArray class]]) {
            [constraints addObjectsFromArray:(NSArray *)stored];
        }
    } @catch (__unused NSException *e) {}
    for (NSLayoutConstraint *c in constraints) {
        if (![c isKindOfClass:[NSLayoutConstraint class]]) continue;
        BOOL isBarHeight = (c.firstItem == navBar && c.firstAttribute == NSLayoutAttributeHeight);
        BOOL isSceneVertical = ((c.firstItem == sceneView &&
                                 (c.firstAttribute == NSLayoutAttributeTop || c.firstAttribute == NSLayoutAttributeBottom)) ||
                                (c.secondItem == sceneView &&
                                 (c.firstAttribute == NSLayoutAttributeTop || c.firstAttribute == NSLayoutAttributeBottom)));
        if (isBarHeight || isSceneVertical) {
            c.constant = 0.0;
        }
    }
    [rootView setNeedsLayout];
    [rootView layoutIfNeeded];
}

static void hook_DecoratedVC_updateVerticalConstraints(id self, SEL _cmd) {
    if (orig_DecoratedVC_updateVerticalConstraints) {
        orig_DecoratedVC_updateVerticalConstraints(self, _cmd);
    }
    LCApplyHiddenMultitaskWindowBarToDVC(self);
}

static void LCInstallWindowCloseHooks(Class cls);

static void LCInstallHideMultitaskWindowBarHooksIfNeeded(void) {
    if (gHideMultitaskWindowBarHooksInstalled) return;
    Class dvcCls = LCFindHostClass(@"DecoratedAppSceneViewController");
    if (!dvcCls) return;
    LCInstallWindowCloseHooks(dvcCls);
    Method m = class_getInstanceMethod(dvcCls, NSSelectorFromString(@"updateVerticalConstraints"));
    if (!m) return;
    if (method_getImplementation(m) == (IMP)hook_DecoratedVC_updateVerticalConstraints) {
        gHideMultitaskWindowBarHooksInstalled = YES;
        return;
    }
    orig_DecoratedVC_updateVerticalConstraints = (void (*)(id, SEL))method_setImplementation(m, (IMP)hook_DecoratedVC_updateVerticalConstraints);
    if (!orig_DecoratedVC_updateVerticalConstraints) return;
    gHideMultitaskWindowBarHooksInstalled = YES;
    [[NSNotificationCenter defaultCenter] addObserverForName:LCPlusConfigDidChangeNotification
                                                     object:nil
                                                      queue:[NSOperationQueue mainQueue]
                                                 usingBlock:^(__unused NSNotification *note) {
        LCRefreshMultitaskWindowBarAppearance();
    }];
    LCRefreshMultitaskWindowBarAppearance();
}

static void LCInstallMultitaskSidebarReplacementHooksIfNeeded(void) {
    if (gMultitaskHooksInstalled || !LCIsLiveContainerHostProcess()) return;
    gMultitaskHooksInstalled = YES;
    LCInstallHideMultitaskWindowBarHooksIfNeeded();

    // 仅给 UIWindow 自身添加 didAddSubview:，第一时间拦截原版 Dock 浮层（不修改 UIView 基类）
    SEL didAddSel = @selector(didAddSubview:);
    if (!class_addMethod([UIWindow class], didAddSel, (IMP)hook_Window_didAddSubview, "v@:@")) {
        Method m = class_getInstanceMethod([UIWindow class], didAddSel);
        if (m && method_getImplementation(m) != (IMP)hook_Window_didAddSubview) {
            orig_Window_didAddSubview = (void (*)(id, SEL, UIView *))method_setImplementation(m, (IMP)hook_Window_didAddSubview);
        }
    }

    // 延时 0.8 秒待宿主就绪后启动 0.5s 轻量级多任务状态同步。
    // 原 0.15s 会在主线程持续遍历所有 Scene / Window / ViewController，长时间使用明显发热。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        static NSTimer *sHostMultitaskSyncTimer = nil;
        static NSUInteger sHostSyncTick = 0;
        if (sHostMultitaskSyncTimer) return;
        sHostMultitaskSyncTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer * _Nonnull timer) {
            if (LCIsMultitaskExtensionProcess() || [LCPlus isContainerGuestRunning]) {
                [timer invalidate];
                sHostMultitaskSyncTimer = nil;
                return;
            }
            if ([UIApplication sharedApplication].applicationState != UIApplicationStateActive) {
                return;
            }
            if (LCUsesNativeWindows()) {
                if (gIsMultitaskHostMode) LCActivateMultitaskHostSwitcherIfNeeded(NO);
                return;
            }
            // 每 2 秒做一次重活（导航栏按钮扫描 / Dock 隐藏 / 自动最大化），其余 tick 只做轻量状态检查
            BOOL deepSync = ((sHostSyncTick++ % 4) == 0);
            LCInstallHideMultitaskWindowBarHooksIfNeeded();
            if (deepSync) {
                LCAttachBeadSettingsButtonToMultitaskNavBarIfNeeded();
            }
            id dockMgr = nil;
            BOOL hasMultitask = LCIsHostCurrentlyMultitasking(&dockMgr);
            if (hasMultitask) {
                if (deepSync) {
                    LCHideLCMultitaskDockWindow(dockMgr);
                }
                LCActivateMultitaskHostSwitcherIfNeeded(YES);
                // 若用户持久化开启了全局完全全屏（preferMultitaskFullscreen），重启 LC 后自动恢复全屏状态
                BOOL collapsed = NO;
                @try { collapsed = [[dockMgr valueForKey:@"isCollapsed"] boolValue]; } @catch (__unused NSException *e) {}
                BOOL preferFullscreen = LCSharedPreferMultitaskFullscreen();
                if (dockMgr && preferFullscreen && !collapsed) {
                    SEL toggleSel = NSSelectorFromString(@"toggleDockCollapse");
                    if ([dockMgr respondsToSelector:toggleSel]) {
                        [dockMgr performSelector:toggleSel];
                        collapsed = YES;
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                            LCHideLCMultitaskDockWindow(dockMgr);
                        });
                    }
                }
                if (deepSync) {
                    LCPlus *mgr = [LCPlus sharedManager];
                    for (UIViewController *dvc in [mgr.overlayController allActiveDecoratedSceneVCs]) {
                        @try {
                            LCRestoreGuestScale(dvc, LCWindowUUID(dvc));
                            if (!(collapsed || preferFullscreen)) continue;
                            BOOL isMax = [[dvc valueForKey:@"isMaximized"] boolValue];
                            if (!isMax && [dvc respondsToSelector:NSSelectorFromString(@"maximizeWindow")]) {
                                [dvc performSelector:NSSelectorFromString(@"maximizeWindow")];
                            }
                        } @catch (__unused NSException *e) {}
                    }
                }
            } else if (gIsMultitaskHostMode) {
                LCActivateMultitaskHostSwitcherIfNeeded(NO);
            }
        }];
    });
}

// MARK: - 桌面快捷方式 URL 直达（客态进程内接管）
//
// 单开客态进程运行的是 LiveContainerMain 纯净壳，宿主 App 的 Swift 代码并不在其中。
// iOS 13+ / iOS 27 下外部快捷指令 / WebClip 的 livecontainer://livecontainer-launch URL
// 会优先通过 -[UIScene scene:didReceiveActions:fromTransitionContext:]（其次才是
// -[UIApplication _applicationOpenURLAction:payload:origin:]）进入客态，
// 被 TweakLoader 的 guest hook 拦下并仅写入 lcUserDefaults 后重载，未写宿主的
// next_launch_container.plist，导致重启时目标容器信息不完整而退回宿主 UI。
// 这里在 LCPlus（晚于 TweakLoader 加载）里优先接管这两个入口，复用侧边栏同一套交接逻辑秒切。

static IMP LCDesktopShortcutPreviousOpenURLIMP = NULL;
static IMP LCDesktopShortcutPreviousSceneActionsIMP = NULL;
static BOOL LCDesktopShortcutDispatching = NO;

static BOOL LCDesktopShortcutIsSwitchURL(NSURL *url) {
    if (![url isKindOfClass:[NSURL class]]) return NO;
    NSString *scheme = url.scheme.lowercaseString;
    if (![scheme isEqualToString:@"livecontainer"]) return NO;
    NSString *host = url.host.lowercaseString;
    return [host isEqualToString:@"livecontainer-launch"]
        || [host isEqualToString:@"launch-container"]
        || [host isEqualToString:@"launch"];
}

static BOOL LCDesktopShortcutConsume(NSURL *url) {
    if (LCDesktopShortcutDispatching) return NO;
    // 宿主进程必须把 URL 交还给 LiveContainer 自身处理：
    // LCGridLayout 等插件在宿主内通过 openURL(livecontainer-launch...) 启动应用，
    // LCPlus 若在宿主劫持该 URL，会走单任务交接并 SIGKILL 宿主，导致多任务会话全部失效。
    if (LCIsLiveContainerHostProcess()) return NO;
    if (!LCDesktopShortcutIsSwitchURL(url)) return NO;

    NSURLComponents *components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    NSString *folder = nil;
    NSString *dataUUID = nil;
    NSString *openUrlParam = nil;
    for (NSURLQueryItem *item in components.queryItems) {
        NSString *name = item.name.lowercaseString;
        if (([name isEqualToString:@"bundle-name"] || [name isEqualToString:@"folder-name"] || [name isEqualToString:@"folder"]) && folder.length == 0) {
            folder = item.value;
        } else if (([name isEqualToString:@"container-folder-name"] || [name isEqualToString:@"selected-container"]) && dataUUID.length == 0) {
            dataUUID = item.value;
        } else if ([name isEqualToString:@"open-url"] && openUrlParam.length == 0) {
            openUrlParam = item.value;
        }
    }
    if (folder.length == 0) return NO;

    if ([folder caseInsensitiveCompare:@"ui"] == NSOrderedSame) {
        NSLog(@"[LCPlus] ⚡️ 桌面快捷方式直达返回宿主 UI");
        LCDesktopShortcutDispatching = YES;
        [LCPlus clearLaunchSelectionFromHost];
        [LCPlus dispatchSwitchToApp:@"ui" dataUUID:@""];
        return YES;
    }

    NSString *currentGuest = NSBundle.mainBundle.bundlePath.lastPathComponent;
    if (currentGuest.length > 0 && [folder caseInsensitiveCompare:currentGuest] == NSOrderedSame) {
        if (openUrlParam.length > 0) {
            // 同应用且携带 open-url，交还给 TweakLoader 转发给当前客态
            return NO;
        }
        NSLog(@"[LCPlus] 快捷方式目标即当前应用，忽略切换: %@", folder);
        return YES;
    }

    if (dataUUID.length == 0) {
        const char *homeEnv = getenv("LC_HOME_PATH");
        if (homeEnv) {
            NSString *plistPath = [NSString stringWithFormat:@"%s/Documents/Applications/%@/LCAppInfo.plist", homeEnv, folder];
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:plistPath];
            dataUUID = LCAppContainer(info);
        }
    }

    if (!dataUUID.length) return NO; // Let LC handle first launch without a stale selection.
    NSLog(@"[LCPlus] ⚡️ 桌面快捷方式直达切换: %@ (uuid=%@)", folder, dataUUID ?: @"");
    LCDesktopShortcutDispatching = YES;
    [LCPlus syncLaunchSelectionToHost:folder dataUUID:(dataUUID ?: @"") isJIT:NO];
    [LCPlus dispatchSwitchToApp:folder dataUUID:(dataUUID ?: @"")];
    return YES;
}

static void LCDesktopShortcutSceneDidReceiveActions(id self, SEL _cmd, id scene, NSSet *actions, id context) {
    if ([actions isKindOfClass:[NSSet class]]) {
        Class openURLActionClass = NSClassFromString(@"UIOpenURLAction");
        SEL urlSel = NSSelectorFromString(@"url");
        if (openURLActionClass) {
            for (id obj in actions) {
                if ([obj isKindOfClass:openURLActionClass] && [obj respondsToSelector:urlSel]) {
                    NSURL *url = ((NSURL *(*)(id, SEL))objc_msgSend)(obj, urlSel);
                    if (LCDesktopShortcutConsume(url)) {
                        return;
                    }
                }
            }
        }
    }
    if (LCDesktopShortcutPreviousSceneActionsIMP) {
        ((void (*)(id, SEL, id, NSSet *, id))LCDesktopShortcutPreviousSceneActionsIMP)(self, _cmd, scene, actions, context);
    }
}

static void LCDesktopShortcutOpenURLAction(id self, SEL _cmd, id action, NSDictionary *payload, id origin) {
    NSURL *url = nil;
    id raw = [payload isKindOfClass:[NSDictionary class]] ? payload[UIApplicationLaunchOptionsURLKey] : nil;
    if ([raw isKindOfClass:[NSURL class]]) {
        url = raw;
    } else if ([raw isKindOfClass:[NSString class]]) {
        url = [NSURL URLWithString:raw];
    }
    if (LCDesktopShortcutConsume(url)) {
        return;
    }
    if (LCDesktopShortcutPreviousOpenURLIMP) {
        ((void (*)(id, SEL, id, NSDictionary *, id))LCDesktopShortcutPreviousOpenURLIMP)(self, _cmd, action, payload, origin);
    }
}

static void LCDesktopShortcutInstallOpenURLHook(void) {
    // 仅在客态进程（存在 LC_HOME_PATH 且非宿主 UI）中挂载，避免干扰宿主自身 URL 路由。
    // 注意：LiveContainer 宿主也会设置 LC_HOME_PATH，因此还必须显式排除宿主进程。
    if (!getenv("LC_HOME_PATH") && !getenv("LC_APP_ID")) return;
    if (LCIsLiveContainerHostProcess()) return;

    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class sceneCls = NSClassFromString(@"UIScene");
        if (sceneCls) {
            Method sceneMethod = class_getInstanceMethod(sceneCls, NSSelectorFromString(@"scene:didReceiveActions:fromTransitionContext:"));
            if (sceneMethod) {
                LCDesktopShortcutPreviousSceneActionsIMP = method_setImplementation(sceneMethod, (IMP)LCDesktopShortcutSceneDidReceiveActions);
                NSLog(@"[LCPlus] ✅ 已挂载 UIScene 桌面快捷方式 URL 直达钩子");
            }
        }
        Method method = class_getInstanceMethod([UIApplication class], NSSelectorFromString(@"_applicationOpenURLAction:payload:origin:"));
        if (method) {
            LCDesktopShortcutPreviousOpenURLIMP = method_setImplementation(method, (IMP)LCDesktopShortcutOpenURLAction);
            NSLog(@"[LCPlus] ✅ 已挂载 UIApplication 桌面快捷方式 URL 直达钩子");
        }
    });
}

// MARK: - 动态库构造器入口 (自动监听生命周期 + dlopen 延迟注入立即挂载)

static BOOL LGVersionAtLeast(NSString *version, NSString *minimum);
static BOOL LCSupportedHostVersion(NSBundle *bundle) {
    NSString *version = bundle.infoDictionary[@"CFBundleShortVersionString"];
    return [version isKindOfClass:NSString.class] && LGVersionAtLeast(version, @"3.8.0");
}

__attribute__((constructor)) static void LCPlusInit(void) {
    @autoreleasepool {
        if (![NSUserDefaults respondsToSelector:@selector(lcMainBundle)] ||
            !LCSupportedHostVersion([NSUserDefaults lcMainBundle])) return;
        LCDesktopShortcutInstallOpenURLHook();
        dispatch_async(dispatch_get_main_queue(), ^{
            LCInstallMultitaskSidebarReplacementHooksIfNeeded();
            [LCPlus setupIfNeeded];
        });

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

        [nc addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
            LCInstallMultitaskSidebarReplacementHooksIfNeeded();
            [LCPlus setupIfNeeded];
        }];

        [nc addObserverForName:UISceneWillConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
            LCInstallMultitaskSidebarReplacementHooksIfNeeded();
            [LCPlus setupIfNeeded];
        }];

        [nc addObserverForName:UISceneDidActivateNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
            LCInstallMultitaskSidebarReplacementHooksIfNeeded();
            [LCPlus setupIfNeeded];
        }];
    }
}

#pragma clang diagnostic pop

// MARK: - 合并的 LCGridLayout 实现
// Derived from LCGridLayout 0.0.6. See README.md and Grid/LICENSE-AGPL-3.0.

static NSString *const LGColumns = @"LCGridLayout.columns";
static NSString *const LGNames = @"LCGridLayout.showNames";
static NSString *const LGNative = @"LCGridLayout.nativeList";
static NSString *const LGCompactTop = @"LCGridLayout.compactTop";
static NSString *const LGManualPinned = @"LCGridLayout.manualPinned";
static NSString *const LGManualOrigin = @"LCGridLayout.manualOrigin";
static NSString *const LGLastAutomatic = @"LCGridLayout.lastAutomaticSort";
static NSString *const LGFollowSort = @"LCGridLayout.followLCSort";
static NSString *const LGUseGHProxy = @"LCGridLayout.useGHProxy";
static NSString *const LGDisableReminder = @"LCPlus.disableUpdateReminder";
static NSString *const LGSkipRelease = @"LCPlus.skippedVersion";
static NSString *const LGLastCheck = @"LCPlus.lastUpdateCheck";
static NSString *const LGIgnoredApps = @"LCPlus.ignoredUpdates";
static NSString *const LGByDate = @"LCGridLayout.sourceByDate";
static NSString *const LGFolders = @"LCGridLayout.folders";
static NSString *const LGHiddenGroup = @"folder:hidden";
static NSString *const LGHiddenTitle = @"隐藏应用";
static NSString *const LGOrder = @"LCGridLayout.order";
static NSString *const LGSpaces = @"LCGridLayout.spaces";
static NSString *const LGHomeSpace = @"home";
static NSString *LGSessionSpaceID;
static NSString *const LGTitleX = @"LCGridLayout.titleX";
static NSString *const LGTitleFont = @"LCGridLayout.titleFont";
static NSString *const LGIconScale = @"LCGridLayout.iconScale";
static NSString *const LGAppearance = @"LCGridLayout.appearance";
static NSString *const LGCustomizations = @"LCGridLayout.customizations";
static NSString *const LGAllowNativeList = @"LCGridLayout.allowNativeList";
static NSArray<NSString *> *LGGridPreferenceKeys(void) {
    static NSArray<NSString *> *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[LGColumns, LGNames, LGCompactTop, LGOrder, LGSpaces, LGIconScale,
                 LGAppearance, LGCustomizations, LGAllowNativeList, LGFolders, LGUseGHProxy, LGByDate,
                 LGDisableReminder, LGSkipRelease, LGIgnoredApps];
    });
    return keys;
}
static NSString *const LGPreferencesDidChangeNotification = @"LCGridLayoutPreferencesDidChange";
static CFTimeInterval LGStartTime;
// Mode is shared by rebuilt overlays, but never restored across process launches.
static BOOL LGSessionNativeMode = NO;
NSNotificationName const LGHiddenVisibilityChanged = @"LCPlusHiddenVisibilityChanged";

static BOOL LGAllowNativeListEnabled(void) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:LGAllowNativeList];
    return value == nil ? YES : [value boolValue];
}

static void LGNotifyPreferencesDidChange(NSString *kind) {
    if (!kind.length) return;
    [[NSNotificationCenter defaultCenter] postNotificationName:LGPreferencesDidChangeNotification
                                                        object:nil
                                                      userInfo:@{@"kind": kind}];
}

static UIButtonConfiguration *LGFloatingGlassButtonConfiguration(void) {
    // Older SDKs lack the declaration even when the runtime supports glass.
    SEL glass = NSSelectorFromString(@"clearGlassButtonConfiguration");
    if ([UIButtonConfiguration respondsToSelector:glass]) {
        UIButtonConfiguration *config = ((UIButtonConfiguration *(*)(id, SEL))objc_msgSend)(UIButtonConfiguration.class, glass);
        config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
        config.baseForegroundColor = UIColor.labelColor;
        return config;
    }
    // iOS 26 之前没有系统 Liquid Glass 按钮，退回成通透的模糊胶囊。
    UIButtonConfiguration *config = [UIButtonConfiguration filledButtonConfiguration];
    config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    config.baseForegroundColor = UIColor.labelColor;
    config.baseBackgroundColor = UIColor.clearColor;
    UIBackgroundConfiguration *background = config.background;
    background.visualEffect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial];
    background.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.06];
    config.background = background;
    return config;
}

static UIProgressView *LGProgressViewInView(UIView *root) {
    if (!root) return nil;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    while (stack.count) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        if ([view isKindOfClass:UIProgressView.class]) return (UIProgressView *)view;
        [stack addObjectsFromArray:view.subviews];
    }
    return nil;
}

// Keep one surface throughout the zoom. Only the home backdrop blurs.
static UIColor *LGFolderSurface(void) {
    static UIColor *surface;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        surface = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *traits) {
            BOOL dark = traits.userInterfaceStyle == UIUserInterfaceStyleDark;
            BOOL solid = UIAccessibilityIsReduceTransparencyEnabled() ||
                         traits.accessibilityContrast == UIAccessibilityContrastHigh;
            return dark ? [UIColor colorWithRed:0.23 green:0.24 blue:0.27 alpha:solid ? 1 : 0.76]
                        : [UIColor colorWithRed:0.81 green:0.83 blue:0.86 alpha:solid ? 1 : 0.72];
        }];
    });
    return surface;
}

static CGFloat LGClampedIconScale(CGFloat scale) {
    return isfinite(scale) && scale > 0 ? MIN(1.25, MAX(0.75, scale)) : 1.0;
}
// Keep the page we just left alive for a reverse swipe. Never construct
// offscreen pages merely because they are adjacent to the current one.
static BOOL LGKeepPage(CGRect page, CGRect viewport, BOOL loaded) {
    if (CGRectIsEmpty(page) || CGRectIsEmpty(viewport)) return NO;
    if (CGRectIntersectsRect(page, viewport)) return YES;
    return loaded && fabs(CGRectGetMidX(page) - CGRectGetMidX(viewport)) <= viewport.size.width + 0.5;
}

static CGFloat LGStableGridTop(CGFloat previous, CGFloat candidate, BOOL sameSize, BOOL busy) {
    if (!sameSize || previous <= 0) return candidate;
    if (busy || candidate <= 0 || fabs(candidate - previous) < 1) return previous;
    return candidate;
}

static CGRect LGFolderCardFrame(CGRect area) {
    CGFloat width = MIN(380, MAX(0, area.size.width - 48));
    CGFloat height = MIN(area.size.height, width + 16);
    return CGRectMake(CGRectGetMidX(area) - width / 2, CGRectGetMidY(area) - height / 2, width, height);
}

static CGRect LGFolderMiniFrame(CGFloat size, NSUInteger i) {
    CGFloat unit = floor(size * 0.246);
    CGFloat gap = MAX(1, floor(size * 0.045));
    CGFloat inset = (size - unit * 3 - gap * 2) * 0.5;
    return CGRectMake(inset + (unit + gap) * (i % 3), inset + (unit + gap) * (i / 3), unit, unit);
}

// Project the home tile's exact miniatures into the expanded card's coordinates.
static CGRect LGFolderLandingFrame(CGSize card, CGSize tile, NSUInteger index) {
    CGRect mini = LGFolderMiniFrame(tile.width, index);
    return CGRectApplyAffineTransform(mini, CGAffineTransformMakeScale(card.width / tile.width,
                                                                       card.height / tile.height));
}

static CGRect LGFolderTitleFrame(CGRect card, CGFloat height) {
    return CGRectMake(card.origin.x, card.origin.y - height - 12, card.size.width, height);
}

static NSArray<NSArray *> *LGFolderPages(NSArray *members) {
    NSMutableArray *pages = [NSMutableArray array];
    for (NSUInteger start = 0; start < members.count; start += 9)
        [pages addObject:[members subarrayWithRange:NSMakeRange(start, MIN(9, members.count - start))]];
    return pages.count ? pages : @[@[]];
}

// Moving across a boundary shifts one neighbour back, keeping pages full.
static NSArray *LGMoveAcrossFolderPage(NSArray *members, id item, NSInteger direction) {
    NSUInteger from = [members indexOfObject:item];
    if (from == NSNotFound || (direction != -1 && direction != 1)) return nil;
    NSInteger page = (NSInteger)(from / 9) + direction;
    if (page < 0 || page * 9 >= (NSInteger)members.count) return nil;
    NSMutableArray *next = members.mutableCopy;
    [next removeObjectAtIndex:from];
    [next insertObject:item atIndex:page * 9 + (direction < 0 ? 8 : 0)];
    return next;
}

static CGAffineTransform LGCollapseToIcon(CGRect card, CGRect icon) {
    if (CGRectIsEmpty(card) || CGRectIsEmpty(icon) ||
        icon.size.width >= card.size.width || icon.size.height >= card.size.height)
        return CGAffineTransformIdentity;
    return CGAffineTransformMake(icon.size.width / card.size.width, 0, 0, icon.size.height / card.size.height,
                                 CGRectGetMidX(icon) - CGRectGetMidX(card), CGRectGetMidY(icon) - CGRectGetMidY(card));
}

static CGFloat LGIconSide(CGFloat cellWidth, BOOL pad, CGFloat scale) {
    // Home-screen proportions, with a slightly larger phone default than the old 60pt cap.
    return floor(MIN(MAX(0, cellWidth - 8), (pad ? 76 : 64) * LGClampedIconScale(scale)));
}
static CGFloat LGFooterHeight(CGFloat lineHeight) { return MAX(44, ceil(lineHeight + 12)); }
static NSUInteger LGNextTapCount(NSUInteger count, CFTimeInterval previous, CFTimeInterval now) {
    return count > 0 && now >= previous && now - previous <= 0.65 ? count + 1 : 1;
}
static UIUserInterfaceStyle LGPreferredAppearance(void) {
    NSInteger style = [NSUserDefaults.standardUserDefaults integerForKey:LGAppearance];
    return style == UIUserInterfaceStyleLight || style == UIUserInterfaceStyleDark ? style : UIUserInterfaceStyleUnspecified;
}
static id LGGet(id object, NSString *selector) {
    SEL sel = NSSelectorFromString(selector);
    return [object respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(object, sel) : nil;
}
static NSString *LGLogPath(void) {
    NSURL *library = [NSFileManager.defaultManager URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;
    return [library URLByAppendingPathComponent:@"Logs/LCGridLayout.log"].path;
}
static void LGAppendLog(NSString *message) {
    NSLog(@"[LCGridLayout] %@", message);
    // All writes run on LGLogQueue. An appearance hook can log before the first main-queue turn.
    static BOOL started;
    NSURL *url = [NSURL fileURLWithPath:LGLogPath()];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSData *data = [[NSString stringWithFormat:@"%@ pid=%d %@\n", NSDate.date, getpid(), message] dataUsingEncoding:NSUTF8StringEncoding];
    NSDictionary *attrs = started ? [fm attributesOfItemAtPath:url.path error:nil] : nil;
    NSError *error = nil;
    if (!attrs || [attrs fileSize] + data.length > 131072) {
        if (!attrs) [fm createDirectoryAtURL:url.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:&error];
        if (!error) started = [data writeToURL:url options:NSDataWritingAtomic error:&error];
    } else {
        NSFileHandle *file = [NSFileHandle fileHandleForWritingToURL:url error:&error];
        if ([file seekToEndReturningOffset:NULL error:&error]) [file writeData:data error:&error];
        [file closeAndReturnError:nil];
    }
    if (error) NSLog(@"[LCGridLayout] Log write failed: %@ %ld", error.domain, (long)error.code);
}
static dispatch_queue_t LGLogQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ queue = dispatch_queue_create("LCPlus.grid.log", DISPATCH_QUEUE_SERIAL); });
    return queue;
}
static void LGLog(NSString *message) {
    dispatch_async(LGLogQueue(), ^{ LGAppendLog(message); });
}
static void LGInteractionFeedback(UIView *view) {
    if (!view.window || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    UIImpactFeedbackGenerator *feedback;
    if (@available(iOS 17.5, *)) {
        feedback = [UIImpactFeedbackGenerator feedbackGeneratorWithStyle:UIImpactFeedbackStyleMedium forView:view];
    } else {
        feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    }
    [feedback impactOccurred];
}

static NSString *LGDetectedVersion;

// Numeric semantic-version comparison; "3.8.11" > "3.8.2" > "3.8.0".
static BOOL LGVersionAtLeast(NSString *version, NSString *minimum) {
    NSArray<NSString *> *have = [version componentsSeparatedByString:@"."];
    NSArray<NSString *> *need = [minimum componentsSeparatedByString:@"."];
    NSUInteger count = MAX(have.count, need.count);
    for (NSUInteger i = 0; i < count; i++) {
        NSInteger a = i < have.count ? have[i].integerValue : 0;
        NSInteger b = i < need.count ? need[i].integerValue : 0;
        if (a != b) return a > b;
    }
    return YES;
}

static BOOL LGHost(void) {
    // Runtime host state is essential: guest processes may also contain LC frameworks.
    Class defaults = NSUserDefaults.class;
    SEL liveProcess = NSSelectorFromString(@"isLiveProcess");
    if (![defaults respondsToSelector:liveProcess] ||
        ![defaults respondsToSelector:NSSelectorFromString(@"lcGuestAppId")]) return NO;
    if (((BOOL (*)(id, SEL))objc_msgSend)(defaults, liveProcess)) return NO;
    if (LGGet(defaults, @"lcGuestAppId") != nil) return NO;
    NSBundle *bundle = LGGet(defaults, @"lcMainBundle");
    if (!LCSupportedHostVersion(bundle)) return NO;
    LGDetectedVersion = bundle.infoDictionary[@"CFBundleShortVersionString"];
    return NSClassFromString(@"LCUtils") != Nil;
}
static NSDictionary *LGPlist(NSURL *url) {
    return LCAppPlist(url, NULL);
}
typedef NS_ENUM(NSInteger, LGEntryState) {
    LGEntryStateOK,
    LGEntryStateHidden,
    LGEntryStateDamaged
};
// Single source of truth for "may this app be shown / launched from the grid".
// Damaged or ambiguous metadata fails closed.
static LGEntryState LGStateFor(NSDictionary *info, NSDictionary *meta, BOOL metaOnDisk) {
    if (!info || (metaOnDisk && !meta)) return LGEntryStateDamaged;
    if ([info[@"isHidden"] boolValue] || [meta[@"isHidden"] boolValue]) return LGEntryStateHidden;
    return LGEntryStateOK;
}
static LGEntryState LGEntryStateFor(NSURL *url, NSDictionary **outMeta) {
    BOOL exists = NO;
    NSDictionary *meta = LCAppPlist([url URLByAppendingPathComponent:@"LCAppInfo.plist"], &exists);
    if (outMeta) *outMeta = meta;
    return LGStateFor(LGPlist([url URLByAppendingPathComponent:@"Info.plist"]), meta, exists);
}

// Version is derived from the dylib's own file name (e.g. LCGridLayout_v4.dylib),
// so the log always names the build that is actually loaded.
static NSString *LGLoadedName(void) {
    Dl_info info;
    if (dladdr((const void *)&LGLoadedName, &info) && info.dli_fname) {
        return [NSString stringWithUTF8String:info.dli_fname].lastPathComponent;
    }
    return @"LCGridLayout";
}

static NSString *LGBackgroundPath(void) {
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *dir = [support URLByAppendingPathComponent:@"LCGridLayout" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir URLByAppendingPathComponent:@"background.jpg"].path;
}

static BOOL LGBackgroundExists(void) {
    return [[NSFileManager defaultManager] fileExistsAtPath:LGBackgroundPath()];
}

static void LGPresentImagePicker(UIViewController<PHPickerViewControllerDelegate> *host) {
    PHPickerConfiguration *config = [[PHPickerConfiguration alloc] init];
    config.filter = [PHPickerFilter imagesFilter];
    config.selectionLimit = 1;
    PHPickerViewController *picker = [[PHPickerViewController alloc] initWithConfiguration:config];
    picker.delegate = host;
    picker.overrideUserInterfaceStyle = host.overrideUserInterfaceStyle;
    [host presentViewController:picker animated:YES completion:nil];
}

static void LGLoadPickedImage(PHPickerViewController *picker, NSArray<PHPickerResult *> *results,
                              void (^completion)(UIImage *, NSString *)) {
    [picker dismissViewControllerAnimated:YES completion:^{
        if (!results.count) return;
        NSItemProvider *provider = results.firstObject.itemProvider;
        if (![provider canLoadObjectOfClass:UIImage.class]) {
            completion(nil, @"请换一张图片重试。");
            return;
        }
        [provider loadObjectOfClass:UIImage.class completionHandler:^(id<NSItemProviderReading> object, NSError *error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                UIImage *image = [object isKindOfClass:UIImage.class] ? (UIImage *)object : nil;
                if (image.size.width > 0 && image.size.height > 0) completion(image, nil);
                else completion(nil, @"图片可能尚未下载完成，请重试或换一张图片。");
            });
        }];
    }];
}

static BOOL LGSaveBackgroundImage(UIImage *image) {
    if (!image) return NO;
    // Cap physical pixels, including Retina images.
    CGFloat maxSide = 2200;
    CGSize size = image.size;
    CGFloat longest = MAX(size.width, size.height);
    if (longest * image.scale > maxSide) {
        CGFloat ratio = maxSide / longest;
        CGSize target = CGSizeMake(MAX(1, round(size.width * ratio)), MAX(1, round(size.height * ratio)));
        UIGraphicsImageRendererFormat *format = UIGraphicsImageRendererFormat.defaultFormat;
        format.scale = 1;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:target format:format];
        image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
            [image drawInRect:CGRectMake(0, 0, target.width, target.height)];
        }];
    }
    NSData *data = UIImageJPEGRepresentation(image, 0.9);
    if (!data) return NO;
    return [data writeToFile:LGBackgroundPath() atomically:YES];
}

@interface LGEntry : NSObject
@property(nonatomic, copy) NSString *originalBundleId;
@property(nonatomic, readonly) NSString *sourceBundleId;
@property(nonatomic, strong) NSURL *url;
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSString *originalName;
@property(nonatomic, copy) NSString *folder;
@property(nonatomic, copy) NSString *bundleId;
@property(nonatomic, copy) NSString *version;
@property(nonatomic, copy) NSString *buildVersion;
@property(nonatomic, copy) NSDictionary *iconMetadata;
@property(nonatomic, copy) NSString *iconRevision;
// LCDataUUID from LCAppInfo.plist — the data container LiveContainer would use
// for this app by default. The native launch route needs it, otherwise it falls
// back to whatever container another app had selected.
@property(nonatomic, copy) NSString *container;
@property(nonatomic) BOOL locked;
@property(nonatomic, copy) NSString *nativeSortID;
@property(nonatomic, strong) NSDate *lastLaunched;
@property(nonatomic, strong) NSDate *installedAt;
@property(nonatomic, copy) NSString *groupID;
@property(nonatomic, copy) NSArray<LGEntry *> *members;
@property(nonatomic) BOOL shared;
@property(nonatomic) BOOL hidden;
@end
@implementation LGEntry
- (NSString *)sourceBundleId { return self.originalBundleId ?: self.bundleId; }
@end

// LC spells this key "Orignal". Missing metadata on a masked app must not
// associate it with the host or with other apps using the same host ID.
static NSString *LGOriginalBundleID(NSDictionary *meta) {
    if (![meta[@"doUseLCBundleId"] boolValue]) return nil;
    id original = meta[@"LCOrignalBundleIdentifier"];
    return [original isKindOfClass:NSString.class] ? original : @"";
}

static NSString *LGAppKey(BOOL shared, NSString *bundleId, NSString *folder) {
    return [NSString stringWithFormat:@"%@:%@:%@", shared ? @"shared" : @"local", bundleId ?: @"", folder];
}
static NSString *LGCustomizationKey(LGEntry *entry) {
    if (entry.groupID.length) return entry.groupID;
    // No absolute sandbox path: it changes after reinstall/signing. Keep local/shared separate.
    return LGAppKey(entry.shared, entry.bundleId, entry.folder);
}
// LC sorts visible and hidden models separately. Stable ties retain scan order.
static NSArray<LGEntry *> *LGSortedEntries(NSArray<LGEntry *> *apps, NSString *mode, NSArray *order) {
    NSMutableDictionary<NSString *, NSNumber *> *rank = [NSMutableDictionary new];
    for (id key in order) if ([key isKindOfClass:NSString.class] && !rank[key]) rank[key] = @(rank.count);
    BOOL manual = [mode isEqual:@"manual"], nativeGrid = [mode isEqual:@"grid"], custom = [mode isEqual:@"custom"];
    BOOL launched = [mode isEqual:@"last_launched"], installed = [mode isEqual:@"installationDate"];
    return [apps sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(LGEntry *a, LGEntry *b) {
        if (a.hidden != b.hidden) return a.hidden ? NSOrderedDescending : NSOrderedAscending;
        if (manual || custom || nativeGrid) {
            NSNumber *x = rank[(manual ? a.folder : a.nativeSortID) ?: @""], *y = rank[(manual ? b.folder : b.nativeSortID) ?: @""];
            if (x && y) return [x compare:y];
            if (x || y) return x ? NSOrderedAscending : NSOrderedDescending;
            if (nativeGrid) return NSOrderedSame;
        } else if (launched || installed) {
            NSDate *x = launched ? a.lastLaunched : a.installedAt;
            NSDate *y = launched ? b.lastLaunched : b.installedAt;
            if (x && y) return [y compare:x];
            if (x || y) return x ? NSOrderedAscending : NSOrderedDescending;
            return NSOrderedSame;
        } else if ([mode isEqual:@"reverse_alphabetical"]) {
            return [(b.originalName ?: b.name) localizedStandardCompare:(a.originalName ?: a.name)];
        } else if (![mode isEqual:@"alphabetical"]) return NSOrderedSame;
        return [(a.originalName ?: a.name) localizedStandardCompare:(b.originalName ?: b.name)];
    }];
}

// Keep the original app keys on their pages. Only the presentation groups them.
static NSArray<NSDictionary *> *LGValidFolders(id stored) {
    NSMutableSet *seen = [NSMutableSet new], *ids = [NSMutableSet new];
    NSMutableArray *result = [NSMutableArray new];
    for (id row in [stored isKindOfClass:NSArray.class] ? stored : @[]) {
        if (![row isKindOfClass:NSDictionary.class]) continue;
        id ident = row[@"id"], name = row[@"name"], keys = row[@"apps"];
        if (![ident isKindOfClass:NSString.class] || ![ident hasPrefix:@"folder:"] || [ident isEqual:LGHiddenGroup] || [ids containsObject:ident] ||
            ![name isKindOfClass:NSString.class] || ![name length] || ![keys isKindOfClass:NSArray.class]) continue;
        NSMutableArray *members = [NSMutableArray new];
        for (id key in keys) {
            if (![key isKindOfClass:NSString.class] || ![key length] || [key hasPrefix:@"folder:"] || [seen containsObject:key]) continue;
            [members addObject:key];
            [seen addObject:key];
        }
        if (!members.count) continue;
        [ids addObject:ident];
        [result addObject:@{@"id":ident, @"name":name, @"apps":members.copy}];
    }
    return result.copy;
}

static NSArray *LGAssignFolder(NSArray *folders, NSString *key, NSString *target, NSString *newName) {
    NSMutableArray *result = [NSMutableArray new];
    if (target && !newName && ![[folders valueForKey:@"id"] containsObject:target]) return folders;
    for (NSDictionary *row in folders) {
        NSMutableArray *keys = [row[@"apps"] mutableCopy];
        [keys removeObject:key];
        if ([row[@"id"] isEqual:target]) [keys addObject:key];
        if (keys.count) [result addObject:@{@"id":row[@"id"], @"name":row[@"name"], @"apps":keys}];
    }
    if (target && newName.length) [result addObject:@{@"id":target, @"name":newName, @"apps":@[key]}];
    return LGValidFolders(result);
}

// Project the LC hidden flag without changing the user's saved memberships.
static NSArray *LGDisplayFolders(NSArray *folders, NSArray<NSString *> *hiddenKeys) {
    if (!hiddenKeys.count) return folders;
    NSSet *hidden = [NSSet setWithArray:hiddenKeys];
    NSMutableArray *groups = [NSMutableArray new];
    for (NSDictionary *row in folders) {
        NSMutableArray *keys = [NSMutableArray new];
        for (NSString *key in row[@"apps"]) if (![hidden containsObject:key]) [keys addObject:key];
        // Keep an empty group as a layout anchor. LGFolderTiles omits it from the UI.
        [groups addObject:@{@"id":row[@"id"], @"name":row[@"name"], @"apps":keys}];
    }
    [groups addObject:@{@"id":LGHiddenGroup, @"name":LGHiddenTitle, @"apps":hiddenKeys}];
    return groups;
}

static NSDictionary<NSString *, LGEntry *> *LGFolderTiles(NSArray *folders, NSArray<LGEntry *> *visible) {
    if (!folders.count || !visible.count) return @{};
    NSMutableDictionary *tiles = [NSMutableDictionary new], *byKey = [NSMutableDictionary new];
    for (LGEntry *app in visible) byKey[LGCustomizationKey(app)] = app;
    for (NSDictionary *group in folders) {
        NSMutableArray *ordered = [NSMutableArray new];
        for (NSString *key in group[@"apps"]) {
            LGEntry *app = byKey[key];
            if (app) [ordered addObject:app];
        }
        if (!ordered.count) continue;
        LGEntry *tile = [LGEntry new];
        tile.groupID = group[@"id"];
        tile.name = group[@"name"];
        tile.members = ordered;
        tiles[tile.groupID] = tile;
    }
    return tiles;
}

// Keep the slots of members omitted by the current visibility filter.
static NSArray *LGReorderMembers(NSArray *saved, NSArray *ordered) {
    NSSet *visible = [NSSet setWithArray:ordered];
    if (visible.count != ordered.count) return nil;
    NSMutableArray *result = saved.mutableCopy;
    NSUInteger next = 0;
    for (NSUInteger i = 0; i < saved.count; i++) {
        if ([visible containsObject:saved[i]]) {
            if (next >= ordered.count) return nil;
            result[i] = ordered[next++];
        }
    }
    return next == ordered.count ? result : nil;
}

static void LGFillPages(NSMutableDictionary *pageEntries, NSArray *spaces, NSArray *entries, NSDictionary *tiles) {
    NSMutableDictionary *byKey = [NSMutableDictionary dictionaryWithCapacity:entries.count];
    for (LGEntry *entry in entries) byKey[LGCustomizationKey(entry)] = entry;
    for (LGEntry *tile in tiles.allValues) {
        for (LGEntry *member in tile.members) [byKey removeObjectForKey:LGCustomizationKey(member)];
        byKey[tile.groupID] = tile;
    }
    for (NSDictionary *space in spaces) {
        NSMutableArray *items = [NSMutableArray new];
        for (NSString *key in space[@"apps"]) {
            LGEntry *item = byKey[key];
            if (item) [items addObject:item];
        }
        pageEntries[space[@"id"]] = items;
    }
}

// Reorder only known, visible LC slots. Preserve other instances and stale entries.
static NSArray *LGNativeOrderForPages(NSArray *saved, NSArray *spaces, NSDictionary *pages) {
    if (!saved.count) return nil;
    NSSet *known = [NSSet setWithArray:saved];
    if (known.count != saved.count) return nil;
    NSMutableArray *order = [NSMutableArray new];
    for (NSDictionary *space in spaces) {
        for (LGEntry *item in pages[space[@"id"]]) {
            for (LGEntry *app in item.members ?: @[item]) {
                if (!app.hidden && app.nativeSortID.length && [known containsObject:app.nativeSortID])
                    [order addObject:app.nativeSortID];
            }
        }
    }
    return LGReorderMembers(saved, order);
}

static NSArray *LGGridSearch(NSArray<LGEntry *> *entries, NSString *query) {
    if (!query.length) return entries;
    NSMutableArray *matches = [NSMutableArray new];
    for (LGEntry *entry in entries) {
        if (entry.hidden) continue;
        if ([entry.name localizedCaseInsensitiveContainsString:query] ||
            (entry.originalName != entry.name && [entry.originalName localizedCaseInsensitiveContainsString:query]))
            [matches addObject:entry];
    }
    return matches;
}

// Small edits keep existing UIKit cells. Bound diff work on large inventories.
static NSOrderedCollectionDifference *LGGridDifference(NSArray *old, NSArray *next) {
    if (labs((long)next.count - (long)old.count) > 8) return nil;
    NSMutableArray *before = [NSMutableArray new], *after = [NSMutableArray new];
    for (LGEntry *item in old) [before addObject:LGCustomizationKey(item)];
    for (LGEntry *item in next) [after addObject:LGCustomizationKey(item)];
    if (after.count > 512 && ![after isEqual:before]) return nil;
    NSOrderedCollectionDifference *diff = [after differenceFromArray:before];
    return (diff.insertions.count + diff.removals.count <= 8) ? diff : nil;
}

static NSUserDefaults *LGHostPreferences(void) {
    NSUserDefaults *store = LGGet(NSUserDefaults.class, @"lcUserDefaults");
    return [store isKindOfClass:NSUserDefaults.class] && !LGHost() ? store : NSUserDefaults.standardUserDefaults;
}
static NSDictionary *LGHostCustomizations(void) {
    return [LGHostPreferences() dictionaryForKey:LGCustomizations];
}
NSArray<NSDictionary *> *LGBlockingFolders(NSArray<NSString *> *hiddenKeys) {
    NSUserDefaults *store = LGHostPreferences();
    return LGDisplayFolders(LGValidFolders([store arrayForKey:LGFolders]), hiddenKeys);
}

// LC can create an idle, visible bar at zero before its first SwiftUI update.
typedef NS_ENUM(NSInteger, LGImportState) { LGImportIdle, LGImportVisible, LGImportFinished };
static LGImportState LGImportTransition(BOOL active, BOOL visible, float progress, BOOL wasHidden,
                                        BOOL timedOut) {
    if (visible && isfinite(progress) && progress >= 0 && progress <= 1 &&
        (active || wasHidden || progress > 0) && !timedOut) return LGImportVisible;
    return active ? LGImportFinished : LGImportIdle;
}

// LCAppListView.installIpaFile uses a discrete 100-unit parent, with an
// 80-unit extraction child followed by an optional 20-unit signing child.
static BOOL LGImportRoot(int64_t total, int64_t childTotal, int64_t units, int64_t completed) {
    return units == 80 && total == 100 && childTotal == 100 && completed == 0;
}

static BOOL LGImportAlive(BOOL cancelled, BOOL finished, BOOL sawBar, BOOL visible,
                          CFTimeInterval elapsed, CFTimeInterval stalled, CFTimeInterval missing) {
    if (cancelled || elapsed >= 600 || stalled >= 120) return NO;
    if (elapsed < 0.55) return YES;
    if (finished && stalled >= 0.45) return NO;
    return !(sawBar && !visible && missing >= 0.65);
}

static BOOL LGEditLayoutTitle(NSString *title, NSString *localized) {
    return title.length && ([title isEqual:localized] || [title isEqual:@"lc.appList.editLayout"] ||
        [title isEqual:@"编辑布局"] || [title isEqual:@"編輯佈局"] || [title isEqual:@"Edit Layout"]);
}

static BOOL LGNativeAppPageName(NSString *name) {
    return [name isEqual:@"LCAppListViewController"] || [name hasSuffix:@".LCAppListViewController"];
}

static BOOL LGMatchesAppPage(NSString *title, NSString *appTitle, BOOL presented, BOOL selectedTab) {
    if (presented || !selectedTab) return NO;
    return !title.length || [title isEqual:appTitle];
}

static BOOL LGCustomSortTitle(NSString *title, NSString *localized) {
    return title.length && ([title isEqual:localized] || [@[@"自订", @"自訂", @"自定义", @"自定義", @"Custom"] containsObject:title]);
}

static BOOL LGCustomSortSheet(NSString *type, NSString *title, NSString *localized, BOOL custom, BOOL editorControls, BOOL navigationTitle) {
    if ([type containsString:@"LCCustomSortView"]) return YES;
    return custom && (editorControls || navigationTitle) && LGCustomSortTitle(title, localized);
}

static NSArray *LGChangedSlots(NSArray *before, NSArray *after) {
    if (before.count != after.count) return nil;
    NSMutableArray *changed = [NSMutableArray new];
    for (NSUInteger i = 0; i < after.count; i++)
        if (before[i] != after[i]) [changed addObject:@(i)];
    return changed;
}

static NSString *LGTitle(void);
static NSUserDefaults *LGSortStore(void) {
    NSUserDefaults *store = LGGet(NSClassFromString(@"LCUtils"), @"appGroupUserDefault");
    if (![store isKindOfClass:NSUserDefaults.class]) store = LGAppGroupDefaults();
    return store ?: NSUserDefaults.standardUserDefaults;
}

static NSArray<NSString *> *LGAutomaticSortModes(void) {
    return @[@"default", @"alphabetical", @"reverse_alphabetical", @"last_launched", @"installationDate"];
}

static NSString *LGValidatedSort(NSString *mode) {
    return [mode isEqual:@"custom"] || (mode.length && [LGAutomaticSortModes() containsObject:mode]) ? mode : @"default";
}

// LCPlus manual pages take precedence. Only read LC's own grid order.
static NSDictionary *LGGridSort(NSUserDefaults *host, NSUserDefaults *local) {
    NSString *mode = LGValidatedSort([host stringForKey:@"LCAppSortType"]);
    if (![mode isEqual:@"custom"]) {
        NSArray *order = [mode isEqual:@"default"] ? [host arrayForKey:@"LCAppGridOrder"] : nil;
        if ([mode isEqual:@"default"] && [[host stringForKey:@"LCAppListLayout"] isEqual:@"list"]) {
            NSString *list = [host stringForKey:@"LCAppListSortOrder"];
            if ([list isEqual:@"reverseAlphabetical"]) mode = @"reverse_alphabetical";
            else if ([list isEqual:@"lastLaunched"]) mode = @"last_launched";
            else if ([list isEqual:@"installationDate"] || [list isEqual:@"alphabetical"]) mode = list;
        }
        if (order && [mode isEqual:@"default"])
            return @{@"mode":@"grid", @"order":order};
        return @{@"mode":mode, @"order":@[]};
    }
    return @{@"mode":@"manual", @"order":[local arrayForKey:LGOrder] ?: @[]};
}

static BOOL LGHasLayout(NSUserDefaults *local) {
    if ([local arrayForKey:LGOrder].count) return YES;
    for (id page in [local arrayForKey:LGSpaces])
        if ([page isKindOfClass:NSDictionary.class] && [page[@"apps"] isKindOfClass:NSArray.class] && [page[@"apps"] count]) return YES;
    return NO;
}

static void LGSeedLayout(NSUserDefaults *local, NSArray<LGEntry *> *entries) {
    if (!entries.count || LGHasLayout(local)) return;
    NSMutableArray *keys = [NSMutableArray new];
    for (LGEntry *entry in entries) [keys addObject:LGCustomizationKey(entry)];
    [local setObject:@[@{@"id":LGHomeSpace, @"apps":keys}] forKey:LGSpaces];
    [local setObject:[entries valueForKey:@"folder"] forKey:LGOrder];
}

static NSDictionary *LGSortPreferences(void) {
    return LGGridSort(LGSortStore(), NSUserDefaults.standardUserDefaults);
}

static void LGChooseSort(NSString *mode) {
    NSUserDefaults *host = LGSortStore();
    if (![[host stringForKey:@"LCAppSortType"] isEqual:mode])
        [host setObject:LGValidatedSort(mode) forKey:@"LCAppSortType"];
    LGNotifyPreferencesDidChange(@"sort");
}

static NSSet *LGReferencedIcons(NSDictionary *customizations) {
    NSMutableSet *icons = [NSMutableSet new];
    if (![customizations isKindOfClass:NSDictionary.class]) return icons;
    for (id row in customizations.allValues) {
        id name = [row isKindOfClass:NSDictionary.class] ? row[@"icon"] : nil;
        if ([name isKindOfClass:NSString.class]) [icons addObject:name];
    }
    return icons;
}

static void LGPruneOrphanedCustomizations(NSDictionary *byKey) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSDictionary *saved = [defaults dictionaryForKey:LGCustomizations];
    NSMutableDictionary *remaining = nil;
    for (NSString *key in saved) {
        if (byKey[key]) continue;
        // Missing metadata or a temporarily inaccessible shared root is not an uninstall.
        NSString *folder = [key componentsSeparatedByString:@":"].lastObject;
        if (![folder.pathExtension isEqual:@"app"] || ![folder isEqual:folder.lastPathComponent]) continue;
        NSURL *root = nil;
        if ([key hasPrefix:@"shared:"]) root = LCSharedAppsRoot();
        else if ([key hasPrefix:@"local:"]) root = [[NSFileManager.defaultManager
            URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject URLByAppendingPathComponent:@"Applications"];
        if (!root || ![NSFileManager.defaultManager isReadableFileAtPath:root.path]) continue;
        struct stat st;
        if (lstat([root URLByAppendingPathComponent:folder].fileSystemRepresentation, &st) == 0 || errno != ENOENT) continue;
        if (!remaining) remaining = saved.mutableCopy;
        [remaining removeObjectForKey:key];
    }
    if (remaining) [defaults setObject:remaining forKey:LGCustomizations];
    static BOOL scanned;
    if (scanned && !remaining) return;
    scanned = YES;
    NSSet *icons = LGReferencedIcons(remaining ?: saved);
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *dir = [support URLByAppendingPathComponent:@"LCGridLayout/Icons" isDirectory:YES];
    for (NSURL *url in [NSFileManager.defaultManager contentsOfDirectoryAtURL:dir includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:nil] ?: @[]) {
        if ([url.pathExtension.lowercaseString isEqual:@"png"] && ![icons containsObject:url.lastPathComponent])
            [NSFileManager.defaultManager removeItemAtURL:url error:nil];
    }
}

static NSDictionary *LGCustomization(LGEntry *entry) {
    id value = [NSUserDefaults.standardUserDefaults dictionaryForKey:LGCustomizations][LGCustomizationKey(entry)];
    return [value isKindOfClass:NSDictionary.class] ? value : @{};
}
static void LGSaveCustomization(LGEntry *entry, NSDictionary *value) {
    NSMutableDictionary *all = [[NSUserDefaults.standardUserDefaults dictionaryForKey:LGCustomizations] mutableCopy] ?: [NSMutableDictionary new];
    if (value.count) all[LGCustomizationKey(entry)] = value;
    else [all removeObjectForKey:LGCustomizationKey(entry)];
    [NSUserDefaults.standardUserDefaults setObject:all forKey:LGCustomizations];
}
static NSURL *LGIconURLUnderSupport(NSURL *support, id filename) {
    // Only plugin-owned, flat PNG filenames may resolve under Icons/.
    if (![filename isKindOfClass:NSString.class] || ![filename length] ||
        ![filename isEqualToString:[filename lastPathComponent]] || ![[filename pathExtension] isEqualToString:@"png"]) return nil;
    return [[support URLByAppendingPathComponent:@"LCGridLayout/Icons" isDirectory:YES] URLByAppendingPathComponent:filename];
}
static NSURL *LGCustomIconURL(id filename) {
    if (!filename) return nil;
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    return LGIconURLUnderSupport(support, filename);
}
static void LGRemoveCustomIcon(id filename) {
    NSURL *url = LGCustomIconURL(filename);
    if (!url || ![NSFileManager.defaultManager fileExistsAtPath:url.path]) return;
    NSError *error = nil;
    if (![NSFileManager.defaultManager removeItemAtURL:url error:&error]) LGLog(@"Unable to remove an obsolete custom icon");
}

static BOOL LGValidCustomName(id name) {
    if (![name isKindOfClass:NSString.class] || ![name length] || [name length] > 80) return NO;
    // LC also passes displayName to JIT-provider URLs, some without escaping it.
    return [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location == NSNotFound &&
           [name rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"&#%?="]].location == NSNotFound;
}
static NSString *LGNativeCustomizationKey(NSString *path, NSString *bundleId) {
    NSString *parent = path.stringByDeletingLastPathComponent;
    BOOL shared = [parent hasSuffix:@"/LiveContainer/Applications"];
    if (!shared && ![parent hasSuffix:@"/Documents/Applications"]) return nil;
    if (![path.pathExtension isEqualToString:@"app"]) return nil;
    return LGAppKey(shared, bundleId, path.lastPathComponent);
}
static NSDictionary *LGNativeCustomization(id appInfo) {
    NSDictionary *all = [NSUserDefaults.standardUserDefaults dictionaryForKey:LGCustomizations];
    if (!all.count) return nil;
    NSString *path = LGGet(appInfo, @"bundlePath");
    if (![path isKindOfClass:NSString.class]) return nil;
    NSString *candidate = LGNativeCustomizationKey(path, @"");
    if (!candidate) return nil; // Excludes the built-in SideStore and installation staging folders.
    static char identityKey;
    NSDictionary *identity = objc_getAssociatedObject(appInfo, &identityKey);
    if (![identity[@"path"] isEqualToString:path]) {
        // Only customized folders need a disk read. LC's bundleIdentifier getter
        // can differ from Info.plist when "Use LC Bundle ID" is enabled.
        NSString *scope = [[candidate componentsSeparatedByString:@":"] firstObject];
        BOOL customized = NO;
        for (id key in all) {
            if ([key isKindOfClass:NSString.class] && [key hasPrefix:[scope stringByAppendingString:@":"]] &&
                [key hasSuffix:[@":" stringByAppendingString:path.lastPathComponent]]) { customized = YES; break; }
        }
        if (!customized) return nil;
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"Info.plist"]];
        if (!info) return nil;
        NSString *key = LGNativeCustomizationKey(path, info[@"CFBundleIdentifier"]);
        identity = @{@"path":path, @"key":key};
        objc_setAssociatedObject(appInfo, &identityKey, identity, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    id value = all[identity[@"key"]];
    return [value isKindOfClass:NSDictionary.class] ? value : nil;
}
static BOOL LGNativeHooksInstalled;
static NSCache *LGNativeIcons;
static id (*LGOriginalDisplayName)(id, SEL);
static id (*LGOriginalNativeIcon)(id, SEL, BOOL);
static id LGNativeDisplayName(id object, SEL selector) {
    id name = LGNativeCustomization(object)[@"name"];
    return LGValidCustomName(name) ? name : LGOriginalDisplayName(object, selector);
}
static id LGNativeIcon(id object, SEL selector, BOOL dark) {
    id filename = LGNativeCustomization(object)[@"icon"];
    NSURL *url = LGCustomIconURL(filename);
    static char colorKey;
    id old = objc_getAssociatedObject(object, &colorKey);
    if ((old || url) && ![old isEqual:filename]) {
        // Keep LC's dynamic banner colors in sync without deleting its original icon cache.
        for (NSString *name in @[@"setCachedColor:", @"setCachedColorDark:"]) {
            SEL setter = NSSelectorFromString(name);
            if ([object respondsToSelector:setter]) ((void (*)(id, SEL, id))objc_msgSend)(object, setter, nil);
        }
        objc_setAssociatedObject(object, &colorKey, url ? filename : nil, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
    if (url) {
        id image = [LGNativeIcons objectForKey:filename];
        if (!image) {
            image = [UIImage imageWithContentsOfFile:url.path];
            if (!image) LGLog(@"Native custom icon missing/invalid; using original");
            [LGNativeIcons setObject:image ?: NSNull.null forKey:filename cost:1024 * 1024];
        }
        if ([image isKindOfClass:UIImage.class]) return image;
    }
    return LGOriginalNativeIcon(object, selector, dark);
}
static BOOL LGNativeMethodMatches(Method method, BOOL takesBool) {
    if (!method || method_getNumberOfArguments(method) != (takesBool ? 3 : 2)) return NO;
    char type[16] = {0};
    method_getReturnType(method, type, sizeof(type));
    if (type[0] != '@') return NO;
    if (takesBool) {
        method_getArgumentType(method, 2, type, sizeof(type));
        if (strcmp(type, @encode(BOOL)) != 0) return NO;
    }
    return YES;
}
static void LGInstallNativeCustomizationHooks(void) {
    if (LGNativeHooksInstalled) return;
    Class cls = NSClassFromString(@"LCAppInfo");
    Method name = class_getInstanceMethod(cls, NSSelectorFromString(@"displayName"));
    Method icon = class_getInstanceMethod(cls, NSSelectorFromString(@"iconIsDarkIcon:"));
    if (!LGNativeMethodMatches(name, NO) || !LGNativeMethodMatches(icon, YES) ||
        !LGNativeMethodMatches(class_getInstanceMethod(cls, NSSelectorFromString(@"bundlePath")), NO)) return;
    LGNativeIcons = [NSCache new];
    LGNativeIcons.countLimit = 32;
    LGNativeIcons.totalCostLimit = 32 * 1024 * 1024;
    LGOriginalDisplayName = (void *)method_setImplementation(name, (IMP)LGNativeDisplayName);
    LGOriginalNativeIcon = (void *)method_setImplementation(icon, (IMP)LGNativeIcon);
    LGNativeHooksInstalled = YES;
}

// Space records are immutable snapshots: a cancelled drag can restore the exact
// arrangement. Hidden apps are included in knownKeys, so locking never erases pages.
static NSUInteger LGSpaceIndex(NSArray<NSDictionary *> *spaces, NSString *spaceID) {
    return [spaces indexOfObjectPassingTest:^BOOL(NSDictionary *space, NSUInteger index, BOOL *stop) {
        return [space[@"id"] isEqual:spaceID];
    }];
}
static NSUInteger LGSpaceContainingApp(NSArray<NSDictionary *> *spaces, NSString *key) {
    if (!key.length) return NSNotFound;
    return [spaces indexOfObjectPassingTest:^BOOL(NSDictionary *space, NSUInteger index, BOOL *stop) {
        return [space[@"apps"] containsObject:key];
    }];
}
static NSArray<NSDictionary *> *LGNormalizeSpaces(id saved, NSArray<NSString *> *knownKeys) {
    // Missing apps may be mid-update. Only confirmed uninstalls remove saved placement.
    NSMutableSet *seenApps = [NSMutableSet new], *seenPages = [NSMutableSet new];
    NSMutableArray *pages = [NSMutableArray new];
    for (id value in [saved isKindOfClass:NSArray.class] ? saved : @[]) {
        if (![value isKindOfClass:NSDictionary.class]) continue;
        id pageID = value[@"id"], items = value[@"apps"];
        if (![pageID isKindOfClass:NSString.class] || ![pageID length] || [pageID isEqual:@"search"] || [seenPages containsObject:pageID]) continue;
        [seenPages addObject:pageID];
        NSMutableArray *apps = [NSMutableArray new];
        for (id key in [items isKindOfClass:NSArray.class] ? items : @[]) {
            if (![key isKindOfClass:NSString.class] || [seenApps containsObject:key]) continue;
            [apps addObject:key]; [seenApps addObject:key];
        }
        if (apps.count || [pageID isEqual:LGHomeSpace]) [pages addObject:@{@"id":pageID, @"apps":[apps copy]}];
    }
    NSUInteger home = LGSpaceIndex(pages, LGHomeSpace);
    if (home == NSNotFound) {
        home = 0;
        [pages insertObject:@{@"id":LGHomeSpace, @"apps":@[]} atIndex:home];
    }
    NSMutableArray *homeApps = [pages[home][@"apps"] mutableCopy];
    NSMutableArray *bounded = [NSMutableArray new];
    for (NSUInteger i = 0; i < pages.count; i++) {
        if ((i < home && home-i > 2) || (i > home && i-home > 2)) [homeApps addObjectsFromArray:pages[i][@"apps"]];
        else [bounded addObject:pages[i]];
    }
    for (NSString *key in knownKeys) {
        if (![seenApps containsObject:key]) { [homeApps addObject:key]; [seenApps addObject:key]; }
    }
    home = MIN(home, 2);
    bounded[home] = @{@"id":LGHomeSpace, @"apps":[homeApps copy]};
    return [bounded copy];
}
// Manual pages arrive normalized. Keep their positions unless a folder was added or dissolved.
static NSArray *LGGridPages(NSArray *saved, NSArray *folders, NSArray<LGEntry *> *nativeOrder) {
    NSSet *ids = [NSSet setWithArray:[folders valueForKey:@"id"]];
    NSMutableSet *missing = ids.mutableCopy;
    BOOL stale = NO;
    for (NSDictionary *page in nativeOrder ? nil : saved) {
        for (NSString *key in page[@"apps"]) {
            if (![key hasPrefix:@"folder:"]) continue;
            if ([ids containsObject:key]) [missing removeObject:key];
            else stale = YES;
        }
    }
    if (!nativeOrder && !stale && !missing.count) return saved;
    NSMutableDictionary *owners = [NSMutableDictionary new];
    for (NSDictionary *group in folders) {
        if (![missing containsObject:group[@"id"]]) continue;
        for (NSString *key in group[@"apps"]) owners[key] = group[@"id"];
    }
    if (nativeOrder) {
        NSMutableOrderedSet *order = [NSMutableOrderedSet new];
        for (LGEntry *app in nativeOrder) {
            NSString *key = LGCustomizationKey(app);
            [order addObject:owners[key] ?: key];
        }
        return @[@{@"id":LGHomeSpace, @"apps":order.array}];
    }
    NSMutableArray *pages = [NSMutableArray new];
    for (NSDictionary *page in saved) {
        NSMutableArray *raw = [NSMutableArray new];
        for (NSString *key in page[@"apps"]) {
            if ([key hasPrefix:@"folder:"] && ![ids containsObject:key]) continue;
            NSString *owner = owners[key];
            if (owner && [missing containsObject:owner]) {
                [raw addObject:owner];
                [missing removeObject:owner];
            }
            [raw addObject:key];
        }
        if (raw.count || [page[@"id"] isEqual:LGHomeSpace])
            [pages addObject:@{@"id":page[@"id"], @"apps":raw.copy}];
    }
    return pages.copy;
}

static NSArray<NSDictionary *> *LGMoveSpaceApp(NSArray<NSDictionary *> *spaces, NSString *key, NSString *destinationID, NSUInteger index) {
    if (LGSpaceIndex(spaces, destinationID) == NSNotFound || LGSpaceContainingApp(spaces, key) == NSNotFound) return spaces;
    NSMutableArray *result = [NSMutableArray new];
    for (NSDictionary *space in spaces) {
        NSMutableArray *apps = [space[@"apps"] mutableCopy];
        [apps removeObject:key];
        if ([space[@"id"] isEqual:destinationID]) [apps insertObject:key atIndex:MIN(index, apps.count)];
        [result addObject:@{@"id":space[@"id"], @"apps":[apps copy]}];
    }
    return [result copy]; // Empty pages survive until the drag commits or cancels.
}
static BOOL LGCanExtendSpace(NSArray<NSDictionary *> *spaces, NSInteger direction) {
    NSUInteger home = LGSpaceIndex(spaces, LGHomeSpace);
    if (home == NSNotFound) return NO;
    return direction == -1 ? home < 2 : (direction == 1 && spaces.count-home-1 < 2);
}
static NSArray<NSDictionary *> *LGTransferSpaceApp(NSArray<NSDictionary *> *spaces, NSString *key, NSString *sourceID, NSInteger direction, NSString *newPageID) {
    NSUInteger current = LGSpaceIndex(spaces, sourceID);
    if ((direction != -1 && direction != 1) || current == NSNotFound || LGSpaceContainingApp(spaces, key) != current) return spaces;
    NSInteger destination = (NSInteger)current + direction;
    if (destination < 0 || destination >= (NSInteger)spaces.count) {
        if (!LGCanExtendSpace(spaces, direction) || !newPageID.length || [newPageID isEqual:@"search"] || LGSpaceIndex(spaces, newPageID) != NSNotFound) return spaces;
        NSMutableArray *pages = [spaces mutableCopy];
        NSDictionary *page = @{@"id":newPageID, @"apps":@[]};
        if (direction < 0) { [pages insertObject:page atIndex:0]; destination = 0; }
        else { [pages addObject:page]; destination = pages.count-1; }
        spaces = pages;
    }
    NSDictionary *target = spaces[destination];
    return LGMoveSpaceApp(spaces, key, target[@"id"], [target[@"apps"] count]);
}
static NSInteger LGDragEdge(CGFloat x, CGFloat y, CGFloat width, CGFloat height) {
    if (width < 100 || y < 0 || y > height || x < -24 || x > width+24) return 0;
    return x < 28 ? -1 : (x > width-28 ? 1 : 0);
}

static NSUInteger LGCountHidden, LGCountAmbiguous, LGCountDamaged;
static NSDictionary *LGIconMetadata(NSDictionary *info);

static NSArray<LGEntry *> *LGReadApps(void) {
    LGCountHidden = LGCountAmbiguous = LGCountDamaged = 0;
    NSURL *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
    NSArray<NSURL *> *roots = LCAppsRoots(docs);
    NSArray<LCInstalledAppRecord *> *records = LCEnumerateInstalledApps(roots, NULL);
    NSMutableArray<LGEntry *> *result = [NSMutableArray new];

    NSDictionary *customizations = [NSUserDefaults.standardUserDefaults dictionaryForKey:LGCustomizations];
    for (LCInstalledAppRecord *record in records) {
        NSDictionary *info = record.info;
        NSDictionary *meta = record.metadata;
        LGEntryState state = LGStateFor(info, meta, record.metadataExists);
        if (state == LGEntryStateDamaged) { LGCountDamaged++; continue; }
        if (state == LGEntryStateHidden) LGCountHidden++;
        if (record.ambiguous) { LGCountAmbiguous++; continue; }
        LGEntry *entry = [LGEntry new];
        entry.url = record.url;
        entry.folder = record.folderName;
        entry.bundleId = info[@"CFBundleIdentifier"];
        entry.originalBundleId = LGOriginalBundleID(meta);
        NSString *nativeID = entry.sourceBundleId;
        entry.nativeSortID = [NSString stringWithFormat:@"%@:%@", nativeID.length ? nativeID : @"Unknown", entry.folder];
        if ([meta[@"lastLaunched"] isKindOfClass:NSDate.class]) entry.lastLaunched = meta[@"lastLaunched"];
        if ([meta[@"installationDate"] isKindOfClass:NSDate.class]) entry.installedAt = meta[@"installationDate"];
        entry.version = [info[@"CFBundleShortVersionString"] isKindOfClass:NSString.class] ? info[@"CFBundleShortVersionString"] : (([info[@"CFBundleVersion"] isKindOfClass:NSString.class]) ? info[@"CFBundleVersion"] : @"");
        entry.buildVersion = [info[@"CFBundleVersion"] isKindOfClass:NSString.class] ? info[@"CFBundleVersion"] : @"";
        entry.iconMetadata = LGIconMetadata(info);
        entry.shared = record.shared;
        entry.hidden = (state == LGEntryStateHidden);
        entry.locked = [meta[@"isLocked"] boolValue];
        entry.container = LCAppContainer(meta);
        entry.name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"] ?: info[@"CFBundleExecutable"] ?: entry.folder.stringByDeletingPathExtension;
        if (![entry.name isKindOfClass:NSString.class]) entry.name = entry.folder;
        entry.originalName = entry.name;
        id custom = customizations[LGCustomizationKey(entry)];
        id customName = [custom isKindOfClass:NSDictionary.class] ? custom[@"name"] : nil;
        if ([customName isKindOfClass:NSString.class] && [customName length]) entry.name = customName;
        [result addObject:entry];
    }
    return result;
}


#pragma mark - AltStore / SideStore 应用源与版本检测

static BOOL LGSourceHasUpdateForEntry(LGSourceApp *source, LGEntry *installed) {
    if (!source || !installed) return NO;
    if (!installed.version.length) return YES;
    NSComparisonResult result = LGCompareVersions(source.latestVersion.version, installed.version);
    if (result != NSOrderedSame) return result == NSOrderedDescending;
    if (source.latestVersion.buildVersion.length && installed.buildVersion.length) {
        return LGCompareVersions(source.latestVersion.buildVersion, installed.buildVersion) == NSOrderedDescending;
    }
    return NO;
}

static NSDictionary *LGInstalledBySourceID(NSArray<LGEntry *> *entries, BOOL unlocked) {
    NSMutableDictionary<NSString *, LGEntry *> *map = [NSMutableDictionary dictionary];
    for (LGEntry *entry in entries) {
        if (entry.hidden && !unlocked) continue;
        NSString *identifier = entry.sourceBundleId;
        if (!identifier.length) continue;
        LGEntry *existing = map[identifier];
        // A source has one row. Show it whenever any visible copy needs an update.
        NSComparisonResult version = LGCompareVersions(entry.version, existing.version);
        if (!existing || version == NSOrderedAscending ||
            (version == NSOrderedSame && entry.buildVersion.length && (!existing.buildVersion.length ||
             LGCompareVersions(entry.buildVersion, existing.buildVersion) == NSOrderedAscending))) {
            map[identifier] = entry;
        }
    }
    return map;
}

static NSString *LGReleaseVersion(id tag) {
    if (![tag isKindOfClass:NSString.class]) return nil;
    NSString *version = [tag hasPrefix:@"v"] ? [tag substringFromIndex:1] : tag;
    NSArray *parts = [version componentsSeparatedByString:@"."];
    if (parts.count != 3) return nil;
    for (NSString *part in parts)
        if (!part.length || [part rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location != NSNotFound) return nil;
    return version;
}

static NSArray *LGIgnoredRows(NSArray *identifiers, NSDictionary *sources, NSSet *locked) {
    NSMutableArray *rows = [NSMutableArray new];
    for (NSString *identifier in identifiers) {
        if ([locked containsObject:identifier]) continue;
        LGSourceApp *app = sources[identifier];
        if (!app) {
            // Keep the preference removable even after a source disappears.
            app = [LGSourceApp new];
            app.bundleId = identifier;
            app.name = identifier;
        }
        [rows addObject:app];
    }
    return rows;
}

// The source manager already sorts by name. Build the store sections once per snapshot.
static NSArray *LGSourceRows(NSArray<LGSourceApp *> *apps, NSDictionary *installed,
                             NSSet *ignored, NSArray **updates, NSDictionary **categories) {
    NSMutableArray *newer = [NSMutableArray new], *available = categories ? [NSMutableArray new] : nil, *current = categories ? [NSMutableArray new] : nil;
    for (LGSourceApp *app in apps) {
        LGEntry *entry = installed[app.bundleId];
        if (!entry) [available addObject:app];
        else if (![ignored containsObject:app.bundleId] && LGSourceHasUpdateForEntry(app, entry)) [newer addObject:app];
        else [current addObject:app];
    }
    *updates = [newer copy];
    if (!categories) return nil;
    [newer addObjectsFromArray:available];
    [newer addObjectsFromArray:current];
    NSArray *rows = newer;
    NSMutableDictionary *groups = [NSMutableDictionary new], *names = [NSMutableDictionary new];
    for (LGSourceApp *app in rows) {
        for (NSString *label in app.categories) {
            NSString *key = label.lowercaseString;
            NSString *name = names[key];
            if (!name) {
                names[key] = name = label;
                groups[name] = [NSMutableArray new];
            }
            [groups[name] addObject:app];
        }
    }
    *categories = groups;
    return rows;
}

static BOOL LGStoreReleaseMatches(LGSourceApp *shown, LGSourceApp *current) {
    LGSourceVersion *a = shown.latestVersion, *b = current.latestVersion;
    return [a.downloadURL isEqual:b.downloadURL] &&
        LGCompareRelease(a.version, a.buildVersion, b.version, b.buildVersion) == NSOrderedSame;
}

static NSArray *LGSearchApps(NSArray *apps, NSString *query) {
    if (!query.length) return apps;
    return [apps filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(LGSourceApp *app, NSDictionary *bindings) {
        if ([app.name localizedCaseInsensitiveContainsString:query] ||
            [app.bundleId localizedCaseInsensitiveContainsString:query] ||
            [app.developerName localizedCaseInsensitiveContainsString:query] ||
            [app.sourceName localizedCaseInsensitiveContainsString:query]) return YES;
        for (NSString *tag in app.categories)
            if ([tag localizedCaseInsensitiveContainsString:query]) return YES;
        return NO;
    }]];
}

// A bundle ID alone cannot identify one of several installed copies.
static NSString *LGInstallIconKey(NSString *bundle, NSArray<LGEntry *> *entries, LGEntry *selected) {
    if (!bundle.length) return nil;
    NSString *key = nil;
    for (LGEntry *entry in entries) {
        if (![entry.sourceBundleId isEqual:bundle]) continue;
        if (selected) {
            if ([LGCustomizationKey(entry) isEqual:LGCustomizationKey(selected)]) return LGCustomizationKey(entry);
            continue;
        }
        if (key) return nil;
        key = LGCustomizationKey(entry);
    }
    return key;
}

static NSArray *LGNewestFirst(NSArray *apps) {
    return [apps sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(LGSourceApp *a, LGSourceApp *b) {
        return [(b.latestVersion.published ?: NSDate.distantPast) compare:(a.latestVersion.published ?: NSDate.distantPast)];
    }];
}

static BOOL LGMatchesRelease(LGSourceApp *target, NSString *identifier, NSString *version, NSString *build) {
    if (![identifier isKindOfClass:NSString.class] || ![identifier isEqual:target.bundleId] ||
        ![version isKindOfClass:NSString.class] || !version.length) return NO;
    LGSourceVersion *release = target.latestVersion;
    NSComparisonResult order = LGCompareVersions(version, release.version);
    if (order != NSOrderedSame) return order == NSOrderedDescending;
    if (!release.buildVersion.length) return YES;
    return [build isKindOfClass:NSString.class] && build.length &&
        LGCompareVersions(build, release.buildVersion) != NSOrderedAscending;
}

static BOOL LGInstalledReleaseFound(LGSourceApp *target, NSArray<LGEntry *> *entries) {
    for (LGEntry *entry in entries)
        if (LGMatchesRelease(target, entry.sourceBundleId, entry.version, entry.buildVersion)) return YES;
    return NO;
}

static BOOL LGReleaseOnDisk(LGSourceApp *target, NSArray<NSURL *> *roots) {
    for (NSURL *root in roots) {
        for (NSURL *url in [NSFileManager.defaultManager contentsOfDirectoryAtURL:root includingPropertiesForKeys:nil
            options:NSDirectoryEnumerationSkipsHiddenFiles error:nil]) {
            if (![url.pathExtension isEqual:@"app"]) continue;
            NSDictionary *info = LCAppPlist([url URLByAppendingPathComponent:@"Info.plist"], NULL);
            if (!info) continue;
            NSDictionary *meta = LCAppPlist([url URLByAppendingPathComponent:@"LCAppInfo.plist"], NULL);
            NSString *identifier = LGOriginalBundleID(meta) ?: info[@"CFBundleIdentifier"];
            if (LGMatchesRelease(target, identifier, info[@"CFBundleShortVersionString"] ?: info[@"CFBundleVersion"],
                                 info[@"CFBundleVersion"])) return YES;
        }
    }
    return NO;
}

// A move within a volume preserves this identifier even if LC renames the app.
static NSURL *LGImportBundle(NSArray<NSURL *> *roots, id identifier) {
    NSURL *candidate = nil;
    for (NSURL *root in roots) {
        for (NSURL *file in [NSFileManager.defaultManager contentsOfDirectoryAtURL:root
            includingPropertiesForKeys:@[NSURLFileResourceIdentifierKey, NSURLIsDirectoryKey, NSURLIsSymbolicLinkKey]
            options:NSDirectoryEnumerationSkipsHiddenFiles error:nil]) {
            if (![file.pathExtension isEqual:@"app"]) continue;
            NSDictionary *attrs = [file resourceValuesForKeys:@[NSURLIsDirectoryKey, NSURLIsSymbolicLinkKey,
                NSURLFileResourceIdentifierKey] error:nil];
            if (![attrs[NSURLIsDirectoryKey] boolValue] || [attrs[NSURLIsSymbolicLinkKey] boolValue]) continue;
            if (identifier && ![identifier isEqual:attrs[NSURLFileResourceIdentifierKey]]) continue;
            if (candidate) return nil;
            candidate = file;
        }
    }
    return candidate;
}

// Fast extractions can finish before the first progress sample. Only accept
// one newly moved bundle, never a pre-existing copy or a hidden container.
static NSURL *LGNewImportBundle(NSArray<NSURL *> *roots, NSSet *known, NSDate *since) {
    if (!known || !since) return nil;
    NSURL *match = nil;
    for (NSURL *root in roots) {
        for (NSURL *file in [NSFileManager.defaultManager contentsOfDirectoryAtURL:root includingPropertiesForKeys:nil
            options:NSDirectoryEnumerationSkipsHiddenFiles error:nil]) {
            if (![file.pathExtension isEqual:@"app"] || [known containsObject:file.lastPathComponent]) continue;
            struct stat st;
            if (lstat(file.fileSystemRepresentation, &st) || !S_ISDIR(st.st_mode) ||
                st.st_ctimespec.tv_sec < floor(since.timeIntervalSince1970)) continue;
            BOOL exists = NO;
            NSDictionary *meta = LCAppPlist([file URLByAppendingPathComponent:@"LCAppInfo.plist"], &exists);
            if ((exists && !meta) || [meta[@"isHidden"] boolValue]) continue;
            if (match) return nil;
            match = file;
        }
    }
    return match;
}

// Match only a unique addition. An existing copy can share the bundle ID.
static NSString *LGNewInstallKey(NSString *identifier, NSDictionary *before, NSDictionary *after) {
    if (!identifier.length || !before) return nil;
    NSString *match = nil;
    for (NSString *key in after) {
        LGEntry *entry = after[key];
        if (![entry.sourceBundleId isEqual:identifier] || before[key]) continue;
        if (match || entry.hidden) return nil;
        match = key;
    }
    return match;
}

static NSUInteger LGPendingSlot(NSUInteger count, NSUInteger lastVisible) {
    return lastVisible < count ? lastVisible : count;
}

#pragma mark - Final rendered icon cache

static NSString *LGIconDigest(id components) {
    if (![NSJSONSerialization isValidJSONObject:components]) return nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:components options:NSJSONWritingSortedKeys error:nil];
    if (!data) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    static const char hex[] = "0123456789abcdef";
    char key[2 * sizeof(digest)];
    for (NSUInteger i = 0; i < sizeof(digest); i++) {
        key[2*i] = hex[digest[i] >> 4];
        key[2*i+1] = hex[digest[i] & 15];
    }
    return [[NSString alloc] initWithBytes:key length:sizeof(key) encoding:NSASCIIStringEncoding];
}
static NSArray *LGIconFileStamp(NSURL *url) {
    struct stat value;
    if (!url || stat(url.fileSystemRepresentation, &value) != 0) return @[@"missing"];
    // Metadata only: never hash an entire Assets.car on the main thread.
    return @[@(value.st_size), @(value.st_mtimespec.tv_sec), @(value.st_mtimespec.tv_nsec),
             @(value.st_ctimespec.tv_sec), @(value.st_ctimespec.tv_nsec), @(value.st_ino)];
}
static NSDictionary *LGIconMetadata(NSDictionary *info) {
    NSMutableDictionary *metadata = [NSMutableDictionary new];
    for (NSString *key in @[@"CFBundleShortVersionString", @"CFBundleVersion", @"CFBundleIcons", @"CFBundleIcons~ipad", @"CFBundleIconFiles", @"CFBundleIconFile", @"CFBundleIconName"]) {
        id value = info[key];
        if (value && [NSJSONSerialization isValidJSONObject:@[value]]) metadata[key] = value;
    }
    return metadata;
}
static void LGDeclaredIconPaths(id value, NSMutableSet<NSString *> *paths) {
    if ([value isKindOfClass:NSDictionary.class]) {
        for (id child in [value allValues]) LGDeclaredIconPaths(child, paths);
    } else if ([value isKindOfClass:NSArray.class]) {
        for (id child in value) LGDeclaredIconPaths(child, paths);
    } else if ([value isKindOfClass:NSString.class] && [value length] && ![value isAbsolutePath] &&
               ![[value pathComponents] containsObject:@".."]) {
        NSString *base = [[value pathExtension].lowercaseString isEqual:@"png"] ? [value stringByDeletingPathExtension] : value;
        [paths addObject:value];
        for (NSString *suffix in @[@".png", @"@2x.png", @"@3x.png", @".icon"]) [paths addObject:[base stringByAppendingString:suffix]];
    }
}
static NSURL *LGImportPNG(NSURL *bundle, NSDictionary *info) {
    NSMutableSet *paths = [NSMutableSet new];
    for (NSString *field in @[@"CFBundleIcons", @"CFBundleIcons~ipad"]) {
        NSDictionary *icons = info[field];
        if ([icons isKindOfClass:NSDictionary.class]) LGDeclaredIconPaths(icons[@"CFBundlePrimaryIcon"], paths);
    }
    for (NSString *key in @[@"CFBundleIconFiles", @"CFBundleIconFile", @"CFBundleIconName"])
        LGDeclaredIconPaths(info[key], paths);
    [paths addObjectsFromArray:@[@"AppIcon60x60@3x.png", @"AppIcon60x60@2x.png", @"AppIcon76x76@2x~ipad.png", @"Icon.png"]];
    NSURL *best = nil;
    off_t size = 0;
    for (NSString *path in paths) {
        if (![path.pathExtension.lowercaseString isEqual:@"png"] || path.pathComponents.count != 1) continue;
        NSURL *file = [bundle URLByAppendingPathComponent:path];
        struct stat st;
        if (lstat(file.fileSystemRepresentation, &st) || !S_ISREG(st.st_mode) || st.st_size <= size || st.st_size > 4194304) continue;
        best = file;
        size = st.st_size;
    }
    return best;
}

static NSString *LGIconResourceRevision(NSURL *bundleURL, NSDictionary *metadata) {
    NSMutableSet<NSString *> *paths = [NSMutableSet setWithObject:@"Assets.car"];
    // Also cover icons with nonstandard names. Exclude LC's border=YES caches:
    // their creation must neither invalidate our border=NO rendering nor be reused.
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:bundleURL.path error:nil]) {
        if ([@[@"LCAppIconLight.png", @"LCAppIconDark.png"] containsObject:name]) continue;
        if ([@[@"png", @"car", @"icon", @"icns"] containsObject:name.pathExtension.lowercaseString]) [paths addObject:name];
    }
    for (NSString *key in @[@"CFBundleIcons", @"CFBundleIcons~ipad", @"CFBundleIconFiles", @"CFBundleIconFile", @"CFBundleIconName"]) LGDeclaredIconPaths(metadata[key], paths);
    NSMutableArray *stamps = [NSMutableArray new];
    for (NSString *name in paths) {
        NSURL *url = [bundleURL URLByAppendingPathComponent:name];
        [stamps addObject:@[name, LGIconFileStamp(url)]];
        // Icon Composer packages are small directories; include their leaf metadata.
        // Do not walk the application bundle, Frameworks, or arbitrary subdirectories.
        if ([name.pathExtension.lowercaseString isEqual:@"icon"]) {
            struct stat package;
            if (lstat(url.fileSystemRepresentation, &package) != 0 || !S_ISDIR(package.st_mode)) continue;
            NSDirectoryEnumerator *files = [NSFileManager.defaultManager enumeratorAtURL:url includingPropertiesForKeys:@[NSURLIsSymbolicLinkKey] options:NSDirectoryEnumerationSkipsHiddenFiles errorHandler:nil];
            for (NSURL *file in files) {
                NSNumber *symlink = nil; [file getResourceValue:&symlink forKey:NSURLIsSymbolicLinkKey error:nil];
                if (symlink.boolValue) { [files skipDescendants]; continue; }
                NSString *relative = [file.path substringFromIndex:url.path.length];
                [stamps addObject:@[[name stringByAppendingString:relative], LGIconFileStamp(file)]];
            }
        }
    }
    // Directory enumeration order is not stable; sort all resource records by path.
    [stamps sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) { return [a[0] compare:b[0]]; }];
    return LGIconDigest(@[metadata ?: @{}, stamps]);
}
static UIUserInterfaceStyle LGResolvedIconStyle(UIUserInterfaceStyle preferred, UIUserInterfaceStyle view, UIUserInterfaceStyle window) {
    for (NSNumber *candidate in @[@(preferred), @(view), @(window)]) {
        NSInteger style = candidate.integerValue;
        if (style == UIUserInterfaceStyleLight || style == UIUserInterfaceStyleDark) return style;
    }
    return UIUserInterfaceStyleUnspecified;
}
static NSString *LGRenderedIconKey(NSString *identity, NSString *revision, UIUserInterfaceStyle style, CGFloat scale, NSString *custom, NSString *environment) {
    if (!identity || !revision || !environment || !isfinite(scale) || scale <= 0 ||
        (style != UIUserInterfaceStyleLight && style != UIUserInterfaceStyleDark)) return nil;
    return LGIconDigest(@[@"grid-render-v1;hasBorder=NO", identity, revision, @(style), @(scale), custom ?: @"", environment]);
}
static BOOL LGIconRequestMatches(NSString *requested, NSString *current) {
    return requested.length && current.length && [requested isEqualToString:current];
}
static NSURL *LGRenderedIconURL(NSURL *directory, NSString *key) {
    if (key.length != 64 || [key rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location != NSNotFound) return nil;
    return [directory URLByAppendingPathComponent:[key stringByAppendingPathExtension:@"png"]];
}
static CGImageRef LGReadRenderedPNG(NSURL *url) CF_RETURNS_RETAINED {
    struct stat value;
    if (!url || lstat(url.fileSystemRepresentation, &value) != 0 || !S_ISREG(value.st_mode) || value.st_size <= 0 || value.st_size > 4*1024*1024) return NULL;
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!source) return NULL;
    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    NSUInteger width = [properties[(__bridge NSString *)kCGImagePropertyPixelWidth] unsignedIntegerValue];
    NSUInteger height = [properties[(__bridge NSString *)kCGImagePropertyPixelHeight] unsignedIntegerValue];
    CGImageRef image = NULL;
    if (CGImageSourceGetType(source) && CFEqual(CGImageSourceGetType(source), CFSTR("public.png")) && CGImageSourceGetStatusAtIndex(source, 0) == kCGImageStatusComplete && width && height && width <= 1024 && height <= 1024) {
        image = CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGImageSourceShouldCacheImmediately:@YES});
    }
    CFRelease(source);
    return image;
}
static BOOL LGWriteRenderedPNG(CGImageRef image, NSURL *url) {
    NSMutableData *data = [NSMutableData new];
    CGImageDestinationRef destination = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data, CFSTR("public.png"), 1, NULL);
    if (!destination) return NO;
    CGImageDestinationAddImage(destination, image, NULL);
    BOOL encoded = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    return encoded && data.length <= 4*1024*1024 &&
        [NSFileManager.defaultManager createDirectoryAtURL:url.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil] &&
        [data writeToURL:url options:NSDataWritingAtomic error:nil];
}
static void LGTrimRenderedIcons(NSURL *directory, NSUInteger maxFiles, unsigned long long maxBytes) {
    NSMutableArray *files = [NSMutableArray new];
    unsigned long long bytes = 0;
    for (NSURL *url in [NSFileManager.defaultManager contentsOfDirectoryAtURL:directory includingPropertiesForKeys:nil options:NSDirectoryEnumerationSkipsHiddenFiles error:nil]) {
        if (![url.pathExtension isEqual:@"png"] || !LGRenderedIconURL(directory, url.lastPathComponent.stringByDeletingPathExtension)) continue;
        struct stat value;
        if (lstat(url.fileSystemRepresentation, &value) != 0 || !S_ISREG(value.st_mode)) continue;
        [files addObject:@{@"url":url, @"size":@(value.st_size), @"time":@(value.st_mtimespec.tv_sec)}];
        bytes += value.st_size;
    }
    [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"time"] compare:b[@"time"]]; }];
    NSUInteger remaining = files.count;
    for (NSDictionary *file in files) {
        if (remaining <= maxFiles && bytes <= maxBytes) break;
        if ([NSFileManager.defaultManager removeItemAtURL:file[@"url"] error:nil]) { remaining--; bytes -= [file[@"size"] unsignedLongLongValue]; }
    }
}

@interface LGRenderedIconCache : NSObject
@property(nonatomic, strong) NSCache<NSString *, UIImage *> *memory;
@property(nonatomic, strong) NSURL *directory;
@property(nonatomic, strong) dispatch_queue_t ioQueue;
+ (instancetype)shared;
- (instancetype)initWithDirectory:(NSURL *)directory;
- (UIImage *)imageForKey:(NSString *)key scale:(CGFloat)scale;
- (void)storeImage:(UIImage *)image key:(NSString *)key persist:(BOOL)persist;
@end
@implementation LGRenderedIconCache
+ (instancetype)shared {
    static LGRenderedIconCache *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURL *root = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
        cache = [[self alloc] initWithDirectory:[root URLByAppendingPathComponent:@"LCGridLayout/RenderedIcons-v1" isDirectory:YES]];
    });
    return cache;
}
- (instancetype)initWithDirectory:(NSURL *)directory {
    if ((self = [super init])) {
        _directory = directory;
        _memory = [NSCache new];
        _memory.countLimit = 150;
        _memory.totalCostLimit = 32 * 1024 * 1024;
        _ioQueue = dispatch_queue_create("LCGridLayout.icon-cache", DISPATCH_QUEUE_SERIAL);
        dispatch_async(_ioQueue, ^{ LGTrimRenderedIcons(directory, 256, 16*1024*1024); });
    }
    return self;
}
- (UIImage *)imageForKey:(NSString *)key scale:(CGFloat)scale {
    NSURL *url = LGRenderedIconURL(self.directory, key);
    if (!url) return nil;
    UIImage *image = [self.memory objectForKey:key];
    if (image) return image;
    CGImageRef pixels = LGReadRenderedPNG(url);
    if (pixels) {
        image = [UIImage imageWithCGImage:pixels scale:scale orientation:UIImageOrientationUp];
        [self.memory setObject:image forKey:key cost:CGImageGetBytesPerRow(pixels)*CGImageGetHeight(pixels)];
        CGImageRelease(pixels);
        dispatch_async(self.ioQueue, ^{ [NSFileManager.defaultManager setAttributes:@{NSFileModificationDate:NSDate.date} ofItemAtPath:url.path error:nil]; });
    } else if ([NSFileManager.defaultManager fileExistsAtPath:url.path]) {
        LGLog(@"Rendered icon cache invalid; will regenerate");
        // A successful render atomically replaces this file. An asynchronous
        // unlink could race the replacement and delete the newly written PNG.
    }
    return image;
}
- (void)storeImage:(UIImage *)image key:(NSString *)key persist:(BOOL)persist {
    NSURL *url = LGRenderedIconURL(self.directory, key);
    if (!image || !url) return;
    CGImageRef pixels = image.CGImage;
    [self.memory setObject:image forKey:key cost:pixels ? CGImageGetBytesPerRow(pixels)*CGImageGetHeight(pixels) : 1024*1024];
    if (!persist || !pixels || image.imageOrientation != UIImageOrientationUp || CGImageGetWidth(pixels) > 1024 || CGImageGetHeight(pixels) > 1024) return;
    CGImageRetain(pixels);
    // Only ImageIO encoding and plugin-owned disk IO run off-main. The host's
    // UIKit/IconServices renderer remains on the main queue, with explicit traits.
    dispatch_async(self.ioQueue, ^{
        @autoreleasepool {
            BOOL saved = LGWriteRenderedPNG(pixels, url);
            CGImageRelease(pixels);
            if (!saved) dispatch_async(dispatch_get_main_queue(), ^{ LGLog(@"Rendered icon cache write failed; memory image retained"); });
            LGTrimRenderedIcons(self.directory, 256, 16*1024*1024);
        }
    });
}
@end

// LiveContainer 3.8.x can show its own search field in the navigation area.
// Walking the window (skipping our overlay) lets us avoid stacking a second one.
static BOOL LGIsSearchField(UIView *view) {
    if ([view isKindOfClass:UISearchBar.class]) return YES;
    NSString *name = NSStringFromClass(view.class);
    return [name containsString:@"SearchField"] || [name containsString:@"SearchBar"];
}
// Include already suppressed search bars so they can be restored.
static void LGCollectSearchBars(UIView *view, UIView *skip, NSMutableArray<UIView *> *result) {
    if (!view || view == skip) return;
    if (LGIsSearchField(view) && view.window) {
        [result addObject:view];
        return;
    }
    for (UIView *sub in view.subviews) LGCollectSearchBars(sub, skip, result);
}
// Anything that already handles taps itself. Used to keep our guard gestures off
// the host's buttons and rows.
static BOOL LGIsControlLike(UIView *view) {
    for (UIView *v = view; v; v = v.superview) {
        if ([v isKindOfClass:UIControl.class]) return YES;
        if ([v isKindOfClass:UITableViewCell.class] || [v isKindOfClass:UICollectionViewCell.class]) return YES;
    }
    return NO;
}

@interface LGPassView : UIView
@end
@implementation LGPassView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end

// Running state. LC exposes the container owner as a URL scheme; a non-empty answer
// means some LiveContainer instance is holding that container, i.e. the guest is up.
static BOOL LGRunningGuest(NSString *container) {
    if (container.length == 0) return NO;
    static Class utils;
    static SEL selector;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        utils = NSClassFromString(@"LCSharedUtils");
        selector = NSSelectorFromString(@"getContainerUsingLCSchemeWithFolderName:");
    });
    if (!utils || ![utils respondsToSelector:selector]) return NO;
    id owner = nil;
    @try { owner = ((id (*)(id, SEL, id))objc_msgSend)(utils, selector, container); }
    @catch (__unused NSException *e) { return NO; }
    return [owner isKindOfClass:NSString.class] && ((NSString *)owner).length > 0;
}

static NSMutableSet<NSString *> *LGClosingGuests(void) {
    static NSMutableSet<NSString *> *closing;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        closing = [NSMutableSet new];
    });
    return closing;
}

// The underlying LC lookup parses the shared container-lock plist on every call.
// Cache the display value briefly so one refresh can update all visible cells from
// the same observation instead of issuing one file read per cell.
static NSMutableDictionary<NSString *, NSNumber *> *LGRunningGuestDisplayCacheMap(void) {
    static NSMutableDictionary<NSString *, NSNumber *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary new]; });
    return cache;
}

static CFAbsoluteTime LGRunningGuestDisplayCacheAt;
static const CFTimeInterval LGRunningGuestDisplayCacheTTL = 1.5;
static NSDictionary<NSString *, id> *sLGRunningLockInfoCache;
static CFAbsoluteTime sLGRunningLockInfoCacheAt;
static const CFTimeInterval LGRunningLockInfoCacheTTL = 0.5;

static NSRecursiveLock *LGRunningGuestLockInfoLock(void) {
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSRecursiveLock new]; });
    return lock;
}

static NSDictionary<NSString *, id> *LGRunningGuestLockInfo(BOOL *valid) {
    static dispatch_once_t once;
    static Class utils;
    static SEL pathSel;
    dispatch_once(&once, ^{
        utils = NSClassFromString(@"LCSharedUtils");
        pathSel = NSSelectorFromString(@"containerLockPath");
    });
    @synchronized (LGRunningGuestLockInfoLock()) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (sLGRunningLockInfoCache && now - sLGRunningLockInfoCacheAt < LGRunningLockInfoCacheTTL) {
            if (valid) *valid = YES;
            return sLGRunningLockInfoCache;
        }
        sLGRunningLockInfoCache = nil;
        sLGRunningLockInfoCacheAt = now;
        if (!utils || ![utils respondsToSelector:pathSel]) {
            if (valid) *valid = NO;
            return nil;
        }
        id pathObj = nil;
        @try { pathObj = ((id (*)(id, SEL))objc_msgSend)(utils, pathSel); }
        @catch (__unused NSException *e) { pathObj = nil; }
        NSString *path = [pathObj isKindOfClass:NSURL.class] ? ((NSURL *)pathObj).path : nil;
        if (!path.length) {
            if (valid) *valid = NO;
            return nil;
        }
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            sLGRunningLockInfoCache = @{};
            if (valid) *valid = YES;
            return sLGRunningLockInfoCache;
        }
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![info isKindOfClass:NSDictionary.class]) {
            if (valid) *valid = NO;
            return nil;
        }
        sLGRunningLockInfoCache = info;
        if (valid) *valid = YES;
        return sLGRunningLockInfoCache;
    }
}

static void LGRunningGuestDisplayCacheInvalidate(void) {
    NSMutableDictionary<NSString *, NSNumber *> *cache = LGRunningGuestDisplayCacheMap();
    @synchronized (cache) {
        [cache removeAllObjects];
        LGRunningGuestDisplayCacheAt = 0;
    }
    @synchronized (LGRunningGuestLockInfoLock()) {
        sLGRunningLockInfoCache = nil;
        sLGRunningLockInfoCacheAt = 0;
    }
}

static void LGTrackGuestClose(NSString *uuid) {
    if ([LGClosingGuests() containsObject:uuid]) return;
    [LGClosingGuests() addObject:uuid];
    LGRunningGuestDisplayCacheInvalidate();
    // LC gives a guest three seconds to exit before forcing termination.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [LGClosingGuests() removeObject:uuid];
        LGRunningGuestDisplayCacheInvalidate();
        LCPlusOverlayController *sidebar = LCPlus.sharedManager.overlayController;
        if (sidebar.isDrawerOpen && [[LCPlus runningMultitaskDataUUIDs] containsObject:uuid])
            [sidebar refreshAppList];
    });
}

static BOOL LGRunningGuestForDisplay(NSString *container) {
    if (container.length == 0) return NO;
    NSString *key = [container copy];
    BOOL running = NO;
    NSMutableDictionary<NSString *, NSNumber *> *cache = LGRunningGuestDisplayCacheMap();
    @synchronized (cache) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (now - LGRunningGuestDisplayCacheAt >= LGRunningGuestDisplayCacheTTL) {
            [cache removeAllObjects];
            LGRunningGuestDisplayCacheAt = now;
        }
        NSNumber *cached = cache[key];
        if (cached) {
            running = cached.boolValue;
        } else {
            BOOL lockInfoValid = NO;
            NSDictionary *lockInfo = LGRunningGuestLockInfo(&lockInfoValid);
            BOOL knownCandidate = lockInfoValid && (lockInfo[container] != nil);
            if (lockInfoValid && !knownCandidate) {
                running = NO;
            } else {
                running = LGRunningGuest(container);
            }
            cache[key] = @(running);
        }
    }
    if (!running) return NO;
    return ![LGClosingGuests() containsObject:container ?: @""];
}

static BOOL LGCloseGuestEntry(LGEntry *entry) {
    @try {
        if ([LCPlus closeRunningGuestWithDataUUID:entry.container ?: @""]) return YES;
    } @catch (__unused NSException *e) {}
    Class multitask = NSClassFromString(@"LCOrbitMultitask");
    SEL selector = NSSelectorFromString(@"closeGuest:error:");
    if (!multitask || ![multitask respondsToSelector:selector]) return NO;
    NSDictionary *guest = @{@"path": entry.folder ?: @"",
                            @"uuid": entry.container ?: @"",
                            @"folder": entry.url.path ?: @""};
    NSError *error = nil;
    BOOL ok = NO;
    @try { ok = ((BOOL (*)(id, SEL, id, NSError **))objc_msgSend)(multitask, selector, guest, &error); }
    @catch (__unused NSException *e) { return NO; }
    if (!ok) LGLog([NSString stringWithFormat:@"Close guest refused: %@", error.localizedDescription ?: @"?"]);
    return ok;
}

// A live multitask window for this container shows up as an AppSceneViewController
// whose public dataUUID matches. Finding one means the guest is up, which is exactly
// the state where launching again crashes LiveContainer.
static UIViewController *LGSearchForSceneVC(UIView *view, Class cls, NSString *container, NSInteger depth) {
    // A guest cannot live inside the grid. Avoid walking every cell and its responders.
    if (!view || depth > 32 || [view isKindOfClass:LGPassView.class]) return nil;
    NSInteger hops = 0;
    for (UIResponder *r = view.nextResponder; r && hops < 16; r = r.nextResponder, hops++) {
        // Ancestor views were already visited by the root-to-leaf walk.
        if ([r isKindOfClass:UIView.class]) break;
        if (![r isKindOfClass:UIResponder.class]) break;
        if ([r isKindOfClass:cls]) {
            id uuid = [r respondsToSelector:@selector(dataUUID)] ? [r valueForKey:@"dataUUID"] : nil;
            if ([uuid isKindOfClass:NSString.class] && [uuid isEqualToString:container]) {
                return [r isKindOfClass:UIViewController.class] ? (UIViewController *)r : nil;
            }
            break;   // this chain belongs to another guest; its siblings may not
        }
    }
    for (UIView *sub in view.subviews) {
        UIViewController *found = LGSearchForSceneVC(sub, cls, container, depth + 1);
        if (found) return found;
    }
    return nil;
}

// The guard needs to treat a just-created scene as occupied while its guest process is
// still starting, but a terminated-screen scene must stop blocking a relaunch. LC's
// -isAppRunning is false in both phases; its termination cleanup flag distinguishes
// the post-exit state.
static BOOL LGSceneIsOccupied(UIViewController *sceneVC) {
    if (!sceneVC) return NO;
    SEL runningSel = NSSelectorFromString(@"isAppRunning");
    if ([sceneVC respondsToSelector:runningSel]) {
        BOOL running = NO;
        @try { running = ((BOOL (*)(id, SEL))objc_msgSend)(sceneVC, runningSel); }
        @catch (__unused NSException *e) { running = NO; }
        if (running) return YES;
    }
    SEL cleanupSel = NSSelectorFromString(@"isAppTerminationCleanUpCalled");
    if ([sceneVC respondsToSelector:cleanupSel]) {
        BOOL cleaned = NO;
        @try { cleaned = ((BOOL (*)(id, SEL))objc_msgSend)(sceneVC, cleanupSel); }
        @catch (__unused NSException *e) { cleaned = NO; }
        if (cleaned) return NO;
    }
    // The scene exists and its termination cleanup has not run: still starting/occupied.
    return YES;
}

static UIViewController *LGLiveSceneForContainer(NSString *container) {
    if (container.length == 0) return nil;
    Class cls = NSClassFromString(@"AppSceneViewController");
    if (!cls) return nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            UIViewController *found = LGSearchForSceneVC(window, cls, container, 0);
            if (found && LGSceneIsOccupied(found)) return found;
        }
    }
    return nil;
}

// Red disc with a white cross, drawn rather than borrowed from SF Symbols: the symbol's
// cross is a knockout, so it goes transparent once the ring is removed.
static UIImage *LGCloseBadgeImage(CGFloat diameter) {
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(diameter, diameter) format:format];
    return [[renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGContextRef ctx = context.CGContext;
        [UIColor.systemRedColor setFill];
        CGContextFillEllipseInRect(ctx, CGRectMake(0, 0, diameter, diameter));
        CGFloat inset = diameter * 0.29, width = MAX(1.4, diameter * 0.13);
        [UIColor.whiteColor setStroke];
        CGContextSetLineWidth(ctx, width);
        CGContextSetLineCap(ctx, kCGLineCapRound);
        CGContextMoveToPoint(ctx, inset, inset);
        CGContextAddLineToPoint(ctx, diameter - inset, diameter - inset);
        CGContextMoveToPoint(ctx, diameter - inset, inset);
        CGContextAddLineToPoint(ctx, inset, diameter - inset);
        CGContextStrokePath(ctx);
    }] imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

#pragma mark - 应用商店

typedef NS_ENUM(NSInteger, LGStorePage) { LGExplore, LGCategories, LGUpdates, LGIgnored };

@interface LGStoreController : UITabBarController
@property(nonatomic, copy) void (^onInstall)(LGSourceApp *app);
@property(nonatomic, copy) NSDictionary<NSString *, LGEntry *> *installedByBundleId;
@property(nonatomic, copy) NSArray *catalog, *updates, *categoryNames;
@property(nonatomic, copy) NSSet *lockedSourceIDs;
@property(nonatomic, copy) NSDictionary *groups;
- (void)updateInstalledFromEntries:(NSArray<LGEntry *> *)entries;
- (void)refreshSources:(id)sender;
@end

@interface LGStoreList : UITableViewController <UISearchResultsUpdating>
@property(nonatomic) LGStorePage page;
@property(nonatomic, copy) NSString *categoryName;
@property(nonatomic, copy) NSArray<LGSourceApp *> *filteredApps;
- (void)applyFilter;
@end

@implementation LGStoreController

- (void)viewDidLoad {
    [super viewDidLoad];
    NSArray *titles = @[@"探索", @"分类", @"更新"];
    NSArray *symbols = @[@"safari", @"square.grid.2x2", @"arrow.down.circle"];
    NSMutableArray *tabs = [NSMutableArray new];
    for (NSInteger i = 0; i < (NSInteger)titles.count; i++) {
        LGStoreList *list = [[LGStoreList alloc] initWithStyle:UITableViewStyleInsetGrouped];
        list.page = i;
        list.title = titles[i];
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:list];
        nav.navigationBar.prefersLargeTitles = YES;
        nav.tabBarItem = [[UITabBarItem alloc] initWithTitle:titles[i] image:[UIImage systemImageNamed:symbols[i]] tag:i];
        [tabs addObject:nav];
    }
    self.viewControllers = tabs;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(sourcesDidUpdate:) name:LGSourceManagerDidUpdateNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(hiddenVisibilityChanged:) name:LGHiddenVisibilityChanged object:nil];
    [self refreshSources:nil];
}

- (void)updateInstalledFromEntries:(NSArray<LGEntry *> *)entries {
    self.installedByBundleId = LGInstalledBySourceID(entries, LGSessionHiddenUnlocked);
    NSMutableSet *locked = [NSMutableSet new];
    if (!LGSessionHiddenUnlocked) {
        for (LGEntry *entry in entries)
            if (entry.hidden && entry.sourceBundleId.length && !self.installedByBundleId[entry.sourceBundleId])
                [locked addObject:entry.sourceBundleId];
    }
    self.lockedSourceIDs = locked;
}

- (void)refreshSources:(id)sender {
    if (sender || !self.installedByBundleId) [self updateInstalledFromEntries:LGReadApps()];
    if (sender) [LGSourceManager.shared refresh];
    else [LGSourceManager.shared refreshIfNeeded];
    [self sourcesDidUpdate:nil];
}

- (void)hiddenVisibilityChanged:(NSNotification *)notification {
    [self updateInstalledFromEntries:LGReadApps()];
    [self sourcesDidUpdate:nil];
}

- (void)sourcesDidUpdate:(NSNotification *)notification {
    NSArray *updates;
    NSDictionary *groups;
    self.catalog = LGSourceRows(LGSourceManager.shared.apps, self.installedByBundleId,
        [NSSet setWithArray:[NSUserDefaults.standardUserDefaults stringArrayForKey:LGIgnoredApps] ?: @[]], &updates, &groups);
    self.updates = updates;
    self.groups = groups;
    self.categoryNames = [groups.allKeys sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
    self.viewControllers[LGUpdates].tabBarItem.badgeValue = updates.count ? @(updates.count).stringValue : nil;
    for (UINavigationController *nav in self.viewControllers) {
        if ([nav.topViewController isKindOfClass:LGSourceDetail.class]) {
            LGSourceDetail *detail = (LGSourceDetail *)nav.topViewController;
            NSString *bundle = detail.app.bundleId;
            LGEntry *installed = self.installedByBundleId[bundle];
            if (!LGStoreReleaseMatches(detail.app, LGSourceManager.shared.appsByBundle[bundle]) ||
                detail.installed != (installed != nil) ||
                (installed && LGCompareRelease(detail.installedVersion, detail.installedBuild,
                    installed.version, installed.buildVersion) != NSOrderedSame)) {
                if (detail.presentedViewController) [detail dismissViewControllerAnimated:NO completion:nil];
                [nav popViewControllerAnimated:NO];
            }
        }
        for (LGStoreList *list in nav.viewControllers) {
            if (![list isKindOfClass:LGStoreList.class] || !list.isViewLoaded) continue;
            list.navigationItem.rightBarButtonItem.enabled = !LGSourceManager.shared.loading;
            if (!LGSourceManager.shared.loading) [list.refreshControl endRefreshing];
            if (nav == self.selectedViewController && list == nav.topViewController) [list applyFilter];
        }
    }
}
@end

@interface LGSourceList : UITableViewController
@property(nonatomic, copy) NSArray<NSString *> *urls;
@end

@implementation LGSourceList
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"软件源";
    self.urls = LGSourceManager.shared.sourceURLs;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd
        target:self action:@selector(addSource)];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.urls.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return @"与 LiveContainer 共用来源。左滑可删除，只添加你信任的软件源。";
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    NSString *raw = self.urls[path.row];
    cell.textLabel.text = [raw isEqual:LGGalleryURL] ? @"AltGallery" : (LGResolveURL(raw,nil).host ?: @"软件源");
    cell.detailTextLabel.text = raw;
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    return cell;
}

- (void)saveURLs:(NSArray *)urls {
    [LGSourceManager.shared saveSourceURLs:urls];
    self.urls = urls;
    [self.tableView reloadData];
}

- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)path {
    if (style != UITableViewCellEditingStyleDelete || (NSUInteger)path.row >= self.urls.count) return;
    NSMutableArray *urls = [LGSourceManager.shared.sourceURLs mutableCopy];
    [urls removeObject:self.urls[path.row]];
    [self saveURLs:urls];
}

- (void)addSource {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"添加软件源" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"https://example.org/apps.json";
        field.keyboardType = UIKeyboardTypeURL;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
    }];
    UITextField *field = alert.textFields.firstObject;
    [alert addAction:[UIAlertAction actionWithTitle:@"添加" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSURL *url = LGResolveURL(field.text, nil);
        NSArray *urls = LGSourceManager.shared.sourceURLs;
        if (url.host.length && !url.isFileURL && ![urls containsObject:url.absoluteString]) {
            [self saveURLs:[urls arrayByAddingObject:url.absoluteString]];
            return;
        }
        NSString *message = url.host.length && !url.isFileURL ? @"软件源已存在" : @"请输入完整的 HTTP 或 HTTPS 地址";
        UIAlertController *error = [UIAlertController alertControllerWithTitle:message message:nil preferredStyle:UIAlertControllerStyleAlert];
        [error addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
        [self presentViewController:error animated:YES completion:nil];
    }]];
    if (![self.urls containsObject:LGGalleryURL]) {
        [alert addAction:[UIAlertAction actionWithTitle:@"恢复 AltGallery" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            NSArray *urls = LGSourceManager.shared.sourceURLs;
            if (![urls containsObject:LGGalleryURL]) [self saveURLs:[urls arrayByAddingObject:LGGalleryURL]];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
@end

@implementation LGStoreList {
    NSMutableSet<NSURL *> *_iconRequests;
    NSArray<NSString *> *_labels;
}

- (LGStoreController *)store { return (LGStoreController *)self.tabBarController; }

static void LGSetStoreIcon(UITableViewCell *cell, UIImage *image) {
    UIListContentConfiguration *content = (id)cell.contentConfiguration;
    if (!image || ![content isKindOfClass:UIListContentConfiguration.class] || content.image == image) return;
    content = [content copy];
    content.image = image;
    cell.contentConfiguration = content;
}

- (NSURL *)iconURLAtPath:(NSIndexPath *)path {
    if (self.page == LGCategories || (NSUInteger)path.row >= self.filteredApps.count) return nil;
    return self.filteredApps[path.row].iconURL;
}

- (void)finishIconRequest:(NSURL *)url retry:(BOOL)retry {
    [_iconRequests removeObject:url];
    if (!self.isViewLoaded || (retry && !self.view.window)) return;
    UIImage *image = [LGSourceIcons() objectForKey:url.absoluteString];
    for (NSIndexPath *path in self.tableView.indexPathsForVisibleRows) {
        if (![[self iconURLAtPath:path] isEqual:url]) continue;
        if (!image) {
            if (retry) [self loadIcon:url retry:NO];
            return;
        }
        LGSetStoreIcon([self.tableView cellForRowAtIndexPath:path], image);
    }
}

- (void)loadIcon:(NSURL *)url retry:(BOOL)retry {
    if ([_iconRequests containsObject:url]) return;
    [_iconRequests addObject:url];
    __weak typeof(self) weakSelf = self;
    LGLoadSourceImage(url, 240, ^(UIImage *image) {
        if (image) [LGSourceIcons() setObject:image forKey:url.absoluteString];
        if (!image && retry && !url.isFileURL) {
            // Reserve the URL until retry, even if the list reloads in between.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 750 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                [weakSelf finishIconRequest:url retry:YES];
            });
        } else [weakSelf finishIconRequest:url retry:NO];
    });
}

// UIKit can prepare a row before an earlier request populates the cache.
- (void)tableView:(UITableView *)tableView willDisplayCell:(UITableViewCell *)cell forRowAtIndexPath:(NSIndexPath *)path {
    NSURL *url = [self iconURLAtPath:path];
    if (!url) return;
    UIImage *cached = [LGSourceIcons() objectForKey:url.absoluteString];
    if (cached) LGSetStoreIcon(cell, cached);
    else [self loadIcon:url retry:YES];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.definesPresentationContext = YES;
    _iconRequests = [NSMutableSet new];
    self.tableView.estimatedRowHeight = 78;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    [self.tableView registerClass:UITableViewCell.class forCellReuseIdentifier:@"UpdateCell"];
    UISearchController *search = [[UISearchController alloc] initWithSearchResultsController:nil];
    search.searchResultsUpdater = self;
    search.obscuresBackgroundDuringPresentation = NO;
    search.searchBar.placeholder = self.page == LGCategories ? @"搜索分类" : @"搜索 App、开发者或标签";
    self.navigationItem.searchController = search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    if (!self.categoryName && self.page != LGIgnored) self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"关闭" style:UIBarButtonItemStylePlain target:self action:@selector(closeTapped)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self action:@selector(refreshSources:)];
    self.refreshControl = [UIRefreshControl new];
    [self.refreshControl addTarget:self action:@selector(refreshSources:) forControlEvents:UIControlEventValueChanged];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.navigationItem.rightBarButtonItem.enabled = !LGSourceManager.shared.loading;
    if (self.page == LGExplore || self.page == LGUpdates) [self configureSourceSort];
    [self applyFilter];
}

- (void)refreshSources:(id)sender { [self.store refreshSources:sender]; }

- (void)closeTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)configureSourceSort {
    BOOL byDate = [NSUserDefaults.standardUserDefaults boolForKey:LGByDate];
    __weak typeof(self) weakSelf = self;
    NSMutableArray *items = [NSMutableArray new];
    for (NSInteger i = 0; i < 2; i++) {
        UIAction *action = [UIAction actionWithTitle:i ? @"更新日期（最新优先）" : (self.page == LGUpdates ? @"名称" : @"默认（可更新优先）")
            image:nil identifier:nil handler:^(UIAction *sender) {
                [NSUserDefaults.standardUserDefaults setBool:i forKey:LGByDate];
                [weakSelf configureSourceSort];
                [weakSelf applyFilter];
                if (weakSelf.filteredApps.count)
                    [weakSelf.tableView scrollToRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0] atScrollPosition:UITableViewScrollPositionTop animated:NO];
            }];
        action.state = byDate == i ? UIMenuElementStateOn : UIMenuElementStateOff;
        [items addObject:action];
    }
    UIBarButtonItem *sort = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"arrow.up.arrow.down"]
        menu:[UIMenu menuWithTitle:@"排序方式" children:items]];
    sort.accessibilityLabel = @"排序方式";
    NSMutableArray *buttons = [NSMutableArray arrayWithObjects:self.navigationItem.rightBarButtonItem, sort, nil];
    if (self.page == LGUpdates) {
        [buttons addObject:[[UIBarButtonItem alloc] initWithTitle:@"已忽略" style:UIBarButtonItemStylePlain
            target:self action:@selector(showIgnoredUpdates)]];
    }
    if (self.page == LGExplore && !self.categoryName) {
        [buttons addObject:[[UIBarButtonItem alloc] initWithTitle:@"软件源" style:UIBarButtonItemStylePlain
            target:self action:@selector(showSources)]];
    }
    self.navigationItem.rightBarButtonItems = buttons;
}

- (void)showSources {
    [self.navigationController pushViewController:[[LGSourceList alloc] initWithStyle:UITableViewStyleInsetGrouped] animated:YES];
}

- (void)showIgnoredUpdates {
    LGStoreList *list = [[LGStoreList alloc] initWithStyle:UITableViewStyleInsetGrouped];
    list.page = LGIgnored;
    list.title = @"已忽略的更新";
    [self.navigationController pushViewController:list animated:YES];
}

- (void)setIgnored:(BOOL)ignored identifier:(NSString *)identifier {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSMutableArray *ids = [[defaults stringArrayForKey:LGIgnoredApps] mutableCopy] ?: [NSMutableArray new];
    if ([ids containsObject:identifier] == ignored) return;
    if (ignored) [ids addObject:identifier];
    else [ids removeObject:identifier];
    [defaults setObject:ids forKey:LGIgnoredApps];
    LGStoreController *store = self.store;
    NSArray *updates;
    LGSourceRows(LGSourceManager.shared.apps, store.installedByBundleId, [NSSet setWithArray:ids], &updates, NULL);
    store.updates = updates;
    self.navigationController.tabBarItem.badgeValue = updates.count ? @(updates.count).stringValue : nil;
    [self applyFilter];
    LGNotifyPreferencesDidChange(@"ignoredUpdates");
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)path {
    if (self.page != LGUpdates || (NSUInteger)path.row >= self.filteredApps.count) return nil;
    NSString *identifier = self.filteredApps[path.row].bundleId;
    __weak typeof(self) weakSelf = self;
    UIContextualAction *ignore = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal
        title:@"忽略更新" handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) {
            done(YES);
            [weakSelf setIgnored:YES identifier:identifier];
        }];
    ignore.backgroundColor = UIColor.systemOrangeColor;
    UISwipeActionsConfiguration *actions = [UISwipeActionsConfiguration configurationWithActions:@[ignore]];
    actions.performsFirstActionWithFullSwipe = NO;
    return actions;
}

- (void)applyFilter {
    LGStoreController *store = self.store;
    if (!store) return;
    NSString *query = [self.navigationItem.searchController.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSUInteger count;
    if (self.page == LGCategories) {
        _labels = query.length ? [store.categoryNames filteredArrayUsingPredicate:
            [NSPredicate predicateWithFormat:@"SELF CONTAINS[cd] %@", query]] : store.categoryNames;
        count = _labels.count;
    } else {
        NSArray *items = self.page == LGIgnored ?
            LGIgnoredRows([NSUserDefaults.standardUserDefaults stringArrayForKey:LGIgnoredApps], LGSourceManager.shared.appsByBundle, store.lockedSourceIDs) :
            self.categoryName ? store.groups[self.categoryName] :
            (self.page == LGUpdates ? store.updates : store.catalog);
        items = LGSearchApps(items, query);
        self.filteredApps = [NSUserDefaults.standardUserDefaults boolForKey:LGByDate] ? LGNewestFirst(items) : items;
        count = self.filteredApps.count;
    }
    LGSourceManager *manager = LGSourceManager.shared;
    if (!count) {
        UILabel *empty = [UILabel new];
        empty.text = self.page == LGIgnored ? (query.length ? @"没有匹配结果" : @"暂无已忽略的更新") :
            manager.loading ? @"正在读取应用源…" :
            !manager.hasConfiguredSources ? @"尚未配置应用源" :
            query.length ? @"没有匹配结果" :
            manager.errors.count ? @"部分来源读取失败，请下拉重试" :
            self.page == LGUpdates ? @"暂无可用更新" : @"暂无应用";
        empty.textColor = UIColor.secondaryLabelColor;
        empty.textAlignment = NSTextAlignmentCenter;
        empty.numberOfLines = 0;
        self.tableView.backgroundView = empty;
    } else self.tableView.backgroundView = nil;
    [self.tableView reloadData];
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    [self applyFilter];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.page == LGCategories ? _labels.count : self.filteredApps.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (self.page == LGCategories) return _labels.count ? @"按标签浏览" : nil;
    if (!self.filteredApps.count) return nil;
    return [NSString stringWithFormat:self.page == LGUpdates ? @"%lu 个可用更新" : @"%lu 个 App", (unsigned long)self.filteredApps.count];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (self.page == LGIgnored) return @"恢复后，有新版时会再次提醒。";
    if (self.page == LGUpdates && self.filteredApps.count) return @"向左轻扫 App 可忽略该应用的后续更新。";
    return [LGSourceManager.shared.errors componentsJoinedByString:@"\n"];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (self.page == LGCategories) {
        if ((NSUInteger)indexPath.row >= _labels.count) return [UITableViewCell new];
        NSString *label = _labels[indexPath.row];
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"UpdateCell" forIndexPath:indexPath];
        UIListContentConfiguration *content = UIListContentConfiguration.valueCellConfiguration;
        content.text = label;
        content.secondaryText = @([self.store.groups[label] count]).stringValue;
        static NSDictionary *icons;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            icons = @{@"工具":@"wrench.and.screwdriver.fill", @"游戏":@"gamecontroller.fill",
                @"音乐":@"music.note", @"娱乐":@"play.tv.fill", @"社交":@"bubble.left.and.bubble.right.fill",
                @"摄影与录像":@"camera.fill", @"开发工具":@"chevron.left.forwardslash.chevron.right",
                @"效率":@"checklist", @"教育":@"graduationcap.fill", @"图书":@"book.fill",
                @"新闻":@"newspaper.fill", @"生活":@"leaf.fill", @"健康健身":@"heart.fill",
                @"未分类":@"square.grid.2x2.fill"};
        });
        content.image = [UIImage systemImageNamed:icons[label] ?: @"tag.fill"];
        content.imageProperties.reservedLayoutSize = CGSizeMake(28, 28);
        content.imageProperties.tintColor = self.view.tintColor;
        cell.contentConfiguration = content;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    if (indexPath.row < 0 || indexPath.row >= (NSInteger)self.filteredApps.count) {
        return [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    }
    LGSourceApp *app = self.filteredApps[indexPath.row];
    LGEntry *installed = self.store.installedByBundleId[app.bundleId];
    BOOL canUpdate = LGSourceHasUpdateForEntry(app, installed);
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"UpdateCell" forIndexPath:indexPath];
    UIListContentConfiguration *content = UIListContentConfiguration.subtitleCellConfiguration;
    content.text = app.name;
    content.secondaryTextProperties.numberOfLines = self.page == LGUpdates ? 4 : 2;
    content.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    LGSourceVersion *release = app.latestVersion;
    NSString *line = canUpdate ? [NSString stringWithFormat:@"%@ → %@", LGReleaseLabel(installed.version, installed.buildVersion),
        LGReleaseLabel(release.version, release.buildVersion)] : (app.subtitle.length ? app.subtitle : [app.categories componentsJoinedByString:@" · "]);
    NSString *meta = canUpdate ? app.sourceName : [NSString stringWithFormat:@"%@ · %@", app.sourceName, release.version];
    if (release.published && (self.page == LGUpdates || [NSUserDefaults.standardUserDefaults boolForKey:LGByDate])) {
        NSString *date = [NSDateFormatter localizedStringFromDate:release.published dateStyle:NSDateFormatterShortStyle timeStyle:NSDateFormatterNoStyle];
        meta = [NSString stringWithFormat:@"%@ · %@", meta, date];
    }
    content.secondaryText = [NSString stringWithFormat:@"%@\n%@", line, meta];
    if (self.page == LGUpdates && release.releaseNotes.length)
        content.secondaryText = [content.secondaryText stringByAppendingFormat:@"\n%@", release.releaseNotes];
    if (self.page == LGIgnored) {
        content.secondaryText = release ? app.bundleId : @"当前来源不可用";
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        __weak typeof(self) weakSelf = self;
        cell.accessoryView = [UIButton buttonWithConfiguration:UIButtonConfiguration.tintedButtonConfiguration
            primaryAction:[UIAction actionWithTitle:@"恢复" image:nil identifier:nil handler:^(UIAction *sender) {
                [weakSelf setIgnored:NO identifier:app.bundleId];
            }]];
        [cell.accessoryView sizeToFit];
    } else {
        UILabel *action = (UILabel *)cell.accessoryView ?: [UILabel new];
        action.text = canUpdate ? @"更新" : installed ? @"已安装" : @"获取";
        action.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
        action.textColor = installed && !canUpdate ? UIColor.secondaryLabelColor : UIColor.systemBlueColor;
        action.backgroundColor = UIColor.tertiarySystemFillColor;
        action.textAlignment = NSTextAlignmentCenter;
        [action sizeToFit];
        action.frame = CGRectMake(0, 0, action.bounds.size.width + 24, action.bounds.size.height + 10);
        action.layer.cornerRadius = action.bounds.size.height / 2;
        action.clipsToBounds = YES;
        cell.accessoryView = action;
    }
    UIImage *image = app.iconURL ? [LGSourceIcons() objectForKey:app.iconURL.absoluteString] : nil;
    content.image = image ?: [UIImage systemImageNamed:@"app.fill"];
    content.imageProperties.maximumSize = CGSizeMake(56, 56);
    content.imageProperties.reservedLayoutSize = CGSizeMake(56, 56);
    content.imageProperties.cornerRadius = 13;
    cell.contentConfiguration = content;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (self.page == LGCategories) {
        if (indexPath.row >= (NSInteger)_labels.count) return;
        LGStoreList *list = [[LGStoreList alloc] initWithStyle:UITableViewStyleInsetGrouped];
        list.categoryName = _labels[indexPath.row];
        list.title = list.categoryName;
        [self.navigationItem.searchController.searchBar resignFirstResponder];
        [self.navigationController pushViewController:list animated:YES];
        return;
    }
    if (indexPath.row >= (NSInteger)self.filteredApps.count) return;
    if (self.page != LGIgnored) [self showDetailsForApp:self.filteredApps[indexPath.row]];
}

- (void)showDetailsForApp:(LGSourceApp *)app {
    if (self.navigationController.topViewController != self || !app) return;
    app = LGSourceManager.shared.appsByBundle[app.bundleId];
    if (!app) { [self applyFilter]; return; }
    [self.navigationItem.searchController.searchBar resignFirstResponder];
    LGEntry *installed = self.store.installedByBundleId[app.bundleId];
    LGSourceDetail *detail = [LGSourceDetail new];
    detail.app = app;
    detail.installed = installed != nil;
    detail.installedVersion = installed.version;
    detail.installedBuild = installed.buildVersion;
    detail.canUpdate = LGSourceHasUpdateForEntry(app, installed);
    detail.onInstall = self.store.onInstall;
    detail.overrideUserInterfaceStyle = self.overrideUserInterfaceStyle;
    [self.navigationController pushViewController:detail animated:YES];
}

@end

@interface LGCell : UICollectionViewCell
@property(nonatomic, strong) UIView *menuAnchor;
@property(nonatomic, strong) UIImageView *icon;
@property(nonatomic, copy) NSString *representedEntryKey;
@property(nonatomic, copy) NSString *requestedIconKey;
@property(nonatomic, copy) NSString *displayedIconKey;
@property(nonatomic, strong) UILabel *label;
@property(nonatomic, strong) UIImageView *lock;
@property(nonatomic) BOOL showName;
@property(nonatomic) BOOL locked;
@property(nonatomic, strong) UIView *runningLight;
@property(nonatomic, strong) UIButton *closeBadge;
@property(nonatomic, strong) UIImageView *updateBadge;
@property(nonatomic, copy) NSArray<NSString *> *miniKeys;
@property(nonatomic, copy) NSArray<UIImageView *> *miniViews;
@property(nonatomic, copy) void (^onClose)(void);
- (void)setRunning:(BOOL)running;
- (void)lgShowIcon:(UIImage *)image animated:(BOOL)animated;
- (void)lgShowPlaceholder;
@end
@implementation LGCell
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _icon = [UIImageView new];
        _icon.contentMode = UIViewContentModeScaleAspectFit;
        _icon.backgroundColor = UIColor.tertiarySystemFillColor;
        _icon.clipsToBounds = YES;
        _icon.layer.cornerCurve = kCACornerCurveContinuous;
        _label = [UILabel new];
        _label.font = [UIFont systemFontOfSize:12];
        _label.textColor = UIColor.labelColor;
        _label.textAlignment = NSTextAlignmentCenter;
        _label.lineBreakMode = NSLineBreakByTruncatingTail;
        _lock = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"lock.fill"]];
        _lock.contentMode = UIViewContentModeCenter;
        _lock.tintColor = UIColor.whiteColor;
        _lock.backgroundColor = [UIColor colorWithWhite:0 alpha:0.62];
        _lock.layer.cornerRadius = 9;
        _lock.clipsToBounds = YES;
        _lock.hidden = YES;
        _runningLight = [UIView new];
        _runningLight.userInteractionEnabled = NO;
        _runningLight.backgroundColor = UIColor.systemGreenColor;
        _runningLight.layer.cornerRadius = 5;
        _runningLight.layer.borderWidth = 1.5;
        _runningLight.layer.borderColor = UIColor.whiteColor.CGColor;
        _runningLight.hidden = YES;
        _closeBadge = [UIButton buttonWithType:UIButtonTypeCustom];
        [_closeBadge setImage:LGCloseBadgeImage(19) forState:UIControlStateNormal];
        _closeBadge.hidden = YES;
        [_closeBadge addTarget:self action:@selector(closeTapped) forControlEvents:UIControlEventTouchUpInside];
        _updateBadge = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"arrow.up.circle.fill"]];
        _updateBadge.tintColor = UIColor.systemBlueColor;
        _updateBadge.backgroundColor = UIColor.systemBackgroundColor;
        _updateBadge.layer.cornerRadius = 10;
        _updateBadge.layer.masksToBounds = YES;
        _updateBadge.hidden = YES;
        [self.contentView addSubview:_icon];
        [self.contentView addSubview:_lock];
        [self.contentView addSubview:_runningLight];
        [self.contentView addSubview:_closeBadge];
        [self.contentView addSubview:_updateBadge];
        [self.contentView addSubview:_label];
        self.backgroundColor = UIColor.clearColor;
        self.contentView.backgroundColor = UIColor.clearColor;
        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitButton;
    }
    return self;
}
- (void)setLocked:(BOOL)locked {
    _locked = locked;
    self.lock.hidden = !locked;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat size = LGIconSide(self.bounds.size.width, self.traitCollection.userInterfaceIdiom == UIUserInterfaceIdiomPad,
                             [NSUserDefaults.standardUserDefaults doubleForKey:LGIconScale]);
    size = MIN(size, MAX(0, self.bounds.size.height - (_showName ? 29 : 12)));
    _icon.bounds = CGRectMake(0, 0, size, size);
    _icon.center = CGPointMake(self.bounds.size.width / 2, 6 + size / 2);
    CGFloat iconLeft = _icon.center.x - size / 2;
    CGFloat iconRight = iconLeft + size;
    CGFloat iconTop = _icon.center.y - size / 2;
    CGFloat iconBottom = iconTop + size;
    _icon.layer.cornerRadius = size * 0.2237;
    for (NSUInteger i=0; i<_miniViews.count; i++) {
        UIImageView *mini = _miniViews[i];
        mini.frame = LGFolderMiniFrame(size, i);
        mini.layer.cornerRadius = mini.bounds.size.width * 0.224;
    }
    _lock.frame = CGRectMake(iconRight-19, iconBottom-19, 18, 18);
    _runningLight.frame = CGRectMake(_locked ? iconLeft + 2 : iconRight - 12, iconBottom - 12, 10, 10);
    CGFloat badgeSize = 24;
    _closeBadge.frame = CGRectMake(iconRight-badgeSize+4,
                                   iconTop-5, badgeSize, badgeSize);
    _updateBadge.frame = CGRectMake(iconLeft-4, iconTop-4, 20, 20);
    _label.frame = CGRectMake(1, size+11, self.bounds.size.width-2, 18);
    _label.hidden = !self.showName;
}
// UIKit owns the icon throughout context-menu lift and dismissal.
- (void)setRunning:(BOOL)running {
    self.runningLight.hidden = !running;
    self.closeBadge.hidden = !running;
    self.accessibilityValue = running ? @"正在运行" : nil;
}
- (void)setUpdateAvailable:(BOOL)available {
    self.updateBadge.hidden = !available;
}
- (void)prepareForReuse {
    [super prepareForReuse];
    self.runningLight.hidden = YES;
    self.closeBadge.hidden = YES;
    self.updateBadge.hidden = YES;
    self.onClose = nil;
    self.contentView.alpha = 1;
    [self.contentView.layer removeAnimationForKey:@"lg.arrange"];
    [self.icon.layer removeAllAnimations];
    self.icon.hidden = NO;
    self.representedEntryKey = nil;
    [self lgShowPlaceholder];
}
// A standalone cell retains the actual images even after UIKit recycles the source.
- (LGCell *)dragCopy {
    LGCell *copy = [[LGCell alloc] initWithFrame:self.bounds];
    copy.representedEntryKey = self.representedEntryKey;
    copy.requestedIconKey = self.requestedIconKey;
    copy.displayedIconKey = self.displayedIconKey;
    copy.icon.image = self.icon.image;
    copy.icon.backgroundColor = self.icon.backgroundColor;
    copy.miniKeys = self.miniKeys;
    NSMutableArray *minis = [NSMutableArray new];
    for (UIImageView *source in self.miniViews) {
        UIImageView *mini = [[UIImageView alloc] initWithImage:source.image];
        mini.contentMode = source.contentMode;
        mini.backgroundColor = source.backgroundColor;
        mini.clipsToBounds = YES;
        mini.layer.cornerCurve = kCACornerCurveContinuous;
        [copy.icon addSubview:mini];
        [minis addObject:mini];
    }
    copy.miniViews = minis;
    copy.label.text = self.label.text;
    copy.showName = self.showName;
    copy.locked = self.locked;
    copy.runningLight.hidden = self.runningLight.hidden;
    copy.closeBadge.hidden = self.closeBadge.hidden;
    copy.updateBadge.hidden = self.updateBadge.hidden;
    copy.isAccessibilityElement = NO;
    copy.accessibilityElementsHidden = YES;
    copy.userInteractionEnabled = NO;
    return copy;
}

- (void)keepImagesIn:(NSMutableDictionary *)images {
    if (self.displayedIconKey.length && self.icon.image) images[self.displayedIconKey] = self.icon.image;
    for (NSUInteger i = 0; i < self.miniKeys.count; i++) {
        if (self.miniKeys[i].length && self.miniViews[i].image) images[self.miniKeys[i]] = self.miniViews[i].image;
    }
}

- (BOOL)needsImageKey:(NSString *)key {
    return LGIconRequestMatches(key, self.requestedIconKey) || [self.miniKeys containsObject:key];
}

- (void)acceptImage:(UIImage *)image key:(NSString *)key {
    if (self.miniKeys.count) {
        NSUInteger index = [self.miniKeys indexOfObject:key];
        if (index < self.miniViews.count) self.miniViews[index].image = image;
    } else if (LGIconRequestMatches(key, self.requestedIconKey)) {
        [self lgShowIcon:image animated:self.displayedIconKey != nil];
        self.displayedIconKey = key;
    }
}

- (void)closeTapped {
    if (self.onClose) self.onClose();
}
// A cache hit is final on its first paint. Only a cache miss or a genuine
// appearance change transitions, without blanking an already correct app image.
- (void)lgShowIcon:(UIImage *)image animated:(BOOL)animated {
    if (!image || self.icon.image == image) return;
    void (^update)(void) = ^{ self.icon.backgroundColor = UIColor.clearColor; self.icon.image = image; };
    [self.icon.layer removeAnimationForKey:@"lg.icon.contents"];
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        CATransition *fade = [CATransition animation];
        fade.type = kCATransitionFade;
        fade.duration = 0.14;
        [self.icon.layer addAnimation:fade forKey:@"lg.icon.contents"];
        update();
    } else {
        [UIView performWithoutAnimation:update];
    }
}
- (void)lgShowPlaceholder {
    [self.contentView.layer removeAnimationForKey:@"lg.drop"];
    [self.layer removeAnimationForKey:@"lg.reorder"];
    for (UIImageView *view in self.miniViews) [view removeFromSuperview];
    self.miniViews = nil;
    self.miniKeys = nil;
    self.requestedIconKey = nil;
    [self.icon.layer removeAnimationForKey:@"lg.icon.contents"];
    self.icon.image = nil;
    self.icon.backgroundColor = UIColor.tertiarySystemFillColor;
    self.displayedIconKey = nil;
}
@end

#pragma mark - Settings sheet

// The grid settings page is pushed from LCPlus settings. It is self-contained:
// every control writes NSUserDefaults and posts a change notification; mounted grid
// overlays apply the change immediately.
@interface LGGridSettingsViewController : UIViewController <PHPickerViewControllerDelegate>
@property(nonatomic) NSInteger columns;
@property(nonatomic) BOOL showNames;
@property(nonatomic) BOOL compactTop;
@property(nonatomic) BOOL hasBackground;
@property(nonatomic) BOOL allowNativeList;
@property(nonatomic) CGFloat iconScale;
@property(nonatomic) UIUserInterfaceStyle appearance;
@property(nonatomic, strong) UILabel *iconScaleLabel;
@property(nonatomic, strong) UIButton *backgroundChooseButton;
@property(nonatomic, strong) UIButton *backgroundRemoveButton;
- (UIView *)rowWithTitle:(NSString *)title control:(UIView *)control;
- (UIView *)cardWithRows:(NSArray<UIView *> *)rows;
- (UIView *)separator;
- (UIButton *)pillButton:(NSString *)title action:(SEL)action;
- (UIView *)settingCardWithTitle:(UIView *)title control:(UIControl *)control;
@end

// LiveContainer 的原生应用设置页由原生 app banner 的 delegate 推入。这里通过定位
// 原生列表中的 banner、调用它自己的 @objc 双击处理入口来复用完整原生设置页。
@interface LGNativeBannerTapGestureRecognizer : UITapGestureRecognizer
@end

@implementation LGNativeBannerTapGestureRecognizer
- (CGPoint)locationInView:(UIView *)view {
    return CGPointMake(-100000.0, -100000.0);
}
@end

static void LGCollectScrollViewsOutsideView(UIView *root, UIView *exclude, NSMutableArray<UIScrollView *> *out) {
    if (!root || root == exclude) return;
    if ([root isKindOfClass:UIScrollView.class]) [out addObject:(UIScrollView *)root];
    for (UIView *sub in root.subviews) LGCollectScrollViewsOutsideView(sub, exclude, out);
}

static UIView *LGFindDescendantViewWithClass(UIView *root, UIView *exclude, NSString *classNeedle) {
    if (!root || root == exclude || classNeedle.length == 0) return nil;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:root];
    NSUInteger index = 0;
    while (index < queue.count && index < 5000) {
        UIView *view = queue[index++];
        if ([NSStringFromClass(view.class) containsString:classNeedle]) return view;
        for (UIView *sub in view.subviews) {
            if (sub == exclude) continue;
            [queue addObject:sub];
        }
    }
    return nil;
}

static UIScrollView *LGEnclosingScrollView(UIView *view) {
    for (UIView *v = view; v; v = v.superview) {
        if ([v isKindOfClass:UIScrollView.class]) return (UIScrollView *)v;
    }
    return nil;
}

static UIViewController *LGBannerControllerForView(UIView *view) {
    for (UIResponder *r = view; r; r = r.nextResponder) {
        if ([r isKindOfClass:UIViewController.class] &&
            [NSStringFromClass(r.class) containsString:@"LCAppBannerViewController"]) {
            return (UIViewController *)r;
        }
    }
    return nil;
}

@interface LGGridController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegateFlowLayout, UISearchBarDelegate, PHPickerViewControllerDelegate, UIGestureRecognizerDelegate>
@property(nonatomic, strong) UIView *panel;
@property(nonatomic, strong) UIImageView *backgroundView;
@property(nonatomic, strong) UIView *dimView;
@property(nonatomic, strong) UICollectionView *collection; // current space (or global search)
@property(nonatomic, strong) UIScrollView *spacesPager;
@property(nonatomic, strong) UIPageControl *spaceControl;
@property(nonatomic, strong) NSMutableDictionary<NSString *, UICollectionView *> *spaceCollections;
@property(nonatomic, strong) NSMutableSet<NSString *> *loadedSpaces;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *spaceOffsets;
@property(nonatomic, strong) NSArray<NSDictionary *> *spaces;
@property(nonatomic, strong) NSArray<NSString *> *displaySpaceIDs;
@property(nonatomic, strong) NSDictionary<NSString *, LGEntry *> *allEntriesByKey;
@property(nonatomic, strong) NSDictionary<NSString *, NSArray<LGEntry *> *> *spaceEntries;
@property(nonatomic, copy) NSString *currentSpaceID;
@property(nonatomic) BOOL layingOutSpaces;
@property(nonatomic, strong) NSArray<NSDictionary *> *dragOriginalSpaces;
@property(nonatomic, copy) NSString *dragOriginalSpaceID;
@property(nonatomic, strong) LGCell *dragPreview;
@property(nonatomic) CGPoint dragTouchOffset;
@property(nonatomic, strong) NSTimer *dragTimer;
@property(nonatomic) NSInteger dragEdge;
@property(nonatomic) CFTimeInterval dragEdgeSince;
@property(nonatomic) CFTimeInterval spaceAnimationUntil;
@property(nonatomic) BOOL spaceTransitioning;
@property(nonatomic) CFTimeInterval lastDragTick;
@property(nonatomic, strong) id inactiveObserver;
@property(nonatomic, strong) UISearchBar *search;
// The host draws "App" as a large title inside its navigation bar, which sits above
// our overlay. In grid mode that bar is covered, so the title is reproduced here with
// the same font and inset to keep the page visually identical.
@property(nonatomic, strong) UILabel *titleLabel;
// Native hides its search field until the list is pulled down; mirror that instead of
// parking an always-visible field above the icons.
@property(nonatomic) BOOL searchRevealed;
@property(nonatomic) CFTimeInterval searchToggleTime;
@property(nonatomic) CFTimeInterval lastRunningCheck;
// Host recognizers we already made wait for the nav guard. Without this the 0.5s
// rescan re-applied requireGestureRecognizerToFail: to the same objects and logged
// once per scan, which is what flooded the device log.
@property(nonatomic, strong) NSHashTable<UIGestureRecognizer *> *adoptedGestures;
@property(nonatomic) BOOL loggedNavAdoption;
// Single floating entry point. Tap toggles grid / native list; long press opens
// LCPlus settings, where the grid settings page now lives.
@property(nonatomic, strong) UIButton *switchButton;
// 应用源 / 更新入口（更新数量显示为角标）
@property(nonatomic, strong) UIButton *updateButton;
@property(nonatomic, strong) UILabel *updateBadgeLabel;
@property(nonatomic, copy) NSDictionary<NSString *, LGSourceApp *> *updatesByEntryKey;
@property(nonatomic, strong) NSArray<LGEntry *> *entries;
@property(nonatomic, strong) NSMutableSet<NSString *> *failedIcons;
@property(nonatomic, copy) NSString *lastIconContext;
@property(nonatomic) BOOL nativeMode;
@property(nonatomic) BOOL needsReturnRefresh;
@property(nonatomic) BOOL wasAway;
@property(nonatomic, strong) LGInstallRing *installRing;
@property(nonatomic, copy) NSString *installIconKey;
@property(nonatomic, strong) LGEntry *pendingInstall;
@property(nonatomic, copy) NSString *pendingPage;
@property(nonatomic) NSUInteger pendingSlot;
@property(nonatomic, weak) UIViewController *progressInjector;
@property(nonatomic, weak) UIProgressView *importSource;
@property(nonatomic) CFTimeInterval importMissingSince;
@property(nonatomic, strong) UIImage *importIcon;
@property(nonatomic) NSInteger importProbe;
@property(nonatomic, strong) id importBundleID;
@property(nonatomic) BOOL importWasHidden, importEnded;
@property(nonatomic) float importLastValue;
@property(nonatomic) CFTimeInterval importLastChange;
@property(nonatomic) CFTimeInterval nextInjectorLookup;
@property(nonatomic, strong) LGInstallDownloader *installDownloader;
@property(nonatomic, strong) NSTimer *installProgressTimer;
@property(nonatomic, strong) LGSourceApp *installTarget;
@property(nonatomic) NSUInteger installGeneration;
@property(nonatomic, weak) UIProgressView *mutedInstallBar;
@property(nonatomic) CGFloat installBarAlpha;
@property(nonatomic) CFTimeInterval installStartTime;
@property(nonatomic) CFTimeInterval installLastChange;
@property(nonatomic) float installLastProgress;
@property(nonatomic, strong) NSURL *installTempURL;
@property(nonatomic) BOOL sawNativeInstallProgress;
@property(nonatomic) NSUInteger installProgressTicks;
@property(nonatomic) CFTimeInterval awaySince;
@property(nonatomic) NSUInteger lastLoggedCount;
@property(nonatomic) BOOL nativeSettingsScanInProgress;
@property(nonatomic, strong) NSSet<NSString *> *lgCachedRunningUUIDs;
@property(nonatomic) CFTimeInterval lgCachedRunningUUIDsAt;
@property(nonatomic, strong) LAContext *unlockContext;
@property(nonatomic) NSUInteger footerTapCount;
@property(nonatomic) CFTimeInterval lastFooterTap;
@property(nonatomic) BOOL draggingCell;
@property(nonatomic) BOOL arranging;
@property(nonatomic, strong) UIButton *layoutButton;
@property(nonatomic, copy) NSArray<UIBarButtonItem *> *savedLeftItems;
@property(nonatomic, copy) NSArray<UIBarButtonItem *> *savedRightItems;
@property(nonatomic) BOOL layoutEditor;
@property(nonatomic, weak) LGGridController *layoutOwner;
@property(nonatomic, weak) LGGridController *activeEditor;
@property(nonatomic, copy) NSArray<NSDictionary *> *folders;
@property(nonatomic, copy) NSDictionary<NSString *, LGEntry *> *folderTiles;
@property(nonatomic, copy) NSString *openFolderID;
@property(nonatomic, strong) UIView *folderCard;
@property(nonatomic, strong) UILabel *folderTitle;
@property(nonatomic, strong) UIPageControl *folderDots;
@property(nonatomic, strong) UIControl *folderBackdrop;
@property(nonatomic, strong) UIVisualEffectView *folderBlur;
@property(nonatomic, strong) UIView *folderShade;
@property(nonatomic, strong) UIView *folderHomeSnapshot;
@property(nonatomic, copy) NSDictionary<NSString *, UIImage *> *folderHomeImages;
@property(nonatomic) CFTimeInterval folderAnimationUntil;
@property(nonatomic) BOOL searchChangedDuringDrag;
@property(nonatomic) CGRect folderIconRect;
@property(nonatomic) CGRect homePagerRect;
@property(nonatomic, copy) NSDictionary *sortPreferences;
@property(nonatomic, readonly) BOOL followSort;
@property(nonatomic, copy) NSArray<LGEntry *> *scanOrder;
@property(nonatomic, copy) NSString *lastManualPage;
@property(nonatomic, strong) UIButton *footer;
@property(nonatomic, strong) UILongPressGestureRecognizer *longPress;
@property(nonatomic, strong) NSIndexPath *pressIndexPath;
@property(nonatomic, strong) LGEntry *pressEntry;
@property(nonatomic) CGFloat lastTopInset;
@property(nonatomic) CFTimeInterval headerHoldUntil;
@property(nonatomic) UIEdgeInsets lastSafeInsets;
@property(nonatomic, strong) NSMutableSet<NSString *> *pendingIcons;
@property(nonatomic, strong) NSDictionary<NSString *, UIImage *> *transitionIcons;
@property(nonatomic, strong) NSObject *menuBindingID;
@property(nonatomic, strong) UIContextMenuConfiguration *activeGridMenu;
@property(nonatomic, copy) dispatch_block_t afterGridMenu;
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *iconQueue;
@property(nonatomic) BOOL iconDrainScheduled;
@property(nonatomic, strong) LGEntry *iconPickerEntry;
@property(nonatomic, strong) id nativeSearchObserver;
// LiveContainer search bars we hid in grid mode, kept for restoration.
@property(nonatomic, strong) NSMapTable<UIView *, NSNumber *> *suppressedSearchViews;
@property(nonatomic) CFTimeInterval lastSuppressTime;
// Swallows double taps in the host navigation area, which would otherwise wake
// LiveContainer's searchable and cover the grid.
@property(nonatomic, strong) UITapGestureRecognizer *navTapGuard;
// While the grid covers the page, the native list underneath must not react to
// anything: the "expand search" state is reached through the list's own gestures
// (double tap / scroll to top), which live below our overlay and are therefore out
// of reach for a guard attached to the navigation bar.
@property(nonatomic, weak) UICollectionView *suppressedGrid;
@property(nonatomic, strong) UISearchController *detachedSearch;
@property(nonatomic, weak) UIButton *nativeListSortButton;
@property(nonatomic, strong) NSHashTable<UIView *> *hostDisabledViews;
@property(nonatomic, strong) NSHashTable<UIGestureRecognizer *> *hostDisabledGestures;
@property(nonatomic, strong) NSHashTable<UIScrollView *> *hostFrozenScrollViews;
- (CGFloat)lgTopInset;
- (void)lgSyncLayout;
- (void)bindNativeSortMenu;
- (void)lgSuppressNativeSearch:(BOOL)suppress;
- (void)lgEnsureNavGuard;
- (void)scheduleNextIcon;
- (void)requestHiddenUnlock;
- (void)applyAppearance;
- (void)syncIconAppearance;
- (void)refreshVisibleIcons;
- (void)updateIconLayout;
- (void)lgLaunchEntry:(LGEntry *)entry;
- (void)lgOpenAppSettingsForEntry:(LGEntry *)entry;
- (UIScrollView *)lgNativeListScrollView;
- (UIViewController *)lgFindNativeBannerInScrollView:(UIScrollView *)scrollView entry:(LGEntry *)entry;
- (BOOL)lgTriggerNativeSettingsForBanner:(UIViewController *)banner;
- (void)lgPresentLCPlusAppSettingsForEntry:(LGEntry *)entry;
- (void)lgScanNativeListForEntry:(LGEntry *)entry scrollView:(UIScrollView *)scrollView originalOffset:(CGPoint)originalOffset offset:(CGFloat)offset;
- (BOOL)lgLaunchViaHostAPI:(LGEntry *)entry;
- (void)lgLaunchHiddenEntryDirectly:(LGEntry *)entry;
- (NSSet<NSString *> *)lgQueryRunningMultitaskUUIDs;
- (NSSet<NSString *> *)lgCachedRunningMultitaskUUIDs;
- (BOOL)lgEntryIsRunning:(LGEntry *)entry activeUUIDs:(NSSet<NSString *> *)activeUUIDs;
- (BOOL)lgHandleRunningGuest:(LGEntry *)entry;
- (void)lgUpdateTabVisibility;
- (void)lgUpdateTabVisibilityForce:(BOOL)force;
- (NSNumber *)lgAppsTabState;
- (NSString *)lgAppsTabTitle;
- (NSNumber *)lgSelectedTabViaAccessibility:(NSString *)apps;
- (NSNumber *)lgNavTitleState:(NSString *)apps;
- (BOOL)lgViewOnScreen:(UIView *)view;
- (CGRect)lgNativeTitleFrame;
@property(nonatomic) CFTimeInterval lastLaunchTime;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *recentLaunches;
@property(nonatomic) CFTimeInterval tapTime;
@property(nonatomic) CFTimeInterval lastTabCheck;
@property(nonatomic) BOOL onAppsTab;
@property(nonatomic) CFTimeInterval lastNativeTitleProbe;
@property(nonatomic) CGRect cachedNativeTitleFrame;
@property(nonatomic, strong) UIFont *cachedNativeTitleFont;
@property(nonatomic, weak) UITabBar *cachedTabBar;
- (void)lgCollapseHostSearchIfNeeded;
- (void)lgAdoptHostDoubleTaps:(UIView *)root;
- (CGFloat)lgNavButtonBottomInBar:(UIView *)bar;
- (void)lgRefreshRunningBadges;
- (void)lgCloseEntry:(LGEntry *)entry;
- (void)lgLayoutContentWithWidth:(CGFloat)w height:(CGFloat)h top:(CGFloat)top safe:(UIEdgeInsets)safe;
- (void)setSearchRevealed:(BOOL)revealed animated:(BOOL)animated;
- (void)lgUpdateSwitchButton;
- (void)toggleMode;
- (void)handleSwitchLongPress:(UILongPressGestureRecognizer *)gesture;
- (void)lgFreezeHostContent:(BOOL)freeze;
- (void)refresh;
- (void)finishSpaceDragCancelled:(BOOL)cancelled;
- (void)rebuildSpaces:(NSArray *)results;
- (void)layoutSpacesAligned:(BOOL)aligned;
- (void)updateVisibleSpaces;
- (void)reloadSpaceCells;
- (NSArray<LGEntry *> *)entriesForCollection:(UICollectionView *)collection;
@end

// Only the LC host installs this observer. The weak reference lets cancellation
// and unsigned installs finish even if the parent never reaches 100 percent.
static __weak NSProgress *LGImportProgress;
static NSTimer *LGImportTimer;
static void LGObserveImport(NSProgress *progress);

@implementation LGGridController
- (BOOL)hasNativeGrid {
    return LGNativeAppPageName(NSStringFromClass(self.parentViewController.class));
}
- (void)loadView {
    self.view = [LGPassView new];
    self.overrideUserInterfaceStyle = LGPreferredAppearance();
    self.view.backgroundColor = UIColor.clearColor;
    self.failedIcons = [NSMutableSet new];
    self.menuBindingID = [NSObject new];
    self.pendingIcons = [NSMutableSet new];
    self.iconQueue = [NSMutableArray new];
    self.suppressedSearchViews = [NSMapTable weakToStrongObjectsMapTable];
    self.hostDisabledViews = [NSHashTable weakObjectsHashTable];
    self.hostDisabledGestures = [NSHashTable weakObjectsHashTable];
    self.hostFrozenScrollViews = [NSHashTable weakObjectsHashTable];
    self.adoptedGestures = [NSHashTable weakObjectsHashTable];
    self.entries = @[];
    self.panel = [UIView new];
    self.panel.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.panel.accessibilityViewIsModal = YES;
    [self.view addSubview:self.panel];
    // Background layers sit at the bottom of the panel so the whole page (including
    // the strip under the tab bar) stays opaque.
    self.backgroundView = [UIImageView new];
    self.backgroundView.contentMode = UIViewContentModeScaleAspectFill;
    self.backgroundView.clipsToBounds = YES;
    self.backgroundView.hidden = YES;
    [self.panel addSubview:self.backgroundView];
    self.dimView = [UIView new];
    self.dimView.backgroundColor = [UIColor colorWithWhite:0 alpha:0.35];
    self.dimView.userInteractionEnabled = NO;
    self.dimView.hidden = YES;
    [self.panel addSubview:self.dimView];
    self.titleLabel = [UILabel new];
    self.titleLabel.text = @"App";
    // Use the font captured from the host's own large title in a previous session.
    // Without it the first frames draw with the UIFontMetrics-scaled fallback (39pt
    // line height) and the title visibly shrinks once the probe replaces it with the
    // host's font (37pt) — the "title shrinks a little on launch" reported on
    // 2026-11-13. Same story as the title x: measure once, keep forever.
    UIFont *savedTitleFont = nil;
    NSData *fontData = [NSUserDefaults.standardUserDefaults dataForKey:LGTitleFont];
    if (fontData) {
        savedTitleFont = [NSKeyedUnarchiver unarchivedObjectOfClass:UIFont.class fromData:fontData error:nil];
    }
    if ([savedTitleFont isKindOfClass:UIFont.class]) {
        self.titleLabel.font = savedTitleFont;
        self.titleLabel.adjustsFontForContentSizeCategory = NO;
    } else {
        // First ever launch: no measurement yet. Explicit bold, because
        // preferredFontForTextStyle does not guarantee the nav-bar weight.
        UIFont *titleBase = [UIFont systemFontOfSize:34 weight:UIFontWeightBold];
        self.titleLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleLargeTitle] scaledFontForFont:titleBase];
        self.titleLabel.adjustsFontForContentSizeCategory = YES;
    }
    self.titleLabel.textColor = UIColor.labelColor;
    [self.panel addSubview:self.titleLabel];
    self.search = [UISearchBar new];
    self.search.searchBarStyle = UISearchBarStyleMinimal;
    self.search.placeholder = @"搜索";
    self.search.delegate = self;
    self.search.hidden = YES;   // revealed by pulling the grid down, like the host
    self.search.searchTextField.backgroundColor = UIColor.tertiarySystemFillColor;
    [self.panel addSubview:self.search];
    self.currentSpaceID = self.layoutOwner.currentSpaceID ?: LGSessionSpaceID ?: LGHomeSpace;
    self.spaceCollections = [NSMutableDictionary new];
    self.loadedSpaces = [NSMutableSet new];
    self.spaceOffsets = [NSMutableDictionary new];
    self.spacesPager = [UIScrollView new];
    self.spacesPager.pagingEnabled = YES;
    self.spacesPager.delaysContentTouches = NO;
    self.spacesPager.directionalLockEnabled = YES;
    self.spacesPager.showsHorizontalScrollIndicator = NO;
    self.spacesPager.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.spacesPager.delegate = self;
    [self.panel addSubview:self.spacesPager];
    self.spaceControl = [UIPageControl new];
    self.spaceControl.pageIndicatorTintColor = UIColor.tertiaryLabelColor;
    self.spaceControl.currentPageIndicatorTintColor = UIColor.labelColor;
    self.spaceControl.accessibilityLabel = @"应用空间";
    self.spaceControl.accessibilityHint = @"主空间左右各最多两个空间；拖动图标到边缘可创建空间";
    [self.spaceControl addTarget:self action:@selector(spaceControlChanged:) forControlEvents:UIControlEventValueChanged];
    [self.panel addSubview:self.spaceControl];
    // One floating button: tap switches layout, long press opens settings. The icon
    // shows the *target* mode, so it reads as "go there".
    self.switchButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.switchButton.configuration = LGFloatingGlassButtonConfiguration();
    [self.switchButton addTarget:self action:@selector(toggleMode) forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *switchPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleSwitchLongPress:)];
    switchPress.minimumPressDuration = 0.45;
    [self.switchButton addGestureRecognizer:switchPress];
    [self.view addSubview:self.switchButton];

    self.updateButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.updateButton.configuration = LGFloatingGlassButtonConfiguration();
    self.updateButton.accessibilityLabel = @"应用源与更新";
    [self.updateButton addTarget:self action:@selector(openSourceList) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.updateButton];
    self.updateBadgeLabel = [UILabel new];
    self.updateBadgeLabel.font = [UIFont systemFontOfSize:10 weight:UIFontWeightBold];
    self.updateBadgeLabel.textColor = UIColor.whiteColor;
    self.updateBadgeLabel.backgroundColor = UIColor.systemRedColor;
    self.updateBadgeLabel.textAlignment = NSTextAlignmentCenter;
    self.updateBadgeLabel.layer.cornerRadius = 8;
    self.updateBadgeLabel.layer.masksToBounds = YES;
    self.updateBadgeLabel.hidden = YES;
    self.updateButton.clipsToBounds = NO;
    [self.updateButton addSubview:self.updateBadgeLabel];
    self.updatesByEntryKey = @{};
    [self lgUpdateSwitchButton];
    [self lgUpdateSourceButton];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(lgSourcesDidUpdate:)
                                                 name:LGSourceManagerDidUpdateNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(lgPreferencesDidChange:)
                                                 name:LGPreferencesDidChangeNotification
                                               object:nil];
    self.longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
    self.longPress.minimumPressDuration = 0.14;
    self.longPress.enabled = NO;
    self.layoutButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.layoutButton.hidden = YES;
    self.layoutButton.configuration = UIButtonConfiguration.tintedButtonConfiguration;
    [self.layoutButton addTarget:self action:@selector(endLayoutMode) forControlEvents:UIControlEventTouchUpInside];
    [self.panel addSubview:self.layoutButton];
    self.longPress.delegate = self;   // keep long press off the close badge
    [self.spacesPager addGestureRecognizer:self.longPress];
    // A control is excluded from the host's double-tap guard. Count taps ourselves
    // so slight position/timing changes do not fail UIKit's strict triple-tap recognizer.
    self.footer = [UIButton buttonWithType:UIButtonTypeCustom];
    self.footer.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.footer.titleLabel.adjustsFontForContentSizeCategory = YES;
    [self.footer setTitleColor:UIColor.secondaryLabelColor forState:UIControlStateNormal];
    [self.footer addTarget:self action:@selector(footerTapped:) forControlEvents:UIControlEventTouchUpInside];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(hiddenVisibilityChanged:) name:LGHiddenVisibilityChanged object:nil];
    [self.panel addSubview:self.footer];
    // LiveContainer may show its own search field at the top. Mirror its text into
    // our filter so typing there actually filters the grid (the native list is hidden).
    __weak typeof(self) weakSelf = self;
    self.nativeSearchObserver = [NSNotificationCenter.defaultCenter addObserverForName:UITextFieldTextDidChangeNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        [weakSelf mirrorNativeSearchText:note.object];
    }];
    self.inactiveObserver = [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        [weakSelf finishSpaceDragCancelled:YES];
    }];
    self.nativeMode = !self.layoutEditor && LGSessionNativeMode;
    self.cachedNativeTitleFrame = CGRectNull;   // nothing measured yet; drives the fast retry
    self.onAppsTab = YES;   // until the tab probe says otherwise
    if (self.layoutEditor) {
        self.switchButton.hidden = self.updateButton.hidden = YES;
        self.footer.userInteractionEnabled = NO;
        self.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
        [self setEditingGrid:YES];
    } else [self applyMode];
    [self loadBackground];
    [self refresh];
}
// SwiftUI replaces the progress spinner with the add button during installation.
// Keep the last stable button baseline until the toolbar finishes its transition.
- (BOOL)lgHoldHeader {
    return !self.nativeMode && !self.layoutEditor &&
        (self.savedRightItems || self.installProgressTimer || (self.installRing && !self.installTarget) ||
         CACurrentMediaTime() < self.headerHoldUntil);
}

- (CGFloat)lgTopInset {
    // Anchor on the bar's *buttons*, not on the bar's height. The bar grows by ~52pt
    // for the large title and again by ~52pt when the search field is revealed; both
    // of those are counted from the same button row, which never moves. Anything
    // derived from the total height therefore needs to know which state it is in.
    UINavigationController *nav = self.navigationController;
    BOOL sameGeometry = self.lastTopInset > 0 && CGSizeEqualToSize(self.panel.bounds.size, self.view.bounds.size)
        && fabs(self.lastSafeInsets.top - self.view.safeAreaInsets.top) < 0.5;
    if (nav && !nav.navigationBarHidden && nav.navigationBar) {
        CGFloat bottom = [self lgNavButtonBottomInBar:nav.navigationBar];
        // Native leaves ~22pt between the button row and the large title; the title
        // itself is drawn another 8pt lower, so 12 here lands on the same line.
        if (bottom > 0) return bottom + 12;
        if (sameGeometry) return self.lastTopInset;
        CGFloat status = self.view.window.safeAreaInsets.top;
        if (status <= 0) status = self.view.safeAreaInsets.top;
        CGFloat row = (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) ? 50 : 44;
        return status + row;
    }
    return sameGeometry ? self.lastTopInset : self.view.safeAreaInsets.top;
}

// Bottom of the lowest *non-search* control inside the navigation bar. Buttons live in
// the bar's content row and are the one thing that stays put across large-title and
// search-expanded states.
- (CGFloat)lgNavButtonBottomInBar:(UIView *)bar {
    CGFloat best = 0;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:bar];
    NSUInteger visited = 0;
    while (queue.count > 0 && visited < 300) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        visited++;
        NSString *name = NSStringFromClass(view.class);
        BOOL isSearch = [name rangeOfString:@"Search" options:NSCaseInsensitiveSearch].location != NSNotFound;
        if (view.hidden || view.alpha < 0.05 || isSearch) continue;
        if ([view isKindOfClass:UIControl.class]) {
            CGRect frame = [view convertRect:view.bounds toView:self.view];
            if (CGRectGetHeight(frame) > 8 && CGRectGetMaxY(frame) > 0) {
                CGFloat bottom = CGRectGetMaxY(frame);
                if (!best || bottom < best) best = bottom;
            }
        }
        if (view.subviews.count > 0 && visited < 300) [queue addObjectsFromArray:view.subviews];
    }
    return best;
}
- (BOOL)gridIsMoving {
    return self.draggingCell || self.spacesPager.dragging || self.spacesPager.decelerating ||
        (self.spaceTransitioning && CACurrentMediaTime() < self.spaceAnimationUntil) ||
        CACurrentMediaTime() < self.folderAnimationUntil ||
        self.collection.dragging || self.collection.decelerating;
}

// Navigation bar large-title collapse changes geometry without changing our
// bounds, so viewDidLayoutSubviews never fires and the header keeps its old
// offset (the big blank above the toolbar). Re-layout when that geometry moves.
- (void)lgSyncLayout {
    // Tab visibility was already checked by LGTick.
    // Another tab is up: the host page underneath owns the screen, and freezing or
    // restyling anything from here would hit pages that are not ours.
    if (!self.onAppsTab || self.activeGridMenu || self.presentedViewController || self.navigationController.presentedViewController || self.navigationController.transitionCoordinator || [self gridIsMoving] || (self.lastLaunchTime > 0 && CACurrentMediaTime() - self.lastLaunchTime < 0.4)) return;
    if (self.activeEditor) return;
    if (!self.needsReturnRefresh || self.nativeMode) [self applySortSelection:LGSortPreferences()];
    [self bindNativeSortMenu];
    if (!self.nativeMode) {
        if (self.needsReturnRefresh) {
            [self refresh];
            self.lastRunningCheck = CFAbsoluteTimeGetCurrent();
        }
        // Recheck only the app page and its navigation bar after SwiftUI rebuilds.
        CFTimeInterval now = CFAbsoluteTimeGetCurrent();
        if (now - self.lastSuppressTime > 0.5) {
            self.lastSuppressTime = now;
            [self lgSuppressNativeSearch:YES];
            [self lgFreezeHostContent:YES];
            if (!self.hasNativeGrid) {
                [self lgCollapseHostSearchIfNeeded];
                [self lgAdoptHostDoubleTaps:self.navigationController.view];
            }
        }
        [self lgEnsureNavGuard];
        if (now - self.lastRunningCheck > 1.0) {
            self.lastRunningCheck = now;
            [self lgRefreshRunningBadges];
        }
    }
    UIEdgeInsets safe = self.view.safeAreaInsets;
    if ((self.folderCard || [self lgHoldHeader]) && self.lastTopInset > 0 &&
        CGSizeEqualToSize(self.panel.bounds.size, self.view.bounds.size)) return;
    CGFloat top = [self lgTopInset];
    if (fabs(top - self.lastTopInset) >= 1 || !UIEdgeInsetsEqualToEdgeInsets(safe, self.lastSafeInsets)) {
        [self.view setNeedsLayout];
    }
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    // The overlay covers the whole host view (so nothing leaks through the
    // translucent tab bar); interactive content stays inside the safe area.
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat w = self.view.bounds.size.width, h = self.view.bounds.size.height;
    if (w <= 0 || h <= 0) return; // A detached host must not erase the last stable geometry.
    BOOL sameSize = self.lastTopInset > 0 && CGSizeEqualToSize(self.panel.bounds.size, self.view.bounds.size);
    BOOL transitioning = self.navigationController.transitionCoordinator || self.navigationController.presentedViewController || self.presentedViewController ||
        self.activeGridMenu || self.folderCard || [self gridIsMoving] || !self.onAppsTab;
    if (sameSize && [self lgHoldHeader]) {
        safe.top = self.lastSafeInsets.top;
        transitioning = YES;
    } else if (sameSize && transitioning) safe = self.lastSafeInsets;
    CGFloat measured = sameSize && transitioning ? self.lastTopInset : [self lgTopInset];
    self.lastTopInset = LGStableGridTop(self.lastTopInset, measured, sameSize, transitioning);
    CGFloat top = self.lastTopInset + 2;
    // Loose mode adds breathing room under the bar; compact sits flush.
    if (self.layoutEditor) top = safe.top + 8;
    else if (![NSUserDefaults.standardUserDefaults boolForKey:LGCompactTop]) top += 24;
    self.lastSafeInsets = safe;
    self.panel.frame = self.view.bounds;
    self.backgroundView.frame = self.panel.bounds;
    self.dimView.frame = self.panel.bounds;
    [self lgLayoutContentWithWidth:w height:h top:top safe:safe];
    CGFloat footerHeight = LGFooterHeight(self.footer.titleLabel.font.lineHeight);
    CGFloat footerGap = 14;
    self.footer.frame = CGRectMake(0, MAX(0, h-safe.bottom-footerHeight-footerGap), w, footerHeight);
    // The gear sits just above the tab bar. safeAreaInsets.bottom is the tab bar's
    // own inset, so clamp to its real top edge instead.
    CGFloat bottomLimit = h - safe.bottom;
    UITabBar *tabBar = self.tabBarController.tabBar;
    if (tabBar && !tabBar.hidden && tabBar.window) {
        CGRect tabFrame = [tabBar convertRect:tabBar.bounds toView:self.view];
        if (!CGRectIsEmpty(tabFrame)) bottomLimit = MIN(bottomLimit, CGRectGetMinY(tabFrame));
    }
    CGFloat buttonHeight = 44, settingsWidth = 44;
    CGFloat gap = bottomLimit - safe.top < 360 ? 12 : 18;
    CGFloat buttonX = MAX(8, w - safe.right - 18 - settingsWidth);
    self.switchButton.frame = CGRectMake(buttonX, MAX(0, bottomLimit - buttonHeight - gap), settingsWidth, buttonHeight);
    self.updateButton.frame = CGRectMake(buttonX, MAX(0, CGRectGetMinY(self.switchButton.frame) - buttonHeight - gap), settingsWidth, buttonHeight);
    if (self.layoutEditor) {
        self.switchButton.hidden = self.updateButton.hidden = YES;
        [self syncIconAppearance];
        return;
    }
    [self lgLayoutUpdateBadge];
    // Forced, not throttled: when the Apps tab comes back this is the first thing
    // that runs, and the panel has to be visible again in this same frame or the
    // native list paints once underneath it.
    [self lgUpdateTabVisibilityForce:YES];
    // SwiftUI re-inserts its page view when a tab returns, which can put it above the
    // overlay until the next tick; do it here so the frame is already correct.
    if (self.onAppsTab && self.view.superview && self.view.superview.subviews.lastObject != self.view) {
        [self.view.superview bringSubviewToFront:self.view];
    }
    if (self.onAppsTab && !self.presentedViewController) {
        if (!self.hasNativeGrid) [self bindNativeSortMenu];
        if (!self.nativeMode) [self lgEnsureNavGuard];
        [self lgFreezeHostContent:!self.nativeMode];
    }
    [self syncIconAppearance];
}

// First large-title label the host has on screen. Used once per session, to compare
// our hand-drawn "App" against the real one while switching layouts.
- (UILabel *)lgNativeLargeTitle {
    UINavigationBar *bar = self.navigationController.navigationBar;
    if (!bar.window || bar.hidden || !self.onAppsTab) return nil;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:bar];
    NSUInteger visited = 0;
    while (queue.count > 0 && visited < 800) {
        UIView *view = queue.firstObject;
        [queue removeObjectAtIndex:0];
        visited++;
        if ([view isKindOfClass:UILabel.class]) {
            UILabel *label = (UILabel *)view;
            // Never match our own "App" — it is the same size and would make the
            // alignment read its own position back.
            if ([label isDescendantOfView:self.view]) {
                continue;
            }
            if (label.font.pointSize >= 30 && label.font.pointSize <= 40 &&
                [label.text isEqual:LGTitle()] && !label.hidden && label.alpha > 0.05) return label;
        }
        for (UIView *sub in view.subviews) if (sub != self.view) [queue addObject:sub];
    }
    return nil;
}

// Native large title frame in our own coordinates. Probed once a second rather than
// on every layout pass: it walks the whole window, and the value only changes when
// the host re-lays out. CGRectNull means "not found yet", which makes the caller fall
// back to its own default.
- (CGRect)lgNativeTitleFrame {
    CFTimeInterval now = CFAbsoluteTimeGetCurrent();
    // Retry fast until the first success. The first visible frame decides whether the
    // title sits on the host's 20pt or on the 16pt fallback, and a wrong first frame
    // is exactly the "title shifts a bit when switching to native" reported on
    // 2026-11-13: at mount our view has no window yet and the large title is not
    // rendered, so the probe failed and the title was drawn 4pt left of the host's.
    // After the first success the 1s cadence is plenty.
    CFTimeInterval interval = CGRectIsNull(self.cachedNativeTitleFrame) ? 0.15 : 1.0;
    if (now - self.lastNativeTitleProbe < interval) return self.cachedNativeTitleFrame;
    self.lastNativeTitleProbe = now;
    UILabel *label = [self lgNativeLargeTitle];
    if (!label) return self.cachedNativeTitleFrame;   // keep the last good reading
    self.cachedNativeTitleFrame = [label convertRect:label.bounds toView:self.view];
    if (label.font.pointSize > 0 && ![label.font isEqual:self.cachedNativeTitleFont]) {
        self.cachedNativeTitleFont = label.font;
        // Persist the font object too, so the next launch draws the first frame with
        // it instead of the scaled fallback (which reads one notch bigger).
        NSData *fontData = [NSKeyedArchiver archivedDataWithRootObject:label.font
                                              requiringSecureCoding:NO error:nil];
        if (fontData) [NSUserDefaults.standardUserDefaults setObject:fontData forKey:LGTitleFont];
    }
    CGFloat hostX = CGRectGetMinX(self.cachedNativeTitleFrame);
    if (hostX > 4 && hostX < 60 && fabs(hostX - [NSUserDefaults.standardUserDefaults doubleForKey:LGTitleX]) > 0.5) {
        // Persist: the next launch starts on the measured value instead of flashing
        // the fallback for a fraction of a second.
        [NSUserDefaults.standardUserDefaults setDouble:hostX forKey:LGTitleX];
    }
    return self.cachedNativeTitleFrame;
}

// Title / search / grid frames. Split out so revealing the search field can animate
// just these three without a full layout pass.
- (void)lgLayoutContentWithWidth:(CGFloat)w height:(CGFloat)h top:(CGFloat)top safe:(UIEdgeInsets)safe {
    // Probe first (once a second), then borrow the host's font before measuring the
    // line height, so the title is the same object the native page draws.
    BOOL stable = ![self lgHoldHeader] && !self.navigationController.transitionCoordinator && !self.navigationController.presentedViewController && !self.presentedViewController &&
        !self.activeGridMenu && !self.folderCard && self.onAppsTab && ![self gridIsMoving];
    CGRect hostTitle = self.layoutEditor ? CGRectNull : (stable ? [self lgNativeTitleFrame] : self.cachedNativeTitleFrame);
    if (self.cachedNativeTitleFont && ![self.titleLabel.font isEqual:self.cachedNativeTitleFont]) {
        self.titleLabel.adjustsFontForContentSizeCategory = NO;
        self.titleLabel.font = self.cachedNativeTitleFont;
    }
    CGFloat titleHeight = ceil(self.titleLabel.font.lineHeight);
    // +13 puts the title exactly on the host's 119.333; with the host's font copied
    // over, the old "2pt too low" reading no longer applies.
    CGFloat contentTop = top + 13 + titleHeight + 6;
    self.search.hidden = self.folderCard || !self.searchRevealed;
    // The host list keeps everything on one 16pt vertical line: large title, search
    // field and row content all start there. UISearchBar adds its own inset inside
    // that frame, and the value differs between iOS versions, so take the line from
    // the text field itself instead of hard-coding what that inset is.
    CGFloat barX = 8;
    self.search.frame = CGRectMake(barX, contentTop, MAX(0, w - barX * 2), 48);
    // The title follows the host's own large title, which is the only value guaranteed
    // to match. The search field is NOT the anchor: on iOS 26 the host title sits at
    // 20pt while its search text starts at 16pt, so deriving the title x from the
    // field put it 4pt left — the "shifts right a bit on switching" symptom.
    CGFloat inset = 16;
    CGFloat savedX = [NSUserDefaults.standardUserDefaults doubleForKey:LGTitleX];
    if (savedX > 4 && savedX < 60) inset = savedX;
    if (!CGRectIsNull(hostTitle)) {
        CGFloat hostX = CGRectGetMinX(hostTitle);
        if (hostX > 4 && hostX < 60) inset = hostX;
    }
    CGFloat buttonWidth = self.layoutButton.hidden ? 0 : 76;
    CGRect titleFrame = CGRectMake(inset, top + 13, MAX(0, w - inset * 2 - buttonWidth), titleHeight);
    self.layoutButton.frame = CGRectMake(w - inset - 68, top + 13 + (titleHeight - 44) / 2, 68, 44);
    CGFloat headerHeight = self.searchRevealed ? 48 : 0;
    CGFloat footerHeight = LGFooterHeight(self.footer.titleLabel.font.lineHeight);
    CGFloat footerGap = 14;
    CGRect frame = CGRectMake(0, contentTop + headerHeight, w,
        MAX(0, h - (contentTop + headerHeight) - safe.bottom - footerHeight - footerGap - 2));
    frame.size.height = MAX(0, frame.size.height - 24);
    if (self.folderCard) {
        if (!CGSizeEqualToSize(self.folderBackdrop.bounds.size, self.panel.bounds.size)) {
            self.folderIconRect = CGRectNull;
            self.folderBackdrop.frame = self.panel.bounds;
        }
        self.homePagerRect = frame;
        CGRect snapshot = self.folderHomeSnapshot.bounds;
        if (!CGSizeEqualToSize(snapshot.size, frame.size)) self.folderHomeSnapshot.bounds = (CGRect){CGPointZero, frame.size};
        self.folderHomeSnapshot.center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
        CGFloat labelHeight = ceil(self.folderTitle.font.lineHeight);
        CGFloat minY = MAX(safe.top, top) + labelHeight + 20;
        CGFloat bottom = h - safe.bottom - (self.footer.hidden ? 12 : footerHeight + footerGap);
        CGFloat room = MAX(0, bottom - minY);
        CGRect area = CGRectMake(safe.left, minY, MAX(0, w - safe.left - safe.right), room);
        CGRect card = LGFolderCardFrame(area);
        card.origin.y = MAX(minY, MIN(bottom - card.size.height, h / 2 - card.size.height / 2));
        CGRect titleRect = LGFolderTitleFrame(card, labelHeight);
        self.folderTitle.bounds = (CGRect){CGPointZero, titleRect.size};
        self.folderTitle.center = CGPointMake(CGRectGetMidX(titleRect), CGRectGetMidY(titleRect));
        self.folderCard.bounds = (CGRect){CGPointZero, card.size};
        self.folderCard.center = CGPointMake(CGRectGetMidX(card), CGRectGetMidY(card));
        self.folderCard.layer.cornerRadius = MIN(48, MIN(card.size.width, card.size.height) * 0.14);
        self.folderDots.frame = CGRectMake(0, MAX(0, card.size.height - 34), card.size.width, 32);
        frame = self.folderCard.bounds;
        frame.size.height = MAX(0, frame.size.height - (self.folderDots.hidden ? 0 : 28));
    }
    self.titleLabel.frame = titleFrame;
    BOOL resized = !CGSizeEqualToSize(self.spacesPager.bounds.size, frame.size);
    if (resized && self.draggingCell) [self finishSpaceDragCancelled:YES];
    BOOL placing = self.layingOutSpaces;
    self.layingOutSpaces = YES;
    if (!CGRectEqualToRect(self.spacesPager.frame, frame)) self.spacesPager.frame = frame;
    self.layingOutSpaces = placing;
    self.spaceControl.frame = CGRectMake(64, CGRectGetMaxY(frame), MAX(0, w - 128), 24);
    [self layoutSpacesAligned:resized];
}

- (UITabBar *)lgTabBarIn:(UIView *)root {
    if (!root) return nil;
    if ([root isKindOfClass:UITabBar.class]) return (UITabBar *)root;
    for (UIView *sub in root.subviews) {
        UITabBar *found = [self lgTabBarIn:sub];
        if (found) return found;
    }
    return nil;
}

- (NSString *)lgAppsTabTitle {
    NSBundle *bundle = LGGet(NSUserDefaults.class, @"lcMainBundle");
    return [bundle localizedStringForKey:@"lc.tabView.apps" value:@"" table:nil];
}

// LiveContainer's shell is a single SwiftUI TabView (LCTabView): all four tabs share
// one hosting container, so the overlay covers every page unless it is told which
// tab is up. A wrong guess blanks the grid, so the answer is three-valued — @YES and
// @NO only when the selected tab is actually readable, nil when it is not.
- (NSNumber *)lgAppsTabState {
    // The UIKit grid owns a dedicated navigation stack, independent of tab titles.
    if (self.hasNativeGrid) {
        UIViewController *page = self.parentViewController;
        if (page.navigationController.topViewController != page || !page.viewIfLoaded.window || CGRectIsEmpty(page.view.bounds)) return nil;
        return @([self lgViewOnScreen:page.viewIfLoaded]);
    }
    NSString *apps = [self lgAppsTabTitle];
    if (apps.length == 0) return nil;   // localization unavailable: never hide

    UITabBarController *tabs = self.tabBarController;
    if (tabs) {
        NSString *title = tabs.selectedViewController.tabBarItem.title;
        if (title.length == 0) {
            NSInteger index = tabs.selectedIndex;
            if (index >= 0 && index < (NSInteger)tabs.tabBar.items.count) {
                title = tabs.tabBar.items[index].title;
            }
        }
        if (title.length > 0) return @([title isEqualToString:apps]);
    }

    UITabBar *bar = self.cachedTabBar;
    if (!bar || !bar.window) {
        bar = [self lgTabBarIn:self.view.window];
        self.cachedTabBar = bar;
    }
    if (bar.selectedItem.title.length > 0) return @([bar.selectedItem.title isEqualToString:apps]);

    // SwiftUI's own NavigationStack still shows a real UINavigationBar; the Apps page
    // is the only one whose bar carries this title.
    NSNumber *navState = [self lgNavTitleState:LGTitle()];
    if (navState) return navState;

    // Last resort: even a self-drawn SwiftUI tab bar exposes the selected item as an
    // accessibility element carrying the selected trait.
    return [self lgSelectedTabViaAccessibility:apps];
}

- (BOOL)lgViewOnScreen:(UIView *)view {
    if (!view || !view.window) return NO;
    for (UIView *v = view; v; v = v.superview) {
        if (v.hidden || v.alpha < 0.1) return NO;
    }
    CGRect frame = [view convertRect:view.bounds toView:view.window];
    return CGRectIntersectsRect(frame, view.window.bounds);
}

- (NSNumber *)lgNavTitleState:(NSString *)apps {
    UINavigationController *nav = self.navigationController;
    if (!nav || nav.topViewController != self.parentViewController || ![self lgViewOnScreen:nav.navigationBar]) return nil;
    NSString *title = self.parentViewController.navigationItem.title ?: nav.navigationBar.topItem.title;
    return title.length ? @([title isEqualToString:apps]) : nil;
}

- (NSNumber *)lgSelectedTabViaAccessibility:(NSString *)apps {
    UITabBar *bar = self.cachedTabBar;
    if (!bar.window) return nil;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:bar];
    NSUInteger visited = 0;
    while (stack.count > 0 && visited < 1200) {
        id node = stack.lastObject;
        [stack removeLastObject];
        visited++;
        NSString *label = nil;
        UIAccessibilityTraits traits = 0;
        if ([node isKindOfClass:UIView.class]) {
            UIView *view = node;
            if (view.isAccessibilityElement) {
                label = view.accessibilityLabel;
                traits = view.accessibilityTraits;
            }
            NSArray *elements = view.accessibilityElements;
            if (elements.count > 0) {
                for (id element in elements) if (element != view) [stack addObject:element];
            }
            for (UIView *sub in view.subviews) [stack addObject:sub];
        } else if ([node respondsToSelector:@selector(accessibilityLabel)] &&
                   [node respondsToSelector:@selector(accessibilityTraits)]) {
            label = [(id)node accessibilityLabel];
            traits = [(id)node accessibilityTraits];
        }
        if (label.length > 0 && (traits & UIAccessibilityTraitSelected)) {
            return @([label isEqualToString:apps]);
        }
    }
    return nil;
}

- (void)lgUpdateTabVisibility {
    [self lgUpdateTabVisibilityForce:NO];
}

- (void)lgUpdateTabVisibilityForce:(BOOL)force {
    CFTimeInterval now = CFAbsoluteTimeGetCurrent();
    if (!force && now - self.lastTabCheck < 0.15) return;
    self.lastTabCheck = now;
    if (self.presentedViewController || self.navigationController.presentedViewController) return;
    NSNumber *state = [self lgAppsTabState];
    BOOL onApps = state ? state.boolValue : self.onAppsTab;
    BOOL returned = onApps && !self.onAppsTab;
    self.onAppsTab = onApps;
    if (returned && !LGSourceManager.shared.isCurrentSourceList) [LGSourceManager.shared refresh];
    if (returned && !self.nativeMode) {
        self.headerHoldUntil = CACurrentMediaTime() + 0.45;
        [self lgSuppressNativeSearch:YES];
        // An icon job may have reached the main queue while this tab was away.
        [self refreshVisibleIcons];
        [self lgFreezeHostContent:YES];
        [self.view setNeedsLayout];
    }
    // The overlay sits in the container shared by all four tabs, so on any other tab
    // it would paint the grid over that page. Hide the content and the button, but
    // keep the (transparent, hit-test-passing) view itself mounted so switching back
    // does not depend on a probe that may not be able to read the current tab.
    self.panel.hidden = self.nativeMode || !onApps;
    self.switchButton.hidden = !onApps;
    self.updateButton.hidden = self.nativeMode || !onApps;
    if (!onApps) {
        self.activeGridMenu = nil;
        [self scheduleNextIcon];
        self.afterGridMenu = nil;
        self.footerTapCount = 0;
        if (self.arranging) [self endLayoutMode];
    }
    // The freeze pass disables every sibling of the overlay — on the shared container
    // that includes the other three tabs, which would leave them unresponsive.
    if (!onApps && !self.nativeMode) {
        [self lgFreezeHostContent:NO];
        [self lgSuppressNativeSearch:NO];
    }
}

- (void)setSearchRevealed:(BOOL)revealed animated:(BOOL)animated {
    if (self.folderCard || self.searchRevealed == revealed) return;
    self.searchRevealed = revealed;
    self.searchToggleTime = CFAbsoluteTimeGetCurrent();
    void (^changes)(void) = ^{
        [self lgLayoutContentWithWidth:self.view.bounds.size.width
                                height:self.view.bounds.size.height
                                   top:(self.lastTopInset > 0 ? self.lastTopInset : [self lgTopInset]) + 2 +
                                       ([NSUserDefaults.standardUserDefaults boolForKey:LGCompactTop] ? 0 : 24)
                                  safe:self.view.safeAreaInsets];
    };
    if (animated && !UIAccessibilityIsReduceMotionEnabled()) {
        [UIView animateWithDuration:0.28 delay:0 usingSpringWithDamping:0.94 initialSpringVelocity:0
                            options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                         animations:changes completion:nil];
    } else {
        changes();
    }
    if (!revealed) {
        self.search.text = @"";
        [self.search resignFirstResponder];
        if ([self.displaySpaceIDs.firstObject isEqual:@"search"]) [self filter];
    }
}

// Same behaviour as the host list: pull down past the top to reveal the field, scroll
// up again to put it away. The cooldown keeps the frame change itself from re-triggering.
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (scrollView == self.spacesPager) {
        if (self.layingOutSpaces) return;
        [self updateVisibleSpaces];
        if (self.search.text.length || self.spacesPager.bounds.size.width <= 0) return;
        if (self.openFolderID) {
            if (!self.displaySpaceIDs.count) return;
            NSInteger page = llround(scrollView.contentOffset.x / scrollView.bounds.size.width);
            page = MAX(0, MIN(page, (NSInteger)self.displaySpaceIDs.count - 1));
            if (self.draggingCell) return;
            self.folderDots.currentPage = page;
            self.collection = self.spaceCollections[self.displaySpaceIDs[page]];
            return;
        }
        NSInteger index = MAX(0, MIN((NSInteger)self.spaces.count-1, (NSInteger)llround(scrollView.contentOffset.x / scrollView.bounds.size.width)));
        if (!self.draggingCell && self.spaces.count) {
            self.currentSpaceID = self.spaces[index][@"id"];
            LGSessionSpaceID = self.currentSpaceID;
            self.collection = self.spaceCollections[self.currentSpaceID];
        }
        self.spaceControl.currentPage = index;
        return;
    }
    if (self.folderCard || !scrollView.dragging || scrollView != self.collection || self.arranging || self.draggingCell || self.layingOutSpaces || self.spacesPager.dragging || self.spacesPager.decelerating) return;
    if (self.searchChangedDuringDrag || CFAbsoluteTimeGetCurrent() - self.searchToggleTime < 0.35) return;
    CGFloat offset = scrollView.contentOffset.y + scrollView.adjustedContentInset.top;
    if (!self.searchRevealed && offset < -32) {
        self.searchChangedDuringDrag = YES;
        [self setSearchRevealed:YES animated:YES];
    } else if (self.searchRevealed && offset > 12 && !self.search.isFirstResponder && !self.search.text.length) {
        self.searchChangedDuringDrag = YES;
        [self setSearchRevealed:NO animated:YES];
    }
}
- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    if (scrollView == self.collection) self.searchChangedDuringDrag = NO;
    if (scrollView == self.spacesPager) self.spaceTransitioning = NO;
}
- (void)scrollViewDidEndScrollingAnimation:(UIScrollView *)scrollView {
    if (scrollView == self.spacesPager) self.spaceTransitioning = NO;
}

- (void)lgUpdateSwitchButton {
    UIButtonConfiguration *config = self.switchButton.configuration;
    if (self.nativeMode) {
        config.image = [UIImage systemImageNamed:@"square.grid.3x3.fill"];
        self.switchButton.accessibilityLabel = @"切换到 LCPlus 网格";
        self.switchButton.accessibilityHint = @"长按打开 LCPlus 设置";
    } else if (!LGAllowNativeListEnabled()) {
        config.image = [UIImage systemImageNamed:@"gearshape.fill"];
        self.switchButton.accessibilityLabel = @"LCPlus 设置";
        self.switchButton.accessibilityHint = @"点按或长按打开 LCPlus 设置";
    } else {
        BOOL grid = self.hasNativeGrid && ![[LGSortStore() stringForKey:@"LCAppListLayout"] isEqual:@"list"];
        config.image = [UIImage systemImageNamed:grid ? @"square.grid.2x2" : @"list.bullet"];
        self.switchButton.accessibilityLabel = grid ? @"切换到 LC 原生网格" : @"切换到 LC 原生列表";
        self.switchButton.accessibilityHint = @"长按打开 LCPlus 设置";
    }
    self.switchButton.configuration = config;
}

- (void)lgLayoutUpdateBadge {
    if (!self.updatesByEntryKey.count || self.installRing) {
        self.updateBadgeLabel.hidden = YES;
        return;
    }
    self.updateBadgeLabel.hidden = NO;
    [self.updateBadgeLabel sizeToFit];
    CGFloat width = MAX(16.0, ceil(self.updateBadgeLabel.bounds.size.width) + 8.0);
    CGFloat buttonWidth = CGRectGetWidth(self.updateButton.bounds);
    self.updateBadgeLabel.frame = CGRectMake(MAX(0, buttonWidth - width + 2.0), -4.0, width, 16.0);
}

- (void)lgUpdateSourceButton {
    UIButtonConfiguration *config = self.updateButton.configuration;
    config.image = [UIImage systemImageNamed:@"arrow.triangle.2.circlepath"];
    self.updateButton.configuration = config;
    NSUInteger count = [NSSet setWithArray:self.updatesByEntryKey.allValues ?: @[]].count;
    self.updateBadgeLabel.text = count > 99 ? @"99+" : @(count).stringValue;
    self.updateButton.accessibilityValue = count ? [NSString stringWithFormat:@"%lu 个可更新", (unsigned long)count] : nil;
    [self lgLayoutUpdateBadge];
}

- (BOOL)hasUpdate:(LGEntry *)entry {
    if (!entry.groupID) {
        NSString *key = LGCustomizationKey(entry);
        return ![key isEqual:self.installIconKey] && self.updatesByEntryKey[key] != nil;
    }
    for (LGEntry *app in entry.members) if ([self hasUpdate:app]) return YES;
    return NO;
}

- (void)lgRefreshUpdateState {
    NSDictionary *byBundle = LGSourceManager.shared.appsByBundle;
    if (!byBundle.count) {
        self.updatesByEntryKey = nil;
        [self lgRefreshVisibleUpdates];
        return;
    }
    NSMutableDictionary<NSString *, LGSourceApp *> *updates = [NSMutableDictionary dictionary];
    NSSet *ignored = [NSSet setWithArray:[NSUserDefaults.standardUserDefaults stringArrayForKey:LGIgnoredApps] ?: @[]];
    for (LGEntry *entry in self.entries) {
        NSString *identifier = entry.sourceBundleId;
        if (!identifier.length || [ignored containsObject:identifier]) continue;
        LGSourceApp *source = byBundle[identifier];
        if (LGSourceHasUpdateForEntry(source, entry)) {
            updates[LGCustomizationKey(entry)] = source;
        }
    }
    self.updatesByEntryKey = updates;
    [self lgRefreshVisibleUpdates];
}

- (void)lgRefreshVisibleUpdates {
    [self lgUpdateSourceButton];
    for (UICollectionView *collection in self.spaceCollections.allValues) {
        NSArray *items = [self entriesForCollection:collection];
        for (LGCell *cell in collection.visibleCells) {
            NSIndexPath *path = [collection indexPathForCell:cell];
            if (!path || path.item >= (NSInteger)items.count) continue;
            LGEntry *entry = items[path.item];
            [cell setUpdateAvailable:[self hasUpdate:entry]];
            if (self.installRing) [self lgBindRing:cell entry:entry];
        }
    }
}

- (void)lgSourcesDidUpdate:(NSNotification *)notification {
    [self lgRefreshUpdateState];
}

- (void)lgPreferencesDidChange:(NSNotification *)notification {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self lgPreferencesDidChange:notification];
        });
        return;
    }
    NSString *kind = [notification.userInfo[@"kind"] isKindOfClass:NSString.class]
        ? notification.userInfo[@"kind"] : @"";
    if ([kind isEqualToString:@"ignoredUpdates"]) {
        [self lgRefreshUpdateState];
    } else if ([kind isEqualToString:@"folders"]) {
        NSArray *groups = LGValidFolders([NSUserDefaults.standardUserDefaults arrayForKey:LGFolders]);
        if ([groups isEqual:self.folders]) return;
        [self finishSpaceDragCancelled:YES];
        self.folders = groups;
        [self loadSpaceOrder:@[]];
        [self filter];
    } else if ([kind isEqualToString:@"restore"]) {
        // Restore replaces several related stores at once. Rebuild the in-memory
        // folder tiles and spaces from the restored values before showing success.
        [LGNativeIcons removeAllObjects];
        [self refresh];
    } else if ([kind isEqualToString:@"sort"]) {
        [self applySortSelection:LGSortPreferences()];
    } else if ([kind isEqualToString:@"appearance"]) {
        [self applyAppearance];
    } else if ([kind isEqualToString:@"iconScale"]) {
        [self updateIconLayout];
    } else if ([kind isEqualToString:@"columns"] || [kind isEqualToString:@"names"]) {
        [self updateIconLayout];
        BOOL names = [NSUserDefaults.standardUserDefaults boolForKey:LGNames];
        for (UICollectionView *page in self.spaceCollections.allValues)
            for (LGCell *cell in page.visibleCells) {
                cell.showName = names;
                [cell setNeedsLayout];
            }
    } else if ([kind isEqualToString:@"spacing"]) {
        [self.view setNeedsLayout];
    } else if ([kind isEqualToString:@"nativeList"]) {
        [self lgUpdateSwitchButton];
        if (self.nativeMode && !LGAllowNativeListEnabled()) [self showGrid];
    } else if ([kind isEqualToString:@"background"]) {
        [self loadBackground];
    }
}

- (void)refreshGridAndSources {
    [self refresh];
    [LGSourceManager.shared refresh];
}

- (void)openSourceList {
    if (self.presentedViewController) return;
    if (self.installRing || self.arranging) return;
    LGStoreController *controller = [LGStoreController new];
    if (self.scanOrder && !self.needsReturnRefresh) [controller updateInstalledFromEntries:self.scanOrder];
    controller.overrideUserInterfaceStyle = self.overrideUserInterfaceStyle;
    __weak typeof(self) weakSelf = self;
    controller.onInstall = ^(LGSourceApp *app) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) [strongSelf lgInstallSourceApp:app entry:nil];
    };
    controller.modalPresentationStyle = UIModalPresentationPageSheet;
    [self presentViewController:controller animated:YES completion:nil];
}

- (void)lgAddPendingApp:(LGSourceApp *)app {
    // Display only. Never add a temporary item to the inventory or saved spaces.
    LGEntry *pending = [LGEntry new];
    pending.name = app.name ?: @"正在安装…";
    pending.bundleId = app.bundleId;
    pending.folder = NSUUID.UUID.UUIDString;
    self.pendingInstall = pending;
    self.pendingPage = self.currentSpaceID ?: LGHomeSpace;
    self.installIconKey = LGCustomizationKey(pending);
    pending.installedAt = NSDate.date;
    self.pendingSlot = NSNotFound;
    UICollectionView *page = self.collection;
    if (!self.openFolderID && !self.search.text.length) {
        // Use the last fully visible slot only when the next row is offscreen.
        [page layoutIfNeeded];
        NSUInteger last = NSNotFound;
        for (NSIndexPath *path in page.indexPathsForVisibleItems) {
            CGRect frame = [page layoutAttributesForItemAtIndexPath:path].frame;
            if (CGRectContainsRect(page.bounds, frame) && (last == NSNotFound || path.item > (NSInteger)last))
                last = path.item;
        }
        NSUInteger count = [self entriesForCollection:page].count;
        if (last != NSNotFound) {
            NSUInteger columns = [NSUserDefaults.standardUserDefaults integerForKey:LGColumns] == 5 ? 5 : 4;
            CGRect frame = [page layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:last inSection:0]].frame;
            CGFloat rowGap = ((UICollectionViewFlowLayout *)page.collectionViewLayout).minimumLineSpacing;
            if (last + 1 < count || (count % columns == 0 &&
                CGRectGetMaxY(frame) + rowGap + frame.size.height > CGRectGetMaxY(page.bounds)))
                self.pendingSlot = last;
        }
        [UIView performWithoutAnimation:^{ [self filter]; }];
    }
}

- (void)lgInstallSourceApp:(LGSourceApp *)app entry:(LGEntry *)entry {
    if (self.installRing) return;
    if (LGImportTimer) {
        [self showInstallError:@"正在安装其他应用，请稍后再试。"];
        return;
    }
    LGSourceManager *sources = LGSourceManager.shared;
    if (!sources.isCurrentSourceList) [sources refresh];
    if (!LGStoreReleaseMatches(app, sources.appsByBundle[app.bundleId])) {
        [self showInstallError:@"软件源或版本已变更，请重新选择应用。"];
        return;
    }
    NSURL *url = app.latestVersion.downloadURL;
    if (!url) {
        [self showInstallError:@"这个来源应用没有可用的下载地址。"];
        return;
    }
    LGLog(@"Starting source download");
    NSString *extension = [url.pathExtension.lowercaseString isEqual:@"tipa"] ? @"tipa" : @"ipa";
    NSString *fileName = [@"package" stringByAppendingPathExtension:extension];
    NSString *tempPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                          [NSString stringWithFormat:@"LCPlusInstaller-%@-%@", NSUUID.UUID.UUIDString, fileName]];
    NSURL *destinationURL = [NSURL fileURLWithPath:tempPath];
    self.installGeneration++;
    self.installTarget = app;
    self.installTempURL = destinationURL;

    self.installIconKey = LGInstallIconKey(app.bundleId, self.entries, entry);
    self.installRing = [[LGInstallRing alloc] initWithFrame:CGRectZero];
    if (!self.installIconKey && entry.hidden) self.installIconKey = LGCustomizationKey(entry);
    if (!self.installIconKey) {
        NSURL *url = app.iconURL;
        self.importIcon = url ? [LGSourceIcons() objectForKey:url.absoluteString] : nil;
        [self lgAddPendingApp:app];
        LGEntry *pending = self.pendingInstall;
        if (url && !self.importIcon) {
            __weak typeof(self) weakGrid = self;
            LGLoadSourceImage(url, 240, ^(UIImage *image) {
                if (!image || weakGrid.pendingInstall != pending) return;
                [LGSourceIcons() setObject:image forKey:url.absoluteString];
                if (weakGrid.importIcon) return;
                weakGrid.importIcon = image;
                [weakGrid lgRefreshPendingCell:pending];
            });
        }
    }
    [self lgRefreshVisibleUpdates];

    LGInstallDownloader *downloader = [[LGInstallDownloader alloc] initWithURL:url destinationURL:destinationURL];
    self.installDownloader = downloader;
    __weak typeof(self) weakSelf = self;
    UIAction *cancel = [UIAction actionWithTitle:@"取消下载" image:[UIImage systemImageNamed:@"xmark.circle"]
        identifier:nil handler:^(UIAction *action) {
            if (weakSelf.installDownloader == downloader) [weakSelf lgCancelInstallDownload];
        }];
    cancel.attributes = UIMenuElementAttributesDestructive;
    self.updateButton.menu = [UIMenu menuWithTitle:entry.hidden ? @"正在下载…" : app.name children:@[cancel]];
    self.updateButton.showsMenuAsPrimaryAction = YES;
    self.updateButton.accessibilityLabel = @"正在下载，轻点管理";
    downloader.progressBlock = ^(int64_t received, int64_t expected) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.installRing) return;
        [strongSelf.installRing setProgress:expected > 0 ? (float)((double)received / expected) : -1];
    };
    downloader.completionBlock = ^(NSURL * _Nullable fileURL, NSError * _Nullable error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf lgDownloadFinishedWithFileURL:fileURL error:error];
    };
    [downloader startWithGHProxy:[NSUserDefaults.standardUserDefaults boolForKey:LGUseGHProxy]];
}

- (void)lgPlaceRingOn:(UIView *)icon {
    LGInstallRing *ring = self.installRing;
    if (!ring || !icon || ring.superview == icon) return;
    ring.frame = icon.bounds;
    [icon addSubview:ring];
}

- (UIImage *)pendingIcon {
    return self.importIcon ?: [UIImage systemImageNamed:@"app.fill"];
}

- (void)lgBindRing:(LGCell *)cell entry:(LGEntry *)entry {
    NSString *key = self.installIconKey;
    if (!key || ![cell.representedEntryKey isEqual:LGCustomizationKey(entry)]) return;
    UIView *icon = nil;
    if ([cell.representedEntryKey isEqual:key]) {
        icon = cell.icon;
        cell.updateBadge.hidden = YES;
    } else {
        for (NSUInteger i = 0; i < MIN(entry.members.count, cell.miniViews.count); i++) {
            if ([LGCustomizationKey(entry.members[i]) isEqual:key]) {
                icon = cell.miniViews[i];
                break;
            }
        }
    }
    if (icon) [self lgPlaceRingOn:icon];
    else if ([self.installRing isDescendantOfView:cell]) [self.installRing removeFromSuperview];
}

- (void)collectionView:(UICollectionView *)collectionView didEndDisplayingCell:(UICollectionViewCell *)cell
    forItemAtIndexPath:(NSIndexPath *)path {
    if ([self.installRing isDescendantOfView:cell]) [self.installRing removeFromSuperview];
}

- (void)lgCancelInstallDownload {
    LGInstallDownloader *downloader = self.installDownloader;
    self.installDownloader = nil;
    [downloader cancel];
    [self lgFinishInstallWithRefresh:NO removeTemp:NO];
}

- (void)lgDownloadFinishedWithFileURL:(NSURL *)fileURL error:(NSError *)error {
    self.installDownloader = nil;
    self.updateButton.menu = nil;
    self.updateButton.showsMenuAsPrimaryAction = NO;
    self.updateButton.accessibilityLabel = @"正在安装";
    if (error) {
        [self lgFinishInstallWithRefresh:NO removeTemp:YES];
        if (error.code == NSURLErrorCancelled) return;
        [self showInstallError:error.localizedDescription ?: @"下载失败。"];
        return;
    }
    if (!fileURL || ![[NSFileManager defaultManager] fileExistsAtPath:fileURL.path]) {
        [self lgFinishInstallWithRefresh:NO removeTemp:YES];
        [self showInstallError:@"下载完成，但找不到安装包文件。"];
        return;
    }
    self.installTempURL = fileURL;
    if (!self.installRing) return;

    // Keep LC’s progress readable for the icon ring, including the first frame.
    [self.installRing setProgress:-1];
    [self lgStartNativeInstallMonitoring];
    [self lgMuteInstallBar:[self lgAppInstallBar]];
    [[NSNotificationCenter defaultCenter] postNotificationName:@"InstallAppNotification"
                                                        object:@{@"url": fileURL}];
}

- (void)lgStartNativeInstallMonitoring {
    [self lgStopNativeInstallMonitoring];
    self.sawNativeInstallProgress = NO;
    self.installProgressTicks = 0;
    self.installStartTime = self.installLastChange = CACurrentMediaTime();
    self.installLastProgress = -1;
    __weak typeof(self) weakSelf = self;
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer * _Nonnull t) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            [t invalidate];
            return;
        }
        [strongSelf lgPollNativeInstallProgress];
    }];
    self.installProgressTimer = timer;
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];

    // Fast installs may never show a bar. Finish early once the target appears.
    LGSourceApp *target = self.installTarget;
    if (!target || LGInstalledReleaseFound(target, self.entries)) return;
    NSURL *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
    NSArray *roots = LCAppsRoots(docs);
    for (NSNumber *delay in @[@1, @3, @6]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay.longLongValue * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            LGGridController *grid = weakSelf;
            if (!grid || grid.installProgressTimer != timer || grid.sawNativeInstallProgress) return;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                if (!LGReleaseOnDisk(target, roots)) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    LGGridController *current = weakSelf;
                    if (current.installProgressTimer == timer && !current.sawNativeInstallProgress)
                        [current lgEndProgressObservation];
                });
            });
        });
    }
}

- (void)lgStopNativeInstallMonitoring {
    [self.installProgressTimer invalidate];
    self.installProgressTimer = nil;
}

// Importing from Files or Open In bypasses the source downloader. Read LC's
// progress even when its injector could not attach the bar to the navigation bar.
- (UIProgressView *)lgAppInstallBar {
    UIViewController *host = self.parentViewController;
    UIViewController *injector = self.progressInjector;
    CFTimeInterval now = CACurrentMediaTime();
    if (!self.hasNativeGrid && (!injector || !injector.parentViewController) && host && now >= self.nextInjectorLookup) {
        self.nextInjectorLookup = now + 2;
        NSMutableArray *stack = [host.childViewControllers mutableCopy];
        while (stack.count) {
            UIViewController *child = stack.lastObject;
            [stack removeLastObject];
            if ([child isKindOfClass:LGGridController.class]) continue;
            if ([NSStringFromClass(child.class) containsString:@"ProgressInjectorViewController"]) {
                self.progressInjector = injector = child;
                break;
            }
            [stack addObjectsFromArray:child.childViewControllers];
        }
    }
    if (injector.parentViewController) {
        Ivar field = class_getInstanceVariable(injector.class, "progressView");
        const char *type = field ? ivar_getTypeEncoding(field) : NULL;
        if (type && *type == '@') {
            id bar = object_getIvar(injector, field);
            if ([bar isKindOfClass:UIProgressView.class]) {
                if (![bar window] && ![bar isHidden]) {
                    UIProgressView *attached = LGProgressViewInView(self.navigationController.navigationBar);
                    if (attached.window && !attached.hidden) return attached;
                }
                return bar;
            }
        }
    }
    UIProgressView *bar = self.importSource;
    UINavigationBar *nav = self.navigationController.navigationBar;
    if (nav && bar.window && [bar isDescendantOfView:nav]) return bar;
    return LGProgressViewInView(nav);
}

- (UIImage *)lgRenderBundleIcon:(NSURL *)bundle {
    SEL selector = NSSelectorFromString(@"generateIconForBundleURL:style:hasBorder:");
    __block UIImage *rendered = nil;
    UIUserInterfaceStyle style = [self iconStyle];
    UITraitCollection *traits = [UITraitCollection traitCollectionWithTraitsFromCollections:@[
        self.traitCollection, [UITraitCollection traitCollectionWithUserInterfaceStyle:style]]];
    @try {
        [traits performAsCurrentTraitCollection:^{
            if ([UIImage.class respondsToSelector:selector]) rendered = ((id (*)(id, SEL, id, NSInteger, BOOL))objc_msgSend)(UIImage.class, selector, bundle, style == UIUserInterfaceStyleDark ? 1 : 0, NO);
        }];
    } @catch (__unused NSException *e) { LGLog(@"Host icon rendering threw; retaining current image/placeholder"); }
    return rendered;
}

// Both extraction callbacks must match the current install before adopting its file ID.
- (BOOL)lgNeedsPreviewForIdentifier:(NSString *)identifier pending:(LGEntry *)pending {
    if (!pending || self.pendingInstall != pending || self.importIcon || !identifier.length ||
        (pending.bundleId.length && ![pending.bundleId isEqual:identifier])) return NO;
    if (!LGSessionHiddenUnlocked) {
        for (LGEntry *entry in self.scanOrder)
            if (entry.hidden && [entry.sourceBundleId isEqual:identifier]) return NO;
    }
    NSString *key = self.installTarget ? nil : LGInstallIconKey(identifier, self.entries, nil);
    if (!key) return YES;
    self.installIconKey = key;
    self.pendingInstall = nil;
    self.pendingPage = nil;
    [self filter];
    [self lgRefreshVisibleUpdates];
    return NO;
}

// LC can move Payload immediately after reading the identifier.
- (void)lgCaptureImportBundle:(NSURL *)bundle identifier:(NSString *)identifier {
    LGEntry *pending = self.pendingInstall;
    NSDictionary *info = LCAppPlist([bundle URLByAppendingPathComponent:@"Info.plist"], NULL);
    if (![info[@"CFBundleIdentifier"] isEqual:identifier] || [info[@"isHidden"] boolValue] ||
        ![self lgNeedsPreviewForIdentifier:identifier pending:pending]) return;
    NSURL *png = LGImportPNG(bundle, info);
    UIImage *image = png ? [UIImage imageWithContentsOfFile:png.path] : nil;
    if (!image) image = [self lgRenderBundleIcon:bundle];
    if (!image) { LGLog(@"Import preview: no image at extraction"); return; }
    NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
    if ([name isKindOfClass:NSString.class] && name.length) pending.name = name;
    pending.bundleId = identifier;
    self.installIconKey = LGCustomizationKey(pending);
    self.importIcon = image;
    [self lgRefreshPendingCell:pending];
    LGLog(@"Import preview: captured at extraction");
}

// Inspect only LC's own extraction. Never reopen or unpack the IPA.
- (void)lgReadImportMetadata {
    LGEntry *pending = self.pendingInstall;
    id fileID = self.importBundleID;
    BOOL extracted = self.importProbe >= 5;
    NSSet *known = extracted && !fileID && self.scanOrder ? [NSSet setWithArray:[self.scanOrder valueForKey:@"folder"]] : nil;
    NSDate *since = pending.installedAt;
    __weak typeof(self) weakGrid = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSURL *payload = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES] URLByAppendingPathComponent:@"Payload"];
        struct stat st;
        NSURL *bundle = nil;
        if (lstat(payload.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode))
            bundle = LGImportBundle(@[payload], fileID);
        BOOL inPayload = bundle != nil;
        if (!bundle && extracted) {
            NSURL *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
            NSArray *roots = LCAppsRoots(docs);
            bundle = fileID ? LGImportBundle(roots, fileID) : LGNewImportBundle(roots, known, since);
        }
        if (!bundle) return;
        id resource = nil;
        if (!fileID) [bundle getResourceValue:&resource forKey:NSURLFileResourceIdentifierKey error:nil];
        NSURL *plist = [bundle URLByAppendingPathComponent:@"Info.plist"];
        if (![plist.URLByResolvingSymlinksInPath.URLByDeletingLastPathComponent.path isEqual:bundle.URLByResolvingSymlinksInPath.path]) return;
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfURL:plist error:nil];
        NSDictionary *meta = inPayload ? nil : LCAppPlist([bundle URLByAppendingPathComponent:@"LCAppInfo.plist"], NULL);
        if ([info[@"isHidden"] boolValue] || [meta[@"isHidden"] boolValue]) return;
        NSString *identifier = LGOriginalBundleID(meta) ?: info[@"LCBundleIdentifier"] ?: info[@"CFBundleIdentifier"];
        if (![identifier isKindOfClass:NSString.class] || !identifier.length) return;
        NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"];
        if (![name isKindOfClass:NSString.class] || !name.length) name = bundle.lastPathComponent.stringByDeletingPathExtension;
        NSURL *icon = LGImportPNG(bundle, info);
        // Read before LC moves Payload out of its temporary directory.
        UIImage *preview = icon ? LGSourceThumbnail([NSData dataWithContentsOfURL:icon], 240) : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            LGGridController *grid = weakGrid;
            if (resource && grid.importBundleID && ![resource isEqual:grid.importBundleID]) return;
            if (![grid lgNeedsPreviewForIdentifier:identifier pending:pending]) return;
            if (resource) grid.importBundleID = resource;
            BOOL changed = ![pending.bundleId isEqual:identifier] || ![pending.name isEqual:name];
            pending.bundleId = identifier;
            pending.name = name;
            grid.installIconKey = LGCustomizationKey(pending);
            // Never feed a partially written asset catalog to IconServices.
            if (!preview && extracted && [NSFileManager.defaultManager fileExistsAtPath:plist.path])
                grid.importIcon = [grid lgRenderBundleIcon:bundle];
            if (!grid.importIcon) grid.importIcon = preview;
            if (changed || grid.importIcon) [grid lgRefreshPendingCell:pending];
        });
    });
}

- (void)lgRefreshPendingCell:(LGEntry *)pending {
    UICollectionView *page = self.spaceCollections[self.pendingPage] ?: self.spaceCollections[LGHomeSpace];
    if (!page) return;
    NSUInteger index = [[self entriesForCollection:page] indexOfObject:pending];
    if (index == NSNotFound || index >= (NSUInteger)[page numberOfItemsInSection:0]) return;
    NSIndexPath *path = [NSIndexPath indexPathForItem:index inSection:0];
    LGCell *cell = (LGCell *)[page cellForItemAtIndexPath:path];
    if (!cell) return;
    [UIView performWithoutAnimation:^{
        cell.label.text = pending.name;
        cell.accessibilityLabel = pending.name;
        cell.representedEntryKey = self.installIconKey;
        cell.icon.image = [self pendingIcon];
        [self lgBindRing:cell entry:pending];
    }];
}

- (void)lgClearInstallPreview {
    [self.installRing removeFromSuperview];
    self.installRing = nil;
    self.installIconKey = nil;
    self.pendingInstall = nil;
    self.pendingPage = nil;
    self.importIcon = nil;
    self.importProbe = 0;
    self.importBundleID = nil;
}

- (void)lgDisplayImport:(BOOL)show value:(float)value {
    if (self.installTarget) return;
    if (!show) {
        if (!self.installRing) return;
        self.headerHoldUntil = CACurrentMediaTime() + 0.45;
        if (self.pendingInstall && !self.importIcon) LGLog(@"Import preview: ended without image");
        [self lgClearInstallPreview];
        // The next inventory refresh replaces the placeholder in one pass.
        self.needsReturnRefresh = YES;
        return;
    }
    if (!self.installRing) {
        if (self.arranging || self.draggingCell || !self.collection) return;
        LGLog(@"Import preview: grid started");
        self.installRing = [[LGInstallRing alloc] initWithFrame:CGRectZero];
        [self lgAddPendingApp:nil];
        [self lgRefreshVisibleUpdates];
    }
    [self.installRing setProgress:value > 0 ? value : -1];
    [self lgProbeImportAtProgress:value];
}

- (void)lgProbeImportAtProgress:(float)value {
    // Coalesce skipped milestones when a small IPA finishes in one tick.
    if (self.pendingInstall && !self.importIcon) {
        NSInteger stage = value >= 0.96f ? 6 : value >= 0.80f ? 5 : value >= 0.75f ? 4 :
                          value >= 0.40f ? 3 : value >= 0.15f ? 2 : value > 0 ? 1 : 0;
        if (stage > self.importProbe) {
            self.importProbe = stage;
            [self lgReadImportMetadata];
            if (stage == 5) {
                // LC may be moving Payload while signing is still at zero.
                LGEntry *pending = self.pendingInstall;
                __weak typeof(self) weakGrid = self;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                    if (weakGrid.pendingInstall == pending && !weakGrid.importIcon && weakGrid.importProbe == 5)
                        [weakGrid lgReadImportMetadata];
                });
            }
        }
    }
}

- (void)lgSyncExternalImport {
    if (LGImportTimer || self.layoutEditor) return;
    if (self.installTarget || self.nativeMode) {
        [self lgDisplayImport:NO value:0];
        return;
    }
    UIProgressView *source = [self lgAppInstallBar];
    if (!self.installRing && self.mutedInstallBar) {
        if (source == self.mutedInstallBar && !source.hidden && source.progress >= self.importLastValue) return;
        [self lgMuteInstallBar:nil];
    }
    BOOL active = self.installRing != nil;
    BOOL visible = source && !source.hidden;
    CFTimeInterval now = CACurrentMediaTime();
    float value = source.progress;
    BOOL same = source && source == self.importSource;
    if (!visible && active) {
        if (!self.importMissingSince) self.importMissingSince = now;
        if (now - self.importMissingSince < 0.6) return;
    }
    self.importMissingSince = 0;
    BOOL missed = !active && same && !visible && self.importWasHidden &&
        value > 0 && value != self.importLastValue;
    if (!same || !visible || value != self.importLastValue) {
        self.importLastChange = now;
        self.importEnded = NO;
    }
    LGImportState state = LGImportTransition(active, visible, value, same && self.importWasHidden,
                                             self.importEnded || now - self.importLastChange >= 120);
    self.importSource = source;
    self.importLastValue = value;
    self.importWasHidden = source && source.hidden;
    if (state == LGImportVisible) [self lgMuteInstallBar:source];
    [self lgDisplayImport:state == LGImportVisible value:value];
    if (state == LGImportFinished || missed) self.needsReturnRefresh = YES;
}

// LC controls isHidden. Changing it would also change our completion signal.
- (void)lgMuteInstallBar:(UIProgressView *)bar {
    if (self.nativeMode) bar = nil;
    UIProgressView *old = self.mutedInstallBar;
    if (old != bar) {
        if (old && old.alpha == 0) old.alpha = self.installBarAlpha;
        self.mutedInstallBar = bar;
        self.installBarAlpha = bar.alpha;
    }
    if (bar.alpha != 0) {
        self.installBarAlpha = bar.alpha;
        bar.alpha = 0;
    }
}

- (void)lgPollNativeInstallProgress {
    if (!self.installRing) {
        [self lgStopNativeInstallMonitoring];
        return;
    }
    CFTimeInterval now = CACurrentMediaTime();
    UIProgressView *progressView = [self lgAppInstallBar];
    [self lgMuteInstallBar:progressView];
    NSProgress *tracked = LGImportProgress;
    if (tracked || (progressView && !progressView.isHidden)) {
        self.sawNativeInstallProgress = YES;
        self.installProgressTicks = 0;
        float value = tracked ? (float)tracked.fractionCompleted : progressView.progress;
        if (isfinite(value) && value >= 0 && value <= 1 && self.installLastProgress != value) {
            self.installLastChange = now;
            self.installLastProgress = value;
            [self.installRing setProgress:value];
            if (value >= 0.8f) [self lgProbeImportAtProgress:value];
        }
    } else if (self.sawNativeInstallProgress) {
        // A navigation transition can briefly remove the progress bar.
        if (++self.installProgressTicks >= 10) {
            [self lgEndProgressObservation];
            return;
        }
    }
    if ((!self.sawNativeInstallProgress && now - self.installStartTime >= 8.0) ||
        now - self.installLastChange >= 120.0 || now - self.installStartTime >= 600.0) {
        // Lost progress is not proof of failure. Leave the IPA for the host.
        [self lgEndProgressObservation];
    }
}

// A navigation bar may never expose progress. A missing view or timeout says
// nothing about success or failure. Keep the file available to the host.
- (void)lgEndProgressObservation {
    LGSourceApp *target = self.installTarget;
    NSUInteger generation = self.installGeneration;
    NSURL *temp = self.installTempURL;
    [self lgFinishInstallWithRefresh:YES removeTemp:NO];
    // This is our unique download, never an externally shared file. Give LC
    // time to finish signing even if its native progress view disappeared.
    if (temp) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 600 * NSEC_PER_SEC),
        dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            [NSFileManager.defaultManager removeItemAtURL:temp error:nil];
        });
    if (!target || LGInstalledReleaseFound(target, self.entries)) return;
    // Signing or a pending replacement prompt can outlive the ring.
    __weak typeof(self) weakSelf = self;
    for (NSNumber *delay in @[@2, @8, @25, @60]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay.longLongValue * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            LGGridController *grid = weakSelf;
            if (!grid || grid.installGeneration != generation || grid.installRing ||
                LGInstalledReleaseFound(target, grid.entries) || !grid.viewIfLoaded.window ||
                UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
            NSURL *docs = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
            NSArray *roots = LCAppsRoots(docs);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                if (!LGReleaseOnDisk(target, roots)) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    LGGridController *current = weakSelf;
                    if (current && current.installGeneration == generation && !current.installRing && !current.draggingCell)
                        [current refresh];
                });
            });
        });
    }
}

- (void)lgFinishInstallWithRefresh:(BOOL)refresh removeTemp:(BOOL)removeTemp {
    if (self.installProgressTimer) self.headerHoldUntil = CACurrentMediaTime() + 0.45;
    self.installTarget = nil;
    [self lgStopNativeInstallMonitoring];
    BOOL hadPlaceholder = self.pendingInstall != nil;
    [self lgClearInstallPreview];
    if (hadPlaceholder && !refresh) [self filter];
    self.updateButton.menu = nil;
    self.updateButton.showsMenuAsPrimaryAction = NO;
    self.updateButton.accessibilityLabel = @"应用源与更新";
    if (!refresh) [self lgRefreshVisibleUpdates];
    if (self.mutedInstallBar.hidden || self.nativeMode) [self lgMuteInstallBar:nil];
    else if (self.mutedInstallBar) self.importLastValue = self.mutedInstallBar.progress;
    self.sawNativeInstallProgress = NO;
    self.installProgressTicks = 0;
    if (removeTemp && self.installTempURL) {
        [[NSFileManager defaultManager] removeItemAtURL:self.installTempURL error:nil];
    }
    self.installTempURL = nil;
    if (refresh) [self refresh];
}
- (void)toggleMode {
    if (self.nativeMode) {
        [self showGrid];
        return;
    }
    if (!LGAllowNativeListEnabled()) {
        [LCPlus presentSettingsFromTopViewController];
        return;
    }
    [self showNative];
}
- (void)handleSwitchLongPress:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    LGInteractionFeedback(self.view);
    [LCPlus presentSettingsFromTopViewController];
}
- (void)applyMode {
    if (self.nativeMode) { [self lgMuteInstallBar:nil]; [self finishSpaceDragCancelled:YES]; }
    self.panel.hidden = self.nativeMode || !self.onAppsTab;
    self.updateButton.hidden = self.nativeMode || !self.onAppsTab;
    [self lgUpdateSwitchButton];
    [self lgSuppressNativeSearch:!self.nativeMode];
    [self lgFreezeHostContent:!self.nativeMode];
    if (self.nativeMode && self.navTapGuard) {
        [self.navTapGuard.view removeGestureRecognizer:self.navTapGuard];
        self.navTapGuard = nil;
    }
    LGSessionNativeMode = self.nativeMode;
    [self bindNativeSortMenu];
    self.footerTapCount = 0;
}
- (void)updateIconLayout {
    for (UICollectionView *collection in self.spaceCollections.allValues) {
        [collection.collectionViewLayout invalidateLayout];
        [collection layoutIfNeeded];
        for (LGCell *cell in collection.visibleCells) [cell setNeedsLayout];
    }
}
- (void)applyAppearance {
    self.overrideUserInterfaceStyle = LGPreferredAppearance();
    self.presentedViewController.overrideUserInterfaceStyle = self.overrideUserInterfaceStyle;
    [self syncIconAppearance];
}
- (void)showNative {
    if (!LGAllowNativeListEnabled()) return;
    [self endLayoutMode];
    [self.view endEditing:YES];
    self.nativeMode = YES;
    self.lastNativeTitleProbe = 0;
    [self applyMode];
    if (!self.hasNativeGrid || self.installRing || self.draggingCell ||
        (self.followSort && ![self.sortPreferences[@"mode"] isEqual:@"grid"] && ![self.sortPreferences[@"mode"] isEqual:@"default"]) ||
        ![[LGGet(NSClassFromString(@"LCUtils"), @"appUrlScheme") lowercaseString] isEqual:@"livecontainer"]) return;
    NSUserDefaults *store = LGSortStore();
    NSArray *saved = [store arrayForKey:@"LCAppGridOrder"];
    NSDictionary *pages = self.spaceEntries;
    if (self.openFolderID || self.search.text.length || !pages[LGHomeSpace]) {
        NSMutableDictionary *full = [NSMutableDictionary new];
        LGFillPages(full, self.spaces, self.entries, self.folderTiles);
        pages = full;
    }
    NSArray *order = LGNativeOrderForPages(saved, self.spaces, pages);
    if (!order || [order isEqual:saved]) return;
    [store setObject:order forKey:@"LCAppGridOrder"];
    // LC 3.8.18 reads the shared order on this scene-specific refresh.
    UIViewController *page = self.parentViewController;
    SEL refresh = NSSelectorFromString(@"refreshSharedLayout:");
    UIWindowScene *scene = page.viewIfLoaded.window.windowScene;
    if (scene && [page respondsToSelector:refresh]) {
        NSNotification *note = [NSNotification notificationWithName:UISceneDidActivateNotification object:scene];
        ((void (*)(id, SEL, id))objc_msgSend)(page, refresh, note);
    }
}
- (void)showGrid {
    if (self.hasNativeGrid && self.parentViewController.isEditing)
        [self.parentViewController setEditing:NO animated:NO];
    self.nativeMode = NO;
    self.lastNativeTitleProbe = 0;
    [self applyMode];
    [self refresh];
}
- (BOOL)followSort {
    return ![self.sortPreferences[@"mode"] isEqual:@"manual"];
}

- (void)applySortSelection:(NSDictionary *)sort {
    if ([self.sortPreferences isEqual:sort] || !self.scanOrder || self.draggingCell) return;
    BOOL manual = [sort[@"mode"] isEqual:@"manual"];
    if (manual && self.followSort) {
        LGSeedLayout(NSUserDefaults.standardUserDefaults, self.entries);
        sort = LGSortPreferences();
        if (self.lastManualPage) self.currentSpaceID = self.lastManualPage;
    } else if (!manual && !self.followSort) {
        self.lastManualPage = self.currentSpaceID;
        if (self.arranging) [self setEditingGrid:NO];
    }
    self.sortPreferences = sort;
    [self displaySortedApps:LGSortedEntries(self.scanOrder, sort[@"mode"], sort[@"order"])];
    self.menuBindingID = [NSObject new];
    [self bindNativeSortMenu];
}

- (void)displaySortedApps:(NSArray<LGEntry *> *)sorted {
    NSMutableArray *keys = self.followSort ? nil : [NSMutableArray arrayWithCapacity:sorted.count];
    NSMutableArray *visible = [NSMutableArray arrayWithCapacity:sorted.count];
    for (LGEntry *app in sorted) {
        if (keys) [keys addObject:LGCustomizationKey(app)];
        if (!app.hidden || LGSessionHiddenUnlocked) [visible addObject:app];
    }
    self.entries = visible;
    [self loadSpaceOrder:keys ?: @[]];
    [self filter];
}

- (void)refresh {
    self.needsReturnRefresh = NO;
    [self.failedIcons removeAllObjects];
    // Requests already carry the revision, identity and appearance. Keep
    // in-flight work; the renderer revalidates it against the new inventory.
    [self finishSpaceDragCancelled:YES];
    NSString *action = LGSessionHiddenUnlocked ? @"重新锁定隐藏应用" : @"解锁隐藏应用";
    self.footer.accessibilityCustomActions = @[[[UIAccessibilityCustomAction alloc] initWithName:action target:self selector:@selector(accessibilityToggleHiddenApps:)]];
    NSDictionary *selection = LGSortPreferences();
    if (![selection isEqual:self.sortPreferences]) self.menuBindingID = [NSObject new];
    self.sortPreferences = selection;
    if (!self.openFolderID && !self.layoutEditor && self.arranging && self.followSort) [self setEditingGrid:NO];
    self.folders = LGValidFolders([NSUserDefaults.standardUserDefaults arrayForKey:LGFolders]);
    LGGridController *owner = self.layoutOwner;
    self.scanOrder = owner.scanOrder ?: LGReadApps();
    NSDictionary *sort = self.sortPreferences;
    BOOL seed = !self.followSort && !LGHasLayout(NSUserDefaults.standardUserDefaults);
    if (seed) {
        // On a first launch already set to Custom, import the existing LC order once.
        NSUserDefaults *store = LGSortStore();
        NSArray *order = [store arrayForKey:@"LCAppGridOrder"];
        if (order) sort = @{@"mode":@"grid", @"order":order};
        else if ((order = [store arrayForKey:@"LCCustomSortOrder"]).count) sort = @{@"mode":@"custom", @"order":order};
    }
    NSArray<LGEntry *> *all = LGSortedEntries(self.scanOrder, sort[@"mode"], sort[@"order"]);
    if (owner.scanOrder && owner.allEntriesByKey) {
        self.allEntriesByKey = owner.allEntriesByKey;
    } else {
        NSMutableDictionary *byKey = [NSMutableDictionary dictionaryWithCapacity:all.count];
        for (LGEntry *entry in all) {
            NSString *key = LGCustomizationKey(entry);
            byKey[key] = entry;
        }
        // The progress observer may have ended already. The old grid still
        // owns the visible placeholder until displaySortedApps replaces it.
        LGEntry *pending = self.pendingInstall;
        LGCell *preview = nil;
        UICollectionView *page = self.collection;
        NSArray *items = [self entriesForCollection:page];
        for (LGCell *cell in page.visibleCells) {
            NSIndexPath *path = [page indexPathForCell:cell];
            if (!path || (NSUInteger)path.item >= items.count) continue;
            LGEntry *item = items[path.item];
            if (item.url || item.groupID || (pending && pending != item) ||
                ![cell.representedEntryKey isEqual:LGCustomizationKey(item)]) continue;
            pending = item;
            preview = cell;
            break;
        }
        NSString *installed = LGNewInstallKey(pending.bundleId, self.allEntriesByKey, byKey);
        if (installed) {
            if (self.pendingInstall) {
                self.installIconKey = installed;
                self.pendingInstall = nil;
                self.pendingPage = nil;
            }
            if (preview.icon.image && !LGCustomization(byKey[installed])[@"icon"]) {
                // Identity keys are temporary fallbacks, never rendered cache keys.
                NSMutableDictionary *images = [self.transitionIcons mutableCopy] ?: [NSMutableDictionary new];
                images[installed] = preview.icon.image;
                self.transitionIcons = images;
            }
        }
        if (!self.layoutEditor) LGPruneOrphanedCustomizations(byKey);
        self.allEntriesByKey = byKey;
    }
    if (seed) {
        LGSeedLayout(NSUserDefaults.standardUserDefaults, all);
        self.sortPreferences = LGSortPreferences();
    }
    [self displaySortedApps:all];
    for (UICollectionView *collection in self.spaceCollections.allValues) [collection.refreshControl endRefreshing];
    // Log on change only: a rescan runs on every tab return and the line was printed
    // dozens of times a minute, burying anything useful.
    NSUInteger total = all.count + LGCountAmbiguous + LGCountDamaged;
    if (total != self.lastLoggedCount) {
        self.lastLoggedCount = total;
        LGLog([NSString stringWithFormat:@"Loaded %lu app(s); skipped hidden=%lu ambiguous=%lu damaged=%lu",
               (unsigned long)self.entries.count, (unsigned long)LGCountHidden,
               (unsigned long)LGCountAmbiguous, (unsigned long)LGCountDamaged]);
    }
    if (self.layoutEditor) return;
    [self lgRefreshUpdateState];
    LGSourceManager *sources = LGSourceManager.shared;
    if (!sources.isCurrentSourceList) [sources refresh];
}
- (void)loadSpaceOrder:(NSArray *)keys {
    NSMutableArray *hidden = [NSMutableArray new];
    for (LGEntry *app in self.scanOrder)
        if (app.hidden) [hidden addObject:LGCustomizationKey(app)];
    NSArray *groups = LGDisplayFolders(self.folders, hidden);
    self.folderTiles = LGFolderTiles(groups, self.entries);
    if (self.openFolderID && !self.folderTiles[self.openFolderID]) {
        if (self.arranging) [self setEditingGrid:NO];
        self.openFolderID = nil;
        self.search.text = @"";
    }
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    if (self.followSort) {
        self.spaces = LGGridPages(nil, groups, self.entries);
        return;
    }
    NSArray *saved = [defaults arrayForKey:LGSpaces];
    // Folder edits and returning from the editor may omit the inventory.
    if (!keys.count && self.entries.count) {
        NSMutableArray *visibleKeys = [NSMutableArray arrayWithCapacity:self.entries.count];
        for (LGEntry *entry in self.entries) [visibleKeys addObject:LGCustomizationKey(entry)];
        keys = visibleKeys;
    }
    self.spaces = LGGridPages(LGNormalizeSpaces(saved, keys), groups, nil);
    if (![self.spaces isEqual:saved]) [defaults setObject:self.spaces forKey:LGSpaces];
}

- (void)filter {
    [self finishSpaceDragCancelled:YES];
    NSString *query = self.openFolderID ? @"" : (self.search.text ?: @"");
    LGEntry *folder = self.openFolderID ? self.folderTiles[self.openFolderID] : nil;
    if (!folder && self.folderCard) [self dismissFolderCard];
    NSArray *results = folder ? folder.members : LGGridSearch(self.entries, query);
    self.titleLabel.hidden = folder != nil;
    self.titleLabel.text = self.layoutEditor ? @"自订布局" : @"App";
    self.folderTitle.text = folder.name;
    self.footer.hidden = folder && ![folder.groupID isEqual:LGHiddenGroup];
    self.layoutButton.hidden = !self.arranging || self.savedRightItems != nil;
    [self.layoutButton setTitle:@"完成" forState:UIControlStateNormal];
    [self.view setNeedsLayout];
    [self rebuildSpaces:results];
    if (folder) {
        // Keep the triple-tap target in the hidden folder without showing a count.
        [self.footer setTitle:nil forState:UIControlStateNormal];
        return;
    }
    NSString *fmt = [LGGet(NSUserDefaults.class, @"lcMainBundle") localizedStringForKey:@"lc.appList.appCounter" value:@"共 %lld 个 App" table:nil];
    if (![fmt isKindOfClass:NSString.class] || fmt.length == 0) fmt = @"共 %lld 个 App";
    NSString *counter = [NSString localizedStringWithFormat:fmt, (long long)results.count];
    [self.footer setTitle:self.layoutEditor ? @"按住图标拖动，停在屏幕边缘可翻页" : counter forState:UIControlStateNormal];
}
- (void)searchBar:(UISearchBar *)searchBar textDidChange:(NSString *)searchText { [self filter]; }
- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar { [searchBar resignFirstResponder]; }
- (NSInteger)collectionView:(UICollectionView *)collectionView numberOfItemsInSection:(NSInteger)section {
    return [self.loadedSpaces containsObject:collectionView.accessibilityIdentifier] ? [self entriesForCollection:collectionView].count : 0;
}
- (UICollectionViewCell *)collectionView:(UICollectionView *)collectionView cellForItemAtIndexPath:(NSIndexPath *)indexPath {
    LGCell *cell = [collectionView dequeueReusableCellWithReuseIdentifier:@"App" forIndexPath:indexPath];
    LGEntry *entry = [self entriesForCollection:collectionView][indexPath.item];
    cell.transform = CGAffineTransformIdentity;
    cell.contentView.alpha = self.draggingCell && [LGCustomizationKey(entry) isEqual:LGCustomizationKey(self.pressEntry)] ? 0 : 1;
    cell.label.text = entry.name;
    cell.locked = entry.locked;
    cell.accessibilityLabel = entry.groupID ? [NSString stringWithFormat:@"%@，文件夹，%lu 个应用",entry.name,(unsigned long)entry.members.count] : entry.name;
    cell.showName = [NSUserDefaults.standardUserDefaults boolForKey:LGNames];
    [self configureIconForEntry:entry cell:cell];
    __weak typeof(self) weakSelf = self;
    cell.onClose = ^{ [weakSelf lgCloseEntry:entry]; };
    NSSet<NSString *> *activeUUIDs = entry.hidden ? [self lgCachedRunningMultitaskUUIDs] : nil;
    [cell setRunning:[self lgEntryIsRunning:entry activeUUIDs:activeUUIDs]];
    [cell setUpdateAvailable:[self hasUpdate:entry]];
    if (self.installRing && cell.window) [self lgBindRing:cell entry:entry];
    [cell setNeedsLayout];
    return cell;
}
- (void)collectionView:(UICollectionView *)collectionView willDisplayCell:(UICollectionViewCell *)cell forItemAtIndexPath:(NSIndexPath *)indexPath {
    LGCell *visible = (LGCell *)cell;
    visible.showName = [NSUserDefaults.standardUserDefaults boolForKey:LGNames];
    visible.contentView.alpha = self.draggingCell && [visible.representedEntryKey isEqual:LGCustomizationKey(self.pressEntry)] ? 0 : 1;
    [self setArrangingAnimationForCell:visible];
    // UIKit can create cells before they are visible. Resume requests that the
    // queue skipped while this cell was offscreen or had no attached traits.
    NSArray<LGEntry *> *items = [self entriesForCollection:collectionView];
    if (indexPath.item < (NSInteger)items.count) {
        [self configureIconForEntry:items[indexPath.item] cell:visible];
        if (self.installRing) [self lgBindRing:visible entry:items[indexPath.item]];
    }
}
- (CGSize)collectionView:(UICollectionView *)collectionView layout:(UICollectionViewLayout *)layout sizeForItemAtIndexPath:(NSIndexPath *)path {
    NSInteger columns = self.openFolderID ? 3 : ([NSUserDefaults.standardUserDefaults integerForKey:LGColumns] == 5 ? 5 : 4);
    // Match sectionInset's 16pt sides: the host list starts its rows on the same line.
    CGFloat width = floor(MAX(0, collectionView.bounds.size.width - 32) / columns);
    CGFloat side = LGIconSide(width, self.traitCollection.userInterfaceIdiom == UIUserInterfaceIdiomPad,
                             [NSUserDefaults.standardUserDefaults doubleForKey:LGIconScale]);
    if (self.openFolderID) return CGSizeMake(width, MAX(54, floor((collectionView.bounds.size.height - 32) / 3)));
    return CGSizeMake(width, side + ([NSUserDefaults.standardUserDefaults boolForKey:LGNames] ? 32 : 14));
}
- (UIUserInterfaceStyle)iconStyle {
    UIWindow *window = self.viewIfLoaded.window;
    if (!window) return UIUserInterfaceStyleUnspecified;
    return LGResolvedIconStyle(LGPreferredAppearance(), self.traitCollection.userInterfaceStyle, window.traitCollection.userInterfaceStyle);
}
- (NSString *)iconRenderingContext {
    UIUserInterfaceStyle style = [self iconStyle];
    CGFloat scale = self.viewIfLoaded.window.screen.scale;
    if (style == UIUserInterfaceStyleUnspecified || scale <= 0) return nil;
    static NSString *environment;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *host = LGGet(NSUserDefaults.class, @"lcMainBundle");
        environment = LGIconDigest(@[NSProcessInfo.processInfo.operatingSystemVersionString,
            LGDetectedVersion ?: @"", host.infoDictionary[@"CFBundleVersion"] ?: @"", LGIconFileStamp(host.executableURL)]);
    });
    return LGIconDigest(@[environment ?: @"", @(style), @(scale), @(UIScreen.mainScreen.scale),
        @(self.traitCollection.userInterfaceIdiom), @(self.traitCollection.displayGamut), @(self.traitCollection.accessibilityContrast)]);
}
- (NSString *)iconKeyForEntry:(LGEntry *)entry {
    return [self iconKeyForEntry:entry context:[self iconRenderingContext]];
}
- (NSString *)iconKeyForEntry:(LGEntry *)entry context:(NSString *)context {
    if (!context || !entry.url || entry.groupID) return nil; // Wait for attached, resolved traits; never assume light.
    if (!entry.iconRevision) entry.iconRevision = LGIconResourceRevision(entry.url, entry.iconMetadata);
    id filename = LGCustomization(entry)[@"icon"];
    NSURL *custom = LGCustomIconURL(filename);
    NSString *customRevision = custom ? LGIconDigest(@[filename, LGIconFileStamp(custom)]) : @"";
    return LGRenderedIconKey(LGCustomizationKey(entry), entry.iconRevision, [self iconStyle], self.view.window.screen.scale, customRevision, context);
}
- (void)configureIconForEntry:(LGEntry *)entry cell:(LGCell *)cell {
    NSString *identity = LGCustomizationKey(entry);
    if (![cell.representedEntryKey isEqual:identity]) {
        if (cell.representedEntryKey) [cell lgShowPlaceholder];
        cell.representedEntryKey = identity;
    }
    if (!entry.url && !entry.groupID) {
        cell.requestedIconKey = nil;
        cell.icon.image = [self pendingIcon];
        return;
    }
    // UIKit may detach the grid between tabs. A missing screen/trait context is
    // not a new icon revision. Preserve existing artwork until it can be rebound.
    NSString *context = [self iconRenderingContext];
    if (!context) {
        self.lastIconContext = nil;
        cell.requestedIconKey = nil;
        if ([entry.groupID isEqual:LGHiddenGroup] && !LGSessionHiddenUnlocked) [cell lgShowPlaceholder];
        return;
    }
    if (entry.groupID) {
        cell.requestedIconKey = nil;
        cell.icon.backgroundColor = LGFolderSurface();
        cell.icon.image = nil;
        NSMutableDictionary *previous = cell.miniViews.count ? [NSMutableDictionary new] : nil;
        if (previous) [cell keepImagesIn:previous];
        NSMutableArray *keys = [NSMutableArray new], *views = [NSMutableArray new];
        for (NSUInteger i=0; i<MIN(9,entry.members.count); i++) {
            LGEntry *child = entry.members[i];
            NSString *key = [self iconKeyForEntry:child context:context];
            UIImageView *mini = i < cell.miniViews.count ? cell.miniViews[i] : [UIImageView new];
            mini.contentMode = UIViewContentModeScaleAspectFit;
            mini.clipsToBounds = YES;
            mini.layer.cornerCurve = kCACornerCurveContinuous;
            mini.backgroundColor = UIColor.tertiarySystemFillColor;
            BOOL same = i < cell.miniKeys.count && LGIconRequestMatches(key, cell.miniKeys[i]);
            if (!same || !mini.image) mini.image = key ? (previous[key] ?: self.transitionIcons[key] ?:
                self.folderHomeImages[key] ?: [LGRenderedIconCache.shared.memory objectForKey:key]) : nil;
            if (!mini.superview) [cell.icon addSubview:mini];
            [views addObject:mini];
            [keys addObject:key ?: @""];
            if (key && !mini.image) [self requestIconForEntry:child key:key];
        }
        for (NSUInteger i=views.count; i<cell.miniViews.count; i++) [cell.miniViews[i] removeFromSuperview];
        cell.miniKeys = keys;
        cell.miniViews = views;
        [cell setNeedsLayout];
        return;
    }
    NSString *key = [self iconKeyForEntry:entry context:context];
    cell.requestedIconKey = key;
    if (!key || (LGIconRequestMatches(key, cell.displayedIconKey) && cell.icon.image)) return;
    LGRenderedIconCache *cache = LGRenderedIconCache.shared;
    UIImage *image = self.transitionIcons[key] ?: self.folderHomeImages[key] ?: [cache.memory objectForKey:key];
    if (image) {
        BOOL changingExisting = cell.icon.image != nil && cell.displayedIconKey != nil;
        [cell lgShowIcon:image animated:changingExisting];
        cell.displayedIconKey = key;
    } else {
        // Keep the old image on updates. A new install can move to a different
        // sorted slot, so carry its preview by identity until rendering finishes.
        if (!cell.icon.image) [cell lgShowIcon:self.transitionIcons[identity] animated:NO];
        [self requestIconForEntry:entry key:key];
    }
}
- (void)refreshVisibleIcons {
    for (UICollectionView *collection in self.spaceCollections.allValues) {
        NSArray *items = [self entriesForCollection:collection];
        for (NSIndexPath *path in collection.indexPathsForVisibleItems) {
            if (path.item >= (NSInteger)items.count) continue;
            LGCell *cell = (LGCell *)[collection cellForItemAtIndexPath:path];
            if (cell) [self configureIconForEntry:items[path.item] cell:cell];
        }
    }
}
- (void)syncIconAppearance {
    NSString *context = [self iconRenderingContext];
    if (!context) { self.lastIconContext = nil; return; }
    if ([context isEqual:self.lastIconContext]) return;
    self.lastIconContext = context;
    [self.iconQueue removeAllObjects];
    [self.pendingIcons removeAllObjects];
    [self refreshVisibleIcons];
}
- (BOOL)hasVisibleIconRequest:(NSString *)key {
    if ([self.dragPreview needsImageKey:key]) return YES;
    for (UICollectionView *collection in self.spaceCollections.allValues)
        for (LGCell *cell in collection.visibleCells) if ([cell needsImageKey:key]) return YES;
    return NO;
}
- (void)showLoadedIcon:(UIImage *)icon key:(NSString *)key {
    [self.dragPreview acceptImage:icon key:key];
    for (UICollectionView *collection in self.spaceCollections.allValues)
        for (LGCell *cell in collection.visibleCells) [cell acceptImage:icon key:key];
}

- (void)requestIconForEntry:(LGEntry *)entry key:(NSString *)key {
    if (!key || [self.pendingIcons containsObject:key]) return;
    [self.pendingIcons addObject:key];
    LGRenderedIconCache *cache = LGRenderedIconCache.shared;
    CGFloat scale = self.view.window.screen.scale;
    NSURL *custom = LGCustomIconURL(LGCustomization(entry)[@"icon"]);
    __weak typeof(self) weakSelf = self;
    dispatch_async(cache.ioQueue, ^{
        @autoreleasepool {
            UIImage *image = [cache imageForKey:key scale:scale];
            if (!image && custom) {
                image = [UIImage imageWithContentsOfFile:custom.path];
                if (image) [cache storeImage:image key:key persist:NO];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                LGGridController *grid = weakSelf;
                if (!grid || ![grid.pendingIcons containsObject:key]) return;
                if (image) {
                    [grid.pendingIcons removeObject:key];
                    [grid showLoadedIcon:image key:key];
                } else {
                    [grid.iconQueue addObject:@{@"entry":entry, @"key":key}];
                    [grid scheduleNextIcon];
                }
            });
        }
    });
}
- (void)scheduleNextIcon {
    if (self.iconDrainScheduled || self.activeGridMenu || self.iconQueue.count == 0) return;
    self.iconDrainScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.016 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        LGGridController *grid = weakSelf;
        if (!grid) return;
        if (grid.activeGridMenu) { grid.iconDrainScheduled = NO; return; }
        BOOL launching = grid.lastLaunchTime > 0 && CACurrentMediaTime() - grid.lastLaunchTime < 0.35;
        NSUInteger index = 0;
        if (grid.dragPreview) {
            index = [grid.iconQueue indexOfObjectPassingTest:^BOOL(NSDictionary *item, NSUInteger i, BOOL *stop) {
                return [grid.dragPreview needsImageKey:item[@"key"]];
            }];
        }
        if (launching || ([grid gridIsMoving] && (!grid.dragPreview || index == NSNotFound))) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (launching ? 350 : 70) * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                grid.iconDrainScheduled = NO;
                [grid scheduleNextIcon];
            });
            return;
        }
        // Old pages can leave many cache misses in the queue. Drop stale
        // requests together, while limiting host rendering to one per tick.
        NSUInteger budget = 12;
        while (index < grid.iconQueue.count && budget-- > 0) {
            NSDictionary *request = grid.iconQueue[index];
            [grid.iconQueue removeObjectAtIndex:index];
            NSString *key = request[@"key"];
            if ([grid hasVisibleIconRequest:key]) {
                [grid generateIconForEntry:request[@"entry"] key:key];
                break;
            }
            [grid.pendingIcons removeObject:key];
            if (grid.dragPreview) break;
        }
        grid.iconDrainScheduled = NO;
        [grid scheduleNextIcon];
    });
}
- (void)retryIconForEntry:(LGEntry *)entry key:(NSString *)key {
    if ([self.failedIcons containsObject:key]) return;
    [self.failedIcons addObject:key];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        LGGridController *grid = weakSelf;
        if (![grid.failedIcons containsObject:key] || ![grid hasVisibleIconRequest:key] ||
            [grid.pendingIcons containsObject:key]) return;
        [grid.pendingIcons addObject:key];
        [grid.iconQueue addObject:@{@"entry":entry, @"key":key}];
        [grid scheduleNextIcon];
    });
}
- (void)generateIconForEntry:(LGEntry *)queuedEntry key:(NSString *)key {
    [self.pendingIcons removeObject:key];
    if (self.nativeMode || !self.onAppsTab) return;
    LGEntry *entry = self.allEntriesByKey[LGCustomizationKey(queuedEntry)];
    if (!entry || !LGIconRequestMatches(key, [self iconKeyForEntry:entry])) return;
    // A refresh may replace LGEntry while requests are queued; consult the current
    // inventory and recheck file metadata before using the host renderer.
    NSDictionary *info = LGPlist([entry.url URLByAppendingPathComponent:@"Info.plist"]);
    if (!info) { [self retryIconForEntry:entry key:key]; return; }
    entry.iconMetadata = LGIconMetadata(info);
    entry.iconRevision = LGIconResourceRevision(entry.url, entry.iconMetadata);
    if (!LGIconRequestMatches(key, [self iconKeyForEntry:entry])) { [self refreshVisibleIcons]; return; }
    LGRenderedIconCache *cache = LGRenderedIconCache.shared;
    UIImage *icon = [cache.memory objectForKey:key];
    if (!icon) {
        icon = [self lgRenderBundleIcon:entry.url];
        if (!icon) {
            [self retryIconForEntry:entry key:key];
            return;
        }
        if (!LGIconRequestMatches(key, [self iconKeyForEntry:entry])) return;
        [cache storeImage:icon key:key persist:YES];
    }
    [self.failedIcons removeObject:key];
    [self showLoadedIcon:icon key:key];
}
- (void)collectionView:(UICollectionView *)collectionView didSelectItemAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *items = [self entriesForCollection:collectionView];
    if (self.draggingCell || indexPath.item >= (NSInteger)items.count) return;
    LGEntry *entry = items[indexPath.item];
    [collectionView deselectItemAtIndexPath:indexPath animated:NO];
    if (self.arranging) return;
    if ((!entry.url && !entry.groupID) || [self.installIconKey isEqual:LGCustomizationKey(entry)]) return;
    if (entry.groupID) { [self switchFolder:entry.groupID]; return; }
    // Hidden entries are shown only after unlocking, so they must stay launchable;
    // only damaged metadata (or a stale hidden entry) is dropped here.
    self.tapTime = CACurrentMediaTime();
    if (!self.recentLaunches) self.recentLaunches = [NSMutableDictionary new];
    for (NSString *path in self.recentLaunches.allKeys)
        if (self.tapTime - self.recentLaunches[path].doubleValue >= 1.0) [self.recentLaunches removeObjectForKey:path];
    if (self.recentLaunches[entry.url.path]) return;
    NSDictionary *meta = nil;
    LGEntryState state = LGEntryStateFor(entry.url, &meta);
    if (state == LGEntryStateDamaged || (state == LGEntryStateHidden && !LGSessionHiddenUnlocked)) {
        [self refresh];
        return;
    }
    entry.hidden = state == LGEntryStateHidden;
    entry.container = LCAppContainer(meta);
    // A new copy can have no data directory yet. LC's runApp owns creation.
    // If several containers exist without a valid default, ask instead of
    // silently opening another profile or launching with a missing UUID.
    if (!entry.container.length && [meta[@"LCContainers"] isKindOfClass:NSArray.class]) {
        __weak typeof(self) weakSelf = self;
        UIAlertController *picker = LCContainerPicker(meta, entry.name, ^(NSString *folder) {
            NSDictionary *current = nil;
            LGEntryState state = LGEntryStateFor(entry.url, &current);
            if (state == LGEntryStateDamaged || (state == LGEntryStateHidden && !LGSessionHiddenUnlocked) ||
                ![LCExplicitContainerNames(current) containsObject:folder]) {
                [weakSelf refresh];
                return;
            }
            entry.hidden = state == LGEntryStateHidden;
            entry.container = folder;
            [weakSelf lgLaunchEntry:entry];
        });
        if (picker) { [self presentAlert:picker retries:0]; return; }
    }
    [self lgLaunchEntry:entry];
}

// LiveContainer picks the launch route per app: a multitask window when that app (or
// the global default) asks for it, a classic restart into the guest otherwise.
// Mirrors LCAppModel.shouldLaunchInMultitaskMode, so the grid does not silently
// disable a setting the user turned on.
// LCUtils reads `selected` / `selectedContainer` and removes them again, so they
// must be written immediately before the call. NO means the entry point is missing
// and the caller should fall back to the classic URL launch.
// YES means a running guest was found: the caller must not start anything. The
// window is raised with public API only (activating an existing session cannot
// create a scene), and if that is not possible the user is told instead.
- (BOOL)lgHandleRunningGuest:(LGEntry *)entry {
    NSString *container = entry.container;
    if (container.length == 0) return NO;

    BOOL allowLock = YES;
    NSSet<NSString *> *activeUUIDs = nil;
    if (entry.hidden) {
        activeUUIDs = [self lgQueryRunningMultitaskUUIDs];
        // The live session list is authoritative for hidden apps; a leftover
        // container lock must not keep a closed hidden app looking open.
        if (activeUUIDs) allowLock = NO;
    }
    NSString *source = nil;
    // ① The floating-menu tweak tracks the windows it manages, so ask it first.
    Class orbit = NSClassFromString(@"LCOrbitMultitask");
    SEL orbitRunning = NSSelectorFromString(@"isRunningGuest:");
    if (orbit && [orbit respondsToSelector:orbitRunning]) {
        NSDictionary *guest = @{@"path": entry.folder ?: @"",
                                @"uuid": container,
                                @"folder": entry.url.path ?: @""};
        BOOL running = NO;
        @try { running = ((BOOL (*)(id, SEL, id))objc_msgSend)(orbit, orbitRunning, guest); }
        @catch (__unused NSException *e) { running = NO; }
        if (running) source = @"orbit";
    }
    if (!source && activeUUIDs && [activeUUIDs containsObject:container]) source = @"multitask-session";
    // ② LiveContainer's own container lock — the same check the floating menu runs
    //    before it launches anything.
    if (!source && allowLock && LGRunningGuest(container)) source = @"container-lock";
    // ③ Look for the live scene itself, which needs no lock file and no tweak.
    UIViewController *sceneVC = source ? nil : LGLiveSceneForContainer(container);
    if (!source && !sceneVC) return NO;
    if (!source) source = @"scene";

    LGLog([NSString stringWithFormat:@"Existing session detected via %@", source]);
    BOOL raised = NO;
    @try { raised = [LCPlus bringRunningGuestToFrontWithDataUUID:container]; }
    @catch (__unused NSException *e) {}
    // Raise, attempt 2: the floating-menu tweak's own activation. It injects
    // orbit_activate onto the window objects (LCOrbitMultitaskUI.m:864) and uses
    // exactly this loop when the user taps a running app in its own UI, so it is the
    // one raise path proven to work on this setup. beta20's requestSceneSessionActivation
    // silently no-ops for an already-connected scene, which read as "no response".
    Class orbitRaise = NSClassFromString(@"LCOrbitMultitask");
    SEL windowsSel = NSSelectorFromString(@"windows");
    if (!raised && orbitRaise && [orbitRaise respondsToSelector:windowsSel]) {
        NSArray *taskWindows = nil;
        @try { taskWindows = ((NSArray *(*)(id, SEL))objc_msgSend)(orbitRaise, windowsSel); }
        @catch (__unused NSException *e) { taskWindows = nil; }
        SEL appScene = NSSelectorFromString(@"appSceneVC");
        SEL activate = NSSelectorFromString(@"orbit_activate");
        for (id window in taskWindows) {
            if (![window respondsToSelector:appScene]) continue;
            id scene = nil;
            @try { scene = ((id (*)(id, SEL))objc_msgSend)(window, appScene); }
            @catch (__unused NSException *e) { scene = nil; }
            id uuid = [scene respondsToSelector:@selector(dataUUID)] ? [scene valueForKey:@"dataUUID"] : nil;
            if (![uuid isKindOfClass:NSString.class] || ![uuid isEqualToString:container]) continue;
            if ([window respondsToSelector:activate]) {
                @try {
                    ((void (*)(id, SEL))objc_msgSend)(window, activate);
                    raised = YES;
                    LGLog(@"Raised the running guest via LCOrbitMultitask orbit_activate");
                } @catch (__unused NSException *e) { raised = NO; }
            }
            break;
        }
    }
    // Raise, attempt 3: activate the existing session through public API. This cannot
    // create a scene, but UIKit may simply ignore it for a connected one.
    if (!raised) {
        if (!sceneVC) sceneVC = LGLiveSceneForContainer(container);
        UISceneSession *session = sceneVC.view.window.windowScene.session;
        if (session) {
            @try {
                [UIApplication.sharedApplication requestSceneSessionActivation:session
                                                                 userActivity:nil
                                                                     options:nil
                                                               errorHandler:nil];
                raised = YES;
            } @catch (__unused NSException *e) { raised = NO; }
        }
    }
    if (!raised) {
        [self showError:[NSString stringWithFormat:
            @"「%@」正在运行。\n请切换到它的窗口，或先在微珠里关闭它。",
            entry.name ?: entry.folder]];
    }
    return YES;
}

static BOOL LGUsesMultitask(NSDictionary *meta) {
    if ([meta[@"classicMode"] boolValue]) return NO;
    NSInteger specified = [meta[@"MultitaskSpecified"] integerValue];
    if (specified == 2) return YES;
    if (specified == 1) return NO;
    return [NSUserDefaults.standardUserDefaults boolForKey:@"LCLaunchInMultitaskMode"];
}

// Strict hiding prevents URL lookup. Use the same non-forced executable check
// as LCAppModel.signApp before entering either direct launch path.
- (void)lgLaunchHiddenEntryDirectly:(LGEntry *)entry {
    Class cls = LCFindHostClass(@"LCAppInfo");
    if (![cls instancesRespondToSelector:@selector(initWithBundlePath:)] ||
        ![cls instancesRespondToSelector:@selector(patchExecAndSignIfNeedWithCompletionHandler:progressHandler:forceSign:)]) {
        [self showError:@"当前 LC 缺少签名检查接口，请从 LC 原生界面启动应用。"];
        return;
    }
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"SigningInProgress"]) {
        [self showError:@"LC 正在签名，请完成后再试。"];
        return;
    }
    NSString *container = entry.container;
    id<LGGuestSigning> app = [(id<LGGuestSigning>)[cls alloc] initWithBundlePath:entry.url.path];
    if (!app) { [self showError:@"无法读取应用信息，请在 LC 中检查安装。"]; return; }
    __weak typeof(self) weakSelf = self;
    [app patchExecAndSignIfNeedWithCompletionHandler:^(bool success, NSString *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LGGridController *grid = weakSelf;
            if (!grid.onAppsTab || grid.nativeMode || !LGSessionHiddenUnlocked || !grid.viewIfLoaded.window) return;
            if (!success) {
                [grid.recentLaunches removeObjectForKey:entry.url.path];
                [grid showError:error.length ? error : @"LC 签名检查失败，请在原生应用设置中重新签名。"];
                return;
            }
            NSDictionary *meta = nil;
            if (LGEntryStateFor(entry.url, &meta) != LGEntryStateHidden ||
                ![entry.container isEqual:container] ||
                !([LCAppContainer(meta) isEqual:container] || [LCExplicitContainerNames(meta) containsObject:container])) {
                [grid refresh];
                return;
            }
            if ([grid lgHandleRunningGuest:entry]) return;
            BOOL jit = [meta[@"isJITNeeded"] boolValue] || [meta[@"isJITEnabled"] boolValue];
            if (LGUsesMultitask(meta) && [LCPlus launchGuestInMultitaskWithFolderName:entry.folder
                appName:entry.name dataUUID:container isJIT:jit]) return;
            if (![grid lgLaunchViaHostAPI:entry]) [grid showError:@"LC 未接受启动请求，请从原生界面重试。"];
        });
    } progressHandler:^(__unused NSProgress *progress) {} forceSign:NO];
}

- (UIScrollView *)lgNativeListScrollView {
    UIView *host = self.view.superview;
    if (!host) return nil;
    UIView *bannerRoot = LGFindDescendantViewWithClass(host, self.view, @"LCAppBannerRootView");
    if (bannerRoot) {
        UIScrollView *scroll = LGEnclosingScrollView(bannerRoot);
        if (scroll) return scroll;
    }
    NSMutableArray<UIScrollView *> *scrollViews = [NSMutableArray array];
    LGCollectScrollViewsOutsideView(host, self.view, scrollViews);
    UIScrollView *best = nil;
    for (UIScrollView *scroll in scrollViews) {
        if (scroll.contentSize.height <= 0 || scroll.bounds.size.height <= 0) continue;
        if (!best || scroll.contentSize.height > best.contentSize.height) best = scroll;
    }
    return best;
}

static NSString *LGEntrySelectedContainerName(LGEntry *entry) {
    if (!entry.url) return nil;
    NSDictionary *meta = LGPlist([entry.url URLByAppendingPathComponent:@"LCAppInfo.plist"]);
    id list = meta[@"LCContainers"];
    if (![list isKindOfClass:NSArray.class]) return nil;
    NSString *selected = entry.container.length ? entry.container : meta[@"LCDataUUID"];
    if (![selected isKindOfClass:NSString.class] || [selected length] == 0) return nil;
    for (id item in (NSArray *)list) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *container = (NSDictionary *)item;
        if (![container[@"folderName"] isEqual:selected]) continue;
        id name = container[@"name"];
        if ([name isKindOfClass:NSString.class] && [name length] > 0) return name;
    }
    return nil;
}

- (UIViewController *)lgFindNativeBannerInScrollView:(UIScrollView *)scrollView entry:(LGEntry *)entry {
    if (!scrollView || !entry) return nil;
    NSString *containerName = LGEntrySelectedContainerName(entry);
    UIViewController *bundleMatch = nil;
    NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:scrollView];
    NSUInteger index = 0;
    while (index < queue.count && index < 6000) {
        UIView *view = queue[index++];
        NSString *label = [view.accessibilityLabel isKindOfClass:NSString.class] ? view.accessibilityLabel : @"";
        NSString *value = [view.accessibilityValue isKindOfClass:NSString.class] ? view.accessibilityValue : @"";
        NSMutableString *text = [NSMutableString stringWithString:label ?: @""];
        if (value.length) [text appendFormat:@" %@", value];
        if ([view isKindOfClass:UILabel.class] && ((UILabel *)view).text.length) {
            [text appendFormat:@" %@", ((UILabel *)view).text];
        }
        BOOL match = entry.bundleId.length ? [text containsString:entry.bundleId]
                                           : (entry.name.length && [text containsString:entry.name]);
        if (match) {
            UIViewController *banner = LGBannerControllerForView(view);
            if (banner) {
                if (containerName.length == 0 || [text containsString:containerName]) return banner;
                if (!bundleMatch) bundleMatch = banner;
            }
        }
        for (UIView *sub in view.subviews) [queue addObject:sub];
    }
    return bundleMatch;
}

- (BOOL)lgTriggerNativeSettingsForBanner:(UIViewController *)banner {
    if (!banner) return NO;
    SEL selector = NSSelectorFromString(@"bannerDoubleTapped:");
    if (![banner respondsToSelector:selector]) {
        LGLog(@"Native settings entry missing bannerDoubleTapped:");
        return NO;
    }
    LGNativeBannerTapGestureRecognizer *gesture = [LGNativeBannerTapGestureRecognizer new];
    @try {
        ((void (*)(id, SEL, id))objc_msgSend)(banner, selector, gesture);
    } @catch (__unused NSException *e) {
        return NO;
    }
    return YES;
}

- (void)lgPresentLCPlusAppSettingsForEntry:(LGEntry *)entry {
    [LCPlus presentAppSettingsForFolder:entry.folder bundleId:entry.bundleId appName:entry.name];
}

- (void)lgScanNativeListForEntry:(LGEntry *)entry
                      scrollView:(UIScrollView *)scrollView
                  originalOffset:(CGPoint)originalOffset
                          offset:(CGFloat)offset {
    UIViewController *banner = [self lgFindNativeBannerInScrollView:scrollView entry:entry];
    if (banner) {
        scrollView.contentOffset = originalOffset;
        self.nativeSettingsScanInProgress = NO;
        if (![self lgTriggerNativeSettingsForBanner:banner]) {
            LGLog(@"Native settings banner trigger failed; using fallback");
            [self lgPresentLCPlusAppSettingsForEntry:entry];
        }
        return;
    }
    UIEdgeInsets inset = scrollView.adjustedContentInset;
    CGFloat topY = -inset.top;
    CGFloat maxY = MAX(topY, scrollView.contentSize.height - scrollView.bounds.size.height + inset.bottom);
    if (offset > maxY + 0.5) {
        scrollView.contentOffset = originalOffset;
        self.nativeSettingsScanInProgress = NO;
        LGLog(@"Native settings banner not found; using fallback");
        [self lgPresentLCPlusAppSettingsForEntry:entry];
        return;
    }
    scrollView.contentOffset = CGPointMake(originalOffset.x, offset);
    [scrollView layoutIfNeeded];
    __weak typeof(self) weakSelf = self;
    CGFloat step = MAX(scrollView.bounds.size.height * 0.75, 120.0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.07 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        LGGridController *grid = weakSelf;
        if (!grid) {
            scrollView.contentOffset = originalOffset;
            return;
        }
        [grid lgScanNativeListForEntry:entry
                           scrollView:scrollView
                       originalOffset:originalOffset
                               offset:offset + step];
    });
}

// LC 3.8.18 puts the settings action in a menu section titled relativeBundlePath.
// Query only on selection. The saved order is a hint, never the app identity.
- (UIAction *)lgNativeGridSettingsForEntry:(LGEntry *)entry {
    UICollectionView *grid = self.suppressedGrid;
    id<UICollectionViewDelegate> delegate = grid.delegate;
    NSInteger section = entry.hidden ? 1 : 0;
    if (!entry.folder.length || section >= grid.numberOfSections ||
        ![delegate respondsToSelector:@selector(collectionView:contextMenuConfigurationForItemAtIndexPath:point:)]) return nil;
    NSBundle *host = LGGet(NSUserDefaults.class, @"lcMainBundle") ?: NSBundle.mainBundle;
    NSString *title = [host localizedStringForKey:@"lc.tabView.settings" value:nil table:nil];
    NSArray *order = [LGSortStore() arrayForKey:@"LCAppGridOrder"];
    NSUInteger count = [grid numberOfItemsInSection:section];
    NSUInteger first = !entry.hidden && order && entry.nativeSortID ? [order indexOfObject:entry.nativeSortID] : NSNotFound;
    if (first >= count) first = 0;
    @try {
        for (NSUInteger i = 0; i < count; i++) {
            @autoreleasepool {
                NSIndexPath *path = [NSIndexPath indexPathForItem:(first + i) % count inSection:section];
                // LCAppGrid implements the single-item delegate, including on iOS 16+.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                UIContextMenuConfiguration *config = [delegate collectionView:grid contextMenuConfigurationForItemAtIndexPath:path point:CGPointZero];
#pragma clang diagnostic pop
                if (!config) continue;
                // UIKit does not expose a public getter for the host's provider.
                id provider = [config valueForKey:@"actionProvider"];
                if (![provider isKindOfClass:NSClassFromString(@"NSBlock")]) return nil;
                UIMenu *menu = ((UIContextMenuActionProvider)provider)(@[]);
                for (UIMenu *group in menu.children) {
                    if (![group isKindOfClass:UIMenu.class] || !(group.options & UIMenuOptionsDisplayInline) ||
                        ![group.title isEqual:entry.folder]) continue;
                    for (UIAction *action in group.children) {
                        if ([action isKindOfClass:UIAction.class] && [action.title isEqual:title] &&
                            !(action.attributes & (UIMenuElementAttributesDisabled | UIMenuElementAttributesDestructive | UIMenuElementAttributesHidden)))
                            return action;
                    }
                }
            }
        }
    } @catch (__unused NSException *e) {
        LGLog(@"Native grid settings menu unavailable");
    }
    return nil;
}

- (void)lgOpenAppSettingsForEntry:(LGEntry *)entry {
    if (!entry || self.nativeSettingsScanInProgress || (entry.hidden && !LGSessionHiddenUnlocked)) return;
    if (self.hasNativeGrid) {
        UIAction *settings = [self lgNativeGridSettingsForEntry:entry];
        if (settings) [[UIControl new] sendAction:settings];
        else [self showError:@"LC 暂未提供此应用的原生设置。请确认应用已停止运行、签名已完成，并在 LC 中解锁后重试。"];
        return;
    }
    LGLog(@"Opening app settings");
    UIScrollView *scrollView = [self lgNativeListScrollView];
    if (scrollView) {
        UIViewController *banner = [self lgFindNativeBannerInScrollView:scrollView entry:entry];
        if (banner && [self lgTriggerNativeSettingsForBanner:banner]) {
            LGLog(@"Opened native app settings");
            return;
        }
        if (scrollView.contentSize.height > 0) {
            self.nativeSettingsScanInProgress = YES;
            [self lgScanNativeListForEntry:entry
                                scrollView:scrollView
                            originalOffset:scrollView.contentOffset
                                    offset:-scrollView.adjustedContentInset.top];
            return;
        }
    }
    LGLog(@"No native app-list scroll view; using fallback");
    [self lgPresentLCPlusAppSettingsForEntry:entry];
}

// Last-resort fallback when the system refuses openURL. This is the host private
// entry: LCSharedUtils parses the same launch URL, then uses LSApplicationWorkspace
// to relaunch LiveContainer itself (and SIGKILLs the current process), so the guest
// starts from a fresh launch. It does NOT create a data container and does not go
// through runApp — never use it as the primary path, only when the native URL is
// rejected.
- (BOOL)lgLaunchViaHostAPI:(LGEntry *)entry {
    if (!entry.container.length) return NO; // The direct bootstrap cannot create a container.
    Class utils = NSClassFromString(@"LCSharedUtils");
    SEL direct = NSSelectorFromString(@"launchToGuestAppWithURL:");
    if (!utils || ![utils respondsToSelector:direct]) return NO;
    NSString *scheme = LGGet(NSClassFromString(@"LCUtils"), @"appUrlScheme") ?: @"livecontainer";
    NSURL *url = LCGuestLaunchURL(scheme, entry.folder, entry.container, NO);
    if (!url) return NO;
    BOOL accepted = NO;
    @try {
        accepted = ((BOOL (*)(id, SEL, NSURL *))objc_msgSend)(utils, direct, url);
    } @catch (__unused NSException *e) {
        accepted = NO;
    }
    LGLog(accepted ? @"Host private launch API accepted (LiveContainer will relaunch)"
                   : @"Host private launch API refused");
    return accepted;
}

- (void)lgLaunchEntry:(LGEntry *)entry {
    if (entry.hidden && !LGSessionHiddenUnlocked) return;
    LGRunningGuestDisplayCacheInvalidate();
    self.lgCachedRunningUUIDs = nil;
    self.lgCachedRunningUUIDsAt = 0;
    // Never start a guest that is already running: the new scene makes
    // AppSceneViewController.setUpAppPresenter resolve an invalid pid and
    // +[FBSSceneClientIdentity identityForProcessIdentity:] traps (EXC_BREAKPOINT,
    // 2026-11-13 crash reports). This blocks every launch path alike, which is what
    // stock LC does too (it reports the container as in use).
    if ([self lgHandleRunningGuest:entry]) return;
    // Debounce this app only. Never delay an unrelated multitask window.
    self.lastLaunchTime = CACurrentMediaTime();
    self.headerHoldUntil = self.lastLaunchTime + 0.4;
    if ([self.sortPreferences[@"mode"] isEqual:@"last_launched"]) {
        // LC writes its launch timestamp asynchronously. Only re-read the launched app.
        __weak typeof(self) weakGrid = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            LGGridController *grid = weakGrid;
            if (!grid || ![grid.sortPreferences[@"mode"] isEqual:@"last_launched"] ||
                grid.allEntriesByKey[LGCustomizationKey(entry)] != entry) return;
            NSDictionary *meta = nil;
            if (LGEntryStateFor(entry.url, &meta) == LGEntryStateDamaged) return;
            NSDate *date = meta[@"lastLaunched"];
            if (![date isKindOfClass:NSDate.class] || [date isEqual:entry.lastLaunched]) return;
            entry.lastLaunched = date;
            NSArray *sorted = LGSortedEntries(grid.entries, @"last_launched", @[]);
            if ([sorted isEqual:grid.entries]) return;
            grid.entries = sorted;
            [grid loadSpaceOrder:@[]];
            [grid filter];
        });
    }
    self.recentLaunches[entry.url.path] = @(self.lastLaunchTime);
    if (self.search.isFirstResponder || self.search.searchTextField.isFirstResponder) [self.search resignFirstResponder];

    // Hidden apps cannot be resolved by LiveContainer's visible-model deep-link
    // handler (strict hiding). Use the host launch APIs directly for them.
    if (entry.hidden && entry.container.length) {
        [self lgLaunchHiddenEntryDirectly:entry];
        return;
    }

    // Single source of truth: open the app with its own launch URL and let LC's
    // native flow (onOpenURL -> dispatchURL -> LCAppModel.runApp) do everything.
    // runApp creates the data container for first launches (UUID + plist) and then
    // picks multitask vs classic from the app setting and LCLaunchInMultitaskMode,
    // so the grid no longer re-implements any of that. Calling
    // launchMultitaskGuestApp: directly skipped container creation: a brand-new app
    // passed a nil dataUUID into AppSceneViewController and crashed with
    // "attempt to insert nil object from objects[2]".
    NSString *scheme = LGGet(NSClassFromString(@"LCUtils"), @"appUrlScheme");
    if (![scheme isKindOfClass:NSString.class] || scheme.length == 0) {
        LGLog(@"No native URL scheme; trying the host private API");
        if ([self lgLaunchViaHostAPI:entry]) return;
        [self showError:@"LiveContainer 没有提供启动用的 URL scheme，无法从这个网格启动应用。请改用 LC 原生界面。"];
        return;
    }
    NSURL *url = LCGuestLaunchURL(scheme, entry.folder, entry.container, NO);
    if (!url) return;
    CFTimeInterval elapsed = CACurrentMediaTime() - self.tapTime;
    LGLog([NSString stringWithFormat:@"Grid selection to native URL dispatch %.2f ms", elapsed * 1000]);
    __weak typeof(self) weakSelf = self;
    [UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL success) {
        LGLog(success ? @"Native launch URL accepted" : @"Native launch URL rejected");
        if (success) return;
        // Rare: the system refused the URL. The private host entry still starts the
        // guest (it relaunches LiveContainer through LSApplicationWorkspace), but it
        // bypasses container creation, so it stays a fallback only.
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf.recentLaunches removeObjectForKey:entry.url.path];
            if ([weakSelf lgLaunchViaHostAPI:entry]) return;
            [weakSelf showError:@"系统拒绝了启动请求。请改用 LC 原生界面，并查看 LCGridLayout.log。"];
        });
    }];
}

- (NSSet<NSString *> *)lgQueryRunningMultitaskUUIDs {
    @try { return [LCPlus runningMultitaskDataUUIDs]; }
    @catch (__unused NSException *e) { return nil; }
}

- (NSSet<NSString *> *)lgCachedRunningMultitaskUUIDs {
    CFTimeInterval now = CACurrentMediaTime();
    if (self.lgCachedRunningUUIDs && now - self.lgCachedRunningUUIDsAt < 0.4) return self.lgCachedRunningUUIDs;
    NSSet<NSString *> *sessions = [self lgQueryRunningMultitaskUUIDs];
    self.lgCachedRunningUUIDs = sessions;
    self.lgCachedRunningUUIDsAt = now;
    return sessions;
}

// Hidden apps are not part of LiveContainer's visible app model, so their container
// lock can be left behind by a still-alive LiveProcess extension. Prefer the host's
// actual live multitask sessions for them; visible apps keep the cross-instance lock
// check (which can also see another LiveContainer instance).
- (BOOL)lgEntryIsRunning:(LGEntry *)entry activeUUIDs:(NSSet<NSString *> *)activeUUIDs {
    if (entry.container.length == 0) return NO;
    if (!entry.hidden) return LGRunningGuestForDisplay(entry.container);
    if ([LGClosingGuests() containsObject:entry.container]) return NO;
    if (activeUUIDs) return [activeUUIDs containsObject:entry.container];
    return LGRunningGuestForDisplay(entry.container);
}

// Poll the host for container ownership once a second; only visible cells are touched,
// so the cost stays flat with the library size.
- (void)lgRefreshRunningBadges {
    NSArray *items = [self entriesForCollection:self.collection];
    NSSet<NSString *> *activeUUIDs = nil;
    for (NSIndexPath *indexPath in self.collection.indexPathsForVisibleItems) {
        if (indexPath.item >= (NSInteger)items.count) continue;
        LGEntry *entry = items[indexPath.item];
        if (entry.hidden && !activeUUIDs) activeUUIDs = [self lgCachedRunningMultitaskUUIDs];
        LGCell *cell = (LGCell *)[self.collection cellForItemAtIndexPath:indexPath];
        if (!cell) continue;
        [cell setRunning:[self lgEntryIsRunning:entry activeUUIDs:activeUUIDs]];
    }
}

- (void)lgCloseEntry:(LGEntry *)entry {
    self.lgCachedRunningUUIDs = nil;
    self.lgCachedRunningUUIDsAt = 0;
    if (!LGCloseGuestEntry(entry)) {
        [self showError:@"当前 LiveContainer 不支持从网格结束正在运行的应用。请在 LC 的多任务界面里关闭它。"];
        return;
    }
    LGLog(@"Closed running guest");
    NSString *container = entry.container ?: @"";
    if (container.length) {
        LGTrackGuestClose(container);
        [self lgRefreshRunningBadges];
    } else {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf lgRefreshRunningBadges];
        });
    }
}

- (void)showError:(NSString *)message {
    if (self.presentedViewController) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"无法启动" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentAlert:alert retries:0];
}

- (void)showInstallError:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"安装失败" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentAlert:alert retries:3];
}
- (void)loadBackground {
    UIImage *image = [UIImage imageWithContentsOfFile:LGBackgroundPath()];
    self.backgroundView.image = image;
    self.backgroundView.hidden = image == nil;
    self.dimView.hidden = image == nil;
    self.panel.backgroundColor = image ? UIColor.clearColor : UIColor.systemGroupedBackgroundColor;
}
- (void)chooseImageForEntry:(LGEntry *)entry retries:(NSInteger)retries {
    // Called from the settings action sheet as well: let it finish dismissing first.
    if (self.presentedViewController) {
        if (retries <= 0) { LGLog(@"Image picker postponed: another sheet is still presented"); return; }
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf chooseImageForEntry:entry retries:retries - 1];
        });
        return;
    }
    self.iconPickerEntry = entry;
    LGPresentImagePicker(self);
}
- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    LGEntry *entry = self.iconPickerEntry;
    self.iconPickerEntry = nil;
    __weak typeof(self) weakSelf = self;
    LGLoadPickedImage(picker, results, ^(UIImage *image, NSString *error) {
        if (error) [weakSelf showAlertTitle:@"无法读取图片" message:error];
        else if (entry) [weakSelf saveCustomIcon:image forEntry:entry];
    });
}
- (void)saveCustomIcon:(UIImage *)image forEntry:(LGEntry *)entry {
    // Center crop into a bounded 512px PNG; scale=1 prevents 3x devices storing 1536px.
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1;
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(512, 512) format:format];
    CGFloat scale = MAX(512 / image.size.width, 512 / image.size.height);
    CGSize size = CGSizeMake(image.size.width * scale, image.size.height * scale);
    UIImage *square = [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [image drawInRect:CGRectMake((512-size.width)/2, (512-size.height)/2, size.width, size.height)];
    }];
    NSString *filename = [NSUUID.UUID.UUIDString stringByAppendingPathExtension:@"png"];
    NSURL *url = LGCustomIconURL(filename);
    NSError *error = nil;
    NSData *data = UIImagePNGRepresentation(square);
    if (!data || ![NSFileManager.defaultManager createDirectoryAtURL:url.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:&error] ||
        ![data writeToURL:url options:NSDataWritingAtomic error:&error]) {
        LGLog(@"Custom icon write failed");
        [self showAlertTitle:@"图标保存失败" message:@"请确认设备有足够空间后重试，原图标未改变。"];
        return;
    }
    NSMutableDictionary *custom = [LGCustomization(entry) mutableCopy];
    id old = custom[@"icon"];
    custom[@"icon"] = filename;
    LGSaveCustomization(entry, custom);
    LGRemoveCustomIcon(old);
    [self refreshVisibleIcons];
    [self customizationDidChange];
    LGLog(@"Custom icon saved");
}
- (void)renameEntry:(LGEntry *)entry {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"修改应用名称" message:@"同步到 LC 原生界面。网格搜索仍可使用原名称。" preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.text = entry.name;
        field.placeholder = entry.originalName;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak typeof(self) weakSelf = self;
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *name = [weakAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!LGValidCustomName(name)) {
            [weakSelf showAlertTitle:@"名称未保存" message:@"请输入 1–80 个字符的单行名称。为兼容原生 JIT 启动，名称不能包含 &、#、%、? 或 =。"];
            return;
        }
        NSMutableDictionary *custom = [LGCustomization(entry) mutableCopy];
        if ([name isEqualToString:entry.originalName]) [custom removeObjectForKey:@"name"];
        else custom[@"name"] = name;
        LGSaveCustomization(entry, custom);
        [weakSelf refresh];
        [weakSelf customizationDidChange];
        LGLog(@"Custom name saved");
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentAlert:alert retries:3];
}
- (void)resetCustomization:(NSString *)field forEntry:(LGEntry *)entry {
    NSMutableDictionary *custom = [LGCustomization(entry) mutableCopy];
    id old = custom[field];
    [custom removeObjectForKey:field];
    LGSaveCustomization(entry, custom);
    if ([field isEqualToString:@"icon"]) LGRemoveCustomIcon(old);
    [self refresh];
    [self customizationDidChange];
    LGLog(@"Customization reset");
}
- (void)customizationDidChange {
    static BOOL explainedRefresh;
    [LGNativeIcons removeAllObjects];
    if (explainedRefresh) return;
    explainedRefresh = YES;
    [self showAlertTitle:LGNativeHooksInstalled ? @"已更新" : @"已更新网格"
                 message:LGNativeHooksInstalled ? @"网格已更新。LC 原生界面可能仍显示旧缓存，请完全退出并重新打开 LiveContainer。停用插件后将显示原名称和图标。" : @"当前 LiveContainer 接口不兼容，LC 原生界面保持原样。详情可导出调试日志查看。"];
}

#pragma mark - Spaces

- (NSArray<LGEntry *> *)entriesForCollection:(UICollectionView *)collection {
    return self.spaceEntries[collection.accessibilityIdentifier] ?: @[];
}
- (UICollectionView *)newSpaceCollection:(NSString *)spaceID {
    UICollectionViewFlowLayout *layout = [UICollectionViewFlowLayout new];
    layout.minimumInteritemSpacing = 0;
    layout.minimumLineSpacing = self.openFolderID ? 0 : 16;
    layout.sectionInset = self.openFolderID ? UIEdgeInsetsMake(20,16,12,16) : UIEdgeInsetsMake(10,16,28,16);
    UICollectionView *collection = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:layout];
    collection.accessibilityIdentifier = spaceID;
    collection.backgroundColor = UIColor.clearColor;
    collection.alwaysBounceVertical = !self.openFolderID;
    collection.delaysContentTouches = NO;
    collection.directionalLockEnabled = YES;
    collection.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    collection.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    collection.dataSource = self;
    collection.delegate = self;
    [collection registerClass:LGCell.class forCellWithReuseIdentifier:@"App"];
    if (!self.openFolderID) {
        UIRefreshControl *refresh = [UIRefreshControl new];
        [refresh addTarget:self action:@selector(refreshGridAndSources) forControlEvents:UIControlEventValueChanged];
        collection.refreshControl = refresh;
    }
    UILabel *empty = [UILabel new];
    empty.text = @"此空间暂无可显示的应用";
    empty.numberOfLines = 0;
    empty.textColor = UIColor.secondaryLabelColor;
    empty.textAlignment = NSTextAlignmentCenter;
    collection.backgroundView = empty;
    [self.spacesPager addSubview:collection];
    return collection;
}
// Keep visible images alive through a layout change even when NSCache evicts them.
// Only exact rendered keys can be used, including style, revision and customization.
- (NSDictionary *)visibleImages {
    NSMutableDictionary *images = [self.transitionIcons mutableCopy] ?: [NSMutableDictionary new];
    for (UICollectionView *collection in self.spaceCollections.allValues)
        for (LGCell *cell in collection.visibleCells) [cell keepImagesIn:images];
    [self.dragPreview keepImagesIn:images];
    return images;
}

- (void)rebuildSpaces:(NSArray *)results {
    NSDictionary *previous = self.spaceEntries;
    self.transitionIcons = [self visibleImages];
    NSMutableDictionary *pageEntries = [NSMutableDictionary new];
    NSString *single = self.search.text.length ? @"search" : nil;
    if (self.openFolderID) {
        NSArray *pages = LGFolderPages(results);
        NSMutableArray *ids = [NSMutableArray array];
        for (NSUInteger i = 0; i < pages.count; i++) {
            NSString *key = [NSString stringWithFormat:@"%@/page/%lu", self.openFolderID, (unsigned long)i];
            pageEntries[key] = pages[i];
            [ids addObject:key];
        }
        self.displaySpaceIDs = ids;
        NSInteger index = MIN(self.folderDots.currentPage, (NSInteger)ids.count - 1);
        self.folderDots.numberOfPages = ids.count;
        self.folderDots.currentPage = index;
        self.folderDots.hidden = ids.count < 2;
        single = ids[index];
    } else if (single) {
        pageEntries[single] = results ?: @[];
        self.displaySpaceIDs = @[single];
    } else {
        LGFillPages(pageEntries, self.spaces, self.entries, self.folderTiles);
        self.displaySpaceIDs = [self.spaces valueForKey:@"id"];
        if (self.pendingInstall && !self.arranging) {
            NSString *page = pageEntries[self.pendingPage] ? self.pendingPage : LGHomeSpace;
            NSMutableArray *items = pageEntries[page];
            [items insertObject:self.pendingInstall atIndex:LGPendingSlot(items.count, self.pendingSlot)];
        }
    }
    for (NSString *key in self.spaceCollections.allKeys) {
        if (![self.displaySpaceIDs containsObject:key]) {
            if ([self.loadedSpaces containsObject:key]) self.spaceOffsets[key] = @(MAX(0, self.spaceCollections[key].contentOffset.y));
            [self.spaceCollections[key] removeFromSuperview];
            [self.spaceCollections removeObjectForKey:key];
            [self.loadedSpaces removeObject:key];
        }
    }
    NSMutableSet *retainedOffsets = [NSMutableSet setWithArray:[self.spaces valueForKey:@"id"]];
    [retainedOffsets addObject:@"search"];
    for (NSString *key in self.spaceOffsets.allKeys) if (![retainedOffsets containsObject:key]) [self.spaceOffsets removeObjectForKey:key];
    for (NSString *key in self.displaySpaceIDs) {
        if (!self.spaceCollections[key]) self.spaceCollections[key] = [self newSpaceCollection:key];
        self.spaceCollections[key].scrollEnabled = !self.draggingCell;
    }
    if (LGSpaceIndex(self.spaces, self.currentSpaceID) == NSNotFound) self.currentSpaceID = LGHomeSpace;
    LGSessionSpaceID = self.currentSpaceID;
    self.collection = self.spaceCollections[single ?: self.currentSpaceID];
    self.spacesPager.scrollEnabled = !self.draggingCell && self.displaySpaceIDs.count > 1;
    self.spaceControl.hidden = single != nil || self.spaces.count < 2;
    self.spaceControl.enabled = !self.draggingCell;
    self.spaceControl.numberOfPages = self.spaces.count;
    for (NSUInteger i = 0; i < self.spaces.count; i++) {
        BOOL home = [self.spaces[i][@"id"] isEqual:LGHomeSpace];
        [self.spaceControl setIndicatorImage:home ? [UIImage systemImageNamed:@"house.fill"] : nil forPage:i];
    }
    self.spaceControl.currentPage = LGSpaceIndex(self.spaces, self.currentSpaceID);
    // Discard retained neighbours only on a model change. Their old item
    // counts must never be used in the current page's batch update.
    for (NSString *key in self.loadedSpaces.allObjects) {
        UICollectionView *other = self.spaceCollections[key];
        if (other == self.collection || CGRectIntersectsRect(other.frame, self.spacesPager.bounds)) continue;
        self.spaceOffsets[key] = @(MAX(0, other.contentOffset.y));
        [self.loadedSpaces removeObject:key];
        [other reloadData];
    }
    // Keep the existing cells when only a few items have been regrouped.
    UICollectionView *current = self.collection;
    NSString *page = current.accessibilityIdentifier ?: LGHomeSpace;
    NSArray *old = previous[page], *next = pageEntries[page];
    BOOL replacingPending = NO;
    for (LGEntry *item in old) {
        if (!item.url && !item.groupID) { replacingPending = YES; break; }
    }
    BOOL canMove = !self.pendingInstall && !replacingPending && !self.pressEntry && !self.folderCard && !self.search.text.length &&
        !self.activeGridMenu && self.onAppsTab && current.window &&
        !self.navigationController.transitionCoordinator && ![self gridIsMoving] &&
        [self.loadedSpaces containsObject:page] && !UIAccessibilityIsReduceMotionEnabled();
    NSMutableDictionary<NSString *, NSValue *> *positions = canMove ? [NSMutableDictionary new] : nil;
    if (canMove) {
        for (LGCell *cell in current.visibleCells) {
            if (!cell.representedEntryKey.length) continue;
            CALayer *source = [cell.layer animationForKey:@"lg.reorder"] ? cell.layer.presentationLayer : nil;
            CGPoint position = (source ?: cell.layer).position;
            positions[cell.representedEntryKey] = [NSValue valueWithCGPoint:position];
        }
    }
    BOOL incremental = self.loadedSpaces.count == 1 && [self.loadedSpaces containsObject:page] &&
        !self.draggingCell && !self.pressEntry && !current.hasUncommittedUpdates &&
        old && next && (NSInteger)old.count == [current numberOfItemsInSection:0];
    NSOrderedCollectionDifference *diff = nil;
    BOOL sameCount = incremental && old.count == next.count;
    if (incremental && !sameCount) diff = LGGridDifference(old, next);
    [CATransaction begin];
    NSDictionary *retained = self.transitionIcons;
    __weak typeof(self) weakGrid = self;
    [CATransaction setCompletionBlock:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            if (weakGrid.transitionIcons == retained) weakGrid.transitionIcons = nil;
        });
    }];
    [UIView performWithoutAnimation:^{
        if (sameCount || diff) {
            if (diff.hasChanges) {
                [current performBatchUpdates:^{
                    self.spaceEntries = pageEntries;
                    for (NSOrderedCollectionChange *change in diff) {
                        NSIndexPath *path = [NSIndexPath indexPathForItem:change.index inSection:0];
                        if (change.changeType == NSCollectionChangeRemove) [current deleteItemsAtIndexPaths:@[path]];
                        else [current insertItemsAtIndexPaths:@[path]];
                    }
                } completion:nil];
            } else self.spaceEntries = pageEntries;
            for (UICollectionView *collection in self.spaceCollections.allValues)
                collection.backgroundView.hidden = [self entriesForCollection:collection].count != 0;
            [current layoutIfNeeded];
            NSMutableArray *changed = [NSMutableArray new];
            if (sameCount) {
                // Rebind slots in place, including prefetched cells. No delete/insert for a permutation.
                for (NSNumber *slot in LGChangedSlots(old, next))
                    [changed addObject:[NSIndexPath indexPathForItem:slot.integerValue inSection:0]];
            } else {
                NSSet *previousItems = [NSSet setWithArray:old];
                for (NSIndexPath *path in current.indexPathsForVisibleItems)
                    if (path.item < (NSInteger)next.count && ![previousItems containsObject:next[path.item]]) [changed addObject:path];
            }
            if (changed.count) [current reconfigureItemsAtIndexPaths:changed];
        } else {
            self.spaceEntries = pageEntries;
            [self reloadSpaceCells];
        }
        [self layoutSpacesAligned:YES];
        [current layoutIfNeeded];
    }];
    if (positions.count && (diff.hasChanges || sameCount)) {
        for (LGCell *cell in current.visibleCells) {
            if (!cell.representedEntryKey.length) continue;
            NSValue *start = positions[cell.representedEntryKey];
            if (!start || CGPointEqualToPoint(start.CGPointValue, cell.layer.position)) continue;
            CASpringAnimation *move = [CASpringAnimation animationWithKeyPath:@"position"];
            move.fromValue = start;
            move.toValue = [NSValue valueWithCGPoint:cell.layer.position];
            move.stiffness = 490;
            move.damping = 40;
            move.duration = 0.34;
            [cell.layer addAnimation:move forKey:@"lg.reorder"];
        }
    }
    [CATransaction commit];
}
- (void)layoutSpacesAligned:(BOOL)aligned {
    if (self.layingOutSpaces) return;
    self.layingOutSpaces = YES;
    CGSize size = self.spacesPager.bounds.size;
    if (size.width <= 0 || size.height <= 0) {
        self.layingOutSpaces = NO;
        return;
    }
    for (NSUInteger i = 0; i < self.displaySpaceIDs.count; i++) {
        UICollectionView *collection = self.spaceCollections[self.displaySpaceIDs[i]];
        BOOL resized = !CGSizeEqualToSize(collection.bounds.size, size);
        CGRect pageFrame = CGRectMake(i * size.width, 0, size.width, size.height);
        if (!CGRectEqualToRect(collection.frame, pageFrame)) collection.frame = pageFrame;
        if (resized) [collection.collectionViewLayout invalidateLayout];
    }
    CGSize contentSize = CGSizeMake(size.width * self.displaySpaceIDs.count, size.height);
    if (!CGSizeEqualToSize(self.spacesPager.contentSize, contentSize)) self.spacesPager.contentSize = contentSize;
    if (aligned) {
        self.spaceTransitioning = NO;
        NSUInteger index = self.openFolderID ? self.folderDots.currentPage : (self.search.text.length ? 0 : LGSpaceIndex(self.spaces, self.currentSpaceID));
        CGPoint offset = CGPointMake((index == NSNotFound ? 0 : index) * size.width, 0);
        if (!CGPointEqualToPoint(self.spacesPager.contentOffset, offset))
            [self.spacesPager setContentOffset:offset animated:NO];
    }
    self.layingOutSpaces = NO;
    [self updateVisibleSpaces];
}
- (void)updateVisibleSpaces {
    // A transient zero-sized viewport during a host transition is not a page exit.
    if (CGRectIsEmpty(self.spacesPager.bounds)) return;
    for (NSString *key in self.displaySpaceIDs) {
        UICollectionView *collection = self.spaceCollections[key];
        BOOL loaded = [self.loadedSpaces containsObject:key];
        if (!collection) continue;
        BOOL visible = LGKeepPage(collection.frame, self.spacesPager.bounds, loaded);
        if (visible == loaded) continue;
        BOOL wasLayingOut = self.layingOutSpaces;
        self.layingOutSpaces = YES;
        if (!visible) self.spaceOffsets[key] = @(MAX(0, collection.contentOffset.y));
        if (visible) [self.loadedSpaces addObject:key]; else [self.loadedSpaces removeObject:key];
        [collection reloadData];
        if (visible) {
            [collection layoutIfNeeded];
            CGFloat maximum = MAX(0, collection.contentSize.height-collection.bounds.size.height);
            collection.contentOffset = CGPointMake(0, MIN(maximum, [self.spaceOffsets[key] doubleValue]));
        }
        self.layingOutSpaces = wasLayingOut;
    }
}
- (void)reloadSpaceCells {
    for (UICollectionView *collection in self.spaceCollections.allValues) {
        collection.backgroundView.hidden = [self entriesForCollection:collection].count != 0;
        if ([self.loadedSpaces containsObject:collection.accessibilityIdentifier]) [collection reloadData];
    }
}
- (void)selectSpaceAtIndex:(NSUInteger)index {
    if (self.search.text.length || index >= self.displaySpaceIDs.count) return;
    NSString *page = self.displaySpaceIDs[index];
    if (self.openFolderID) {
        self.folderDots.currentPage = index;
    } else {
        self.currentSpaceID = LGSessionSpaceID = page;
        self.spaceControl.currentPage = index;
    }
    self.collection = self.spaceCollections[page];
    CGPoint target = CGPointMake(index * self.spacesPager.bounds.size.width, 0);
    self.spaceTransitioning = !UIAccessibilityIsReduceMotionEnabled() && !CGPointEqualToPoint(target, self.spacesPager.contentOffset);
    self.spaceAnimationUntil = CACurrentMediaTime() + 1;
    [self.spacesPager setContentOffset:target animated:self.spaceTransitioning];
}
- (void)spaceControlChanged:(UIPageControl *)control {
    [self selectSpaceAtIndex:control.currentPage];
}
- (void)moveDraggedAppToVisibleIndex:(NSUInteger)index {
    NSString *key = LGCustomizationKey(self.pressEntry);
    NSArray<LGEntry *> *items = [self entriesForCollection:self.collection];
    NSUInteger from = [items indexOfObject:self.pressEntry];
    if (from == NSNotFound || index == from || index >= items.count) return;
    if (!self.openFolderID) {
        NSUInteger page = LGSpaceIndex(self.spaces, self.currentSpaceID);
        if (page == NSNotFound) return;
        NSArray *raw = self.spaces[page][@"apps"];
        NSString *target = LGCustomizationKey(items[index]);
        NSMutableArray *without = [raw mutableCopy]; [without removeObject:key];
        NSUInteger destination = [without indexOfObject:target];
        if (destination == NSNotFound) return;
        if (index > from) destination++;
        self.spaces = LGMoveSpaceApp(self.spaces, key, self.currentSpaceID, destination);
    }
    // Only one collection changes during an in-page drag. Preserve its visible cells.
    NSMutableArray *updated = [items mutableCopy];
    [updated removeObjectAtIndex:from];
    [updated insertObject:self.pressEntry atIndex:index];
    NSMutableDictionary *map = [self.spaceEntries mutableCopy];
    map[self.collection.accessibilityIdentifier] = updated;
    self.spaceEntries = map;
    NSIndexPath *source = [NSIndexPath indexPathForItem:from inSection:0];
    NSIndexPath *dest = [NSIndexPath indexPathForItem:index inSection:0];
    if (UIAccessibilityIsReduceMotionEnabled()) {
        [UIView performWithoutAnimation:^{ [self.collection moveItemAtIndexPath:source toIndexPath:dest]; }];
    } else [self.collection moveItemAtIndexPath:source toIndexPath:dest];
}
- (NSArray *)orderedFolderMembers {
    NSMutableArray *members = [NSMutableArray new];
    for (NSString *page in self.displaySpaceIDs) [members addObjectsFromArray:self.spaceEntries[page]];
    return members;
}

- (void)crossSpaceEdge:(NSInteger)direction {
    if (self.openFolderID) {
        NSArray *members = LGMoveAcrossFolderPage([self orderedFolderMembers], self.pressEntry, direction);
        if (!members) return;
        NSInteger page = self.folderDots.currentPage + direction;
        if (page < 0 || page >= (NSInteger)self.displaySpaceIDs.count) return;
        [self rebuildSpaces:members];
        if (!self.draggingCell) return;
        [self selectSpaceAtIndex:page];
        return;
    }
    NSString *key = LGCustomizationKey(self.pressEntry);
    NSArray *next = LGTransferSpaceApp(self.spaces, key, self.currentSpaceID, direction, NSUUID.UUID.UUIDString);
    if (next == self.spaces) return;
    self.spaces = next;
    NSUInteger destination = LGSpaceContainingApp(self.spaces, key);
    // Re-align the source after inserting on the left, then animate to the target.
    [self rebuildSpaces:nil];
    if (!self.draggingCell) return;
    [self selectSpaceAtIndex:destination];
}
- (NSUInteger)dragTargetIndexAtPoint:(CGPoint)point {
    NSArray *items = [self entriesForCollection:self.collection];
    if (!items.count) return NSNotFound;
    [self.collection layoutIfNeeded];
    CGRect last = [self.collection.collectionViewLayout layoutAttributesForItemAtIndexPath:[NSIndexPath indexPathForItem:items.count-1 inSection:0]].frame;
    if (point.y > CGRectGetMaxY(last)) return items.count-1;
    CGFloat nearest = CGFLOAT_MAX;
    NSUInteger target = NSNotFound;
    for (UICollectionViewLayoutAttributes *attributes in [self.collection.collectionViewLayout layoutAttributesForElementsInRect:self.collection.bounds]) {
        if (attributes.representedElementCategory != UICollectionElementCategoryCell) continue;
        CGFloat distance = hypot(point.x-attributes.center.x, point.y-attributes.center.y);
        if (distance < nearest) { nearest = distance; target = attributes.indexPath.item; }
    }
    return target;
}
- (void)spaceDragTick {
    if (!self.draggingCell) return;
    if (!self.view.window || !self.onAppsTab || self.nativeMode || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) {
        [self finishSpaceDragCancelled:YES]; return;
    }
    CGPoint finger = [self.longPress locationInView:self.panel];
    self.dragPreview.center = CGPointMake(finger.x-self.dragTouchOffset.x, finger.y-self.dragTouchOffset.y);
    CFTimeInterval now = CACurrentMediaTime();
    // Touch callbacks can arrive at 120Hz; scrolling/reordering remains bounded at
    // 20Hz, while the snapshot follows every touch. Animation completion gates flips.
    if (now-self.lastDragTick < 0.05) return;
    self.lastDragTick = now;
    if (self.spaceTransitioning) {
        if (now < self.spaceAnimationUntil) return;
        [self layoutSpacesAligned:YES]; // Recover if UIKit cancelled a scrolling completion.
    }
    CGRect viewport = [self.spacesPager convertRect:self.spacesPager.bounds toView:self.panel];
    CGPoint local = CGPointMake(finger.x-viewport.origin.x, finger.y-viewport.origin.y);
    NSInteger edge = LGDragEdge(local.x, local.y, viewport.size.width, viewport.size.height);
    if (edge != self.dragEdge) { self.dragEdge = edge; self.dragEdgeSince = now; }
    if (edge) {
        if (self.dragEdgeSince > 0 && now-self.dragEdgeSince >= 0.55) {
            self.dragEdgeSince = 0; // re-arm only after leaving this edge
            [self crossSpaceEdge:edge];
        }
        return;
    }
    if (!CGRectContainsPoint(viewport, finger)) return;
    CGFloat offset = self.collection.contentOffset.y;
    CGFloat delta = local.y < 36 ? -12 : (local.y > viewport.size.height-36 ? 12 : 0);
    CGFloat maximum = MAX(0, self.collection.contentSize.height-self.collection.bounds.size.height);
    if (delta) self.collection.contentOffset = CGPointMake(0, MIN(maximum, MAX(0, offset+delta)));
    CGPoint point = [self.longPress locationInView:self.collection];
    [self moveDraggedAppToVisibleIndex:[self dragTargetIndexAtPoint:point]];
}
- (void)beginSpaceDrag {
    [self.view endEditing:YES];
    LGCell *cell = (LGCell *)[self.collection cellForItemAtIndexPath:self.pressIndexPath];
    if (!cell.window || ![cell.representedEntryKey isEqual:LGCustomizationKey(self.pressEntry)]) {
        self.pressEntry = nil;
        return;
    }
    LGCell *preview = [cell dragCopy];
    self.dragOriginalSpaces = self.spaces;
    self.dragOriginalSpaceID = self.currentSpaceID;
    self.draggingCell = YES;
    self.dragEdge = 0;
    self.lastDragTick = 0;
    self.spaceAnimationUntil = 0;
    preview.frame = [self.collection convertRect:cell.frame toView:self.panel];
    CGPoint finger = [self.longPress locationInView:self.panel];
    self.dragTouchOffset = CGPointMake(finger.x-preview.center.x, finger.y-preview.center.y);
    self.dragPreview = preview;
    [self.panel addSubview:preview];
    [preview layoutIfNeeded];
    if (!UIAccessibilityIsReduceMotionEnabled()) [UIView animateWithDuration:0.24 delay:0
        usingSpringWithDamping:0.95 initialSpringVelocity:0 options:UIViewAnimationOptionAllowUserInteraction animations:^{
        preview.transform = CGAffineTransformMakeScale(1.05, 1.05);
    } completion:nil];
    self.spacesPager.scrollEnabled = NO;
    self.spaceControl.enabled = NO;
    self.folderDots.enabled = NO;
    for (UICollectionView *collection in self.spaceCollections.allValues) collection.scrollEnabled = NO;
    [cell.contentView.layer removeAnimationForKey:@"lg.drop"];
    cell.contentView.alpha = 0;
    __weak typeof(self) weakSelf = self;
    self.dragTimer = [NSTimer timerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *timer) { [weakSelf spaceDragTick]; }];
    [NSRunLoop.mainRunLoop addTimer:self.dragTimer forMode:NSRunLoopCommonModes];
    LGInteractionFeedback(self.view);
}
- (void)finishSpaceDragCancelled:(BOOL)cancelled {
    if (!self.draggingCell) { self.pressEntry = nil; return; }
    [self.dragTimer invalidate]; self.dragTimer = nil;
    self.draggingCell = NO;
    BOOL folder = self.openFolderID != nil;
    if (!folder) {
        if (cancelled) { self.spaces = self.dragOriginalSpaces; self.currentSpaceID = self.dragOriginalSpaceID; }
        self.spaces = LGNormalizeSpaces(self.spaces, self.allEntriesByKey.allKeys);
        if (!cancelled) [self saveOrder];
    }
    self.dragOriginalSpaces = nil;
    self.dragOriginalSpaceID = nil;
    self.spaceAnimationUntil = 0;
    self.folderDots.enabled = YES;
    if (folder && cancelled) {
        NSArray *members = self.folderTiles[self.openFolderID].members;
        NSUInteger index = [members indexOfObject:self.pressEntry];
        if (index != NSNotFound) self.folderDots.currentPage = index / 9;
        [self rebuildSpaces:members];
    } else if (!folder && (cancelled || ![self.displaySpaceIDs isEqual:[self.spaces valueForKey:@"id"]] ||
        self.spaceTransitioning || self.collection != self.spaceCollections[self.currentSpaceID])) {
        [self rebuildSpaces:nil];
    } else {
        if (self.spaceTransitioning) [self layoutSpacesAligned:YES];
        self.spacesPager.scrollEnabled = self.displaySpaceIDs.count > 1;
        self.spaceControl.enabled = YES;
        for (UICollectionView *page in self.spaceCollections.allValues) page.scrollEnabled = YES;
    }
    LGCell *preview = self.dragPreview; self.dragPreview = nil;
    [self.collection layoutIfNeeded];
    NSUInteger idx = [[self entriesForCollection:self.collection] indexOfObject:self.pressEntry];
    LGCell *target = idx == NSNotFound ? nil : (LGCell *)[self.collection cellForItemAtIndexPath:[NSIndexPath indexPathForItem:idx inSection:0]];
    if (![target.representedEntryKey isEqual:preview.representedEntryKey]) target = nil;
    // UIKit can still be moving cells when the finger lifts. Restore every
    // suppressed visible cell, even if the destination isn't materialized yet.
    [UIView performWithoutAnimation:^{
        for (UICollectionView *page in self.spaceCollections.allValues)
            for (LGCell *cell in page.visibleCells)
                if (cell.contentView.alpha == 0) cell.contentView.alpha = 1;
        target.contentView.alpha = 1;
    }];
    if (preview.icon.image && preview.displayedIconKey) [target acceptImage:preview.icon.image key:preview.displayedIconKey];
    for (NSUInteger i = 0; i < preview.miniKeys.count; i++)
        if (preview.miniKeys[i].length && preview.miniViews[i].image)
            [target acceptImage:preview.miniViews[i].image key:preview.miniKeys[i]];
    if (folder && !cancelled) [self saveFolderOrder];
    if (cancelled || UIAccessibilityIsReduceMotionEnabled()) {
        [preview removeFromSuperview]; self.pressEntry = nil; return;
    }
    // The target stays visible in the model. UIKit reuse or cancellation
    // therefore cannot strand an invisible cell after the preview is removed.
    NSTimeInterval duration = 0.23;
    if (target && UIView.areAnimationsEnabled) {
        CABasicAnimation *hold = [CABasicAnimation animationWithKeyPath:@"opacity"];
        hold.fromValue = hold.toValue = @0;
        hold.duration = duration;
        [target.contentView.layer addAnimation:hold forKey:@"lg.drop"];
    }
    [UIView animateWithDuration:duration delay:0 usingSpringWithDamping:1 initialSpringVelocity:0
                        options:UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction
                     animations:^{
        preview.transform = CGAffineTransformIdentity;
        if (target) preview.center = [self.collection convertPoint:target.center toView:self.panel];
        if (!target) preview.alpha = 0;
    } completion:^(BOOL finished) { [preview removeFromSuperview]; }];
    self.pressEntry = nil;
}

#pragma mark - Home screen editing

- (void)setArrangingAnimationForCell:(LGCell *)cell {
    CALayer *layer = cell.contentView.layer;
    if (!self.arranging || UIAccessibilityIsReduceMotionEnabled()) {
        [layer removeAnimationForKey:@"lg.arrange"];
        return;
    }
    if ([layer animationForKey:@"lg.arrange"]) return;
    CAKeyframeAnimation *wiggle = [CAKeyframeAnimation animationWithKeyPath:@"transform.rotation.z"];
    wiggle.values = @[@(-0.022), @0.022, @(-0.022)];
    wiggle.timingFunctions = @[[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut],
                               [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut]];
    wiggle.duration = 0.24 + arc4random_uniform(40) / 1000.0;
    wiggle.timeOffset = arc4random_uniform(240) / 1000.0;
    wiggle.repeatCount = HUGE_VALF;
    [layer addAnimation:wiggle forKey:@"lg.arrange"];
}

- (void)setEditingGrid:(BOOL)editing {
    self.arranging = editing;
    if (self.folderCard) self.folderBackdrop.accessibilityLabel = editing ? @"完成整理" : @"关闭文件夹";
    self.longPress.enabled = editing;
    self.search.userInteractionEnabled = !editing;
    UINavigationItem *nav = self.parentViewController.navigationItem;
    BOOL animate = self.onAppsTab && !UIAccessibilityIsReduceMotionEnabled();
    if (editing && self.hasNativeGrid && !self.savedRightItems && nav.rightBarButtonItems.count) {
        self.savedLeftItems = nav.leftBarButtonItems;
        self.savedRightItems = nav.rightBarButtonItems;
        UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
            target:self action:@selector(endLayoutMode)];
        [nav setLeftBarButtonItems:nil animated:animate];
        [nav setRightBarButtonItems:@[done] animated:animate];
    } else if (!editing && self.savedRightItems) {
        self.headerHoldUntil = CACurrentMediaTime() + 0.45;
        [nav setLeftBarButtonItems:self.savedLeftItems animated:animate];
        [nav setRightBarButtonItems:self.savedRightItems animated:animate];
        self.savedLeftItems = self.savedRightItems = nil;
    }
    self.layoutButton.hidden = !editing || self.savedRightItems != nil;
    [self.layoutButton setTitle:@"完成" forState:UIControlStateNormal];
    [self.view setNeedsLayout];
    for (UICollectionView *collection in self.spaceCollections.allValues) {
        for (LGCell *cell in collection.visibleCells) [self setArrangingAnimationForCell:cell];
    }
}

- (LGGridController *)makeLayoutEditor {
    if (self.arranging) [self endLayoutMode];
    [self.view endEditing:YES];
    if (self.nativeMode) [self showGrid];
    if (self.openFolderID || self.search.text.length) {
        self.openFolderID = nil;
        self.search.text = @"";
        [self filter];
    }
    if (self.followSort) LGChooseSort(@"custom");
    LGGridController *editor = [LGGridController new];
    editor.layoutEditor = YES;
    editor.layoutOwner = self;
    self.activeEditor = editor;
    return editor;
}

- (void)arrangeFromNativeSort {
    if (!self.onAppsTab || !self.viewIfLoaded.window || self.draggingCell || self.activeEditor) return;
    UIViewController *host = self.parentViewController;
    if (!host || host.presentedViewController) return;
    LGGridController *editor = [self makeLayoutEditor];
    editor.modalPresentationStyle = UIModalPresentationPageSheet;
    editor.modalInPresentation = YES;
    editor.sheetPresentationController.detents = @[UISheetPresentationControllerDetent.largeDetent];
    [host presentViewController:editor animated:YES completion:nil];
}

- (void)beginArranging {
    if (self.pendingInstall || self.arranging || self.draggingCell || !self.onAppsTab || self.nativeMode) return;
    if (self.openFolderID) { [self sortFolder:self.openFolderID]; return; }
    [self.view endEditing:YES];
    if (self.search.text.length) {
        self.search.text = @"";
        [self filter];
    }
    if (self.followSort) LGChooseSort(@"custom");
    if (self.followSort) return;
    [self setEditingGrid:YES];
    LGLog(@"Layout button: editing LCPlus grid");
}

// Keep all transforms off the scroll view. The card exists only while
// browsing a folder, and the home grid keeps its normal layout path.
- (void)presentFolderCard:(NSString *)ident {
    self.folderIconRect = CGRectNull;
    LGCell *source = nil;
    for (LGCell *cell in self.collection.visibleCells) {
        if ([cell.representedEntryKey isEqual:ident]) {
            source = cell;
            self.folderIconRect = [cell.icon convertRect:cell.icon.bounds toView:self.panel];
            break;
        }
    }
    self.folderHomeImages = [self visibleImages];
    self.homePagerRect = self.spacesPager.frame;
    // Capture before hiding the header or changing the pager hierarchy.
    // The expanding card takes the place of the tile in the snapshot.
    BOOL wasHidden = source.hidden;
    source.hidden = YES;
    UIView *home = [self.spacesPager snapshotViewAfterScreenUpdates:YES];
    source.hidden = wasHidden;
    UIControl *backdrop = [[UIControl alloc] initWithFrame:self.panel.bounds];
    [backdrop addTarget:self action:@selector(endLayoutMode) forControlEvents:UIControlEventTouchUpInside];
    [self.panel insertSubview:backdrop belowSubview:self.titleLabel];
    self.folderBackdrop = backdrop;
    backdrop.isAccessibilityElement = YES;
    backdrop.accessibilityLabel = @"关闭文件夹";
    backdrop.accessibilityTraits = UIAccessibilityTraitButton;
    self.search.hidden = YES;
    self.layoutButton.hidden = YES;
    [self.search resignFirstResponder];

    if (home) {
        home.userInteractionEnabled = NO;
        home.frame = self.homePagerRect;
        [backdrop addSubview:home];
        self.folderHomeSnapshot = home;
    }
    UIVisualEffectView *blur = [[UIVisualEffectView alloc] initWithEffect:nil];
    blur.frame = backdrop.bounds;
    blur.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    blur.userInteractionEnabled = NO;
    [backdrop addSubview:blur];
    self.folderBlur = blur;

    // Keep dimming independent of UIKit's material and its internal views.
    UIView *shade = [[UIView alloc] initWithFrame:backdrop.bounds];
    shade.autoresizingMask = blur.autoresizingMask;
    shade.userInteractionEnabled = NO;
    shade.backgroundColor = UIColor.blackColor;
    shade.alpha = 0;
    [backdrop addSubview:shade];
    self.folderShade = shade;
    [backdrop layoutIfNeeded];

    UILabel *title = [UILabel new];
    title.font = [UIFont systemFontOfSize:32 weight:UIFontWeightSemibold];
    title.textColor = UIColor.whiteColor;
    title.shadowColor = [UIColor colorWithWhite:0 alpha:0.38];
    title.shadowOffset = CGSizeMake(0, 1);
    title.textAlignment = NSTextAlignmentCenter;
    title.adjustsFontSizeToFitWidth = YES;
    title.minimumScaleFactor = 0.6;
    title.accessibilityTraits = UIAccessibilityTraitHeader;
    [self.panel insertSubview:title aboveSubview:backdrop];
    self.folderTitle = title;

    UIView *card = [[UIView alloc] initWithFrame:self.homePagerRect];
    card.backgroundColor = LGFolderSurface();
    card.clipsToBounds = YES;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.cornerRadius = 36;
    [self.panel insertSubview:card belowSubview:self.spacesPager];
    BOOL placing = self.layingOutSpaces;
    self.layingOutSpaces = YES;
    [card addSubview:self.spacesPager];
    self.layingOutSpaces = placing;
    UIPageControl *dots = [UIPageControl new];
    dots.pageIndicatorTintColor = UIColor.tertiaryLabelColor;
    dots.currentPageIndicatorTintColor = UIColor.labelColor;
    dots.accessibilityLabel = @"文件夹分页";
    [dots addTarget:self action:@selector(spaceControlChanged:) forControlEvents:UIControlEventValueChanged];
    [card addSubview:dots];
    self.folderDots = dots;
    self.folderCard = card;
    self.switchButton.userInteractionEnabled = self.updateButton.userInteractionEnabled = NO;
}

- (void)dismissFolderCard {
    UIView *card = self.folderCard;
    if (!card) return;
    self.folderCard = nil;
    self.folderAnimationUntil = 0;
    if (self.folderHomeImages.count && !self.openFolderID) {
        NSMutableDictionary *images = [self.folderHomeImages mutableCopy];
        if (self.transitionIcons) [images addEntriesFromDictionary:self.transitionIcons];
        self.transitionIcons = images;
    }
    self.folderHomeImages = nil;
    [card.layer removeAllAnimations];
    [self.spacesPager.layer removeAnimationForKey:@"opacity"];
    self.spacesPager.alpha = 1;
    for (UICollectionView *page in self.spaceCollections.allValues)
        for (LGCell *cell in page.visibleCells) cell.icon.hidden = NO;
    BOOL placing = self.layingOutSpaces;
    self.layingOutSpaces = YES;
    [self.panel insertSubview:self.spacesPager belowSubview:self.spaceControl];
    self.spacesPager.frame = self.homePagerRect;
    self.layingOutSpaces = placing;
    [card removeFromSuperview];
    [self.folderBackdrop removeFromSuperview];
    self.folderHomeSnapshot = nil;
    self.folderBackdrop = nil;
    self.folderBlur = nil;
    self.folderShade = nil;
    [self.folderTitle removeFromSuperview];
    self.folderTitle = nil;
    self.folderDots = nil;
    self.titleLabel.hidden = NO;
    self.footer.hidden = NO;
    self.switchButton.alpha = self.updateButton.alpha = 1;
    self.switchButton.userInteractionEnabled = self.updateButton.userInteractionEnabled = YES;
}

// Commit the final grid geometry before animating its container. Never scale
// cells independently: their miniature-to-cell ratio can exceed one.
- (void)layoutFolderTransition {
    [UIView performWithoutAnimation:^{
        [self filter];
        [self.view layoutIfNeeded];
        [self.spacesPager layoutIfNeeded];
        [self.collection layoutIfNeeded];
    }];
}

// Animate copies inside the card so UIKit can recycle the pager without
// inheriting any transforms. The final frame matches the home tile exactly.
- (void)prepareFolderLanding:(UIView *)card duration:(NSTimeInterval)duration {
    CGSize tile = self.folderIconRect.size;
    LGEntry *folder = self.folderTiles[self.openFolderID];
    UICollectionView *first = self.spaceCollections[self.displaySpaceIDs.firstObject];
    BOOL atStart = first && fabs(self.spacesPager.contentOffset.x - first.frame.origin.x) < 0.5;
    UIView *landing = [[UIView alloc] initWithFrame:card.bounds];
    landing.userInteractionEnabled = NO;
    [card addSubview:landing];
    for (NSUInteger i = 0; i < MIN(9, folder.members.count); i++) {
        LGCell *cell = atStart ? (LGCell *)[first cellForItemAtIndexPath:
            [NSIndexPath indexPathForItem:i inSection:0]] : nil;
        UIImage *image = cell.icon.image;
        if (!image) {
            NSString *key = [self iconKeyForEntry:folder.members[i]];
            if (key) image = self.folderHomeImages[key] ?: [LGRenderedIconCache.shared.memory objectForKey:key];
        }
        CGRect end = LGFolderLandingFrame(card.bounds.size, tile, i);
        UIImageView *mini = [[UIImageView alloc] initWithImage:image];
        mini.contentMode = UIViewContentModeScaleAspectFit;
        mini.clipsToBounds = YES;
        mini.layer.cornerCurve = kCACornerCurveContinuous;
        mini.backgroundColor = UIColor.tertiarySystemFillColor;
        BOOL match = cell.icon.image && !CGRectIsEmpty(cell.icon.bounds);
        mini.frame = match ? [cell.icon convertRect:cell.icon.bounds toView:card] : end;
        mini.layer.cornerRadius = mini.bounds.size.width * 0.224;
        mini.alpha = match ? 1 : 0;
        if (match) cell.icon.hidden = YES;
        [landing addSubview:mini];
        [UIView animateWithDuration:duration delay:0 options:UIViewAnimationOptionCurveEaseInOut animations:^{
            mini.frame = end;
            mini.layer.cornerRadius = end.size.width * 0.224;
            mini.alpha = 1;
        } completion:nil];
    }
    [UIView animateWithDuration:duration * 0.65 animations:^{
        self.spacesPager.alpha = 0;
        self.folderDots.alpha = 0;
    }];
}

- (void)switchFolder:(NSString *)ident {
    BOOL opening = ident != nil;
    if (opening) {
        if (self.folderCard || !self.folderTiles[ident] || self.arranging) return;
        [self.view layoutIfNeeded];
        [self presentFolderCard:ident];
        self.openFolderID = ident;
        [self lgSuppressNativeSearch:YES];
        self.search.text = @"";
        [self layoutFolderTransition];
    } else if (!self.folderCard || !self.folderCard.userInteractionEnabled) {
        return;
    }
    UIView *card = self.folderCard;
    if (!card) return;
    CGAffineTransform small = UIAccessibilityIsReduceMotionEnabled() ? CGAffineTransformIdentity :
        LGCollapseToIcon(card.frame, self.folderIconRect);
    BOOL fade = CGAffineTransformIsIdentity(small);
    NSTimeInterval duration = fade ? 0.15 : (opening ? 0.28 : 0.22);
    self.folderAnimationUntil = CACurrentMediaTime() + duration;
    if (opening) {
        card.transform = small;
        if (fade) card.alpha = 0;
    } else {
        card.userInteractionEnabled = NO;
        self.folderBackdrop.userInteractionEnabled = NO;
        if (!fade) [self prepareFolderLanding:card duration:duration];
    }
    UILabel *title = self.folderTitle;
    CGAffineTransform titleStart = fade ? CGAffineTransformIdentity : CGAffineTransformMake(0.90, 0, 0, 0.90, small.tx * 0.12, 18);
    if (opening) {
        title.transform = titleStart;
        title.alpha = 0;
    }
    UIViewAnimationOptions options = UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionAllowUserInteraction;
    BOOL blur = opening && !UIAccessibilityIsReduceTransparencyEnabled();
    [UIView animateWithDuration:duration delay:0 options:options | UIViewAnimationOptionCurveEaseInOut animations:^{
        self.folderBlur.effect = blur ? [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial] : nil;
        self.folderShade.alpha = opening ? (blur ? 0.20 : 0.42) : 0;
        // Zoom the home screen around the tapped tile, keeping its center fixed.
        CGPoint center = self.folderHomeSnapshot.center;
        self.folderHomeSnapshot.transform = opening && !fade ?
            CGAffineTransformMake(1.10, 0, 0, 1.10,
                (center.x - CGRectGetMidX(self.folderIconRect)) * 0.10,
                (center.y - CGRectGetMidY(self.folderIconRect)) * 0.10) : CGAffineTransformIdentity;
    } completion:nil];
    options |= opening && !fade ? UIViewAnimationOptionCurveEaseOut : UIViewAnimationOptionCurveEaseInOut;
    void (^motion)(void) = ^{
        if (fade) card.alpha = opening ? 1 : 0;
        self.switchButton.alpha = self.updateButton.alpha = opening ? 0 : 1;
        card.transform = opening ? CGAffineTransformIdentity : small;
        if (!opening && !fade) card.layer.cornerRadius = card.bounds.size.width * 0.2237;
    };
    [UIView animateWithDuration:duration delay:0 options:options animations:motion completion:^(BOOL finished) {
        if (opening || self.folderCard != card) return;
        self.openFolderID = nil;
        self.search.text = @"";
        [self layoutFolderTransition];
    }];
    // No delayed animations: a quick reversal must cancel all opening tracks.
    [UIView animateWithDuration:duration * 0.75 delay:0 options:options
                     animations:^{
        title.transform = opening ? CGAffineTransformIdentity : titleStart;
        title.alpha = opening ? 1 : 0;
    } completion:nil];
}

- (BOOL)accessibilityPerformEscape {
    if (!self.folderCard && !self.arranging && !self.layoutEditor) {
        if (!self.searchRevealed) return [super accessibilityPerformEscape];
        [self setSearchRevealed:NO animated:YES];
        return YES;
    }
    [self endLayoutMode];
    return YES;
}

- (void)endLayoutMode {
    if (self.openFolderID && !self.arranging) { [self switchFolder:nil]; return; }
    if (self.layoutEditor) {
        self.layoutButton.enabled = NO;
        [self finishSpaceDragCancelled:YES];
        LGGridController *owner = self.layoutOwner;
        owner.currentSpaceID = self.currentSpaceID;
        owner.lastManualPage = self.currentSpaceID;
        NSDictionary *selection = LGSortPreferences();
        if ([owner.sortPreferences isEqual:selection]) {
            // Moving a folder or changing a page boundary can leave the flat order unchanged.
            [owner loadSpaceOrder:@[]];
            [owner filter];
        } else [owner applySortSelection:selection];
        UIViewController *sheet = self.parentViewController ?: self;
        [sheet dismissViewControllerAnimated:YES completion:^{ owner.activeEditor = nil; }];
        return;
    }
    if (!self.arranging) return;
    [self finishSpaceDragCancelled:YES];
    [self setEditingGrid:NO];
    self.lastRunningCheck = 0;
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)gesture {
    if (!self.arranging || (!self.openFolderID && self.followSort) || self.search.text.length) return;
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan: {
            if ([self gridIsMoving] || self.presentedViewController) return;
            NSIndexPath *path = [self.collection indexPathForItemAtPoint:[gesture locationInView:self.collection]];
            NSArray *items = [self entriesForCollection:self.collection];
            if (!path || path.item >= (NSInteger)items.count) return;
            LGEntry *dragged = items[path.item];
            if (!dragged.url && !dragged.groupID) return;
            self.pressIndexPath = path;
            self.pressEntry = items[path.item];
            [self beginSpaceDrag];
            break;
        }
        case UIGestureRecognizerStateChanged:
            [self spaceDragTick];
            break;
        case UIGestureRecognizerStateEnded: {
            if (!self.draggingCell) return;
            BOOL outside = !CGRectContainsPoint(self.spacesPager.bounds, [gesture locationInView:self.spacesPager]);
            if (!outside) {
                [self layoutSpacesAligned:YES];
                [self moveDraggedAppToVisibleIndex:[self dragTargetIndexAtPoint:[gesture locationInView:self.collection]]];
            }
            [self finishSpaceDragCancelled:outside];
            break;
        }
        default:
            [self finishSpaceDragCancelled:YES];
    }
}

#pragma mark - Folders

- (void)saveFolders:(NSArray *)folders {
    [NSUserDefaults.standardUserDefaults setObject:folders forKey:LGFolders];
    LGNotifyPreferencesDidChange(@"folders");
}

- (void)sortFolder:(NSString *)ident {
    if (self.folderTiles[ident].members.count < 2 || self.presentedViewController) return;
    if (!self.openFolderID) [self switchFolder:ident];
    if ([self.openFolderID isEqual:ident]) [self setEditingGrid:YES];
}

- (void)saveFolderOrder {
    NSString *ident = self.openFolderID;
    NSArray *members = [self orderedFolderMembers];
    LGEntry *folder = self.folderTiles[ident];
    if (members.count != folder.members.count || [members isEqual:folder.members]) return;
    NSMutableArray *keys = [NSMutableArray new];
    for (LGEntry *app in members) [keys addObject:LGCustomizationKey(app)];
    NSMutableArray *groups = LGValidFolders([NSUserDefaults.standardUserDefaults arrayForKey:LGFolders]).mutableCopy;
    for (NSUInteger i = 0; i < groups.count; i++) {
        NSDictionary *group = groups[i];
        if (![group[@"id"] isEqual:ident]) continue;
        NSArray *apps = LGReorderMembers(group[@"apps"], keys);
        if (!apps) return;
        groups[i] = @{@"id":ident, @"name":group[@"name"], @"apps":apps};
        // Keep the live cells in place during the drop animation.
        folder.members = members;
        self.folders = groups;
        [self saveFolders:groups];
        return;
    }
}

- (void)editFolderForEntry:(LGEntry *)entry {
    NSString *title = entry.groupID ? @"重命名文件夹" : @"新建文件夹";
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:nil preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"文件夹名称";
        if (entry.groupID) field.text = entry.name;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    __weak UITextField *field = alert.textFields.firstObject;
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保存" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *name = [field.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!name.length || [name isEqual:LGHiddenTitle]) {
            [weakSelf showAlertTitle:@"无法保存" message:@"请输入名称，“隐藏应用”为系统保留名称。"];
            return;
        }
        NSMutableArray *folders = [weakSelf.folders mutableCopy];
        for (NSDictionary *row in folders) {
            if (![row[@"id"] isEqual:entry.groupID] && [row[@"name"] localizedCaseInsensitiveCompare:name] == NSOrderedSame) {
                [weakSelf showAlertTitle:@"无法保存" message:@"文件夹名称已使用，请换一个名称"];
                return;
            }
        }
        if (entry.groupID) {
            NSUInteger i = [[folders valueForKey:@"id"] indexOfObject:entry.groupID];
            if (i == NSNotFound) return;
            folders[i] = @{@"id":entry.groupID, @"name":name, @"apps":folders[i][@"apps"]};
            [weakSelf saveFolders:folders];
        } else {
            NSString *ident = [@"folder:" stringByAppendingString:NSUUID.UUID.UUIDString];
            [weakSelf saveFolders:LGAssignFolder(folders, LGCustomizationKey(entry), ident, name)];
        }
    }]];
    [self presentAlert:alert retries:3];
}

- (void)confirmDissolveFolder:(LGEntry *)entry {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"解散文件夹？"
        message:@"应用将回到网格，应用和数据都会保留。" preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"解散" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        NSMutableArray *folders = [weakSelf.folders mutableCopy];
        NSUInteger i = [[folders valueForKey:@"id"] indexOfObject:entry.groupID];
        if (i == NSNotFound) return;
        [folders removeObjectAtIndex:i];
        [weakSelf saveFolders:folders];
    }]];
    [self presentAlert:alert retries:3];
}

#pragma mark - System context menus

static UIAction *LGMenuAction(NSString *title, NSString *symbol, dispatch_block_t block) {
    return [UIAction actionWithTitle:title image:[UIImage systemImageNamed:symbol] identifier:nil handler:^(UIAction *sender) {
        dispatch_async(dispatch_get_main_queue(), block);
    }];
}

static NSString *LGSortLabel(NSString *suffix) {
    NSBundle *bundle = LGGet(NSUserDefaults.class, @"lcMainBundle");
    NSString *key = [@"lc.appList.sort." stringByAppendingString:suffix];
    return [bundle localizedStringForKey:key value:@"" table:nil];
}

static NSString *LGSortDisplayName(NSString *mode) {
    NSDictionary *fallback = @{@"default":@"默认顺序", @"alphabetical":@"名称升序",
        @"reverse_alphabetical":@"名称降序", @"last_launched":@"最近打开", @"installationDate":@"安装时间"};
    NSString *suffix = @{@"reverse_alphabetical":@"reverseAlphabetical", @"last_launched":@"lastLaunched"}[mode] ?: mode;
    NSString *name = [mode isEqual:@"default"] ?
        [LGGet(NSUserDefaults.class, @"lcMainBundle") localizedStringForKey:@"lc.common.default" value:nil table:nil] : LGSortLabel(suffix);
    return name.length && ![name hasPrefix:@"lc."] ? name : fallback[mode];
}

static UIMenu *LGUpdateSortItems(UIMenu *menu, LGGridController *grid, NSDictionary *modes, BOOL hasCustom) {
    NSMutableArray *children = [NSMutableArray new];
    BOOL changed = NO;
    __weak LGGridController *weakGrid = grid;
    for (UIMenuElement *item in menu.children) {
        UIMenuElement *replacement = item;
        if ([item isKindOfClass:UIMenu.class]) {
            UIMenu *sub = LGUpdateSortItems((UIMenu *)item, grid, modes, hasCustom);
            if (sub != item && !sub.children.count) { changed = YES; continue; }
            replacement = sub;
        } else if ([item isKindOfClass:UIAction.class]) {
            UIAction *original = (UIAction *)item;
            BOOL manage = [item.title isEqual:LGSortLabel(@"customManage")];
            if (manage && hasCustom) { changed = YES; continue; }
            if (manage || LGCustomSortTitle(item.title, LGSortLabel(@"custom"))) {
                UIAction *action = LGMenuAction(item.title, @"square.grid.3x3", ^{ [weakGrid arrangeFromNativeSort]; });
                action.state = !manage && !grid.followSort ? UIMenuElementStateOn : UIMenuElementStateOff;
                action.attributes = original.attributes;
                replacement = action;
            } else if (modes[item.title]) {
                UIMenuElementState state = [modes[item.title] isEqual:grid.sortPreferences[@"mode"]] ? UIMenuElementStateOn : UIMenuElementStateOff;
                if (original.state != state) {
                    UIAction *copy = [original copy];
                    copy.state = state;
                    replacement = copy;
                }
            }
        }
        [children addObject:replacement];
        changed |= (replacement != item);
    }
    return changed ? [menu menuByReplacingChildren:children] : menu;
}

static UIMenu *LGMenuForGridSort(UIMenu *menu, LGGridController *grid) {
    NSMutableDictionary *modes = [NSMutableDictionary new];
    for (NSString *mode in LGAutomaticSortModes())
        modes[LGSortDisplayName(mode)] = mode;
    NSMutableArray *items = [menu.children mutableCopy];
    BOOL hasName = NO, hasDate = NO, hasCustom = NO;
    while (items.count) {
        UIMenuElement *item = items.lastObject;
        [items removeLastObject];
        if ([item isKindOfClass:UIMenu.class]) [items addObjectsFromArray:((UIMenu *)item).children];
        if (![item isKindOfClass:UIAction.class]) continue;
        hasName |= [modes[item.title] isEqual:@"alphabetical"];
        hasDate |= [modes[item.title] isEqual:@"installationDate"];
        hasCustom |= LGCustomSortTitle(item.title, LGSortLabel(@"custom"));
    }
    return hasName && hasDate ? LGUpdateSortItems(menu, grid, modes, hasCustom) : menu;
}

// 3.8.18 has a direct edit action. 3.8.19 puts it inside the Grid/List menu.
static BOOL LGIsLayoutButton(UIBarButtonItem *button, NSBundle *bundle) {
    NSString *edit = [bundle localizedStringForKey:@"lc.appList.editLayout" value:nil table:nil];
    if (LGEditLayoutTitle(button.accessibilityLabel, edit) || LGEditLayoutTitle(button.primaryAction.title, edit)) return YES;
    if (!button.menu) return NO;
    NSString *layout = [bundle localizedStringForKey:@"lc.appList.layout" value:nil table:nil];
    if (layout.length && [button.accessibilityLabel isEqual:layout]) return YES;
    for (UIMenuElement *section in button.menu.children)
        if ([section isKindOfClass:UIMenu.class])
            for (UIMenuElement *action in ((UIMenu *)section).children)
                if (LGEditLayoutTitle(action.title, edit)) return YES;
    return NO;
}

- (void)bindNativeSortMenu {
    UINavigationItem *item = self.parentViewController.navigationItem;
    if (!item || self.navigationController.topViewController != self.parentViewController) return;
    static char boundKey, editKey;
    if (self.hasNativeGrid) {
        if (self.savedRightItems) return;
        NSArray<UIBarButtonItem *> *buttons = item.rightBarButtonItems;
        NSBundle *bundle = LGGet(NSUserDefaults.class, @"lcMainBundle");
        NSUInteger index = 0;
        for (UIBarButtonItem *candidate in buttons) {
            if (objc_getAssociatedObject(candidate, &editKey)) break;
            if (!self.nativeMode && LGIsLayoutButton(candidate, bundle)) break;
            index++;
        }
        if (index == buttons.count) return;
        UIBarButtonItem *button = buttons[index];
        UIBarButtonItem *original = objc_getAssociatedObject(button, &editKey);
        if (self.nativeMode && !original) return;
        if (!self.nativeMode && original && button.target == self) return;
        NSMutableArray *updated = buttons.mutableCopy;
        if (self.nativeMode) {
            updated[index] = original;
        } else {
            // Match LC's one-tap layout button without starting its underlying editor.
            UIBarButtonItem *source = original ?: button;
            UIImage *image = source.menu ? nil : source.image;
            UIBarButtonItem *edit = [[UIBarButtonItem alloc] initWithImage:image ?: [UIImage systemImageNamed:@"square.grid.2x2"]
                style:source.style target:self action:@selector(beginArranging)];
            edit.tintColor = source.tintColor;
            edit.accessibilityLabel = [bundle localizedStringForKey:@"lc.appList.editLayout" value:@"编辑布局" table:nil];
            objc_setAssociatedObject(edit, &editKey, source, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            updated[index] = edit;
        }
        item.rightBarButtonItems = updated;
        return;
    }
    for (UIBarButtonItem *button in item.rightBarButtonItems) {
        UIButton *custom = [button.customView isKindOfClass:UIButton.class] ? (UIButton *)button.customView : nil;
        UIMenu *original = custom.menu ?: button.menu;
        if (!original || objc_getAssociatedObject(original, &boundKey) == self.menuBindingID) continue;
        UIMenu *replacement = LGMenuForGridSort(original, self);
        objc_setAssociatedObject(replacement, &boundKey, self.menuBindingID, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (replacement == original) continue;
        if (custom.menu) custom.menu = replacement;
        else button.menu = replacement;
    }
}

// A targeted UIKit preview temporarily hides its source icon. Wait for UIKit to
// return the preview before moving the source cell or starting edit animations.
- (void)runAfterGridMenu:(dispatch_block_t)action {
    if (self.activeGridMenu) self.afterGridMenu = action;
    else action();
}

- (void)collectionView:(UICollectionView *)collectionView
    willDisplayContextMenuWithConfiguration:(UIContextMenuConfiguration *)configuration
    animator:(id<UIContextMenuInteractionAnimating>)animator {
    self.activeGridMenu = configuration;
    self.afterGridMenu = nil;
}

- (void)collectionView:(UICollectionView *)collectionView
    willEndContextMenuInteractionWithConfiguration:(UIContextMenuConfiguration *)configuration
    animator:(id<UIContextMenuInteractionAnimating>)animator {
    __weak typeof(self) weakSelf = self;
    dispatch_block_t finish = ^{
        LGGridController *grid = weakSelf;
        if (!grid || grid.activeGridMenu != configuration) return;
        grid.activeGridMenu = nil;
        [grid scheduleNextIcon];
        dispatch_block_t action = grid.afterGridMenu;
        grid.afterGridMenu = nil;
        if (action && grid.onAppsTab && grid.viewIfLoaded.window && !grid.nativeMode) action();
    };
    if (animator) [animator addCompletion:^{ dispatch_async(dispatch_get_main_queue(), finish); }];
    else dispatch_async(dispatch_get_main_queue(), finish);
}

- (UIMenu *)folderMenuForApp:(LGEntry *)entry {
    __weak typeof(self) weakSelf = self;
    NSString *key = LGCustomizationKey(entry);
    NSMutableArray *actions = [NSMutableArray arrayWithObject:LGMenuAction(@"新建文件夹", @"folder.badge.plus", ^{
        [weakSelf editFolderForEntry:entry];
    })];
    for (NSDictionary *row in self.folders) {
        NSString *ident = row[@"id"];
        if (!self.folderTiles[ident]) continue;
        if ([row[@"apps"] containsObject:key]) {
            [actions addObject:LGMenuAction(@"移出文件夹", @"folder.badge.minus", ^{
                [weakSelf saveFolders:LGAssignFolder(weakSelf.folders, key, nil, nil)];
            })];
        } else {
            [actions addObject:LGMenuAction(row[@"name"], @"folder", ^{
                [weakSelf saveFolders:LGAssignFolder(weakSelf.folders, key, ident, nil)];
            })];
        }
    }
    return [UIMenu menuWithTitle:@"移至文件夹" image:[UIImage systemImageNamed:@"folder"] identifier:nil options:0 children:actions];
}

- (UIMenu *)menuForEntry:(LGEntry *)entry {
    __weak typeof(self) weakSelf = self;
    NSMutableArray *actions = [NSMutableArray new];
    if (!self.pendingInstall && !self.followSort && !self.openFolderID && !self.search.text.length) {
        [actions addObject:LGMenuAction(@"整理主屏幕", @"square.grid.3x3", ^{
            [weakSelf runAfterGridMenu:^{ [weakSelf beginArranging]; }];
        })];
    }
    if ([entry.groupID isEqual:LGHiddenGroup]) {
        [actions addObject:LGMenuAction(@"打开隐藏应用", @"folder", ^{ [weakSelf switchFolder:LGHiddenGroup]; })];
        return [UIMenu menuWithTitle:entry.name children:actions];
    }
    NSString *ident = entry.groupID ?: self.openFolderID;
    if (ident && ![ident isEqual:LGHiddenGroup] && self.folderTiles[ident].members.count > 1) {
        [actions addObject:LGMenuAction(@"整理文件夹", @"square.grid.3x3", ^{
            [weakSelf runAfterGridMenu:^{ [weakSelf sortFolder:ident]; }];
        })];
    }
    if (entry.groupID) {
        [actions addObject:LGMenuAction(@"重命名文件夹", @"pencil", ^{ [weakSelf editFolderForEntry:entry]; })];
        UIAction *dissolve = LGMenuAction(@"解散文件夹", @"folder.badge.minus", ^{ [weakSelf confirmDissolveFolder:entry]; });
        dissolve.attributes = UIMenuElementAttributesDestructive;
        [actions addObject:dissolve];
        return [UIMenu menuWithTitle:entry.name children:actions];
    }

    if ([self.installIconKey isEqual:LGCustomizationKey(entry)]) {
        if (self.installDownloader) [actions addObject:LGMenuAction(@"取消下载", @"xmark.circle", ^{
            [weakSelf runAfterGridMenu:^{ if (weakSelf.installDownloader) [weakSelf lgCancelInstallDownload]; }];
        })];
        return [UIMenu menuWithTitle:self.installDownloader ? @"正在下载…" : @"正在安装…" children:actions];
    }
    if (!entry.hidden) [actions addObject:[self folderMenuForApp:entry]];
    [actions addObject:LGMenuAction(@"应用设置", @"gearshape", ^{
        [weakSelf runAfterGridMenu:^{ [weakSelf lgOpenAppSettingsForEntry:entry]; }];
    })];
    LGSourceApp *update = self.updatesByEntryKey[LGCustomizationKey(entry)];
    if (update && !self.installRing) {
        NSString *title = [NSString stringWithFormat:@"更新到 %@", update.latestVersion.version];
        [actions addObject:LGMenuAction(title, @"arrow.down.circle", ^{
            [weakSelf runAfterGridMenu:^{ [weakSelf lgInstallSourceApp:update entry:entry]; }];
        })];
    }
    if ([self lgEntryIsRunning:entry activeUUIDs:entry.hidden ? [self lgCachedRunningMultitaskUUIDs] : nil])
        [actions addObject:LGMenuAction(@"关闭应用", @"xmark.circle", ^{ [weakSelf lgCloseEntry:entry]; })];

    NSMutableArray *custom = [NSMutableArray new];
    [custom addObject:LGMenuAction(@"修改名称", @"pencil", ^{ [weakSelf renameEntry:entry]; })];
    [custom addObject:LGMenuAction(@"更换图标", @"photo", ^{ [weakSelf chooseImageForEntry:entry retries:3]; })];
    NSDictionary *saved = LGCustomization(entry);
    if (saved[@"name"]) [custom addObject:LGMenuAction(@"恢复原名称", @"arrow.uturn.backward", ^{ [weakSelf resetCustomization:@"name" forEntry:entry]; })];
    if (saved[@"icon"]) [custom addObject:LGMenuAction(@"恢复原图标", @"arrow.uturn.backward", ^{ [weakSelf resetCustomization:@"icon" forEntry:entry]; })];
    [actions addObject:[UIMenu menuWithTitle:@"自定义外观" image:[UIImage systemImageNamed:@"paintbrush"] identifier:nil options:0 children:custom]];
    if (!entry.hidden || LGSessionHiddenUnlocked) {
        [actions addObject:LGMenuAction(entry.hidden ? @"取消隐藏" : @"隐藏", entry.hidden ? @"eye" : @"eye.slash", ^{
            [weakSelf runAfterGridMenu:^{ [weakSelf changeVisibilityForEntry:entry]; }];
        })];
    }
    if (!entry.shared) {
        UIAction *uninstall = LGMenuAction(@"卸载", @"trash", ^{ [weakSelf confirmUninstallEntry:entry]; });
        uninstall.attributes = UIMenuElementAttributesDestructive;
        [actions addObject:uninstall];
    }
    return [UIMenu menuWithTitle:entry.name children:actions];
}

- (UIContextMenuConfiguration *)collectionView:(UICollectionView *)collectionView
    contextMenuConfigurationForItemsAtIndexPaths:(NSArray<NSIndexPath *> *)paths point:(CGPoint)point {
    if (paths.count != 1 || self.arranging || self.draggingCell || self.presentedViewController) return nil;
    NSArray *items = [self entriesForCollection:collectionView];
    NSUInteger index = paths.firstObject.item;
    if (index >= items.count) return nil;
    LGEntry *entry = items[index];
    if (!entry.url && !entry.groupID && entry != self.pendingInstall) return nil;
    if (!self.installDownloader && [self.installIconKey isEqual:LGCustomizationKey(entry)]) return nil;
    __weak typeof(self) weakSelf = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:LGCustomizationKey(entry) previewProvider:nil
        actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
            return [weakSelf menuForEntry:entry];
        }];
}

- (UITargetedPreview *)previewForCell:(LGCell *)cell configuration:(UIContextMenuConfiguration *)configuration {
    if (!cell.icon.window || ![cell.representedEntryKey isEqual:configuration.identifier]) return nil;
    UIPreviewParameters *params = [UIPreviewParameters new];
    params.backgroundColor = UIColor.clearColor;
    UIView *source = cell.icon;
    if (!cell.miniViews.count) {
        // Animate a transparent sibling so UIKit never lifts or replaces the app artwork.
        if (!cell.menuAnchor) {
            cell.menuAnchor = [UIView new];
            cell.menuAnchor.userInteractionEnabled = NO;
            [cell.icon.superview insertSubview:cell.menuAnchor belowSubview:cell.icon];
        }
        cell.menuAnchor.frame = cell.icon.frame;
        source = cell.menuAnchor;
        params.shadowPath = [UIBezierPath bezierPath];
    } else {
        CGRect bounds = source.bounds;
        CGFloat radius = source.layer.cornerRadius;
        params.visiblePath = [UIBezierPath bezierPathWithRoundedRect:bounds cornerRadius:radius];
        CGFloat inset = MIN(6.0, MIN(bounds.size.width, bounds.size.height) * 0.1);
        params.shadowPath = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(bounds, inset, inset)
                                                      cornerRadius:MAX(0, radius - inset)];
    }
    return [[UITargetedPreview alloc] initWithView:source parameters:params];
}

- (UITargetedPreview *)collectionView:(UICollectionView *)collectionView contextMenuConfiguration:(UIContextMenuConfiguration *)configuration
    highlightPreviewForItemAtIndexPath:(NSIndexPath *)path {
    return [self previewForCell:(LGCell *)[collectionView cellForItemAtIndexPath:path] configuration:configuration];
}

- (UITargetedPreview *)collectionView:(UICollectionView *)collectionView contextMenuConfiguration:(UIContextMenuConfiguration *)configuration
    dismissalPreviewForItemAtIndexPath:(NSIndexPath *)path {
    return [self previewForCell:(LGCell *)[collectionView cellForItemAtIndexPath:path] configuration:configuration];
}

- (void)presentAlert:(UIAlertController *)alert retries:(NSInteger)retries {
    alert.overrideUserInterfaceStyle = self.overrideUserInterfaceStyle;
    if (self.presentedViewController) {
        if (retries <= 0) { LGLog(@"Alert not shown: another controller is presented"); return; }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self presentAlert:alert retries:retries - 1];
        });
        return;
    }
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)showAlertTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentAlert:alert retries:3];
}

- (void)changeVisibilityForEntry:(LGEntry *)entry {
    if (entry.hidden) {
        [self setEntry:entry hidden:NO];
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"隐藏「%@」？", entry.name]
        message:@"应用将移入隐藏应用文件夹。解锁后可长按图标取消隐藏。" preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"隐藏" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self setEntry:entry hidden:YES];
    }]];
    [self presentAlert:alert retries:3];
}

- (void)setEntry:(LGEntry *)entry hidden:(BOOL)hidden {
    if (!entry.url || (!hidden && !LGSessionHiddenUnlocked)) return;
    NSDictionary *meta = nil;
    LGEntryState state = LGEntryStateFor(entry.url, &meta);
    if (state == LGEntryStateDamaged || self.allEntriesByKey[LGCustomizationKey(entry)] != entry) {
        [self showAlertTitle:@"应用信息已变化" message:@"请刷新后重试。"];
        return;
    }
    if ((state == LGEntryStateHidden) == hidden) { [self refresh]; return; }
    // Use LC's own authentication and model update, including the native grid.
    Class helper = NSClassFromString(@"LCUITweakHelper");
    SEL setter = NSSelectorFromString(@"setHidden:completionHandler:");
    NSArray *models = LGGet(helper, hidden ? @"apps" : @"hiddenApps");
    for (id model in models) {
        NSString *path = LGGet(LGGet(model, @"appInfo"), @"bundlePath");
        if (![path isKindOfClass:NSString.class] || ![path.stringByStandardizingPath isEqual:entry.url.path.stringByStandardizingPath] ||
            ![model respondsToSelector:setter]) continue;
        __weak typeof(self) weakSelf = self;
        ((void (*)(id, SEL, BOOL, id))objc_msgSend)(model, setter, hidden, ^{
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf refresh]; });
        });
        return;
    }
    // Older LC has no Objective-C model API. Preserve lock and container data.
    if (!hidden && ![meta[@"isHidden"] boolValue]) {
        [self showAlertTitle:@"无法取消隐藏" message:@"请通过 LC 原生界面修改该应用。"];
        return;
    }
    NSMutableDictionary *updated = [meta mutableCopy] ?: [NSMutableDictionary new];
    updated[@"isHidden"] = @(hidden);
    NSURL *url = [entry.url URLByAppendingPathComponent:@"LCAppInfo.plist"];
    if (![updated writeToURL:url atomically:YES]) {
        [self showAlertTitle:@"无法更新应用状态" message:@"请刷新后重试。"];
        return;
    }
    [self refresh];
}

- (void)confirmUninstallEntry:(LGEntry *)entry {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"卸载「%@」？", entry.name]
                                                                   message:@"将删除应用包，此操作不可撤销。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"卸载" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self askDeleteDataForEntry:entry];
        });
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentAlert:alert retries:3];
}

- (void)askDeleteDataForEntry:(LGEntry *)entry {
    NSDictionary *meta = nil;
    LGEntryState state = LGEntryStateFor(entry.url, &meta);
    if (state == LGEntryStateDamaged || (state == LGEntryStateHidden && !LGSessionHiddenUnlocked)) return;
    NSArray<NSString *> *containers = LCContainerNames(meta);
    if (containers.count == 0) {
        [self performUninstallEntry:entry deleteContainers:@[]];
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"是否删除应用数据？"
                                                                   message:@"只删除此应用独占的本地容器。共用或无法确认归属的数据会保留。删除后不可找回。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"同时删除数据" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [self performUninstallEntry:entry deleteContainers:containers];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"保留数据" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [self performUninstallEntry:entry deleteContainers:@[]];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self presentAlert:alert retries:3];
}

- (void)performUninstallEntry:(LGEntry *)entry deleteContainers:(NSArray<NSString *> *)containers {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *docs = [fm URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
    NSDictionary *meta = nil;
    LGEntryState state = LGEntryStateFor(entry.url, &meta);
    if (state == LGEntryStateHidden && !LGSessionHiddenUnlocked) return;
    NSArray *current = LCContainerNames(meta);
    NSString *bundle = LGPlist([entry.url URLByAppendingPathComponent:@"Info.plist"])[@"CFBundleIdentifier"];
    if (!docs || entry.shared || state == LGEntryStateDamaged || !current ||
        ![entry.url.URLByDeletingLastPathComponent.URLByResolvingSymlinksInPath.path isEqual:[docs URLByAppendingPathComponent:@"Applications"].URLByResolvingSymlinksInPath.path] ||
        ![bundle isEqual:entry.bundleId] || (containers.count && ![current isEqual:containers])) {
        [self showAlertTitle:@"未卸载" message:@"应用信息已变化或不完整，请刷新后重试。"];
        return;
    }
    NSSet *sessions = [self lgQueryRunningMultitaskUUIDs];
    for (NSString *name in current) {
        if ([sessions containsObject:name] || LGRunningGuest(name) || LGLiveSceneForContainer(name)) {
            [self showAlertTitle:@"应用仍在运行" message:@"请先关闭应用，再尝试卸载。"];
            return;
        }
    }
    NSArray *targets = LCExclusiveDataURLs(entry.url, LCAppsRoots(docs), containers);
    NSError *error = nil;
    if (![fm removeItemAtURL:entry.url error:&error]) {
        [self showAlertTitle:@"卸载失败" message:error.localizedDescription ?: @"无法删除应用包。"];
        return;
    }
    BOOL retained = targets.count != containers.count;
    for (NSURL *target in targets) {
        if (![fm removeItemAtURL:target error:nil]) retained = YES;
    }
    NSMutableArray<NSString *> *order = [[[NSUserDefaults standardUserDefaults] arrayForKey:LGOrder] mutableCopy];
    if (!order) order = [NSMutableArray new];
    NSString *removedKey = LGCustomizationKey(entry);
    [NSUserDefaults.standardUserDefaults setObject:LGAssignFolder(self.folders, removedKey, nil, nil) forKey:LGFolders];
    NSMutableArray *pages = [NSMutableArray new];
    for (NSDictionary *page in LGNormalizeSpaces([NSUserDefaults.standardUserDefaults arrayForKey:LGSpaces], @[])) {
        NSMutableArray *keys = [page[@"apps"] mutableCopy];
        [keys removeObject:removedKey];
        [pages addObject:@{@"id":page[@"id"], @"apps":keys}];
    }
    [NSUserDefaults.standardUserDefaults setObject:LGNormalizeSpaces(pages, @[]) forKey:LGSpaces];
    [order removeObject:entry.folder];
    [[NSUserDefaults standardUserDefaults] setObject:order forKey:LGOrder];
    id customIcon = LGCustomization(entry)[@"icon"];
    LGSaveCustomization(entry, @{});
    LGRemoveCustomIcon(customIcon);
    [self refresh];
    [self showAlertTitle:@"已卸载" message:retained ? @"应用包已删除。部分数据共用、不可用或无法安全删除，已跳过。" : @"应用包已删除。重新打开 LiveContainer 可刷新 LC 原生界面。"];
}

#pragma mark - Reordering

- (void)saveOrder {
    if (self.followSort) return;
    [NSUserDefaults.standardUserDefaults setObject:self.spaces forKey:LGSpaces];
    NSMutableArray<NSString *> *folders = [NSMutableArray new];
    for (NSDictionary *space in self.spaces) {
        for (NSString *key in space[@"apps"]) {
            LGEntry *entry = self.allEntriesByKey[key];
            if (!entry) continue;
            [folders addObject:entry.folder];
        }
    }
    [NSUserDefaults.standardUserDefaults setObject:folders forKey:LGOrder];
    self.sortPreferences = @{@"mode":@"manual", @"order":folders.copy};
}

#pragma mark - Hidden apps unlock

- (void)footerTapped:(UIButton *)sender {
    if (self.unlockContext || !self.onAppsTab || self.nativeMode || self.draggingCell || self.presentedViewController) {
        self.footerTapCount = 0;
        return;
    }
    CFTimeInterval now = CACurrentMediaTime();
    self.footerTapCount = LGNextTapCount(self.footerTapCount, self.lastFooterTap, now);
    self.lastFooterTap = now;
    if (self.footerTapCount == 3) [self toggleHiddenApps];
}
- (BOOL)accessibilityToggleHiddenApps:(UIAccessibilityCustomAction *)action {
    return [self toggleHiddenApps];
}
- (BOOL)toggleHiddenApps {
    if (self.unlockContext || self.presentedViewController || !self.onAppsTab || self.nativeMode || self.draggingCell) return NO;
    self.footerTapCount = 0;
    LGInteractionFeedback(self.view);
    if (LGSessionHiddenUnlocked) [self setHiddenUnlocked:NO];
    else [self requestHiddenUnlock];
    return YES;
}
- (void)requestHiddenUnlock {
    LAContext *context = [LAContext new];
    NSError *error = nil;
    if (![context canEvaluatePolicy:LAPolicyDeviceOwnerAuthentication error:&error]) {
        if (error.code == LAErrorPasscodeNotSet) {
            [self setHiddenUnlocked:YES];
        } else {
            [self showAlertTitle:@"无法解锁隐藏应用" message:@"此设备没有可用的面容 ID 或密码。"];
        }
        return;
    }
    self.unlockContext = context;
    __weak typeof(self) weakSelf = self;
    [context evaluatePolicy:LAPolicyDeviceOwnerAuthentication localizedReason:@"解锁隐藏应用" reply:^(BOOL success, NSError *authError) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LGGridController *grid = weakSelf;
            if (!grid || grid.unlockContext != context) return;
            grid.unlockContext = nil;
            if (success) {
                [grid setHiddenUnlocked:YES];
            } else if (authError.code != LAErrorUserCancel && authError.code != LAErrorSystemCancel) {
                [grid showAlertTitle:@"解锁失败" message:authError.localizedDescription ?: @"认证未通过。"];
            }
        });
    }];
}
- (void)dealloc {
    [self lgMuteInstallBar:nil];
    [self.installProgressTimer invalidate];
    [self.installDownloader cancel];
    [self.unlockContext invalidate];
    [self.dragTimer invalidate];
    if (self.inactiveObserver) [NSNotificationCenter.defaultCenter removeObserver:self.inactiveObserver];
    if (self.nativeSearchObserver) [NSNotificationCenter.defaultCenter removeObserver:self.nativeSearchObserver];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self.navTapGuard.view removeGestureRecognizer:self.navTapGuard];
    if (self.layoutEditor) return;
    // Never leave the host with a hidden search bar.
    [self lgSuppressNativeSearch:NO];
    [self lgFreezeHostContent:NO];
}
- (void)setHiddenUnlocked:(BOOL)unlocked {
    [LCPlus setHiddenAppsUnlocked:unlocked];
}

- (void)hiddenVisibilityChanged:(NSNotification *)notification {
    self.footerTapCount = 0;
    [self.unlockContext invalidate];
    self.unlockContext = nil;
    if (!LGSessionHiddenUnlocked) {
        [self finishSpaceDragCancelled:YES];
        if (self.arranging && !self.layoutEditor) [self setEditingGrid:NO];
        self.folderHomeImages = nil;
        // The background may include the unlocked folder's thumbnails.
        [self.folderHomeSnapshot removeFromSuperview];
        self.folderHomeSnapshot = nil;
        self.transitionIcons = nil;
        if ([self.openFolderID isEqual:LGHiddenGroup]) {
            [self dismissFolderCard];
            [self.search resignFirstResponder];
            self.search.text = @"";
            self.searchRevealed = NO;
            self.openFolderID = nil;
            [self.spaceOffsets removeObjectForKey:@"search"];
        }
        [self.spacesPager.layer removeAllAnimations];
        for (UIView *view in self.panel.subviews)
            if ([view isKindOfClass:LGCell.class]) [view removeFromSuperview];
    }
    [UIView performWithoutAnimation:^{ [self refresh]; }];
}

#pragma mark - Host search suppression / navigation guard

// LiveContainer's searchable sits in the navigation area. A double tap up there
// wakes it and its presentation covers our own search field, so the grid loses both
// its search bar and the space it occupied. Hiding the bar removes the entry point;
// the original state is restored in native mode.
- (void)lgSuppressNativeSearch:(BOOL)suppress {
    if (self.hasNativeGrid || self.detachedSearch || self.nativeListSortButton) {
        // LC attaches the list-only sort button outside the collection, beside the large title.
        if (!suppress) {
            self.nativeListSortButton.alpha = 1;
            self.nativeListSortButton = nil;
        } else if (!self.nativeListSortButton.superview && [[LGSortStore() stringForKey:@"LCAppListLayout"] isEqual:@"list"]) {
            for (UIView *row in self.navigationController.navigationBar.subviews) {
                if (![NSStringFromClass(row.class) hasSuffix:@"NavigationBarLargeTitleView"]) continue;
                for (UIButton *button in row.subviews) {
                    if (![button isKindOfClass:UIButton.class] || !button.showsMenuAsPrimaryAction || !button.menu) continue;
                    NSString *label = [LGGet(NSUserDefaults.class, @"lcMainBundle") localizedStringForKey:@"lc.storage.sortBy" value:nil table:nil];
                    if (![button.accessibilityLabel isEqual:label]) continue;
                    self.nativeListSortButton = button;
                    button.alpha = 0;
                    break;
                }
            }
        }
        UINavigationItem *item = self.parentViewController.navigationItem;
        if (suppress && item.searchController) {
            self.detachedSearch = item.searchController;
            if (self.detachedSearch.active) self.detachedSearch.active = NO;
            item.searchController = nil;
        } else if (!suppress && self.detachedSearch) {
            if (!item.searchController) item.searchController = self.detachedSearch;
            self.detachedSearch = nil;
        }
        return;
    }
    if (suppress) {
        UIWindow *window = self.view.window;
        if (!window) return;
        NSMutableArray<UIView *> *bars = [NSMutableArray array];
        LGCollectSearchBars(self.parentViewController.viewIfLoaded, self.view, bars);
        LGCollectSearchBars(self.navigationController.navigationBar, self.view, bars);
        BOOL changed = NO;
        for (UIView *bar in bars) {
            if (bar.hidden && !bar.userInteractionEnabled) continue;
            if (![self.suppressedSearchViews objectForKey:bar])
                [self.suppressedSearchViews setObject:@((bar.hidden ? 1 : 0) | (bar.userInteractionEnabled ? 2 : 0)) forKey:bar];
            bar.hidden = YES;
            bar.userInteractionEnabled = NO;
            changed = YES;
        }
        // The native field no longer reserves space at the top, so our own header has
        // to move up; without this the grid keeps the old offset for a frame.
        if (changed) [self.view setNeedsLayout];
    } else {
        for (UIView *bar in self.suppressedSearchViews.keyEnumerator.allObjects) {
            NSInteger flags = [self.suppressedSearchViews objectForKey:bar].integerValue;
            bar.hidden = (flags & 1) != 0;
            bar.userInteractionEnabled = (flags & 2) != 0;
        }
        if (self.suppressedSearchViews.count > 0) [self.view setNeedsLayout];
        [self.suppressedSearchViews removeAllObjects];
    }
}

// Swallow double taps in the host navigation area. Buttons are excluded so ➕ / ❓ /
// 🔗 / 排序 keep their single-tap behaviour; the guard only eats taps that land on
// blank navigation chrome.
- (void)lgEnsureNavGuard {
    if (self.nativeMode || self.hasNativeGrid) return;
    UIView *navView = self.navigationController.view;
    if (!navView) return;
    if (self.navTapGuard.view == navView) return;
    [self.navTapGuard.view removeGestureRecognizer:self.navTapGuard];
    self.navTapGuard = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(lgNavTapGuardFired:)];
    self.navTapGuard.numberOfTapsRequired = 2;
    self.navTapGuard.cancelsTouchesInView = YES;
    self.navTapGuard.delegate = self;
    [navView addGestureRecognizer:self.navTapGuard];
    [self lgAdoptHostDoubleTaps:navView];
}

// cancelsTouchesInView only stops touch delivery, not another recognizer from
// recognising. Making the host's own double taps wait for ours is what actually
// keeps LiveContainer's searchable from firing.
- (void)lgAdoptHostDoubleTaps:(UIView *)root {
    if (!self.navTapGuard) return;
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSUInteger visited = 0, adopted = 0;
    while (stack.count > 0 && visited < 500) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        // Never make the grid's footer or its own controls wait for a host double tap.
        if (view == self.view) continue;
        visited++;
        for (UIGestureRecognizer *gesture in view.gestureRecognizers) {
            if (gesture == self.navTapGuard) continue;
            if (![gesture isKindOfClass:UITapGestureRecognizer.class]) continue;
            if (((UITapGestureRecognizer *)gesture).numberOfTapsRequired != 2) continue;
            if ([self.adoptedGestures containsObject:gesture]) continue;
            @try { [gesture requireGestureRecognizerToFail:self.navTapGuard]; } @catch (__unused NSException *e) { continue; }
            [self.adoptedGestures addObject:gesture];
            adopted++;
        }
        [stack addObjectsFromArray:view.subviews];
    }
    // Only new adoptions are worth a line, and only once per session: the rescan runs
    // twice a second and used to print forever.
    if (adopted > 0 && !self.loggedNavAdoption) {
        self.loggedNavAdoption = YES;
        LGLog([NSString stringWithFormat:@"Nav guard adopted %lu host double tap(s)", (unsigned long)adopted]);
    }
}

// The expanded-search state is not a navigation-bar gesture: LiveContainer's own
// list reacts to a double tap / scroll-to-top and asks the search field to reveal,
// which grows the navigation bar and pushes everything down. Our overlay sits on
// top of that list, so the only reliable fix is to take the list's input away while
// the grid is showing. Everything recorded here is restored when the grid hides.
- (void)lgFreezeHostContent:(BOOL)freeze {
    UIView *host = self.view.superview;
    if (!host && freeze) return;
    // 3.8.18 mounts LCAppGrid.collection directly. Leave unrelated gestures alone.
    if (self.hasNativeGrid || self.suppressedGrid) {
        if (!freeze) {
            self.suppressedGrid.hidden = NO;
            self.suppressedGrid = nil;
        } else if (self.suppressedGrid.superview != host) {
            for (UIView *child in host.subviews) {
                if (child.hidden || ![child isKindOfClass:UICollectionView.class]) continue;
                UICollectionView *collection = (UICollectionView *)child;
                if (![collection.dataSource isKindOfClass:LCFindHostClass(@"LCAppGrid")]) continue;
                self.suppressedGrid = collection;
                collection.hidden = YES;
                break;
            }
        }
        return;
    }
    if (freeze) {
        for (UIView *sub in host.subviews) {
            if (sub == self.view) continue;          // never touch our own overlay
            if (!sub.userInteractionEnabled) continue;
            [self.hostDisabledViews addObject:sub];
            sub.userInteractionEnabled = NO;
            [self lgFreezeScrollViewsIn:sub];
        }
        for (UIGestureRecognizer *gesture in host.gestureRecognizers) {
            if (!gesture.enabled) continue;
            [self.hostDisabledGestures addObject:gesture];
            gesture.enabled = NO;
        }
    } else {
        for (UIView *view in self.hostDisabledViews.allObjects) view.userInteractionEnabled = YES;
        for (UIGestureRecognizer *gesture in self.hostDisabledGestures.allObjects) gesture.enabled = YES;
        for (UIScrollView *scroll in self.hostFrozenScrollViews.allObjects) scroll.scrollsToTop = YES;
        [self.hostDisabledViews removeAllObjects];
        [self.hostDisabledGestures removeAllObjects];
        [self.hostFrozenScrollViews removeAllObjects];
    }
}

// `scrollsToTop` is a separate system path: it can scroll the list even when the
// view does not receive the touch itself, and scrolling to the top is exactly what
// reveals the native search field.
- (void)lgFreezeScrollViewsIn:(UIView *)root {
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:root];
    NSUInteger visited = 0;
    while (stack.count > 0 && visited < 400) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        visited++;
        if ([view isKindOfClass:UIScrollView.class] && ((UIScrollView *)view).scrollsToTop) {
            UIScrollView *scroll = (UIScrollView *)view;
            [self.hostFrozenScrollViews addObject:scroll];
            scroll.scrollsToTop = NO;
        }
        [stack addObjectsFromArray:view.subviews];
    }
}

// Second layer: if the search UI still went active (SwiftUI can drive it without a
// recognizer we can see), collapse it right away instead of leaving a blank sheet
// covering the grid.
- (void)lgCollapseHostSearchIfNeeded {
    UINavigationController *nav = self.navigationController;
    if (!nav) return;
    UINavigationItem *item = nav.topViewController.navigationItem ?: self.parentViewController.navigationItem;
    if (@available(iOS 13.0, *)) {
        UISearchController *search = item.searchController;
        if (search && search.isActive) {
            search.active = NO;
            LGLog(@"Collapsed an activated host search");
        }
    }
}
- (void)lgNavTapGuardFired:(UITapGestureRecognizer *)gesture {
    LGLog(@"Swallowed a double tap in the host navigation area");
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    if (gestureRecognizer == self.longPress) {
        // The close badge is a button inside the cell; long pressing it must not start a
        // drag or open the cell menu.
        UIView *view = touch.view;
        if ([view isKindOfClass:UIButton.class] || [view.superview isKindOfClass:UIButton.class]) return NO;
        return YES;
    }
    if (gestureRecognizer != self.navTapGuard) return YES;
    if ([touch.view isDescendantOfView:self.view]) return NO;
    return !LGIsControlLike(touch.view);
}

- (void)mirrorNativeSearchText:(id)object {
    if (self.folderCard || ![object isKindOfClass:UITextField.class] || self.arranging || self.nativeMode) return;
    UITextField *field = (UITextField *)object;
    if ([field isDescendantOfView:self.view]) return;  // our own search bar
    if (![NSStringFromClass(field.class) containsString:@"Search"]) return;
    if (!self.search.hidden) return;                   // native field is not the visible one
    NSString *text = field.text ?: @"";
    if ([self.search.text isEqualToString:text]) return;
    self.search.text = text;
    [self filter];
}
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    [super traitCollectionDidChange:previousTraitCollection];
    [self syncIconAppearance];
}
@end

static const void *LGOverlayKey = &LGOverlayKey;
static NSHashTable<LGGridController *> *LGOverlays;

static char LCClosingSnapshot;
static void (*LCOriginalCloseWindow)(UIViewController *, SEL);
static Class LCDecoratedWindowClass;
static void (*LCOriginalTransition)(Class, SEL, UIView *, NSTimeInterval, UIViewAnimationOptions,
                                    void (^)(void), void (^)(BOOL));

static CGRect LGVisibleGuestIconFrame(NSString *uuid, UIView *host) {
    if (!uuid.length) return CGRectNull;
    for (LGGridController *grid in LGOverlays.allObjects) {
        UICollectionView *page = grid.collection;
        if (!page.window || page.window != host.window || page.hidden || grid.arranging || !grid.onAppsTab || grid.nativeMode || grid.layoutEditor ||
            grid.panel.hidden || grid.presentedViewController || grid.activeGridMenu || [grid gridIsMoving]) continue;
        NSArray *items = [grid entriesForCollection:page];
        for (LGCell *cell in page.visibleCells) {
            NSIndexPath *path = [page indexPathForCell:cell];
            if (!path || (NSUInteger)path.item >= items.count) continue;
            LGEntry *entry = items[path.item];
            BOOL match = [uuid isEqual:entry.container];
            if (!match && entry.groupID && (LGSessionHiddenUnlocked || ![entry.groupID isEqual:LGHiddenGroup])) {
                for (LGEntry *member in entry.members) {
                    if ((!member.hidden || LGSessionHiddenUnlocked) && [uuid isEqual:member.container]) {
                        match = YES;
                        break;
                    }
                }
            }
            if (!match || (entry.hidden && !LGSessionHiddenUnlocked) ||
                ![cell.representedEntryKey isEqual:LGCustomizationKey(entry)] || cell.icon.hidden ||
                !CGRectContainsRect(page.bounds, [cell.icon convertRect:cell.icon.bounds toView:page])) continue;
            return [cell.icon convertRect:cell.icon.bounds toView:host];
        }
    }
    return CGRectNull;
}

static BOOL LCCanAnimateWindow(UIView *view) {
    return view.window && !view.window.hidden && !view.superview.hidden &&
        view.window.windowScene.activationState == UISceneActivationStateForegroundActive &&
        LCFrontWindowVisible(view);
}

static void LCCloseWindow(UIViewController *vc, SEL cmd) {
    // LC destroys the remote scene before notifying its exit delegate.
    if (NSThread.isMainThread && !objc_getAssociatedObject(vc, &LCClosingSnapshot)) {
        UIView *view = vc.viewIfLoaded;
        UIView *shot = LCCanAnimateWindow(view) ? [view snapshotViewAfterScreenUpdates:NO] : nil;
        if (shot) {
            objc_setAssociatedObject(vc, &LCClosingSnapshot, shot, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            __weak UIViewController *owner = vc;
            __weak UIView *pending = shot;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                UIViewController *window = owner;
                if (window && pending && objc_getAssociatedObject(window, &LCClosingSnapshot) == pending)
                    objc_setAssociatedObject(window, &LCClosingSnapshot, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            });
        }
    }
    LCOriginalCloseWindow(vc, cmd);
}

// LC explicitly requests a curl even when implicit animations are disabled.
// Intercept only that transition on a decorated guest's root view.
static void LCWindowTransition(Class cls, SEL cmd, UIView *view, NSTimeInterval seconds,
                               UIViewAnimationOptions flags, void (^changes)(void), void (^done)(BOOL)) {
    const UIViewAnimationOptions transitionMask = 0xfUL << 20;
    UIViewController *vc = nil;
    if (cls == UIView.class && (flags & transitionMask) == UIViewAnimationOptionTransitionCurlUp &&
        NSThread.isMainThread && changes && done && [view.nextResponder isKindOfClass:LCDecoratedWindowClass])
        vc = (UIViewController *)view.nextResponder;
    if (!vc || vc.viewIfLoaded != view)
        return LCOriginalTransition(cls, cmd, view, seconds, flags, changes, done);

    UIView *shot = objc_getAssociatedObject(vc, &LCClosingSnapshot);
    objc_setAssociatedObject(vc, &LCClosingSnapshot, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // VirtualWindowsHostView treats its children as guest controllers.
    UIView *windows = view.superview, *host = windows.superview;
    if (host && LCCanAnimateWindow(view)) {
        if (!shot) shot = [view snapshotViewAfterScreenUpdates:NO];
        shot.frame = [view convertRect:view.bounds toView:host];
        shot.userInteractionEnabled = NO;
        shot.accessibilityElementsHidden = YES;
        shot.clipsToBounds = YES;
        shot.layer.cornerCurve = kCACornerCurveContinuous;
        shot.layer.cornerRadius = view.layer.cornerRadius;
        if (shot) [host insertSubview:shot aboveSubview:windows];
    }
    LGLog(@"Guest exit: replaced window curl");
    // Run LC's hide and removal blocks once. The original exit delegate
    // still manages the dock and relaunch policy.
    [UIView performWithoutAnimation:changes];
    if (!shot.superview || !view.hidden) {
        [shot removeFromSuperview];
        done(YES);
        return;
    }
    BOOL reduce = UIAccessibilityIsReduceMotionEnabled();
    CGAffineTransform end = reduce ? CGAffineTransformIdentity :
        LGCollapseToIcon(shot.frame, LGVisibleGuestIconFrame(LCWindowUUID(vc), host));
    BOOL targeted = !CGAffineTransformIsIdentity(end);
    if (!reduce && !targeted) end = CGAffineTransformMakeScale(0.84, 0.84);
    NSTimeInterval duration = reduce ? 0.14 : targeted ? 0.30 : 0.21;
    UIViewAnimationOptions options = UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction;
    [UIView animateWithDuration:duration delay:0 options:options animations:^{
        shot.transform = end;
        if (!reduce) shot.layer.cornerRadius = MIN(0.22 * CGRectGetWidth(shot.bounds), 80);
    } completion:^(BOOL finished) {
        [shot removeFromSuperview];
        done(finished);
    }];
    NSTimeInterval delay = targeted ? 0.12 : 0;
    [UIView animateWithDuration:duration - delay delay:delay options:options animations:^{
        shot.alpha = 0;
    } completion:nil];
}

static void LCInstallWindowCloseHooks(Class cls) {
    if (LCOriginalTransition || !LCIsLiveContainerHostProcess()) return;
    Method transition = class_getClassMethod(UIView.class, @selector(transitionWithView:duration:options:animations:completion:));
    if (!transition || !class_getInstanceMethod(cls, NSSelectorFromString(@"appSceneVCAppDidExit:"))) return;
    LCDecoratedWindowClass = cls;
    LCOriginalTransition = (void *)method_getImplementation(transition);
    method_setImplementation(transition, (IMP)LCWindowTransition);

    // A pre-termination snapshot is optional. Other exit paths still skip the curl.
    Method close = class_getInstanceMethod(cls, NSSelectorFromString(@"closeWindow"));
    if (!close || close == class_getInstanceMethod(class_getSuperclass(cls), method_getName(close)) ||
        method_getNumberOfArguments(close) != 2 || method_getTypeEncoding(close)[0] != 'v') return;
    LCOriginalCloseWindow = (void *)method_setImplementation(close, (IMP)LCCloseWindow);
}

static void LGObserveImport(NSProgress *progress) {
    if (LGImportTimer && LGImportProgress == progress) return;
    [LGImportTimer invalidate];
    LGImportProgress = progress;
    CFTimeInterval start = CACurrentMediaTime();
    __block CFTimeInterval changed = start, missing = 0;
    __block float value = 0;
    __block BOOL sawBar = NO, sourceInstall = NO;
    // Hold no strong reference to the host's progress or any overlay.
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *tick) {
        NSProgress *parent = LGImportProgress;
        CFTimeInterval now = CACurrentMediaTime();
        double fraction = parent.fractionCompleted;
        if (parent && isfinite(fraction) && (float)fraction > value) {
            value = MIN(1.0f, (float)fraction);
            changed = now;
        }
        NSArray<LGGridController *> *grids = LGOverlays.allObjects;
        BOOL visible = NO, hidden = NO;
        for (LGGridController *grid in grids) {
            if (grid.installProgressTimer) sourceInstall = YES;
            if (!grid.viewIfLoaded.window || !grid.onAppsTab || grid.layoutEditor) continue;
            UIProgressView *bar = [grid lgAppInstallBar];
            [grid lgMuteInstallBar:(grid.installProgressTimer || !bar.hidden) ? bar : nil];
            if (!bar) continue;
            if (bar.hidden) hidden = YES;
            else if (bar.progress > 0 || grid.importWasHidden) visible = YES;
            grid.importSource = bar;
            grid.importLastValue = bar.progress;
            grid.importWasHidden = bar.hidden;
            grid.importLastChange = now;
        }
        if (visible) { sawBar = YES; missing = 0; }
        else if (!hidden) missing = 0; // Off-tab or rebuilding the navigation bar.
        else if (!missing) missing = now;
        BOOL running = LGImportAlive(parent.cancelled, !parent || parent.finished || value >= 1,
            sawBar, visible, now-start, now-changed, missing ? now-missing : 0);
        for (LGGridController *grid in grids) {
            if (grid.layoutEditor) continue;
            // Ignore a stale native value until the bar changes or hides.
            grid.importEnded = !running && grid.importSource != nil;
            BOOL show = running && !sourceInstall && !grid.installTarget && !grid.nativeMode && grid.onAppsTab && grid.viewIfLoaded.window;
            [grid lgDisplayImport:show value:value];
            if (!running && !grid.installTarget) grid.needsReturnRefresh = YES;
        }
        if (!running) {
            [tick invalidate];
            LGImportTimer = nil;
            LGImportProgress = nil;
        }
    }];
    LGImportTimer = timer;
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    [timer fire];
}

static void LGInstallImportObserver(void) {
    SEL selector = @selector(addChild:withPendingUnitCount:);
    Method method = class_getInstanceMethod(NSProgress.class, selector);
    if (!method) return;
    void (*original)(NSProgress *, SEL, NSProgress *, int64_t) = (void *)method_getImplementation(method);
    IMP observer = imp_implementationWithBlock(^(NSProgress *parent, NSProgress *child, int64_t units) {
        original(parent, selector, child, units);
        if (units != 80 || !LGImportRoot(parent.totalUnitCount, child.totalUnitCount, units, parent.completedUnitCount)) return;
        if (NSThread.isMainThread) LGObserveImport(parent);
        else dispatch_async(dispatch_get_main_queue(), ^{ LGObserveImport(parent); });
    });
    method_setImplementation(method, observer);
}


static void LGInstallImportIconObserver(void) {
    Class cls = NSClassFromString(@"LCAppInfo");
    SEL selector = NSSelectorFromString(@"bundleIdentifier");
    Method method = class_getInstanceMethod(cls, selector);
    if (!LGNativeMethodMatches(method, NO) ||
        !LGNativeMethodMatches(class_getInstanceMethod(cls, NSSelectorFromString(@"bundlePath")), NO)) return;
    id (*original)(id, SEL) = (void *)method_getImplementation(method);
    IMP observer = imp_implementationWithBlock(^id(id app) {
        id identifier = original(app, selector);
        if (!NSThread.isMainThread || !LGImportTimer || ![identifier isKindOfClass:NSString.class]) return identifier;
        NSString *path = LGGet(app, @"bundlePath");
        if (![path isKindOfClass:NSString.class] || ![path.pathExtension isEqual:@"app"] ||
            ![path.stringByDeletingLastPathComponent.lastPathComponent isEqual:@"Payload"]) return identifier;
        NSURL *bundle = [NSURL fileURLWithPath:path isDirectory:YES].URLByResolvingSymlinksInPath;
        NSURL *payload = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:@"Payload"];
        if (![bundle.URLByDeletingLastPathComponent.path isEqual:payload.URLByStandardizingPath.path] &&
            ![bundle.URLByDeletingLastPathComponent.path isEqual:payload.URLByResolvingSymlinksInPath.path]) return identifier;
        for (LGGridController *grid in LGOverlays.allObjects) {
            if (!grid.pendingInstall || grid.importIcon) continue;
            [grid lgCaptureImportBundle:bundle identifier:identifier];
        }
        return identifier;
    });
    method_setImplementation(method, observer);
}

// Only the tab bar controller knows a tab change is happening. Polling it means the
// grid comes back up to one tick late, which reads as a flash of the native list;
// hooking the setter puts the panel back in the same runloop turn, before the frame
// is composited. Lives on the concrete SwiftUI subclass when it exists, because that
// subclass overrides the setters and would never reach a hook on the base class.
static void LGRefreshAllTabVisibility(void) {
    for (LGGridController *grid in LGOverlays.allObjects) [grid lgUpdateTabVisibilityForce:YES];
}

static BOOL LGTabHookInstalled = NO;
static NSInteger LGTabHookAttempts = 0;
static IMP LGOriginalSelectIndex;
static IMP LGOriginalSelectController;

static void LGInstallTabSwitchHook(void) {
    // Bounded retries: the class does not exist during the dyld constructor, and
    // hooking the base class is pointless when the subclass overrides the setters.
    if (LGTabHookInstalled || LGTabHookAttempts > 30) return;
    LGTabHookAttempts++;
    Class cls = NSClassFromString(@"SwiftUI.UIKitTabBarController");
    if (!cls) return;
    BOOL hooked = NO;
    SEL indexSel = @selector(setSelectedIndex:);
    Method indexMethod = class_getInstanceMethod(cls, indexSel);
    if (indexMethod) {
        IMP replacement = imp_implementationWithBlock(^(UITabBarController *tab, NSUInteger index) {
            if (LGOriginalSelectIndex) ((void (*)(id, SEL, NSUInteger))LGOriginalSelectIndex)(tab, indexSel, index);
            LGRefreshAllTabVisibility();
        });
        IMP previous = method_setImplementation(indexMethod, replacement);
        if (previous) { LGOriginalSelectIndex = previous; hooked = YES; }
    }
    SEL controllerSel = @selector(setSelectedViewController:);
    Method controllerMethod = class_getInstanceMethod(cls, controllerSel);
    if (controllerMethod) {
        IMP replacement = imp_implementationWithBlock(^(UITabBarController *tab, UIViewController *controller) {
            if (LGOriginalSelectController) ((void (*)(id, SEL, id))LGOriginalSelectController)(tab, controllerSel, controller);
            LGRefreshAllTabVisibility();
        });
        IMP previous = method_setImplementation(controllerMethod, replacement);
        if (previous) { LGOriginalSelectController = previous; hooked = YES; }
    }
    LGTabHookInstalled = hooked;
}

static NSString *LGTitle(void) {
    // Called on every layout pass by the appearance hook, so resolve it once.
    static NSString *cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSBundle *bundle = LGGet(NSUserDefaults.class, @"lcMainBundle");
        cached = [bundle localizedStringForKey:@"lc.appList.myApps" value:@"My Apps" table:nil];
    });
    return cached;
}
static BOOL LGIsAppListHost(UIViewController *vc);
static UIViewController *LGFindList(UIViewController *vc) {
    if (!vc || !vc.isViewLoaded || !vc.view.window || vc.view.hidden) return nil;
    if ([vc isKindOfClass:LGGridController.class]) return nil;
    if ([vc isKindOfClass:UITabBarController.class]) return LGFindList(((UITabBarController *)vc).selectedViewController);
    if ([vc isKindOfClass:UINavigationController.class]) {
        UINavigationController *nav = (id)vc;
        UIViewController *top = nav.topViewController;
        return LGIsAppListHost(top) ? top : nil;
    }
    for (UIViewController *child in vc.childViewControllers) {
        UIViewController *found = LGFindList(child);
        if (found) return found;
    }
    return nil;
}

// Re-entrancy guard for the synchronous layout below: forcing layout inside a
// layout callback would recurse.
static BOOL LGForcingLayout = NO;

// A replaced overlay used to be dropped by clearing the association only. The host
// still retained it as a child view controller, so every SwiftUI rebuild left another
// live grid laying itself out (and logging) behind the current one. Detach it fully.
static void LGDetachOverlay(LGGridController *grid) {
    if (!grid) return;
    [grid finishSpaceDragCancelled:YES];
    if (grid.savedRightItems) [grid setEditingGrid:NO];
    [grid lgFreezeHostContent:NO];
    [grid lgSuppressNativeSearch:NO];
    [grid willMoveToParentViewController:nil];
    [grid.view removeFromSuperview];
    [grid removeFromParentViewController];
    [LGOverlays removeObject:grid];
}

static void LGPresentPendingRelease(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSString *tag = LGPendingReleaseTag;
    NSString *version = [tag hasPrefix:@"v"] ? [tag substringFromIndex:1] : tag;
    if (!version || [defaults boolForKey:LGDisableReminder] || [version isEqual:[defaults stringForKey:LGSkipRelease]]) {
        LGPendingReleaseTag = nil;
        return;
    }
    LGGridController *grid = nil;
    for (LGGridController *candidate in LGOverlays.allObjects)
        if (candidate.viewIfLoaded.window.isKeyWindow && candidate.onAppsTab) { grid = candidate; break; }
    if (!grid || grid.arranging || grid.openFolderID || grid.installRing || grid.pendingInstall || grid.draggingCell || grid.pressEntry ||
        grid.view.window.rootViewController.presentedViewController || grid.presentedViewController ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    LGPendingReleaseTag = nil;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:
        [NSString stringWithFormat:@"LCPlus %@ 已发布", version]
        message:[NSString stringWithFormat:@"当前版本 %@。可前往 GitHub 查看更新说明并下载。", @LCPLUS_VERSION]
        preferredStyle:UIAlertControllerStyleAlert];
    NSURL *page = [NSURL URLWithString:[@"https://github.com/igarashikenshin/LCPlus/releases/tag/" stringByAppendingString:tag]];
    [alert addAction:[UIAlertAction actionWithTitle:@"查看更新" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [UIApplication.sharedApplication openURL:page options:@{} completionHandler:nil];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"忽略此版本" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [defaults setObject:version forKey:LGSkipRelease];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"不再提醒" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [defaults setBool:YES forKey:LGDisableReminder];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"稍后" style:UIAlertActionStyleCancel handler:nil]];
    [grid presentViewController:alert animated:YES completion:nil];
}

static void LGCheckPluginRelease(void) {
    static CFAbsoluteTime retryAfter;
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    double age = now - [defaults doubleForKey:LGLastCheck];
    if ([defaults boolForKey:LGDisableReminder] || now < retryAfter || (age >= 0 && age < 86400) ||
        UIApplication.sharedApplication.applicationState != UIApplicationStateActive || !LGOverlays.count) return;
    retryAfter = now + 900;
    NSURL *url = [NSURL URLWithString:@"https://api.github.com/repos/igarashikenshin/LCPlus/releases/latest"];
    NSURLRequest *request = [NSURLRequest requestWithURL:url cachePolicy:NSURLRequestUseProtocolCachePolicy timeoutInterval:12];
    [[NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error || !data.length || ![response isKindOfClass:NSHTTPURLResponse.class] ||
            ((NSHTTPURLResponse *)response).statusCode != 200) return;
        id release = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![release isKindOfClass:NSDictionary.class] || ![release[@"draft"] isEqual:@NO] ||
            ![release[@"prerelease"] isEqual:@NO]) return;
        NSString *version = LGReleaseVersion(release[@"tag_name"]);
        if (!version) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([defaults boolForKey:LGDisableReminder]) return;
            if (LGCompareVersions(version, @LCPLUS_VERSION) == NSOrderedDescending &&
                ![version isEqual:[defaults stringForKey:LGSkipRelease]]) {
                LGPendingReleaseTag = release[@"tag_name"];
                LGPresentPendingRelease();
            }
            [defaults setDouble:CFAbsoluteTimeGetCurrent() forKey:LGLastCheck];
            retryAfter = 0;
        });
    }] resume];
}

// Mounting is shared by the polling tick and by the UIKit appearance hooks. The
// hooks are the ones that matter on cold start: they run before the host page is
// composited, so the grid is already in place for the very first frame.
static LGGridController *LGMountOverlay(UIViewController *host) {
    if (!host || !host.view) return nil;
    LGGridController *grid = objc_getAssociatedObject(host, LGOverlayKey);
    if (grid && grid.view.superview == host.view) {
        if (grid.onAppsTab && host.view.subviews.lastObject != grid.view) [host.view bringSubviewToFront:grid.view];
        return grid;
    }
    if (grid) {
        LGDetachOverlay(grid);
        objc_setAssociatedObject(host, LGOverlayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // Child containment and search-bar changes can synchronously re-enter layout.
    if (LGForcingLayout) return nil;
    LGForcingLayout = YES;
    grid = [LGGridController new];
    [host addChildViewController:grid];
    grid.view.translatesAutoresizingMaskIntoConstraints = NO;
    [host.view addSubview:grid.view];
    // Cover the host view edge to edge: the native list may extend under the
    // translucent tab bar, and leaving that strip uncovered leaks the unmodified
    // rows through the glass. Content is inset by safeAreaInsets inside
    // LGGridController instead.
    [NSLayoutConstraint activateConstraints:@[
        [grid.view.leadingAnchor constraintEqualToAnchor:host.view.leadingAnchor],
        [grid.view.trailingAnchor constraintEqualToAnchor:host.view.trailingAnchor],
        [grid.view.topAnchor constraintEqualToAnchor:host.view.topAnchor],
        [grid.view.bottomAnchor constraintEqualToAnchor:host.view.bottomAnchor]
    ]];
    [grid didMoveToParentViewController:host];
    objc_setAssociatedObject(host, LGOverlayKey, grid, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [LGOverlays addObject:grid];
    dispatch_async(dispatch_get_main_queue(), ^{ LGCheckPluginRelease(); });
    // The overlay's own frames are only computed in viewDidLayoutSubviews. Mounting
    // from a timer callback does not schedule one before the frame is composited,
    // which left the first frame as an empty transparent overlay — the native list
    // showing straight through. Lay out synchronously while the host still has a
    // size; skip it during a layout callback, where it would recurse.
    if (!CGSizeEqualToSize(host.view.bounds.size, CGSizeZero)) [host.view layoutIfNeeded];
    LGForcingLayout = NO;
    // LC may still be loading its own list when the page first appears — the hook
    // fires earlier than the old timer did. Only a scan that came back empty is
    // worth repeating; reloading on every mount would make the icons blink.
    if (grid.entries.count == 0) {
        __weak LGGridController *weakGrid = grid;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakGrid refresh];
        });
    }
    LGLog([NSString stringWithFormat:@"Mounted on native app-list hosting controller after %.0f ms (safe.top=%.1f navBottom=%.1f)",
           (CFAbsoluteTimeGetCurrent() - LGStartTime) * 1000.0,
           host.view.safeAreaInsets.top, [grid lgTopInset]]);
    return grid;
}

// Both mounting paths must exclude SwiftUI sheets, even before their title is populated.
static BOOL LGIsAppListHost(UIViewController *vc) {
    if (!vc) return NO;
    const char *name = class_getName(vc.class);
    BOOL native = strstr(name, "LCAppListViewController") && LGNativeAppPageName(NSStringFromClass(vc.class));
    if (!native && !strstr(name, "HostingController")) return NO;
    UINavigationController *nav = vc.navigationController;
    if (!nav || nav.viewControllers.count != 1 || nav.topViewController != vc) return NO;
    BOOL selected = YES, presented = NO;
    for (UIViewController *child = vc; child; child = child.parentViewController) {
        if (child.presentingViewController || child.isBeingPresented) { presented = YES; break; }
        UIViewController *parent = child.parentViewController;
        if ([parent isKindOfClass:UITabBarController.class] &&
            ((UITabBarController *)parent).selectedViewController != child) { selected = NO; break; }
    }
    if (native) return selected && !presented;
    NSString *title = vc.navigationItem.title ?: nav.navigationBar.topItem.title;
    if (!title.length && !objc_getAssociatedObject(vc, LGOverlayKey)) {
        NSString *tab = vc.tabBarController.selectedViewController.tabBarItem.title;
        NSString *apps = [LGGet(NSUserDefaults.class, @"lcMainBundle") localizedStringForKey:@"lc.tabView.apps" value:@"" table:nil];
        if (!tab.length || ![tab isEqual:apps]) return NO;
    }
    return LGMatchesAppPage(title, LGTitle(), presented, selected);
}

// Some SwiftUI releases resolve the picker lazily. Only redirect LC's own
// custom sort sheet, never unrelated alerts, settings screens or other windows.
static void LGRedirectSortSheet(LGGridController *grid) {
    if (!grid.onAppsTab || grid.draggingCell || !grid.parentViewController) return;
    UIViewController *sheet = grid.parentViewController.presentedViewController ?: grid.navigationController.presentedViewController;
    if (!sheet) sheet = grid.viewIfLoaded.window.rootViewController.presentedViewController;
    if (!sheet || grid.hasNativeGrid ||
        sheet.isBeingDismissed || sheet.presentedViewController ||
        [sheet isKindOfClass:UIAlertController.class] || [sheet isKindOfClass:LGGridController.class]) return;
    UIWindow *window = sheet.viewIfLoaded.window;
    if (!window || (grid.viewIfLoaded.window && window.windowScene != grid.view.window.windowScene)) return;
    LGGridController *active = grid.activeEditor;
    if (active) {
        if (active.parentViewController == sheet && sheet.view.subviews.lastObject != active.view)
            [sheet.view bringSubviewToFront:active.view];
        return;
    }
    NSString *localized = LGSortLabel(@"custom");
    BOOL custom = [[LGSortStore() stringForKey:@"LCAppSortType"] isEqual:@"custom"];
    NSMutableArray *stack = [NSMutableArray arrayWithObject:sheet];
    BOOL matches = NO;
    while (stack.count && !matches) {
        UIViewController *child = stack.lastObject;
        [stack removeLastObject];
        BOOL nav = [child isKindOfClass:UINavigationController.class];
        UINavigationItem *item = nav ? ((UINavigationController *)child).navigationBar.topItem : child.navigationItem;
        BOOL controls = item.leftBarButtonItems.count && item.rightBarButtonItems.count;
        matches = LGCustomSortSheet(NSStringFromClass(child.class), item.title ?: child.title,
                                    localized, custom, controls, nav);
        [stack addObjectsFromArray:child.childViewControllers];
    }
    // SwiftUI can render the navigation title in a bar without exposing its
    // navigation controller or the cancel/done actions to the hosting controller.
    if (!matches && custom) {
        NSString *resetTip = LGSortLabel(@"customSortResetTip");
        [stack removeAllObjects];
        [stack addObject:sheet.view];
        while (stack.count && !matches) {
            UIView *v = stack.lastObject;
            [stack removeLastObject];
            if (v.hidden || v.alpha < 0.01) continue;
            if (resetTip.length && [v.accessibilityLabel isEqual:resetTip]) {
                matches = YES;
            } else if ([v isKindOfClass:UINavigationBar.class]) {
                UINavigationBar *bar = (UINavigationBar *)v;
                matches = LGCustomSortTitle(bar.topItem.title, localized);
            } else if ([v isKindOfClass:UILabel.class] && LGCustomSortTitle(((UILabel *)v).text, localized)) {
                for (UIView *p = v.superview; p; p = p.superview)
                    if ([p isKindOfClass:UINavigationBar.class]) { matches = YES; break; }
            }
            [stack addObjectsFromArray:v.subviews];
        }
    }
    if (!matches) return;
    // Keep SwiftUI's sheet lifecycle and replace its visible contents in place.
    static char mounting;
    if (objc_getAssociatedObject(sheet, &mounting)) return;
    objc_setAssociatedObject(sheet, &mounting, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    LGGridController *editor = [grid makeLayoutEditor];
    sheet.modalInPresentation = YES;
    [sheet addChildViewController:editor];
    editor.view.frame = sheet.view.bounds;
    editor.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [sheet.view addSubview:editor.view];
    [editor didMoveToParentViewController:sheet];
    [editor.view setNeedsLayout];
}

static void LGTick(void) {
    // The tab bar controller class may not exist yet during the dyld constructor.
    if (!LGTabHookInstalled) LGInstallTabSwitchHook();
    // Inactive is normal during the launch animation; only skip when backgrounded.
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateBackground) return;
    NSHashTable *active = [NSHashTable weakObjectsHashTable];
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState == UISceneActivationStateUnattached || scene.activationState == UISceneActivationStateBackground) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.hidden || window.alpha == 0 || window.windowLevel != UIWindowLevelNormal) continue;
            UIViewController *host = LGFindList(window.rootViewController);
            if (!host) continue;
            LGGridController *grid = objc_getAssociatedObject(host, LGOverlayKey);
            if (grid && grid.view.superview != host.view) {
                // SwiftUI rebuilt the page view under us; drop the stale overlay so
                // it is mounted fresh below instead of silently doing nothing.
                LGDetachOverlay(grid);
                objc_setAssociatedObject(host, LGOverlayKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                grid = nil;
            }
            if (grid) {
                // SwiftUI re-inserts its own content when a tab comes back; without
                // this the native list paints above our overlay until the next tick.
                if (host.view.subviews.lastObject != grid.view) [host.view bringSubviewToFront:grid.view];
                [active addObject:grid];
                continue;
            }
            grid = LGMountOverlay(host);
            if (grid) [active addObject:grid];
        }
    }
    if (LGPendingReleaseTag) LGPresentPendingRelease();
    // Snapshot enumeration: grid state changes during the loop (tab visibility,
    // layout) must not mutate the hash table mid-enumeration.
    for (LGGridController *grid in LGOverlays.allObjects) {
        // Independent of `active`: when SwiftUI swaps tab containers the host page can
        // drop out of the window entirely, and this is the only thing that brings the
        // overlay back when the Apps tab returns.
        [grid lgUpdateTabVisibility];
        if (grid.onAppsTab && grid.viewIfLoaded.window) [grid lgSyncExternalImport];
        LGRedirectSortSheet(grid);
        // Never hide the overlay while the host page is off-screen (tab switch,
        // pushed sheet): the view is simply not visible then, and hiding it makes
        // the native list flash for up to one tick when the user comes back.
        if ([active containsObject:grid]) {
            if (grid.wasAway) {
                grid.wasAway = NO;
                if (!LGSourceManager.shared.isCurrentSourceList) [LGSourceManager.shared refresh];
                // One missed tick is normal while SwiftUI swaps its hierarchy; only a
                // real absence is worth a rescan. Without this guard the list reloaded
                // and logged "Loaded N app(s)" several times a second.
                if (grid.awaySince > 0 && CFAbsoluteTimeGetCurrent() - grid.awaySince > 0.4) grid.needsReturnRefresh = YES;
                grid.awaySince = 0;
            }
            [grid lgSyncLayout];
        } else if (!grid.wasAway) {
            grid.wasAway = YES;
            grid.awaySince = CFAbsoluteTimeGetCurrent();
        }
    }
}

#pragma mark - Appearance hooks (system level)

// Cold start used to depend on the 16ms timer, so the host page could be
// composited once with the native list before the overlay landed. These two UIKit
// callbacks both run inside the pass that produces that frame: viewWillAppear:
// precedes the first layout, and viewDidLayoutSubviews: happens while the frame is
// being laid out. Mounting there makes the overlay part of the frame that gets
// drawn instead of the frame after it.
@interface UIViewController (LCGridEarlyMount)
- (void)lg_earlyViewWillAppear:(BOOL)animated;
- (void)lg_earlyViewDidLayoutSubviews;
@end

@implementation UIViewController (LCGridEarlyMount)
- (void)lg_earlyViewWillAppear:(BOOL)animated {
    if (strstr(class_getName(self.class), "HostingController") && [NSStringFromClass(self.class) containsString:@"LCSourcesView"])
        [LGSourceManager.shared nativeSourcesAppeared:self];
    [self lg_earlyViewWillAppear:animated];   // original IMP after the exchange
    if (!LGForcingLayout && LGIsAppListHost(self)) LGMountOverlay(self);
}
- (void)lg_earlyViewDidLayoutSubviews {
    [self lg_earlyViewDidLayoutSubviews];
    if (self.presentingViewController && self.viewIfLoaded.window &&
        ([self isKindOfClass:UINavigationController.class] || strstr(class_getName(self.class), "HostingController"))) {
        for (LGGridController *grid in LGOverlays.allObjects) LGRedirectSortSheet(grid);
    }
    if (!LGForcingLayout && LGIsAppListHost(self)) LGMountOverlay(self);
}
@end

static BOOL LGWillAppearHooked = NO;
static BOOL LGDidLayoutHooked = NO;

static void LGInstallAppearanceHooks(void) {
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;
    Class cls = UIViewController.class;
    Method will = class_getInstanceMethod(cls, @selector(viewWillAppear:));
    Method mineWill = class_getInstanceMethod(cls, @selector(lg_earlyViewWillAppear:));
    Method layout = class_getInstanceMethod(cls, @selector(viewDidLayoutSubviews));
    Method mineLayout = class_getInstanceMethod(cls, @selector(lg_earlyViewDidLayoutSubviews));
    if (will && mineWill) {
        method_exchangeImplementations(will, mineWill);
        LGWillAppearHooked = YES;
    }
    // Never invent the method when the original is missing: the replacement calls
    // itself through that selector, so it would recurse forever.
    if (layout && mineLayout) {
        method_exchangeImplementations(layout, mineLayout);
        LGDidLayoutHooked = YES;
    }
    // Logging is deferred to the first main-queue turn: this runs inside a dyld
    // constructor, where file IO through NSFileManager is best left alone.
}

__attribute__((constructor)) static void LGInitialize(void) {
    @autoreleasepool {
        if (!LGHost()) return;
        Class helper = NSClassFromString(@"LCUITweakHelper");
        SEL registerPage = NSSelectorFromString(@"registerSettingsPage:");
        if ([helper respondsToSelector:registerPage]) {
            ((void (*)(id, SEL, id))objc_msgSend)(helper, registerPage, ^UIViewController *{
                return [LCPlusSettingsViewController new];
            });
        }
        // Everything the hooks touch must exist before the first UI callback, so it
        // is set up synchronously here rather than on the next main-queue turn.
        LGOverlays = [NSHashTable weakObjectsHashTable];
        LGStartTime = CFAbsoluteTimeGetCurrent();
        [NSUserDefaults.standardUserDefaults registerDefaults:@{LGColumns:@4, LGNames:@YES, LGCompactTop:@YES, LGIconScale:@1.0, LGAppearance:@0}];
        [NSUserDefaults.standardUserDefaults removeObjectForKey:LGNative];
        LGInstallAppearanceHooks();
        LGInstallTabSwitchHook();
        LGInstallNativeCustomizationHooks();
        dispatch_async(dispatch_get_main_queue(), ^{
            LGInstallImportObserver();
            LGInstallImportIconObserver();
            LGLog([NSString stringWithFormat:@"Host gate passed: LiveContainer %@ (>= 3.8.0); %@ loaded; hooks viewWillAppear=%d viewDidLayoutSubviews=%d",
                   LGDetectedVersion ?: @"?", LGLoadedName(), LGWillAppearHooked, LGDidLayoutHooked]);
            LGLog(LGNativeHooksInstalled ? @"Native customization hooks installed" : @"Native customization unavailable: LCAppInfo interface mismatch; grid only");
            // Polling is now only a safety net: the appearance hooks do the real
            // mount before the first frame. The tick still matters for pages that
            // never go through viewWillAppear (SwiftUI rebuilding the page under a
            // live overlay) and for keeping the badge state fresh.
            NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) {
                static NSUInteger idleTicks;
                BOOL visible = NO;
                for (LGGridController *grid in LGOverlays.allObjects) {
                    if (grid.onAppsTab && grid.viewIfLoaded.window && !grid.nativeMode) { visible = YES; break; }
                }
                if (visible || (++idleTicks % 3 == 0)) LGTick();
            }];
            timer.tolerance = 0.05;
            LGTick();
            // Short startup burst for pages that do not go through viewWillAppear
            // in time. Stop as soon as the overlay exists, and never run for more
            // than 1.2s.
            if (LGOverlays.count == 0) {
                [NSTimer scheduledTimerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *burstTimer) {
                    if (LGOverlays.count > 0 || CFAbsoluteTimeGetCurrent() - LGStartTime > 1.2) {
                        [burstTimer invalidate];
                        return;
                    }
                    LGTick();
                    if (LGOverlays.count > 0 || CFAbsoluteTimeGetCurrent() - LGStartTime > 1.2) {
                        [burstTimer invalidate];
                    }
                }];
            }
            [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
                for (LGGridController *grid in LGOverlays.allObjects) grid.needsReturnRefresh = YES;
            }];
            [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
                for (LGGridController *grid in LGOverlays.allObjects) grid.footerTapCount = 0;
                LGTick();
                LGCheckPluginRelease();
            }];
        });
    }
}

#pragma mark - Settings sheet implementation

@implementation LGGridSettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"网格设置";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;

    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    self.columns = [defaults integerForKey:LGColumns];
    self.showNames = [defaults boolForKey:LGNames];
    self.compactTop = [defaults boolForKey:LGCompactTop];
    self.iconScale = LGClampedIconScale([defaults doubleForKey:LGIconScale]);
    self.appearance = LGPreferredAppearance();
    self.allowNativeList = LGAllowNativeListEnabled();
    self.hasBackground = LGBackgroundExists();
    self.overrideUserInterfaceStyle = self.appearance;

    UIScrollView *scroll = [UIScrollView new];
    scroll.alwaysBounceVertical = YES;
    // This page is pushed inside LCPlus settings' navigation controller, so let
    // UIKit adjust the content for the navigation bar instead of covering it.
    scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:scroll];

    UIStackView *root = [UIStackView new];
    root.axis = UILayoutConstraintAxisVertical;
    root.spacing = 16;
    root.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:root];

    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [root.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:10],
        [root.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor constant:20],
        [root.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor constant:-20],
        [root.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-24],
        [root.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-40],
    ]];

    UISegmentedControl *columns = [[UISegmentedControl alloc] initWithItems:@[@"4 列", @"5 列"]];
    columns.selectedSegmentIndex = self.columns == 5 ? 1 : 0;
    [columns addTarget:self action:@selector(columnsChanged:) forControlEvents:UIControlEventValueChanged];
    [columns.widthAnchor constraintEqualToConstant:150].active = YES;
    [root addArrangedSubview:[self cardWithRows:@[[self rowWithTitle:@"列数" control:columns]]]];
    [root setCustomSpacing:6 afterView:root.arrangedSubviews.lastObject];

    self.iconScaleLabel = [UILabel new];
    self.iconScaleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    UISlider *size = [UISlider new];
    size.minimumValue = 0.75;
    size.maximumValue = 1.25;
    size.value = self.iconScale;
    size.accessibilityLabel = @"图标大小，中央为默认";
    [size addTarget:self action:@selector(iconScaleChanged:) forControlEvents:UIControlEventValueChanged];
    [self updateIconScaleLabel:size];
    [root addArrangedSubview:[self settingCardWithTitle:self.iconScaleLabel control:size]];

    UILabel *appearanceTitle = [UILabel new];
    appearanceTitle.text = @"外观";
    appearanceTitle.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    UISegmentedControl *appearance = [[UISegmentedControl alloc] initWithItems:@[@"跟随系统", @"浅色", @"深色"]];
    appearance.selectedSegmentIndex = self.appearance;
    appearance.accessibilityLabel = @"外观";
    [appearance addTarget:self action:@selector(appearanceChanged:) forControlEvents:UIControlEventValueChanged];
    [root addArrangedSubview:[self settingCardWithTitle:appearanceTitle control:appearance]];

    UILabel *sortHint = [UILabel new];
    sortHint.numberOfLines = 0;
    sortHint.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    sortHint.textColor = UIColor.secondaryLabelColor;
    sortHint.text = @"在应用页的排序菜单中选“自订”可整理网格。选择其他排序时会保留自订布局，随时可以切回。";
    [root setCustomSpacing:6 afterView:root.arrangedSubviews.lastObject];
    [root addArrangedSubview:sortHint];

    UISwitch *names = [UISwitch new];
    names.on = self.showNames;
    [names addTarget:self action:@selector(namesChanged:) forControlEvents:UIControlEventValueChanged];
    UISegmentedControl *spacing = [[UISegmentedControl alloc] initWithItems:@[@"紧凑", @"宽松"]];
    spacing.selectedSegmentIndex = self.compactTop ? 0 : 1;
    [spacing addTarget:self action:@selector(spacingChanged:) forControlEvents:UIControlEventValueChanged];
    [spacing.widthAnchor constraintEqualToConstant:150].active = YES;
    [root addArrangedSubview:[self cardWithRows:@[
        [self rowWithTitle:@"应用名称" control:names],
        [self separator],
        [self rowWithTitle:@"顶部间距" control:spacing],
    ]]];
    [root setCustomSpacing:6 afterView:root.arrangedSubviews.lastObject];

    UISwitch *nativeList = [UISwitch new];
    nativeList.on = self.allowNativeList;
    [nativeList addTarget:self action:@selector(nativeListChanged:) forControlEvents:UIControlEventValueChanged];
    [root addArrangedSubview:[self cardWithRows:@[
        [self rowWithTitle:@"允许切换到 LC 原生界面" control:nativeList],
    ]]];
    [root setCustomSpacing:6 afterView:root.arrangedSubviews.lastObject];
    self.backgroundChooseButton = [self pillButton:(self.hasBackground ? @"更换" : @"选择") action:@selector(chooseTapped)];
    self.backgroundRemoveButton = [self pillButton:@"移除" action:@selector(removeTapped)];
    self.backgroundRemoveButton.tintColor = UIColor.systemRedColor;
    UIStackView *buttons = [[UIStackView alloc] initWithArrangedSubviews:@[self.backgroundChooseButton, self.backgroundRemoveButton]];
    buttons.spacing = 8;
    [root addArrangedSubview:[self cardWithRows:@[[self rowWithTitle:@"背景图片" control:buttons]]]];
    [self updateBackgroundButtons];

    UIButton *log = [UIButton buttonWithType:UIButtonTypeSystem];
    [log setTitle:@"导出调试日志" forState:UIControlStateNormal];
    log.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    log.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    [log addTarget:self action:@selector(exportTapped) forControlEvents:UIControlEventTouchUpInside];
    UIView *logRow = [UIView new];
    log.translatesAutoresizingMaskIntoConstraints = NO;
    [logRow addSubview:log];
    [NSLayoutConstraint activateConstraints:@[
        [logRow.heightAnchor constraintEqualToConstant:52],
        [log.leadingAnchor constraintEqualToAnchor:logRow.leadingAnchor constant:16],
        [log.trailingAnchor constraintEqualToAnchor:logRow.trailingAnchor],
        [log.centerYAnchor constraintEqualToAnchor:logRow.centerYAnchor],
    ]];
    [root addArrangedSubview:logRow];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self updateBackgroundButtons];
}

- (void)columnsChanged:(UISegmentedControl *)control {
    NSInteger columns = control.selectedSegmentIndex == 0 ? 4 : 5;
    self.columns = columns;
    [NSUserDefaults.standardUserDefaults setInteger:columns forKey:LGColumns];
    LGNotifyPreferencesDidChange(@"columns");
}

- (void)namesChanged:(UISwitch *)control {
    self.showNames = control.isOn;
    [NSUserDefaults.standardUserDefaults setBool:control.isOn forKey:LGNames];
    LGNotifyPreferencesDidChange(@"names");
}

- (void)spacingChanged:(UISegmentedControl *)control {
    self.compactTop = control.selectedSegmentIndex == 0;
    [NSUserDefaults.standardUserDefaults setBool:self.compactTop forKey:LGCompactTop];
    LGNotifyPreferencesDidChange(@"spacing");
}

- (void)nativeListChanged:(UISwitch *)control {
    self.allowNativeList = control.isOn;
    [NSUserDefaults.standardUserDefaults setBool:control.isOn forKey:LGAllowNativeList];
    LGNotifyPreferencesDidChange(@"nativeList");
}

- (void)iconScaleChanged:(UISlider *)slider {
    CGFloat value = round(slider.value * 100) / 100;
    if (fabs(value - 1.0) <= 0.025) value = 1.0;  // easy to return to the center default
    slider.value = value;
    self.iconScale = value;
    [self updateIconScaleLabel:slider];
    [NSUserDefaults.standardUserDefaults setDouble:LGClampedIconScale(value) forKey:LGIconScale];
    LGNotifyPreferencesDidChange(@"iconScale");
}

- (void)appearanceChanged:(UISegmentedControl *)control {
    self.appearance = (UIUserInterfaceStyle)control.selectedSegmentIndex;
    self.overrideUserInterfaceStyle = self.appearance;
    [NSUserDefaults.standardUserDefaults setInteger:(NSInteger)self.appearance forKey:LGAppearance];
    LGNotifyPreferencesDidChange(@"appearance");
}

- (void)chooseTapped {
    if (self.presentedViewController) return;
    LGPresentImagePicker(self);
}

- (void)picker:(PHPickerViewController *)picker didFinishPicking:(NSArray<PHPickerResult *> *)results {
    __weak typeof(self) weakSelf = self;
    LGLoadPickedImage(picker, results, ^(UIImage *image, NSString *error) {
        __strong typeof(weakSelf) host = weakSelf;
        if (!host) return;
        if (error) [host showAlertWithTitle:@"无法读取图片" message:error];
        else if (LGSaveBackgroundImage(image)) {
            [host updateBackgroundButtons];
            LGNotifyPreferencesDidChange(@"background");
        } else [host showAlertWithTitle:@"背景图片保存失败" message:@"请重试，或确认设备有足够空间。"];
    });
}

- (void)removeTapped {
    if (!LGBackgroundExists()) {
        [self updateBackgroundButtons];
        return;
    }
    [[NSFileManager defaultManager] removeItemAtPath:LGBackgroundPath() error:nil];
    [self updateBackgroundButtons];
    LGNotifyPreferencesDidChange(@"background");
}

- (void)updateBackgroundButtons {
    self.hasBackground = LGBackgroundExists();
    if (self.backgroundChooseButton) {
        UIButtonConfiguration *config = self.backgroundChooseButton.configuration;
        if (config) {
            config.title = self.hasBackground ? @"更换" : @"选择";
            self.backgroundChooseButton.configuration = config;
        }
    }
    self.backgroundRemoveButton.hidden = !self.hasBackground;
}

- (void)exportTapped {
    if (![[NSFileManager defaultManager] fileExistsAtPath:LGLogPath()]) {
        [self showAlertWithTitle:@"还没有日志文件" message:@"插件可能尚未被加载，或本次还没有产生日志。"];
        return;
    }
    NSURL *url = [NSURL fileURLWithPath:LGLogPath()];
    UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
    share.popoverPresentationController.sourceView = self.view;
    share.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:share animated:YES completion:nil];
}

- (void)showAlertWithTitle:(NSString *)title message:(NSString *)message {
    if (self.presentedViewController) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)updateIconScaleLabel:(UISlider *)slider {
    NSInteger percent = lround(slider.value * 100);
    self.iconScaleLabel.text = [NSString stringWithFormat:@"图标大小 · %ld%%%@", (long)percent, percent == 100 ? @"（默认）" : @""];
    slider.accessibilityValue = [NSString stringWithFormat:@"%ld%%", (long)percent];
}

- (UIView *)rowWithTitle:(NSString *)title control:(UIView *)control {
    UIView *row = [UIView new];
    UILabel *label = [UILabel new];
    label.text = title;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    label.adjustsFontForContentSizeCategory = YES;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    control.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:label];
    [row addSubview:control];
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:52],
        [label.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [label.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [label.trailingAnchor constraintLessThanOrEqualToAnchor:control.leadingAnchor constant:-12],
        [control.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [control.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [control.topAnchor constraintGreaterThanOrEqualToAnchor:row.topAnchor constant:8],
        [control.bottomAnchor constraintLessThanOrEqualToAnchor:row.bottomAnchor constant:-8],
    ]];
    return row;
}

- (UIView *)cardWithRows:(NSArray<UIView *> *)rows {
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:rows];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *card = [UIView new];
    card.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    card.layer.cornerRadius = 14;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    [card addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:card.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor],
    ]];
    return card;
}

- (UIView *)separator {
    UIView *line = [UIView new];
    line.backgroundColor = UIColor.separatorColor;
    [line.heightAnchor constraintEqualToConstant:0.5].active = YES;
    return line;
}

- (UIButton *)pillButton:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *config = [UIButtonConfiguration grayButtonConfiguration];
    config.title = title;
    config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    config.contentInsets = NSDirectionalEdgeInsetsMake(6, 14, 6, 14);
    button.configuration = config;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return button;
}

- (UIView *)settingCardWithTitle:(UIView *)title control:(UIControl *)control {
    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[title, control]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    stack.layoutMarginsRelativeArrangement = YES;
    stack.layoutMargins = UIEdgeInsetsMake(12, 16, 12, 16);
    [control.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
    return [self cardWithRows:@[stack]];
}

@end


// Only plugin-owned data. Keep LiveContainer preferences, app bundles, data,
// source URLs, active downloads and the shared system URL cache untouched.
static void LGResetGridDefaults(NSUserDefaults *defaults, BOOL reset) {
    [defaults removeObjectForKey:LGTitleX];
    [defaults removeObjectForKey:LGTitleFont];
    if (!reset) return;
    for (NSString *key in @[LGLastCheck, LGNative, LGFollowSort, LGManualPinned, LGManualOrigin, LGLastAutomatic, @"LCGridLayout.installAsNew"])
        [defaults removeObjectForKey:key];
    for (NSString *key in LGGridPreferenceKeys()) [defaults removeObjectForKey:key];
}

static BOOL LGRemovePluginItem(NSURL *url) {
    if (!url.isFileURL) return NO;
    NSError *error = nil;
    if ([NSFileManager.defaultManager removeItemAtURL:url error:&error]) return YES;
    return [error.domain isEqual:NSCocoaErrorDomain] && error.code == NSFileNoSuchFileError;
}

static BOOL LGClearGridFiles(NSURL *cache, NSURL *support, BOOL reset) {
    BOOL ok = LGRemovePluginItem([cache URLByAppendingPathComponent:@"LCGridLayout/RenderedIcons-v1"]);
    if (reset) {
        if (!LGRemovePluginItem([support URLByAppendingPathComponent:@"LCGridLayout/Icons"])) ok = NO;
        if (!LGRemovePluginItem([support URLByAppendingPathComponent:@"LCGridLayout/background.jpg"])) ok = NO;
    }
    return ok;
}

void LGClearPluginStorage(BOOL reset, void (^completion)(BOOL)) {
    if (!LGHost()) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(YES); });
        return;
    }
    if (reset) LGPendingReleaseTag = nil;
    LGResetGridDefaults(NSUserDefaults.standardUserDefaults, reset);
    LGRunningGuestDisplayCacheInvalidate();
    [LGNativeIcons removeAllObjects];
    [LGSourceIcons() removeAllObjects];
    if (reset) {
        LGSessionSpaceID = nil;
        LGSessionNativeMode = NO;
        [LCPlus setHiddenAppsUnlocked:NO];
    }
    for (LGGridController *grid in LGOverlays.allObjects) {
        [grid.iconQueue removeAllObjects];
        [grid.failedIcons removeAllObjects];
        [grid.pendingIcons removeAllObjects];
        grid.folderHomeImages = nil;
        grid.lgCachedRunningUUIDs = nil;
        if (reset) {
            [grid.unlockContext invalidate];
            grid.unlockContext = nil;
            [grid finishSpaceDragCancelled:YES];
            if (grid.arranging) [grid setEditingGrid:NO];
            [grid dismissFolderCard];
            grid.openFolderID = nil;
            grid.search.text = @"";
            grid.lastManualPage = nil;
            grid.currentSpaceID = LGHomeSpace;
            [grid.spaceOffsets removeAllObjects];
        }
    }
    LGRenderedIconCache *cache = LGRenderedIconCache.shared;
    dispatch_async(cache.ioQueue, ^{
        [cache.memory removeAllObjects];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *caches = [fm URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
        NSURL *support = [fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
        BOOL ok = LGClearGridFiles(caches, support, reset);
        dispatch_async(LGLogQueue(), ^{
            BOOL logOK = LGRemovePluginItem([NSURL fileURLWithPath:LGLogPath()]);
            dispatch_async(dispatch_get_main_queue(), ^{
                for (LGGridController *grid in LGOverlays.allObjects) {
                    if (reset) {
                        [grid loadBackground];
                        [grid applyAppearance];
                        [grid showGrid];
                        [grid updateIconLayout];
                        [grid.view setNeedsLayout];
                    } else {
                        [grid refreshVisibleIcons];
                    }
                }
                completion(ok && logOK);
            });
        });
    });
}

BOOL LGPreferencesUIAvailable(void) {
    return LGHost();
}

UIViewController *LGCreateGridSettingsViewController(void) {
    return [LGGridSettingsViewController new];
}
