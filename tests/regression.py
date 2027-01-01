#!/usr/bin/env python3
"""macOS 回归测试。传入 LCPlus 源码目录。仅对可信的本地副本运行。
从当前工作树截取 Foundation 逻辑，以替身提供进度条。不会加载插件或访问真实应用数据。
退出码 1 表示有不符合预期的结果，2 表示脚本与源码结构不兼容或编译失败。
"""
import pathlib
import plistlib
import subprocess
import sys
import tempfile

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
core = (root / "LCPlus.m").read_text(encoding="utf-8")
grid = core


def extract(start, end, grid=grid):
    try:
        pos = grid.index(start)
        return grid[pos:grid.index(end, pos + len(start))]
    except ValueError:
        raise SystemExit(2) from None


config = extract("static NSString *const LCPlusConfigDidChangeNotification", "static id LGGet(id object, NSString *selector);", core) + r"""
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <errno.h>
#import "LCAppMetadata.h"
#import "LCAppLaunch.h"
#import "Grid/LGSourceManager.h"
#include <unistd.h>
static NSString *testFile;
@interface TestHostBundle : NSObject
@property(copy) NSDictionary *infoDictionary;
@end
@implementation TestHostBundle
@end
@interface FakeDefaults : NSObject
@property(strong) NSMutableDictionary *values;
@end
@implementation FakeDefaults
- (NSInteger)integerForKey:(NSString *)key { return [self.values[key] integerValue]; }
- (NSDictionary *)dictionaryRepresentation { return self.values.copy; }
- (void)removeObjectForKey:(NSString *)key { [self.values removeObjectForKey:key]; }
- (void)setObject:(id)value forKey:(NSString *)key { self.values[key] = value; }
- (id)objectForKey:(NSString *)key { return self.values[key]; }
@end
static FakeDefaults *store;
static NSArray<NSUserDefaults *> *LCPersistentDefaultsStores(void) { return store ? @[(id)store] : @[]; }
static NSString *LCSharedConfigPath(void) { return testFile; }
static NSString *LCSharedConfigLegacyPath(void) { return [testFile stringByAppendingString:@".old"]; }
static void LCEnsureSharedConfigDirectory(void) {}
""" + extract("static NSRecursiveLock *LCSharedConfigLock(", "static BOOL LCSharedPreferMultitaskFullscreen(",core)

program = r"""
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
""" + extract('static CGPoint LCBeadDragCenter(', '@interface LCPlusBeadView') + extract('static CGRect LCDrawerFrame(', '@implementation LCPlusOverlayController {') + extract('static BOOL LGKeepPage(', 'static CGFloat LGIconSide(') + config + extract('static NSString *const LGColumns', 'static CFTimeInterval LGStartTime') + extract('static void LGResetGridDefaults(', 'void LGClearPluginStorage(') + extract('static id LCPreferenceValueWithLegacyKey(', 'static NSDictionary<NSString *, NSNumber *> *LCSharedFolderNumberMap',core) + '\n' + extract(
    'static NSSet *LGReferencedIcons(NSDictionary *customizations) {', 'static void LGPruneOrphanedCustomizations(') + extract(
    '@interface LGEntry :', 'static NSUserDefaults *LGHostPreferences(') + extract(
    'static NSURL *LGIconURLUnderSupport(NSURL *support, id filename) {', 'static NSURL *LGCustomIconURL(') + extract(
    'static BOOL LGBackupFilesValid(', '- (NSDictionary *)backupPayload {') + extract(
    'static BOOL LGValidCustomName(id name) {', 'static NSDictionary *LGNativeCustomization(') + extract(
    'static NSSet<NSString *> *LCSharedHiddenFoldersSet(', '// 多任务模式下是否隐藏',core) + r"""
@interface LCPlusAppInfo : NSObject
@property(copy) NSString *folderName, *dataUUID, *name, *bundleIdentifier;
@property(strong) NSURL *bundleURL;
@property(strong) id icon;
@property BOOL isJITEnabled;
@property BOOL singleGuestActive;
@property(copy) NSString *gridKey;
@property BOOL lcHidden;
@end
@implementation LCPlusAppInfo
@end
""" + extract('static NSArray *LCSidebarGroups(', '// MARK: - 单任务悬浮微珠视图') + extract('static NSArray *LCBlockingSections(', '@interface LCPlusBlockedAppsViewController',core) + extract(
    'static BOOL LGIconRequestMatches(', '\n}',grid) + '\n}\n' + extract(
    'static BOOL LGVersionAtLeast(NSString *version, NSString *minimum) {', 'static BOOL LGHost(void) {') + extract(
    'static BOOL LCSupportedHostVersion(NSBundle *bundle) {','__attribute__((constructor)) static void LCPlusInit') + extract(
    'typedef NS_ENUM(NSInteger, LGImportState)', 'static NSString *LGTitle(void);') + extract(
    'static NSArray<NSString *> *LGAutomaticSortModes(void) {', 'static NSDictionary *LGSortPreferences(') + extract(
    'static NSUInteger LGSpaceIndex(', 'static NSUInteger LGCountHidden') + extract(
    'static void LGDeclaredIconPaths(', 'static NSURL *LGImportPNG(') + extract(
    'static BOOL LGSourceHasUpdateForEntry(', '#pragma mark - Final rendered icon cache') + r"""
""" + extract('static NSUInteger LGNextTapCount(', 'static UIUserInterfaceStyle LGPreferredAppearance(') + r"""
typedef NSString UIImage;
@interface ImageSlot : NSObject
@property(strong) UIImage *image;
@end
@implementation ImageSlot
@end
@interface DragImages : NSObject
@property(strong) ImageSlot *icon;
@property(copy) NSString *displayedIconKey, *requestedIconKey;
@property(copy) NSArray<NSString *> *miniKeys;
@property(copy) NSArray<ImageSlot *> *miniViews;
@end
@implementation DragImages
- (void)lgShowIcon:(UIImage *)image animated:(BOOL)animated { self.icon.image = image; }
""" + extract('- (void)keepImagesIn:', '- (void)closeTapped {') + r"""
@end
#import <objc/runtime.h>
static __weak NSProgress *LGImportProgress;
static NSTimer *LGImportTimer;
static double testTime;
#define CACurrentMediaTime() testTime
static BOOL LGSessionHiddenUnlocked;
typedef NSObject UIButton;
typedef NSObject UIAccessibilityCustomAction;
static void LGInteractionFeedback(id view) {}
static void LGLog(NSString *text) {}
@interface Visibility : NSObject
@property BOOL unlockContext, presentedViewController, onAppsTab, nativeMode, draggingCell;
@property NSUInteger footerTapCount, attempts;
@property double lastFooterTap;
@property(strong) id view;
@end
@implementation Visibility
- (void)setHiddenUnlocked:(BOOL)value { LGSessionHiddenUnlocked = value; }
- (void)requestHiddenUnlock { self.attempts++; }
""" + extract('- (void)footerTapped:', '- (void)requestHiddenUnlock {') + r"""
@end
@interface UIProgressView : NSObject
@property(getter=isHidden) BOOL hidden;
@property (weak) id window;
@property float progress;
@property CGFloat alpha;
@end
@implementation UIProgressView
@end
@interface Panel : NSObject
@property(strong) Panel *installRing;
@property float value;
@property(weak) UIProgressView *mutedInstallBar;
@property CGFloat installBarAlpha;
@property BOOL nativeMode;
@property(strong) UIProgressView *bar;
@property BOOL sawNativeInstallProgress;
@property NSInteger installProgressTicks;
@property CFTimeInterval installStartTime, installLastChange;
@property float installLastProgress;
@property BOOL reportedError;
@property BOOL endedObservation;
@end
@implementation Panel
- (instancetype)initWithFrame:(CGRect)frame { return [super init]; }
- (UIProgressView *)lgAppInstallBar { return self.bar; }
- (void)lgStopNativeInstallMonitoring {}
- (void)lgProbeImportAtProgress:(float)value {}
- (void)showInstallError:(NSString *)message { self.reportedError = YES; }
- (void)lgEndProgressObservation { self.endedObservation = YES; self.installRing = nil; }
- (void)setProgress:(float)f { self.value = f; }
- (void)removeFromSuperview {}
""" + extract('- (void)lgMuteInstallBar:(UIProgressView *)bar {', '- (void)lgEndProgressObservation {') + r"""
@end
@interface LGGridController : Panel
@property BOOL savedRightItems, onAppsTab, layoutEditor, installTarget, importWasHidden, importEnded, needsReturnRefresh, arranging, draggingCell, installProgressTimer;
@property(strong) LGEntry *pendingInstall;
@property(strong) id pendingPage, installIconKey, importIcon, importBundleID;
@property NSInteger importProbe, probes;
@property NSUInteger subviewsAdded, iconRefreshes;
@property(copy) NSString *iconRenderingContext, *lastIconContext;
@property(strong) NSMutableArray *iconQueue, *pendingIcons;
@property float importLastValue;
@property double importLastChange, headerHoldUntil;
@property(strong) UIProgressView *importSource;
@end
@implementation LGGridController
- (void)refreshVisibleIcons { self.iconRefreshes++; }
""" + extract("- (void)syncIconAppearance {", "- (BOOL)hasVisibleIconRequest:") + extract("- (BOOL)lgHoldHeader {", "- (CGFloat)lgTopInset {") + r"""
- (id)window { return self; }
- (id)collection { return self; }
- (void)lgRefreshVisibleUpdates {}
- (void)lgReadImportMetadata { self.probes++; }
- (void)lgAddPendingApp:(id)app { self.subviewsAdded++; self.pendingInstall = [LGEntry new]; }
- (BOOL)showing { return self.installRing != nil && self.pendingInstall != nil; }
#define LGInstallRing Panel
- (LGGridController *)viewIfLoaded { return self; }
""" + extract("- (void)lgClearInstallPreview {", "- (void)lgSyncExternalImport") + r"""
@end
""" + extract("static NSHashTable<LGGridController *> *LGOverlays;", "static char LCClosingSnapshot;") + extract("static void LGObserveImport(NSProgress *progress) {", "static void LGInstallImportIconObserver(") + r"""
#undef CACurrentMediaTime
@interface UIApplication : NSObject
@property BOOL supportsMultipleScenes;
+ (instancetype)sharedApplication;
@end
@implementation UIApplication
+ (instancetype)sharedApplication { static UIApplication *app; return app ?: (app = [self new]); }
@end
static FakeDefaults *windowPrefs;
static id LGGet(id obj, NSString *key) {
    return obj == NSUserDefaults.class && [key isEqual:@"lcSharedDefaults"] ? windowPrefs : nil;
}
""" + extract("static BOOL LCUsesNativeWindows(void) {", "@implementation LCPlus\n") + r"""
static int checks, failures;
static void check(BOOL ok, NSString *name) {
    checks++;
    if (!ok) {
        failures++;
        fprintf(stderr, "FAIL  %s\n", name.UTF8String);
    }
}
int main(int argc, const char **argv) {
    @autoreleasepool {
        testFile = [NSString stringWithUTF8String:argv[1]];
        if (argc == 3) {
            NSString *name = [NSString stringWithUTF8String:argv[2]];
            for (int i=0;i<10;i++) {
                if (!LCCommitConfig(NO, ^(NSMutableDictionary *config) {
                    LCUpdateFolder(config, @"parallel", name, @(i), NO);
                })) return 2;
            }
            return 0;
        }
        LGInstallImportObserver();
        LGOverlays = [NSHashTable weakObjectsHashTable];
        LGGridController *grid = [LGGridController new];
        grid.onAppsTab = YES;
        [LGOverlays addObject:grid];
        NSProgress *otherProgress = [NSProgress discreteProgressWithTotalUnitCount:100];
        [otherProgress addChild:[NSProgress discreteProgressWithTotalUnitCount:100] withPendingUnitCount:20];
        [LGImportTimer fire];
        check(!LGImportTimer && !grid.showing, @"普通子任务不触发安装");
        NSProgress *installRoot = [NSProgress discreteProgressWithTotalUnitCount:100];
        NSProgress *unzip = [NSProgress discreteProgressWithTotalUnitCount:100];
        [installRoot addChild:unzip withPendingUnitCount:80];
        unzip.completedUnitCount = 50;
        [LGImportTimer fire];
        check(grid.showing && grid.installRing.value == .4f, @"无原生进度条时解压过半显示 40%");
        grid.bar = [UIProgressView new]; grid.bar.progress = .4;
        [LGImportTimer fire];
        check(grid.probes == 1, @"进度跳跃合并读取，同一阶段不重复扫描");
        grid.bar.window = grid; [LGImportTimer fire];
        check(grid.showing && grid.subviewsAdded == 1, @"LC 安装条挂载后网格不重复绘制");
        grid.bar = [UIProgressView new]; grid.bar.alpha = 1; grid.bar.progress = .4; [LGImportTimer fire];
        check(grid.subviewsAdded == 1 && grid.installRing.value == .4f && grid.bar.alpha == 0, @"导航栏重建后仍只显示一个图标圆环");
        grid.onAppsTab = NO;
        testTime = 3; [LGImportTimer fire];
        grid.onAppsTab = YES;
        unzip.completedUnitCount = 100; [LGImportTimer fire];
        check(grid.showing && grid.installRing.value == .8f, @"切换标签后恢复到解压完成进度");
        check(grid.importProbe == 5, @"解压完成时触发原生图标读取");
        NSProgress *sign = [NSProgress discreteProgressWithTotalUnitCount:10];
        [installRoot addChild:sign withPendingUnitCount:20];
        sign.completedUnitCount = 10; [LGImportTimer fire];
        check(grid.showing && grid.installRing.value == 1, @"真实签名子进度叠加至 100%");
        check([grid lgHoldHeader], @"签名完成时保持顶部位置");
        grid.importBundleID = @"previous";
        grid.importIcon = @"preview";
        testTime = 4; [LGImportTimer fire];
        check(!grid.importBundleID && !grid.importIcon && !grid.importProbe, @"安装结束后清除前一个包的预览状态");
        check(!grid.showing && !LGImportTimer && grid.needsReturnRefresh, @"完成后停表并请求刷新");
        testTime = 4.2;
        check(LGStableGridTop(98,102,YES,[grid lgHoldHeader]) == 98 &&
              LGStableGridTop(98,45,NO,[grid lgHoldHeader]) == 45, @"工具栏回切不下移，旋转仍适配");
        testTime = 4.6;
        grid.savedRightItems = YES; check([grid lgHoldHeader], @"整理期间保持顶部位置"); grid.savedRightItems = NO;
        LGGridController *returnGrid = [LGGridController new];
        returnGrid.iconRenderingContext = @"dark";
        [returnGrid syncIconAppearance];
        returnGrid.iconRenderingContext = nil;
        [returnGrid syncIconAppearance];
        check(returnGrid.iconRefreshes == 1, @"暂时脱离窗口不刷新图标");
        returnGrid.iconRenderingContext = @"dark";
        [returnGrid syncIconAppearance]; [returnGrid syncIconAppearance];
        check(returnGrid.iconRefreshes == 2, @"以相同外观重新挂载时只补一次可见图标");
        returnGrid.headerHoldUntil = testTime + 0.4;
        check(LGStableGridTop(98,77,YES,[returnGrid lgHoldHeader]) == 98 &&
              LGStableGridTop(98,59,NO,[returnGrid lgHoldHeader]) == 59, @"启动过渡保持顶部高度，旋转后按新尺寸测量");
        check(![grid lgHoldHeader], @"安装结束后恢复导航栏测量");
        grid.bar.alpha = 0.75;
        grid.installProgressTimer = YES;
        grid.installTarget = YES;
        NSProgress *sourceInstall = [NSProgress discreteProgressWithTotalUnitCount:100];
        LGObserveImport(sourceInstall);
        check([grid lgHoldHeader], @"应用源交接 LC 后同样保持顶部位置");
        check(!grid.showing && grid.bar.alpha == 0 && !grid.bar.hidden && grid.bar.progress == .4f, @"图标安装隐藏顶部线条且保留真实进度");
        UIProgressView *oldBar = grid.bar;
        grid.bar = [UIProgressView new]; grid.bar.alpha = 1; grid.bar.progress = .96;
        [LGImportTimer fire];
        check(oldBar.alpha == .75 && grid.bar.alpha == 0, @"导航栏重建时还原旧条并隐藏新条");
        grid.installProgressTimer = NO;
        grid.installTarget = NO;
        [LGImportTimer fire];
        check(!grid.showing && grid.bar.alpha == 0, @"圆环先结束时不补显顶部进度");
        grid.bar.hidden = YES;
        [sourceInstall cancel]; [LGImportTimer fire];
        check(grid.bar.alpha == 1 && !grid.showing, @"宿主隐藏进度后恢复透明度");
        NSProgress *cancel = [NSProgress discreteProgressWithTotalUnitCount:100];
        LGObserveImport(cancel);
        [cancel cancel]; [LGImportTimer fire];
        check(!LGImportTimer && !grid.showing, @"取消立即收起");
        LGObserveImport(otherProgress);
        testTime = 125; [LGImportTimer fire];
        check(!LGImportTimer && !grid.showing, @"进度停滞自动退出");
        testTime = 0;
        check([LGBuildNumber(@{@"buildNumber":NSNull.null, @"buildVersion":@"17"}) isEqual:@"17"], @"构建号为空时回退");
        windowPrefs = [FakeDefaults new];
        windowPrefs.values = [@{@"LCMultitaskMode":@1} mutableCopy];
        check(!LCUsesNativeWindows(), @"不支持多窗口时忽略原生模式残留值");
        UIApplication.sharedApplication.supportsMultipleScenes = YES;
        check(LCUsesNativeWindows(), @"iPad 原生窗口禁用侧边栏");
        windowPrefs.values[@"LCMultitaskMode"] = @0;
        check(!LCUsesNativeWindows(), @"切回虚拟窗口恢复侧边栏");
        windowPrefs = nil;
        check(!LCUsesNativeWindows(), @"旧版缺少共享设置时沿用虚拟窗口");
        CGSize screen = CGSizeMake(390,844);
        CGPoint beadOrigin = CGPointMake(375,350), finger = CGPointMake(354,392);
        check(CGPointEqualToPoint(LCBeadDragCenter(beadOrigin,finger,finger,screen),beadOrigin), @"偏离中心长按时边框不跳到手指位置");
        check(CGPointEqualToPoint(LCBeadDragCenter(beadOrigin,finger,CGPointMake(254,400),screen),CGPointMake(275,358)),
              @"拖动使用触点相对位移");
        check(CGPointEqualToPoint(LCBeadDragCenter(beadOrigin,finger,CGPointMake(-55,980),screen),CGPointMake(15,823)) &&
              CGPointEqualToPoint(LCBeadDragCenter(CGPointMake(15,300),CGPointMake(20,300),CGPointMake(410,0),screen),CGPointMake(375,21)),
              @"左右换边及上下边界限制");
        CGFloat edgeY = LCEdgeOriginRatio(448, 28, 844);
        check(fabs(CGRectGetMidY(LCDrawerFrame(screen,47,34,edgeY*844,YES))-420)<.01 &&
              fabs(CGRectGetMidY(LCDrawerFrame(screen,47,34,edgeY*844,NO))-420)<.01, @"两侧按触点起始高度居中，忽略斜滑偏移");
        check(LCEdgeOriginRatio(-1,0,100)==0 && LCEdgeOriginRatio(202,0,100)==1 &&
              LCEdgeOriginRatio(0,0,0)==.5, @"起滑坐标越界和零尺寸回退");
        check(LCDrawerDismissProgress(CGPointMake(-80,4),200,NO)==0.4 &&
              LCDrawerDismissProgress(CGPointMake(80,4),200,YES)==0.4, @"抽屉向两侧边缘拖动对称");
        check(!LCDrawerDismissProgress(CGPointMake(30,70),200,YES) &&
              !LCDrawerDismissProgress(CGPointMake(-80,0),200,YES) &&
              !LCDrawerDismissProgress(CGPointMake(80,4),0,YES), @"纵向和反向滑动不关闭抽屉");
        check(!LCDrawerShouldDismiss(0,900,260) && !LCDrawerShouldDismiss(0.2,0,260) &&
              !LCDrawerShouldDismiss(0.55,-400,260) && LCDrawerShouldDismiss(0.35,0,260) &&
              LCDrawerShouldDismiss(0.10,700,260), @"短拖和回拉复位，快速外划或拖过阈值收起");
        CGRect left = LCDrawerFrame(screen,47,34,334,NO);
        CGRect right = LCDrawerFrame(screen,47,34,566,YES);
        check(CGRectGetMidY(left)==334 && left.origin.x==10, @"左侧列表以微珠高度为中心");
        check(CGRectGetMidY(right)==566 && CGRectGetMaxX(right)==380, @"右侧列表跟随微珠");
        check(LCDrawerFrame(screen,47,34,96,NO).origin.y==47 &&
              CGRectGetMaxY(LCDrawerFrame(screen,47,34,760,YES))==810, @"上下边缘限制在安全区内");
        check(LCDrawerFrame(CGSizeMake(568,270),20,20,140,YES).size.height==230, @"横屏列表适配短边");
        CGRect viewport = CGRectMake(390,0,390,600);
        CGRect previousPage = CGRectMake(0,0,390,600);
        check(!LCShouldOpenDrawer(CGPointZero, NO) && !LCShouldOpenDrawer(CGPointMake(-5,1), YES), @"点击和轻微抖动不展开侧边栏");
        check(LCShouldOpenDrawer(CGPointMake(15,2), NO) && LCShouldOpenDrawer(CGPointMake(-15,2), YES), @"左右两侧向内滑动展开");
        check(!LCShouldOpenDrawer(CGPointMake(20,0), YES) && !LCShouldOpenDrawer(CGPointMake(-20,0), NO) &&
              !LCShouldOpenDrawer(CGPointMake(16,30), NO), @"向外滑动和纵向滚动不展开");
        check(LGKeepPage(viewport,viewport,NO), @"当前页首次进入时加载");
        check(!LGKeepPage(previousPage,viewport,NO) && LGKeepPage(previousPage,viewport,YES),
              @"反向滑动保留上一页，首次进入不预加载");
        check(LGKeepPage(CGRectOffset(viewport,389,0),viewport,NO), @"相邻页面露出时开始显示");
        check(!LGKeepPage(CGRectOffset(viewport,780,0),viewport,YES), @"离开两页后释放旧页");
        check(!LGKeepPage(CGRectZero,viewport,NO), @"尺寸无效时不启动新页加载");
        check(LGStableGridTop(98,71,YES,YES)==98 && LGStableGridTop(98,0,YES,NO)==98,
              @"转场和无效测量不改变网格位置");
        check(LGStableGridTop(98,98.5,YES,NO)==98 && LGStableGridTop(98,102,YES,NO)==102,
              @"忽略微小偏差并响应真实导航栏变化");
        check(LGStableGridTop(98,45,NO,YES)==45 && LGStableGridTop(0,102,YES,YES)==102,
              @"旋转和首次挂载使用新尺寸");
        CGRect card = LGFolderCardFrame(CGRectMake(0,150,390,570));
        check(CGRectGetMidX(card)==195 && CGRectGetMidY(card)==435 && card.size.width==342, @"文件夹居中并保留两侧空白");
        check(CGRectEqualToRect(LGFolderCardFrame(CGRectMake(40,110,740,180)),CGRectMake(220,110,380,180)), @"横屏文件夹不越界");
        CGRect folderTitle = LGFolderTitleFrame(card, 39);
        check(CGRectGetMidX(folderTitle)==CGRectGetMidX(card) && CGRectGetMaxY(folderTitle)==card.origin.y-12,
              @"文件夹名称固定在卡片正上方居中");
        CGRect wideCard = LGFolderCardFrame(CGRectMake(40,110,740,180));
        CGRect wideTitle = LGFolderTitleFrame(wideCard,48);
        check(CGRectGetMidX(wideTitle)==CGRectGetMidX(wideCard) && wideTitle.size.width==wideCard.size.width,
              @"横屏标题使用卡片全宽并居中");
        for (NSNumber *side in @[@48,@64,@80,@95]) {
            CGFloat size = side.doubleValue;
            BOOL aligned = YES;
            for (NSUInteger slot = 0; slot < 9; slot++) {
                CGRect target = LGFolderMiniFrame(size,slot);
                CGRect projected = LGFolderLandingFrame(CGSizeMake(345,361),CGSizeMake(size,size),slot);
                CGRect actual = CGRectApplyAffineTransform(projected,CGAffineTransformMakeScale(size/345,size/361));
                aligned &= fabs(actual.origin.x-target.origin.x)<0.001 && fabs(actual.origin.y-target.origin.y)<0.001 &&
                           fabs(actual.size.width-target.size.width)<0.001 && fabs(actual.size.height-target.size.height)<0.001;
            }
            check(aligned,[NSString stringWithFormat:@"文件夹收起末帧与主页九宫格对齐（%@ pt）",side]);
        }
        CGRect firstMini = LGFolderMiniFrame(64,0), lastMini = LGFolderMiniFrame(64,8);
        check(CGRectGetMidX(LGFolderMiniFrame(64,4))==32 && CGRectGetMidY(LGFolderMiniFrame(64,4))==32 &&
              firstMini.origin.x==64-CGRectGetMaxX(lastMini) && firstMini.origin.y==64-CGRectGetMaxY(lastMini),
              @"九宫格缩略图对称排列");
        check(!LGMoveAcrossFolderPage(@[@1],@11,1), @"不存在的成员不能拖动");
        {
            BOOL valid = YES;
            NSMutableArray *members = [NSMutableArray new];
            for (NSInteger n = 0; n <= 36; n++) {
                if (n) [members addObject:@(n-1)];
                NSArray *pages = LGFolderPages(members);
                if (pages.count != MAX(1, (n+8)/9)) { valid = NO; break; }
                for (NSUInteger i = 0; i < pages.count; i++) {
                    NSRange range = NSMakeRange(i*9, MIN(9, members.count-i*9));
                    valid &= [pages[i] isEqual:[members subarrayWithRange:range]];
                }
                for (NSNumber *item in members) for (NSInteger step = -1; step <= 1; step += 2) {
                    NSInteger dest = item.integerValue / 9 + step;
                    NSArray *moved = LGMoveAcrossFolderPage(members,item,step);
                    if (dest < 0 || dest * 9 >= n) { valid &= !moved; continue; }
                    valid &= moved.count == n && [moved indexOfObject:item] == dest*9 + (step < 0 ? 8 : 0);
                    NSMutableArray *before = members.mutableCopy, *after = moved.mutableCopy;
                    [before removeObject:item]; [after removeObject:item];
                    valid &= [before isEqual:after];
                }
            }
            check(valid, @"0 至 36 个成员分页、跨页落点和其余图标相对顺序");
        }
        CGRect icon = CGRectMake(29,152,64,64);
        check(CGAffineTransformIsIdentity(LGCollapseToIcon(CGRectMake(0,0,300,40),icon)), @"极窄窗口不从大于卡片的图标缩放");
        CGAffineTransform collapse = LGCollapseToIcon(card,icon);
        check(CGRectGetMidX(card)+collapse.tx==CGRectGetMidX(icon) && CGRectGetMidY(card)+collapse.ty==CGRectGetMidY(icon) &&
              fabs(collapse.a*card.size.width-64)<0.01 && fabs(collapse.d*card.size.height-64)<0.01, @"收起至原图标位置及大小");
        check(CGAffineTransformIsIdentity(LGCollapseToIcon(card,CGRectNull)) &&
              CGAffineTransformIsIdentity(LGCollapseToIcon(CGRectZero,icon)), @"旋转或图标不可见时仅淡出");
        if (![@{@"collapsedOpacity":@0.6} writeToFile:testFile atomically:YES]) return 2;
        if (!LCLoadSharedConfig()[@"collapsedOpacity"]) return 2;
        // 在读取缓存后模拟另一进程已成功提交新字段。
        if (![@{@"collapsedOpacity":@0.6,@"hiddenFolders":@[@"A.app"]} writeToFile:testFile atomically:YES]) return 2;
        LCSaveSharedConfigDictWithNotify(@{@"beadStyle":@"minimalLine"},NO);
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:testFile];
        if (![disk[@"beadStyle"] isEqual:@"minimalLine"]) return 2;
        check([disk[@"hiddenFolders"] isEqual:@[@"A.app"]], @"更新微珠样式时应保留外部刚写入的屏蔽列表");
        check(LCSetBlockedApps(@[@"B.app",@"B.app",@"C.app"],YES) &&
              [LCSharedHiddenFoldersSet() isEqual:[NSSet setWithArray:@[@"A.app",@"B.app",@"C.app"]]], @"整组屏蔽去重并保留原有屏蔽项");
        check(LCSetBlockedApps(@[@"C.app"],NO) && LCSharedFolderIsHidden(@"B.app") &&
              !LCSharedFolderIsHidden(@"C.app"), @"组内可单独解除屏蔽");
        check(LCSetBlockedApps(@[@"B.app",@"C.app"],NO) &&
              [LCLoadSharedConfig()[@"hiddenFolders"] isEqual:@[@"A.app"]], @"整组取消不影响其他文件夹");
        NSSet *emptySessions = [NSSet set];
        check(LCShowInSidebar(YES, NO, LCSidebarRunning(@"A.app",@"A.app",nil,emptySessions)) &&
              !LCSidebarRunning(@"B.app",@"A.app",nil,emptySessions), @"单任务只识别当前隐藏应用，不依赖容器 UUID");
        LCInstalledAppRecord *original = [LCInstalledAppRecord new], *duplicate = [LCInstalledAppRecord new];
        original.folderName = @"org.demo.app"; duplicate.folderName = @"org.demo_123.app";
        original.info = duplicate.info = @{@"CFBundleIdentifier":@"org.demo"};
        original.metadata = @{@"LCDataUUID":@"one"};
        duplicate.metadata = @{@"LCContainers":@[@{@"folderName":@"two"}]};
        NSArray *copies = @[original,duplicate];
        check([LCSidebarGuestFolder(@[original],@"org.demo",nil) isEqual:original.folderName], @"单个应用兼容 Bundle ID");
        check(!LCSidebarGuestFolder(copies,@"org.demo",nil), @"同包副本不能仅凭 Bundle ID 标记前台");
        check([LCSidebarGuestFolder(copies,@"org.demo",@"two") isEqual:duplicate.folderName], @"同包按当前容器定位副本");
        check([LCSidebarGuestFolder(copies,@"/Applications/org.demo_123.app",@"one") isEqual:duplicate.folderName], @"优先使用实际应用路径");
        NSString *activeCopy = LCSidebarGuestFolder(copies,original.folderName,nil);
        check(LCShowInSidebar(YES,YES,LCSidebarRunning(original.folderName,activeCopy,nil,emptySessions)) &&
              !LCShowInSidebar(YES,YES,LCSidebarRunning(duplicate.folderName,activeCopy,nil,emptySessions)), @"同包只放行实际运行的隐藏或屏蔽副本");
        NSDictionary *multi = @{@"LCContainers":@[@{@"folderName":@"A"},@{@"folderName":@"B"},@"bad"]};
        NSSet *sessions = [NSSet setWithObject:@"B"];
        NSString *running = LCSidebarContainer(multi,@"A",sessions,nil);
        check([running isEqual:@"B"] && LCSidebarRunning(@"A.app",nil,running,sessions), @"多容器应用按非默认运行窗口显示");
        check([LCSidebarContainer(multi,@"A",[NSSet setWithArray:@[@"A",@"B"]],@"B") isEqual:@"B"], @"多窗口优先当前前台容器");
        check(!LCSidebarRunning(@"A.app",nil,running,emptySessions) &&
              !LCSidebarRunning(@"A.app",nil,LCSidebarContainer(multi,nil,emptySessions,nil),emptySessions), @"关闭窗口后隐藏应用不再显示");
        check(LCShowInSidebar(YES,YES,YES) && LCShowInSidebar(YES,NO,YES) &&
              !LCShowInSidebar(YES,NO,NO) && !LCShowInSidebar(YES,YES,NO), @"隐藏应用在运行时可见，未运行时继续隐藏");
        check(LCShowInSidebar(NO,YES,YES) && !LCShowInSidebar(NO,YES,NO) &&
              LCShowInSidebar(NO,NO,NO), @"手动屏蔽应用运行时可见，未运行时继续屏蔽");
        NSURL *base = [NSURL URLWithString:@"https://example.org/source/apps.json"];
        for (NSString *link in @[@"https://github.com/org/repo/releases/download/v1/App%20Test.ipa",
                                  @"https://github.com/org/repo/releases/latest/download/A.tipa",
                                  @"https://raw.githubusercontent.com/org/repo/main/A.ipa",
                                  @"https://github.com/org/repo/raw/main/A.ipa?download=1"]) {
            NSURL *url = [NSURL URLWithString:link];
            NSURL *proxy = LGPackageURL(url,YES);
            check([LGPackageURL(url,NO) isEqual:url] && [proxy.absoluteString isEqual:[@"https://ghproxy.net/" stringByAppendingString:link]]
                && [LGPackageURL(proxy,YES) isEqual:proxy], @"GitHub 安装包仅按需代理一次，保留路径编码");
        }
        for (NSString *link in @[@"https://github.com.example.org/o/r/releases/download/v/a.ipa",
            @"https://user:pass@github.com/o/r/releases/download/v/a.ipa", @"https://github.com/o/r/releases/download/v/a.ipa?token=private",
            @"https://github.com/o/r/issues/1", @"https://example.org/app.ipa", @"file:///tmp/app.ipa",
            @"http://github.com/o/r/releases/download/v/a.ipa"]) {
            NSURL *url = [NSURL URLWithString:link];
            check([LGPackageURL(url,YES) isEqual:url], @"其他来源和含凭证链接不交给代理");
        }
        NSString *sourceSuite = NSUUID.UUID.UUIDString;
        NSUserDefaults *sourcePrefs = [[NSUserDefaults alloc] initWithSuiteName:sourceSuite];
        [sourcePrefs setObject:@[@"https://example.org"] forKey:LGAltStoreSourceURLsKey];
        check([LGSourceURLs(sourcePrefs) isEqual:@[@"https://example.org",LGGalleryURL]] &&
              LGSourceURLs(sourcePrefs).count == 2, @"保留原生来源，预置源只追加一次");
        [sourcePrefs setObject:@[] forKey:LGAltStoreSourceURLsKey];
        check(!LGSourceURLs(sourcePrefs).count, @"删除全部来源后不自动加回");
        [sourcePrefs removePersistentDomainForName:sourceSuite];
        check([LGResolveURL(@"app.ipa", base).absoluteString isEqual:@"https://example.org/source/app.ipa"], @"普通相对路径");
        NSURL *url = LGResolveURL(@"/ipa/a.ipa", base);
        check([url.absoluteString isEqual:@"https://example.org/ipa/a.ipa"], [NSString stringWithFormat:@"站点根相对路径 → %@", url]);
        check(LGCompareVersions(@"1.10", @"1.9") == NSOrderedDescending && LGCompareVersions(@"1", @"1.0.0") == NSOrderedSame, @"纯数字版本和末尾零");
        NSDictionary *first = @{@"version":@"2.0",@"buildNumber":@"10",@"downloadURL":@"10.ipa"};
        NSDictionary *last = @{@"version":@"2.0",@"buildNumber":@"12",@"downloadURL":@"12.ipa"};
        NSDictionary *future = @{@"version":@"9.0",@"minOSVersion":@"999.0",@"downloadURL":@"future.ipa"};
        check([LGBestVersionForApp(@{@"versions":@[future,last]},base).version isEqual:@"2.0"] &&
              !LGBestVersionForApp(@{@"versions":@[future],@"version":@"9.0",@"downloadURL":@"future.ipa"},base),
              @"过滤不支持的系统版本，不用重复的顶层下载地址绕过检查");
        LGSourceApp *a = [LGSourceApp new], *b = [LGSourceApp new];
        a.bundleId = b.bundleId = @"org.example.app";
        a.latestVersion = LGBestVersionForApp(@{@"versions":@[first,last]},base);
        b.latestVersion = LGBestVersionForApp(@{@"versions":@[last]},base);
        LGEntry *installed = [LGEntry new];
        installed.version = @"2.0"; installed.buildVersion = @"11";
        check(LGStoreReleaseMatches(a,b) && !LGStoreReleaseMatches(a,nil), @"相同版本链接可保留详情，移除源后不可继续安装");
        LGSourceApp *changedLink = [LGSourceApp new];
        changedLink.latestVersion = LGBestVersionForApp(@{@"version":@"2.0",@"buildNumber":@"12",@"downloadURL":@"replacement.ipa"},base);
        check(!LGStoreReleaseMatches(a,changedLink), @"相同版本更换下载链接后不沿用旧详情");
        check(LGSourceHasUpdateForEntry(b, installed), @"单独给出 build 12 可以检测更新");
        check(LGSourceHasUpdateForEntry(a, installed), [NSString stringWithFormat:@"同源 10、12 对本地 11，选中了 %@", a.latestVersion.buildVersion]);
        {
            LGSourceApp *fresh = [LGSourceApp new], *other = [LGSourceApp new], *latest = [LGSourceApp new];
            fresh.bundleId = @"free.a"; other.bundleId = @"free.b"; latest.bundleId = @"latest";
            other.developerName = @"Studio"; latest.latestVersion = LGBestVersionForApp(@{@"versions":@[first]},base);
            NSArray *source = @[fresh,latest,other,a];
            NSDictionary *localApps = @{a.bundleId:installed, latest.bundleId:installed};
            NSArray *updates;
            NSDictionary *categories;
            fresh.categories = @[@"Tools", @"Music"];
            other.categories = @[@"tools"];
            a.categories = @[@"Music"];
            NSArray *rows = LGSourceRows(source,localApps,nil,&updates,&categories);
            check([rows isEqual:@[a,fresh,other,latest]] && [updates isEqual:@[a]], @"更新页只列出本机有更新的应用，含同版本不同构建");
            check([categories[@"Tools"] isEqual:@[fresh,other]] && [categories[@"Music"] isEqual:@[a,fresh]] &&
                  categories.count == 2, @"合并大小写不同的标签，多分类保留同一应用");
            check([LGSearchApps(rows,@"studio") isEqual:@[other]] && [LGSearchApps(categories[@"Music"],@"free") isEqual:@[fresh]], @"开发者和分类内搜索");
            check([LGSearchApps(rows,@"music") isEqual:@[a,fresh]] && !LGSearchApps(updates,@"absent").count, @"标签搜索和更新页无结果");
            rows = LGSourceRows(source,localApps,[NSSet setWithObject:a.bundleId],&updates,&categories);
            check(!updates.count && [rows containsObject:a] && LGSourceHasUpdateForEntry(a,installed), @"忽略仅隐藏提醒，保留手动更新");
            NSArray *ignored = LGIgnoredRows(@[a.bundleId,@"missing"],@{a.bundleId:a},nil);
            NSSet *locked = [NSSet setWithObject:a.bundleId];
            check(!LGIgnoredRows(@[a.bundleId],@{a.bundleId:a},locked).count &&
                  !LGIgnoredRows(@[a.bundleId],@{},locked).count, @"回锁后不通过名称或失效来源包名显示隐藏记录");
            LGEntry *older = [LGEntry new], *newer = [LGEntry new];
            older.bundleId = newer.bundleId = a.bundleId;
            older.version = newer.version = @"2.0";
            older.buildVersion = @"11"; newer.buildVersion = @"12";
            check(LGInstalledBySourceID(@[older,newer],NO)[a.bundleId] == older &&
                  LGInstalledBySourceID(@[newer,older],NO)[a.bundleId] == older &&
                  LGSourceHasUpdateForEntry(a,older) && !LGSourceHasUpdateForEntry(a,newer), @"同包任一可见副本有更新即提示");
            older.hidden = YES;
            check(LGInstalledBySourceID(@[older,newer],NO)[a.bundleId] == newer, @"回锁后排除旧的隐藏副本");
            check(ignored.firstObject == a && [[ignored.lastObject bundleId] isEqual:@"missing"], @"来源失效仍可移除忽略");
            LGSourceRows(source,localApps,nil,&updates,&categories);
            check([updates isEqual:@[a]], @"取消忽略立即恢复更新");
            check([LGReleaseVersion(@"v1.0.12") isEqual:@"1.0.12"] && !LGReleaseVersion(@"v1.0.12-beta") &&
                !LGReleaseVersion(NSNull.null) && !LGReleaseVersion(@"1..1"), @"插件更新只识别正式版本");
            LGSourceRows(source,@{},nil,&updates,&categories);
            check(!updates.count, @"回锁后剔除不在可见安装清单中的更新");
        }
        a.latestVersion = LGBestVersionForApp(@{@"versions":@[first]},base);
        LGSourceApp *ab = LGMergeSources(@[a,b])[a.bundleId], *ba = LGMergeSources(@[b,a])[a.bundleId];
        check(LGSourceHasUpdateForEntry(ab,installed) && LGSourceHasUpdateForEntry(ba,installed), [NSString stringWithFormat:@"跨源两种顺序分别选中 %@、%@",ab.latestVersion.buildVersion, ba.latestVersion.buildVersion]);
        NSDictionary *modern = @{@"bundleIdentifier":@"org.example.app", @"name":@"Example", @"developerName":@"Dev",
            @"category":@"utilities", @"categories":@[@"工具", @"games"], @"tags":@[@"  IPA，ipa", @{@"name":@"摄影"}, NSNull.null, @4],
            @"subtitle":@"Subtitle", @"localizedDescription":@"Summary", @"versions":@[first,
            @{@"version":@"2.0",@"buildNumber":@12,@"downloadURL":@"/test.ipa",@"localizedDescription":@"Notes",
              @"date":@"2026-12-16T12:00:00Z",@"size":@1024,@"minOSVersion":@"13.0"}],
            @"screenshots":@{@"iphone":@[@{@"imageURL":@"/phone.png"}, @"/phone.png", NSNull.null],
                                @"ipad":@[@"tablet.png"]}};
        NSDictionary *legacy = @{@"bundleIdentifier":@"org.test.legacy",@"version":@"1.2", @"downloadURL":@"b.ipa",
            @"versionDescription":@"notes", @"description":@"intro", @"versionDate":@"2026-12-01", @"size":@"456",
            @"screenshotURLs":@[@"legacy.jpg"]};
        NSData *json = [NSJSONSerialization dataWithJSONObject:@{@"name":@"Test", @"apps":@[modern,legacy]} options:0 error:nil];
        NSMutableSet *paths = [NSMutableSet new];
        LGDeclaredIconPaths(@[@"Logo.png", @"../Unsafe.png"], paths);
        check([paths containsObject:@"Logo@3x.png"] && ![paths containsObject:@"../Unsafe.png"], @"图标扩展名与路径检查");
        check(!LGParseSourceData([@"{}" dataUsingEncoding:NSUTF8StringEncoding], base, NULL) &&
              LGParseSourceData([@"{\"apps\":[]}" dataUsingEncoding:NSUTF8StringEncoding], base, NULL) != nil,
              @"源异常与有效空列表分开处理");
        NSArray<LGSourceApp *> *parsed = LGParseSourceData(json, base, NULL);
        check([parsed.firstObject.categories isEqual:@[@"工具",@"游戏",@"IPA",@"摄影"]] &&
              [parsed.lastObject.categories isEqual:@[@"未分类"]], @"分类与标签规范化去重，缺失标签仍可浏览");
        check(parsed.count == 2 && [parsed.firstObject.summary isEqual:@"Summary"] &&
              [parsed.firstObject.subtitle isEqual:@"Subtitle"] && [parsed.firstObject.developerName isEqual:@"Dev"], @"读取应用详情");
        LGSourceVersion *release = parsed.firstObject.latestVersion;
        {
            LGSourceApp *offset = [LGSourceApp new], *missing = [LGSourceApp new];
            offset.latestVersion = LGBestVersionForApp(@{@"version":@"1",@"downloadURL":@"x.ipa",@"versionDate":@"2026-12-16T19:00:00.123+08:00"},base);
            missing.latestVersion = LGBestVersionForApp(@{@"version":@"1",@"downloadURL":@"x.ipa",@"versionDate":@"invalid"},base);
            check(release.published && parsed.lastObject.latestVersion.published && offset.latestVersion.published &&
                !missing.latestVersion.published, @"纯日期、毫秒、时区和无效日期解析");
            check([LGNewestFirst(@[missing,parsed.lastObject,offset,parsed.firstObject]) isEqual:@[parsed.firstObject,offset,parsed.lastObject,missing]], @"按实际时间倒序，无日期置底");
        }
        check([release.releaseNotes isEqual:@"Notes"] && release.downloadSize == 1024 &&
              [release.minimumOS isEqual:@"13.0"] && [release.releaseDate hasPrefix:@"2026-12-16"], @"更新说明及大小匹配最新构建");
        check(parsed.firstObject.phoneScreenshots.count == 1 &&
              [parsed.firstObject.phoneScreenshots.firstObject.absoluteString isEqual:@"https://example.org/phone.png"] &&
              [parsed.firstObject.padScreenshots.firstObject.lastPathComponent isEqual:@"tablet.png"], @"按设备解析截图并过滤重复项");
        check([parsed.lastObject.summary isEqual:@"intro"] && [parsed.lastObject.latestVersion.releaseNotes isEqual:@"notes"] &&
              parsed.lastObject.phoneScreenshots.count == 1 && parsed.lastObject.latestVersion.downloadSize == 456, @"旧版源详情兼容");
        check(!LGInstalledReleaseFound(parsed.firstObject,@[installed]), @"旧构建不能提前认定为新版本");
        NSURL *appDirectory = [[[NSURL fileURLWithPath:testFile] URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"Applications"];
        NSURL *appFolder = [appDirectory URLByAppendingPathComponent:@"Sample.app"];
        if (![NSFileManager.defaultManager createDirectoryAtURL:appFolder withIntermediateDirectories:YES attributes:nil error:nil]) return 2;
        {
            NSURL *payload = [appDirectory.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Payload"];
            NSURL *original = [payload URLByAppendingPathComponent:@"Original.app"];
            NSURL *moved = [appDirectory URLByAppendingPathComponent:@"Renamed.app"];
            NSFileManager *fm = NSFileManager.defaultManager;
            if (![fm createDirectoryAtURL:original withIntermediateDirectories:YES attributes:nil error:nil]) return 2;
            id fileID = nil;
            [LGImportBundle(@[payload],nil) getResourceValue:&fileID forKey:NSURLFileResourceIdentifierKey error:nil];
            if (![fm moveItemAtURL:original toURL:moved error:nil]) return 2;
            NSSet *known = [NSSet setWithObject:@"Sample.app"];
            NSDate *since = [NSDate dateWithTimeIntervalSinceNow:-3];
            check([LGNewImportBundle(@[appDirectory],known,since).lastPathComponent isEqual:@"Renamed.app"], @"解压过快未取得文件标识时定位唯一新增应用");
            check(!LGNewImportBundle(@[appDirectory],[NSSet set],since) && !LGNewImportBundle(@[appDirectory],known,NSDate.distantFuture), @"多个候选或旧目录不误绑定进度");
            LGEntry *copyApp = [LGEntry new];
            copyApp.bundleId = @"test.copy";
            NSDictionary *before = @{@"old":copyApp}, *after = @{@"old":copyApp, @"new":copyApp};
            check([LGNewInstallKey(copyApp.bundleId,before,after) isEqual:@"new"] &&
                  !LGNewInstallKey(copyApp.bundleId,before,before) &&
                  !LGNewInstallKey(copyApp.bundleId,@{},after), @"预览只交给唯一新增副本，取消和多候选不匹配");
            copyApp.hidden = YES;
            check(!LGNewInstallKey(copyApp.bundleId,before,after), @"隐藏应用不接收安装预览");
            check(LGPendingSlot(30,15)==15 && LGPendingSlot(3,NSNotFound)==3 && LGPendingSlot(0,8)==0, @"安装占位保持可见且不超出网格");
            check(fileID && [LGImportBundle(@[appDirectory],fileID).lastPathComponent isEqual:@"Renamed.app"], @"移动并重命名后仍能定位同一安装包");
            check(!LGImportBundle(@[appDirectory],nil), @"多份应用没有文件标识时拒绝猜测");
            [fm removeItemAtURL:moved error:nil];
            check(!LGImportBundle(@[appDirectory],fileID), @"安装包移除后不会误选其他副本");
        }
        check(!LGReleaseOnDisk(parsed.firstObject,@[appDirectory]), @"未完成安装时等待宿主");
        NSDictionary *installedInfo = @{@"CFBundleIdentifier":@"org.example.app",@"CFBundleShortVersionString":@"2.0",@"CFBundleVersion":@"12"};
        if (![installedInfo writeToURL:[appFolder URLByAppendingPathComponent:@"Info.plist"] atomically:YES]) return 2;
        check(LGReleaseOnDisk(parsed.firstObject,@[appDirectory]) && !LGReleaseOnDisk(parsed.lastObject,@[appDirectory]), @"延迟写入安装结果后识别目标应用和构建号");
        {
            NSDictionary *mask = @{@"doUseLCBundleId":@YES, @"LCOrignalBundleIdentifier":@"org.example.app"};
            LGEntry *masked = [LGEntry new], *other = [LGEntry new];
            masked.folder = @"Sample.app"; other.folder = @"Other.app";
            masked.bundleId = other.bundleId = @"com.test.LiveContainer";
            masked.version = @"2.0"; masked.buildVersion = @"11";
            NSString *savedKey = LGCustomizationKey(masked);
            masked.originalBundleId = LGOriginalBundleID(mask);
            other.originalBundleId = LGOriginalBundleID(@{@"doUseLCBundleId":@YES, @"LCOrignalBundleIdentifier":@"org.other"});
            NSDictionary *index = LGInstalledBySourceID(@[masked,other],NO);
            NSArray *updates; NSDictionary *groups;
            LGSourceRows(parsed,index,nil,&updates,&groups);
            check(index.count == 2 && index[@"org.example.app"] == masked && !index[masked.bundleId] &&
                  [updates isEqual:@[parsed.firstObject]], @"共用 LC 包名的不同应用按原包名分开匹配更新");
            check([LGInstallIconKey(parsed.firstObject.bundleId,@[masked,other],nil) isEqual:savedKey] &&
                  [LGCustomizationKey(masked) isEqual:savedKey], @"更新图标定位原应用，保留布局和自订键");
            masked.hidden = YES;
            check(!LGInstalledBySourceID(@[masked],NO).count && LGInstalledBySourceID(@[masked],YES).count == 1, @"隐藏应用仍按解锁状态检查更新");
            masked.hidden = NO;
            masked.buildVersion = @"12";
            check(LGInstalledReleaseFound(parsed.firstObject,@[masked]) && !LGSourceHasUpdateForEntry(parsed.firstObject,masked), @"安装完成后按原包名确认版本");
            masked.originalBundleId = LGOriginalBundleID(@{@"doUseLCBundleId":@YES,@"LCOrignalBundleIdentifier":@42});
            check(!LGInstalledBySourceID(@[masked],NO).count && !LGOriginalBundleID(@{@"doUseLCBundleId":@NO,@"LCOrignalBundleIdentifier":@"stale"}), @"不使用损坏或已停用的原包名");
            NSMutableDictionary *info = installedInfo.mutableCopy;
            info[@"CFBundleIdentifier"] = masked.bundleId;
            NSURL *plist = [appFolder URLByAppendingPathComponent:@"Info.plist"];
            NSURL *meta = [appFolder URLByAppendingPathComponent:@"LCAppInfo.plist"];
            if (![info writeToURL:plist atomically:YES] || ![mask writeToURL:meta atomically:YES]) return 2;
            check(LGReleaseOnDisk(parsed.firstObject,@[appDirectory]) && !LGReleaseOnDisk(parsed.lastObject,@[appDirectory]), @"延迟签名检查从磁盘读取 LC 原始包名");
            if (![installedInfo writeToURL:plist atomically:YES] || ![NSFileManager.defaultManager removeItemAtURL:meta error:nil]) return 2;
        }
        check(LGImportTransition(NO,YES,0,NO,NO)==LGImportIdle, @"LC 初始空进度条不误报");
        check(LGImportTransition(NO,YES,0,YES,NO)==LGImportVisible &&
              LGImportTransition(NO,YES,0.45,NO,NO)==LGImportVisible, @"外部 IPA 从零开始或中途返回均显示进度");
        check(LGImportTransition(YES,YES,1,NO,NO)==LGImportVisible &&
              LGImportTransition(YES,NO,1,NO,NO)==LGImportFinished &&
              LGImportTransition(NO,NO,1,YES,NO)==LGImportIdle, @"进度条隐藏只触发一次刷新");
        check(LGImportTransition(YES,YES,0.2,NO,YES)==LGImportFinished &&
              LGImportTransition(NO,YES,NAN,NO,NO)==LGImportIdle, @"停滞或无效进度可退出");
        for (int mode=0; mode<3; mode++) {
            testTime = 0;
            Panel *p = [Panel new]; p.installRing = [Panel new];
            if (mode) { p.bar = [UIProgressView new]; [p lgPollNativeInstallProgress]; }
            if (mode == 1) p.bar.hidden = YES; else p.bar = nil;
            for (int i=0; i<100 && p.installRing; i++) { testTime += 0.1; [p lgPollNativeInstallProgress]; }
            check(!p.installRing && p.endedObservation && !p.reportedError && testTime < 10, (@[@"未出现进度条时能退出",@"显示后隐藏能退出",@"进度条移除后按时退出"])[mode]);
        }
        testTime = 0;
        Panel *stalled = [Panel new];
        stalled.bar = [UIProgressView new]; stalled.installRing = [Panel new];
        [stalled lgPollNativeInstallProgress];
        UIProgressView *previous = stalled.bar;
        stalled.bar = nil;
        for (int i=0; i<5; i++) [stalled lgPollNativeInstallProgress];
        check(stalled.installRing != nil, @"短暂丢失进度条时继续等待");
        stalled.bar = previous;
        testTime = 121;
        [stalled lgPollNativeInstallProgress];
        check(stalled.endedObservation && !stalled.reportedError && !stalled.installRing, @"进度条长时间停滞");
        check([LGBuildNumber(@{@"buildNumber":@15}) isEqual:@"15"], @"数字构建号");
        check([LGResolveURL(@"//cdn.example.org/v.ipa",base).host isEqual:@"cdn.example.org"], @"跨域相对路径");
        check(LGResolveURL(@"/tmp/local.ipa",nil).isFileURL, @"本地源绝对路径");
        a.latestVersion = b.latestVersion;
        check(LGMergeSources(@[a,b])[a.bundleId] == a, @"完全同版优先第一个源");
        installed.version = @"3.0";
        check(!LGSourceHasUpdateForEntry(a, installed), @"同 ID 新副本不显示降级更新");
        LGEntry *one = [LGEntry new], *two = [LGEntry new], *ten = [LGEntry new], *secret = [LGEntry new];
        one.name = one.folder = @"App 1";
        two.name = two.folder = @"App 2";
        ten.name = ten.folder = @"App 10";
        secret.name = secret.folder = @"App 0";
        secret.hidden = YES;
        one.nativeSortID = @"id:1.app"; two.nativeSortID = @"id:2.app"; ten.nativeSortID = @"id:10.app";
        one.lastLaunched = two.installedAt = [NSDate dateWithTimeIntervalSince1970:80];
        two.lastLaunched = ten.installedAt = [NSDate dateWithTimeIntervalSince1970:30];
        NSArray *apps = @[two,ten,one];
        check([LGSortedEntries(apps,@"default",@[]) isEqual:apps], @"LC 默认顺序保留扫描次序");
        check([LGSortedEntries(@[secret,two,ten,one],@"alphabetical",@[]) isEqual:@[one,two,ten,secret]], @"LC 名称自然排序，隐藏应用单独排在末尾");
        one.originalName = one.name;
        one.name = @"ZZZ";
        check(LGGridSearch(apps,@"")==apps, @"清空搜索直接复用原列表");
        check([LGGridSearch(apps,@"zzz") isEqual:@[one]] && [LGGridSearch(apps,one.originalName) containsObject:one],
              @"别名和原名称均可检索");
        check(![LGGridSearch(@[secret],secret.name) count] && secret.name.length, @"全局搜索排除隐藏应用");
        check([LGSortedEntries(apps,@"alphabetical",@[]).firstObject isEqual:one], @"网格别名不改变 LC 名称排序");
        one.name = one.originalName;
        check([LGSortedEntries(apps,@"reverse_alphabetical",@[]) isEqual:@[ten,two,one]], @"LC 名称倒序");
        check([LGSortedEntries(apps,@"last_launched",@[]) isEqual:@[one,two,ten]], @"LC 最近启动时间降序，缺失时间排末尾");
        check([LGSortedEntries(@[one,ten,two],@"installationDate",@[]) isEqual:@[two,ten,one]], @"LC 安装日期降序");
        check([LGSortedEntries(apps,@"custom",@[@"missing",@"id:10.app",@"id:10.app"]) isEqual:@[ten,one,two]], @"LC 自定义顺序兼容重复和缺失项目，余项按名称排列");
        check([LGSortedEntries(apps,@"custom",@[]) isEqual:@[one,two,ten]], @"LC 空自定义顺序回退名称排序");
        check([LGSortedEntries(apps,@"manual",@[two.folder,one.folder]) isEqual:@[two,one,ten]], @"旧手动顺序仍按应用目录名读取");
        NSString *k1 = LGCustomizationKey(one), *k2 = LGCustomizationKey(two), *k10 = LGCustomizationKey(ten);
        check([LGAppKey(NO,one.bundleId,one.folder) isEqual:k1] &&
              ![LGAppKey(YES,one.bundleId,one.folder) isEqual:k1], @"侧边栏与网格外观键一致且区分共享应用");
        check([LGNativeCustomizationKey(@"/Documents/Applications/one.app",@"id") isEqual:LGAppKey(NO,@"id",@"one.app")] &&
              ![LGAppKey(NO,@"id",@"one.app") isEqual:LGAppKey(NO,@"id",@"one_2.app")], @"同包副本外观互不影响");
        NSURL *hostSupport = [NSURL fileURLWithPath:@"/host/Library/Application Support" isDirectory:YES];
        {
            NSSet *icons = [NSSet setWithObject:@"icon.png"];
            NSData *bytes = [@"bytes" dataUsingEncoding:NSUTF8StringEncoding];
            check(LGBackupFilesValid(@{@"icon.png":bytes},icons,hostSupport) &&
                  LGBackupFilesValid(@{},[NSSet set],hostSupport), @"备份可包含引用图标或无图片");
            check(!LGBackupFilesValid(@{},icons,hostSupport) &&
                  !LGBackupFilesValid(@{@"icon.png":NSData.data},icons,hostSupport), @"缺失或空图标拒绝恢复");
            check(!LGBackupFilesValid(@{@"__background.jpg":@42},[NSSet set],hostSupport), @"拒绝错误类型的背景数据");
        }
        check([LGIconURLUnderSupport(hostSupport,@"icon.png").path isEqual:@"/host/Library/Application Support/LCGridLayout/Icons/icon.png"] &&
              !LGIconURLUnderSupport(hostSupport,@"../icon.png") && !LGIconURLUnderSupport(hostSupport,NSNull.null), @"侧边栏只使用宿主图标目录内的 PNG");
        check(LGValidCustomName(@"工作副本") && !LGValidCustomName(@"") && !LGValidCustomName(NSNull.null), @"有效自定义名优先，空值或损坏时回退");
        {
            NSArray *order = @[@10,@1,@2,@3,@4,@5,@6,@7,@8,@9];
            NSArray *saved = LGReorderMembers(@[@1,@"hidden",@2,@3,@4,@5,@6,@7,@8,@9,@10],order);
            check([saved isEqual:@[@10,@"hidden",@1,@2,@3,@4,@5,@6,@7,@8,@9]], @"文件夹跨页重排保留不可见成员的位置");
            check(!LGReorderMembers(@[@1,@2],@[@1,@3]) && !LGReorderMembers(@[@1,@2],@[@1,@1]), @"拒绝过期或重复成员");
            check([LGGridPreferenceKeys() containsObject:LGUseGHProxy] && [LGGridPreferenceKeys() containsObject:LGByDate], @"备份和清除涵盖代理偏好与来源排序");
        }
        {
            LGEntry *original = [LGEntry new], *copy = [LGEntry new];
            original.bundleId = copy.bundleId = @"org.example.app";
            original.folder = @"first.app";
            copy.folder = @"second.app";
            check([LGInstallIconKey(original.bundleId,@[original],nil) isEqual:LGCustomizationKey(original)], @"来源更新定位唯一原图标");
            check([LGInstallIconKey(original.bundleId,@[original,copy],copy) isEqual:LGCustomizationKey(copy)], @"长按更新仅定位选中副本");
            check(!LGInstallIconKey(original.bundleId,@[original,copy],nil), @"同包不明确时不覆盖原图标");
            check(!LGInstallIconKey(original.bundleId,@[copy],original), @"目标已移除时不绑定其他图标");
            check(!LGInstallIconKey(nil,@[one],nil), @"无包标识时不猜测目标");
        }
        NSString *g1 = @"folder:1", *g2 = @"folder:2";
        NSArray *groups = LGAssignFolder(@[], k1, g1, @"工作");
        groups = LGAssignFolder(groups,k2,g1,nil);
        groups = LGAssignFolder(groups,k10,g2,@"生活");
        check([LGFolderTiles(groups,apps)[g1].members isEqual:@[one,two]], @"文件夹成员沿用保存顺序");
        check(!LGFolderTiles(groups,@[ten])[g1] && [LGFolderTiles(groups,@[two])[g1].members isEqual:@[two]], @"不可见成员不进入缩略图和计数，空文件夹不显示");
        check([LGValidFolders(@[@42,groups[0],groups[0],@{@"id":g2,@"name":@"重复",@"apps":@[k1,g1]}]) isEqual:@[groups[0]]], @"过滤损坏的文件夹、重复归属和嵌套引用");
        {
            NSArray *anchor = @[@{@"id":LGHomeSpace,@"apps":@[k1,k2,k10,g2]},
                                @{@"id":@"right",@"apps":@[g1]}];
            NSArray *hiddenGroups = LGDisplayFolders(groups,@[k1,k2]);
            NSArray *locked = LGGridPages(anchor,hiddenGroups,nil);
            check(!LGFolderTiles(hiddenGroups,@[ten])[g1] && LGSpaceContainingApp(locked,g1)==1,
                  @"全部成员隐藏时文件夹不显示，保留跨页位置");
            check([LGGridPages(locked,groups,nil) isEqual:anchor], @"取消隐藏后文件夹返回原页原位置");
        }
        NSArray *projected = LGDisplayFolders(groups,@[k2]);
        NSDictionary<NSString *, LGEntry *> *unlocked = LGFolderTiles(projected,apps);
        check([unlocked[LGHiddenGroup].members isEqual:@[two]] && [unlocked[g1].members isEqual:@[one]], @"解锁后隐藏应用从原分组独立出来");
        check(!LGFolderTiles(projected,@[one,ten])[LGHiddenGroup], @"锁定状态下不显示隐藏文件夹");
        check([LGFolderTiles(LGDisplayFolders(groups,@[]),apps)[g1].members isEqual:@[one,two]], @"取消隐藏后恢复原有文件夹");
        check([LGGridPages(nil,projected,apps)[0][@"apps"] isEqual:@[LGHiddenGroup,g2,g1]], @"跟随 LC 时隐藏分组只出现一次");
        check(!LGValidFolders(@[projected.lastObject]).count, @"系统隐藏分组不能被存为自定义文件夹");
        {
            NSMutableArray *items = [NSMutableArray new];
            for (NSString *folder in @[@"A.app",@"B.app",@"C.app",@"D.app",@"E.app"]) {
                LCPlusAppInfo *item = [LCPlusAppInfo new];
                item.folderName = folder;
                item.dataUUID = folder.stringByDeletingPathExtension;
                [items addObject:item];
            }
            NSOrderedSet *pins = [NSOrderedSet orderedSetWithArray:@[@"D.app",@"missing",@"B.app",@"D.app",@"A.app"]];
            NSArray *groups = LCSidebarGroups(items,pins,YES,@"B",[NSSet setWithArray:@[@"B",@"C"]]);
            check([groups isEqual:@[@[items[1]],@[items[2]],@[items[3],items[0]],@[items[4]]]],
                  @"侧边栏按容器区分前后台，运行优先，去重并保留置顶顺序");
            [items[4] setSingleGuestActive:YES];
            check([LCSidebarGroups(items,pins,NO,@"A",[NSSet setWithObject:@"C"])
                   isEqual:@[@[items[4]],@[],@[items[3],items[1],items[0]],@[items[2]]]],
                  @"单任务仅标记当前副本");
            check([LCSidebarGroups(items,[NSOrderedSet orderedSet],YES,nil,nil).lastObject isEqual:items],
                  @"无运行和置顶时保持名称顺序");
        }
        {
            LCPlusAppInfo *a = [LCPlusAppInfo new], *b = [LCPlusAppInfo new];
            a.folderName = b.folderName = @"One.app";
            a.name = b.name = @"One";
            a.dataUUID = b.dataUUID = @"A";
            a.bundleIdentifier = b.bundleIdentifier = @"test.one";
            a.bundleURL = b.bundleURL = [NSURL fileURLWithPath:@"/One.app"];
            check(LCSameSidebarApp(a,b), @"相同行复用");
            b.dataUUID = @"B";
            check(!LCSameSidebarApp(a,b), @"切换容器不能复用旧行");
            b.dataUUID = a.dataUUID;
            b.icon = [NSObject new];
            check(!LCSameSidebarApp(a,b), @"图标变更重新绑定");
        }
        LCPlusAppInfo *regular = [LCPlusAppInfo new], *privateApp = [LCPlusAppInfo new], *extra = [LCPlusAppInfo new];
        regular.gridKey = k1; privateApp.gridKey = k2; privateApp.lcHidden = YES; extra.gridKey = @"local:extra:Extra.app";
        NSArray *sections = LCBlockingSections(@[regular,privateApp,extra], projected);
        check(sections.count == 3 && [sections[0][@"apps"] isEqual:@[regular]] &&
            [sections[1][@"apps"] isEqual:@[privateApp]] && [sections[2][@"apps"] isEqual:@[extra]], @"屏蔽页分为普通文件夹、隐藏应用和未分组，过滤空组");
        check(LCBlockingSections(@[regular],groups).count == 1, @"锁定时屏蔽页不暴露隐藏应用");
        NSOrderedCollectionDifference *move = LGGridDifference(@[one,two,ten],@[one,ten]);
        check(move.removals.count == 1 && [(NSOrderedCollectionChange *)move.removals.firstObject index] == 1 && !move.insertions.count,
              @"移入已有文件夹只移除对应图标");
        NSOrderedCollectionDifference *create = LGGridDifference(@[one,two,ten],@[unlocked[g1],two,ten]);
        check(create.removals.count == 1 && create.insertions.count == 1 && [(NSOrderedCollectionChange *)create.insertions.firstObject index] == 0,
              @"新建文件夹只替换目标格");
        NSOrderedCollectionDifference *same = LGGridDifference(apps,apps);
        check(same && !same.hasChanges, @"相同排序切换整理模式时无需替换任何格");
        check(LGIconRequestMatches(@"a-v1",@"a-v1") && !LGIconRequestMatches(@"a-v1",@"a-v2") &&
            !LGIconRequestMatches(nil,nil), @"只复用精确匹配版本的可见图标");
        groups = LGAssignFolder(groups,k2,g2,nil);
        check([LGFolderTiles(groups,apps)[g1].members isEqual:@[one]] && [LGFolderTiles(groups,apps)[g2].members isEqual:@[ten,two]], @"更换文件夹后仅保留一份归属");
        check([LGAssignFolder(groups,k1,@"folder:gone",nil) isEqual:groups], @"失效的移动目标不会导致应用丢失归属");
        NSArray *manual = @[@{@"id":@"home",@"apps":@[k1,k2]},@{@"id":@"side",@"apps":@[k10]}];
        NSArray *withFolders = LGGridPages(manual,groups,nil);
        NSMutableDictionary *flatPages = [NSMutableDictionary new];
        LGFillPages(flatPages, withFolders, apps, LGFolderTiles(groups,apps));
        NSArray *prior = @[two.nativeSortID,@"unseen",one.nativeSortID,ten.nativeSortID];
        check([LGNativeOrderForPages(prior,withFolders,flatPages) isEqual:@[one.nativeSortID,@"unseen",ten.nativeSortID,two.nativeSortID]],
              @"按文件夹顺序展开，保留其他实例的位置");
        check(!LGNativeOrderForPages(@[@"dup",@"dup"],withFolders,flatPages), @"重复原生标识不写回");
        secret.nativeSortID = @"unseen";
        check([LGNativeOrderForPages(prior,manual,@{@"home":@[secret,one,two,ten]}) isEqual:@[one.nativeSortID,@"unseen",two.nativeSortID,ten.nativeSortID]],
              @"回写原生排序跳过隐藏应用");
        NSArray *native = LGGridPages(withFolders,groups,apps);
        check(native.count == 1 && [native[0][@"apps"] isEqual:@[g2,g1]], @"原生模式按首个可见成员定位文件夹且只展示一次");
        check([LGGridPages(withFolders,@[],nil) isEqual:manual], @"恢复手动顺序并解散文件夹后保留原始分页");
        NSArray *movedGroup = LGTransferSpaceApp(withFolders,g2,@"home",1,@"new");
        check([LGGridPages(movedGroup,groups,nil) isEqual:movedGroup] && LGSpaceContainingApp(movedGroup,g2)==1, @"文件夹跨页移动位置可恢复");
        check(LGGridPages(movedGroup,groups,nil)==movedGroup, @"位置不变时复用已规范化的跨页布局");
        NSArray *transferred = LGTransferSpaceApp(manual,k1,@"home",1,@"new");
        NSArray *reopened = LGNormalizeSpaces(transferred,@[k1,k2,k10]);
        NSMutableDictionary *reopenedPages = [NSMutableDictionary new];
        LGFillPages(reopenedPages,reopened,apps,@{});
        check([reopenedPages[@"home"] isEqual:@[two]] && [reopenedPages[@"side"] containsObject:one] &&
              [reopenedPages[@"side"] containsObject:ten] && [reopenedPages[@"side"] count]==2, @"拖动跨页后重新加载，所有应用仍可见且不重复");
        NSArray *emptyHome = @[@{@"id":LGHomeSpace,@"apps":@[]}];
        check([LGGridPages(@[@{@"id":LGHomeSpace,@"apps":@[g1]},@{@"id":@"right",@"apps":@[g2]}],@[],nil)
               isEqual:emptyHome], @"解散最后的文件夹后删除空页并保留主页");
        check([LGGridPages(movedGroup,groups,apps) isEqual:native], @"原生排序独立于自订跨页位置");
        check([LGNormalizeSpaces(@[@{@"id":@"a",@"apps":@[@"1"]},@{@"id":@"b",@"apps":@[@"2"]},
            @{@"id":@"c",@"apps":@[@"3"]},emptyHome[0]],@[@"4"])[2][@"apps"] isEqual:@[@"1",@"4"]],
            @"超出左侧两页的应用和新增应用依次回到主页");
        groups = LGAssignFolder(groups,k1,nil,nil);
        check(groups.count==1 && !LGFolderTiles(groups,apps)[g1], @"移出最后成员后移除文件夹");
        check(LGDragEdge(4,10,320,400)==-1 && LGDragEdge(310,10,320,400)==1 && LGDragEdge(160,10,320,400)==0, @"拖动边缘翻页与中间区域分离");
        DragImages *drag = [DragImages new];
        drag.icon = [ImageSlot new];
        drag.requestedIconKey = @"app:v1";
        [drag acceptImage:@"image" key:@"app:v1"];
        [drag acceptImage:@"stale" key:@"app:v0"];
        NSMutableDictionary *pins = [NSMutableDictionary new];
        [drag keepImagesIn:pins];
        check([pins[@"app:v1"] isEqual:@"image"] && !pins[@"app:v0"], @"跨页拖动持有当前应用图标并忽略过期结果");
        DragImages *folderDrag = [DragImages new];
        folderDrag.miniKeys = @[@"a",@"b",@"c",@"d"];
        folderDrag.miniViews = @[[ImageSlot new],[ImageSlot new],[ImageSlot new],[ImageSlot new]];
        for (NSString *key in folderDrag.miniKeys) [folderDrag acceptImage:key key:key];
        [folderDrag acceptImage:@"bad" key:@"unknown"];
        [folderDrag keepImagesIn:pins];
        check([folderDrag needsImageKey:@"d"] && ![folderDrag needsImageKey:@"unknown"] &&
            [pins[@"a"] isEqual:@"a"] && [pins[@"d"] isEqual:@"d"] && pins.count == 5, @"拖动文件夹时保留四张缩略图并匹配异步回填");
        DragImages *landing = [DragImages new];
        landing.miniKeys = @[@"d",@"b"];
        landing.miniViews = @[[ImageSlot new],[ImageSlot new]];
        for (NSString *key in pins) [landing acceptImage:pins[key] key:key];
        check([landing.miniViews[0].image isEqual:@"d"] && [landing.miniViews[1].image isEqual:@"b"], @"放下时依照目标缩略图标识恢复图片");
        Visibility *visibility = [Visibility new];
        visibility.onAppsTab = YES;
        LGSessionHiddenUnlocked = YES;
        testTime = 1; [visibility footerTapped:nil];
        testTime = 2; [visibility footerTapped:nil];
        testTime = 2.2; [visibility footerTapped:nil];
        check(LGSessionHiddenUnlocked, @"间隔过长或双击不会回锁");
        testTime = 2.4; [visibility footerTapped:nil];
        check(!LGSessionHiddenUnlocked && visibility.attempts == 0 && !visibility.footerTapCount, @"三击直接回锁，不调用解锁验证");
        for (int n=0;n<3;n++) { testTime += 0.2; [visibility footerTapped:nil]; }
        check(!LGSessionHiddenUnlocked && visibility.attempts == 1, @"回锁后三击重新请求验证");
        visibility.draggingCell = YES;
        for (int n=0;n<3;n++) { testTime += 0.2; [visibility footerTapped:nil]; }
        check(visibility.attempts == 1, @"拖动过程中忽略计数按钮触摸");
        NSArray *pages = @[@{@"id":@"home", @"apps":@[@"A"]}, @{@"id":@"page2", @"apps":@[@"B"]}];
        check(LGCustomSortTitle(@"自訂", @"Custom") && LGCustomSortTitle(@"自订",nil) &&
              LGCustomSortTitle(@"自定义",nil) && LGCustomSortTitle(@"Personnalisé",@"Personnalisé"), @"原生自订入口支持简繁中文和 LC 本地化标题");
        check(!LGCustomSortTitle(@"名称升序",@"自订") && !LGCustomSortTitle(nil,nil), @"普通排序项和空标题不触发整理");
        check(LGCustomSortSheet(@"HostingController<LCCustomSortView>",nil,@"自订",NO,NO,NO), @"原生自订页可在标题加载前按类型识别");
        check(LGCustomSortSheet(@"HostingController",@"自訂",@"自訂",YES,YES,NO), @"延迟菜单通过自订模式、标题和编辑按钮识别");
        check(LGCustomSortSheet(@"HostingController",@"自订",nil,YES,NO,YES), @"SwiftUI 导航标题可识别没有左右按钮的自订窗口");
        check(!LGCustomSortSheet(@"HostingController",@"自订",nil,NO,NO,YES) &&
              !LGCustomSortSheet(@"HostingController",@"设置",nil,YES,NO,YES), @"普通排序及无关导航窗口不加载网格编辑器");
        check(!LGCustomSortSheet(@"HostingController",@"Custom",@"Custom",YES,NO,NO) &&
              !LGCustomSortSheet(@"HostingController",@"Custom",@"Custom",NO,YES,NO) &&
              !LGCustomSortSheet(@"HostingController",@"Settings",@"Custom",YES,YES,NO), @"不把普通弹窗、设置页或非自订模式当成排序页");
        check([LGChangedSlots(@[one,two,ten],@[ten,two,one]) isEqual:@[@0,@2]] &&
              [LGChangedSlots(@[ten,two,one],@[one,two,ten]) isEqual:@[@0,@2]], @"双向切换顺序只更新受影响的格子");
        check(LGChangedSlots(apps,apps).count == 0 && LGChangedSlots(apps,@[one,two]) == nil, @"顺序不变无需更新，数量变化走分页更新");
        check(LGEditLayoutTitle(@"编辑布局", @"Edit Layout") && LGEditLayoutTitle(@"Edit Layout",nil) &&
              !LGEditLayoutTitle(@"打开链接",@"编辑布局") && !LGEditLayoutTitle(nil,nil), @"识别 LC 编辑布局按钮，保留链接按钮");
        TestHostBundle *bundleStub = [TestHostBundle new];
        for (NSString *version in @[@"3.8.0",@"3.8.16",@"3.8.18",@"3.9.0",@"3.7.2"]) {
            bundleStub.infoDictionary = @{@"CFBundleShortVersionString":version};
            check(LCSupportedHostVersion((id)bundleStub) == ![version isEqual:@"3.7.2"], [@"宿主版本检查 " stringByAppendingString:version]);
        }
        check(LGNativeAppPageName(@"LiveContainerSwiftUI.LCAppListViewController") &&
              LGNativeAppPageName(@"LCAppListViewController") && !LGNativeAppPageName(@"OtherLCAppListViewController") &&
              !LGNativeAppPageName(@"LCAppSettingsViewController"), @"识别 UIKit 应用页并排除相似类名和设置页");
        check(!LGMatchesAppPage(@"",@"App",YES,YES) && !LGMatchesAppPage(@"自订",@"App",YES,YES), @"自订弹窗标题未加载和已加载时均不挂载网格");
        check(LGMatchesAppPage(@"My Apps",@"My Apps",NO,YES) && !LGMatchesAppPage(@"Custom",@"My Apps",NO,YES), @"英文原生应用标题与排序页面区分");
        check(!LGMatchesAppPage(@"App",@"App",NO,NO), @"后台标签不抢占网格");
        NSString *suite = [@"test.lcplus." stringByAppendingString:NSUUID.UUID.UUIDString];
        NSString *hostSuite = [suite stringByAppendingString:@".host"];
        NSUserDefaults *host = [[NSUserDefaults alloc] initWithSuiteName:hostSuite];
        NSUserDefaults *local = [[NSUserDefaults alloc] initWithSuiteName:suite];
        [host setObject:@[ten.nativeSortID] forKey:@"LCAppGridOrder"];
        NSDictionary *gridSort = LGGridSort(host,local);
        check([LGSortedEntries(@[two,ten,one],gridSort[@"mode"],gridSort[@"order"]) isEqual:@[ten,two,one]],
              @"读取新版原生网格顺序，新增副本保留扫描次序");
        [host setObject:@"list" forKey:@"LCAppListLayout"];
        [host setObject:@"reverseAlphabetical" forKey:@"LCAppListSortOrder"];
        check([LGGridSort(host,local)[@"mode"] isEqual:@"reverse_alphabetical"], @"3.8.19 跟随原生列表名称降序");
        [host setObject:@"lastLaunched" forKey:@"LCAppListSortOrder"];
        check([LGGridSort(host,local)[@"mode"] isEqual:@"last_launched"], @"3.8.19 跟随列表最近打开");
        [host setObject:@"custom" forKey:@"LCAppSortType"];
        check([LGGridSort(host,local)[@"mode"] isEqual:@"manual"], @"列表自动排序不覆盖手动布局");
        [host removeObjectForKey:@"LCAppSortType"];
        [host setObject:@"grid" forKey:@"LCAppListLayout"];
        check([LGGridSort(host,local) isEqual:gridSort], @"返回网格忽略保留的列表排序");
        [host removeObjectForKey:@"LCAppListSortOrder"];
        [host removeObjectForKey:@"LCAppListLayout"];
        for (NSString *mode in LGAutomaticSortModes()) {
            [host setObject:mode forKey:@"LCAppSortType"];
            NSString *expected = [mode isEqual:@"default"] ? @"grid" : mode;
            check([LGGridSort(host,local)[@"mode"] isEqual:expected] &&
                  [[host arrayForKey:@"LCAppGridOrder"] isEqual:@[ten.nativeSortID]],
                  [@"兼容已有排序偏好并保留原生顺序 " stringByAppendingString:mode]);
        }
        [host setObject:@"custom" forKey:@"LCAppSortType"];
        check([LGGridSort(host,local)[@"mode"] isEqual:@"manual"], @"已有自订布局不被 LC 网格覆盖");
        [host removeObjectForKey:@"LCAppSortType"];
        [host removeObjectForKey:@"LCAppGridOrder"];
        check([LGGridSort(host,local)[@"mode"] isEqual:@"default"] && [LGValidatedSort(@"unknown") isEqual:@"default"], @"空值及未知模式回退默认顺序");
        [local setObject:@[@{@"id":@"home", @"apps":@[]}] forKey:LGSpaces];
        LGSeedLayout(local, apps);
        check([[local arrayForKey:LGOrder] isEqual:[apps valueForKey:@"folder"]], @"首次自订从当前网格开始");
        [local setObject:pages forKey:LGSpaces];
        [local setObject:@[@"B",@"A"] forKey:LGOrder];
        [local setBool:NO forKey:LGFollowSort];
        [local setBool:YES forKey:LGManualPinned];
        for (NSString *mode in @[@"default",@"alphabetical",@"reverse_alphabetical",@"last_launched",@"installationDate"]) {
            [host setObject:mode forKey:@"LCAppSortType"];
            check([LGGridSort(host,local) isEqual:@{@"mode":mode, @"order":@[]}], [@"旧版固定布局不覆盖 LC " stringByAppendingString:mode]);
            [host setObject:@"custom" forKey:@"LCAppSortType"];
            [host setObject:@[mode] forKey:@"LCCustomSortOrder"];
            LGSeedLayout(local, apps);
            check([LGGridSort(host,local) isEqual:@{@"mode":@"manual", @"order":@[@"B",@"A"]}] &&
                  ![local objectForKey:LGLastAutomatic] && [[local arrayForKey:LGSpaces] isEqual:pages] &&
                  [[host arrayForKey:@"LCCustomSortOrder"] isEqual:@[mode]], [@"自订恢复分页且不记录上次排序 " stringByAppendingString:mode]);
        }
        [host removePersistentDomainForName:hostSuite];
        [local removePersistentDomainForName:suite];
        NSArray *partial = LGNormalizeSpaces(pages, @[@"A"]);
        NSArray *restored = LGNormalizeSpaces(partial, @[@"A",@"B"]);
        check([pages isEqual:restored], [NSString stringWithFormat:@"短暂漏扫 B 再恢复后应保留第 2 页，实际剩 %lu 页", (unsigned long)restored.count]);
        {
            NSMutableArray *items = [NSMutableArray arrayWithCapacity:4000];
            for (int i = 0; i < 4000; i++) {
                LGSourceApp *entry = [LGSourceApp new];
                entry.bundleId = @(i).stringValue;
                [items addObject:entry];
            }
            check(LGMergeSources(items).count == items.count, @"大批量合并保留全部不同应用");
        }
        NSURL *launch = LCGuestLaunchURL(@"livecontainer", @"App & Demo.app", @"UUID / 1", YES);
        NSURLComponents *launchComponents = [NSURLComponents componentsWithURL:launch resolvingAgainstBaseURL:NO];
        NSMutableDictionary *query = [NSMutableDictionary new];
        for (NSURLQueryItem *item in launchComponents.queryItems) if (item.name && item.value) query[item.name] = item.value;
        check([launchComponents.host isEqual:@"livecontainer-launch"] &&
              [query[@"bundle-name"] isEqual:@"App & Demo.app"] &&
              [query[@"container-folder-name"] isEqual:@"UUID / 1"] &&
              [query[@"folder-name"] isEqual:@"App & Demo.app"], @"统一启动 URL 对特殊字符安全编码并保留旧别名");
        check(!LCGuestLaunchURL(@"livecontainer", @"", nil, NO), @"启动 URL 拒绝空应用名");
        NSDictionary *fresh = @{@"LCDataUUID":@"old", @"LCContainers":@[]};
        check(![LCExplicitContainerNames(fresh) containsObject:@"old"] && ![LCExplicitContainerNames(nil) containsObject:@"old"], @"容器选择期间删除的目标不能再启动");
        check([LCGuestLaunchURL(@"livecontainer2",@"Sample.app",@"",NO).query isEqual:@"bundle-name=Sample.app"], @"侧边栏首次启动不发送空容器参数");
        check(!LCExplicitContainerNames(@{@"LCContainers":@[@42]}) &&
              LCExplicitContainerNames(fresh).count == 0, @"区分损坏的容器记录和真正的首次启动");
        check(!LCAppContainer(fresh), @"新副本空容器列表不沿用旧 UUID");
        NSURL *copyURL = LCGuestLaunchURL(@"livecontainer", @"example_123.app", LCAppContainer(fresh), NO);
        check([copyURL.query isEqual:@"bundle-name=example_123.app"], @"首次启动只指定副本目录，由 LC 初始化容器");
        NSArray *profiles = @[@{@"folderName":@"A"}, @{@"folderName":@"B"}];
        check([LCAppContainer(@{@"LCDataUUID":@"old", @"LCContainers":@[profiles[0]]}) isEqual:@"A"], @"失效默认值回退到当前唯一容器");
        check([LCExplicitContainerNames(@{@"LCContainers":profiles}) containsObject:@"B"] &&
              ![LCExplicitContainerNames(@{@"LCContainers":profiles,@"LCDataUUID":@"old"}) containsObject:@"old"], @"只接受仍在当前容器列表内的选择");
        check([LCAppContainer(@{@"LCDataUUID":@"B", @"LCContainers":profiles}) isEqual:@"B"], @"保留有效的多容器默认值");
        check(!LCAppContainer(@{@"LCDataUUID":@"old", @"LCContainers":profiles}), @"多容器无有效默认值时不猜测");
        NSURL *meta = [NSURL fileURLWithPath:[testFile stringByAppendingString:@".info"]];
        NSDictionary *sample = @{@"LCContainers":@[@{@"folderName":@"A"}], @"test":pages};
        if (![sample writeToURL:meta atomically:YES]) return 2;
        check([LCAppContainer(LCAppPlist(meta,NULL)) isEqual:@"A"], @"单容器回退");
        check([LCAppPlist(meta,NULL) isEqual:sample], @"重复读取保留完整元数据");
        if (![@{@"LCDataUUID":@"B"} writeToURL:meta atomically:YES]) return 2;
        check([LCAppContainer(LCAppPlist(meta,NULL)) isEqual:@"B"], @"替换元数据后缓存失效");
        [NSFileManager.defaultManager removeItemAtURL:meta error:nil];
        BOOL exists = YES;
        check(!LCAppPlist(meta,&exists) && !exists, @"删除后清除缓存");
        int held = open([testFile stringByAppendingString:@".lock"].fileSystemRepresentation,O_CREAT|O_RDWR,0600);
        if (held < 0 || flock(held, LOCK_EX|LOCK_NB)) return 2;
        check(!LCCommitConfig(NO, ^(NSMutableDictionary *config){config[@"busy"]=@YES;}), @"外部持锁时结束等待，不覆盖原文件");
        {
            NSURL *restore = [NSURL fileURLWithPath:[testFile stringByAppendingString:@".restore"] isDirectory:YES];
            NSURL *old = [restore URLByAppendingPathComponent:@"Icons/old.png"];
            NSURL *bg = [restore URLByAppendingPathComponent:@"background.jpg"];
            NSData *image = [@"image" dataUsingEncoding:NSUTF8StringEncoding];
            check(!LGRestoreFiles(restore,[NSSet setWithObject:@"old.png"],@{@"old.png":image,@"__background.jpg":image},nil), @"首次恢复图片");
            check(LGRestoreFiles(restore,[NSSet set],@{},@{}) && [[NSData dataWithContentsOfURL:old] isEqual:image] &&
                  [[NSData dataWithContentsOfURL:bg] isEqual:image], @"共享配置锁冲突时撤销图标替换和背景删除");
            check(!LGRestoreFiles(restore,[NSSet set],@{},nil) && ![NSData dataWithContentsOfURL:old] &&
                  ![NSData dataWithContentsOfURL:bg], @"无图备份成功替换旧图片");
        }
        close(held);
        LCCommitConfig(NO, ^(NSMutableDictionary *config){LCUpdateFolder(config,@"screenScaleFolders",@"A",@0.8,NO);});
        LCCommitConfig(NO, ^(NSMutableDictionary *config){LCUpdateFolder(config,@"screenScaleFolders",@"B",@1.2,NO);});
        check([LCLoadSharedConfig()[@"screenScaleFolders"] count] == 2, @"两应用设置独立保留");
        store = [FakeDefaults new];
        store.values = [@{@"LCPlus_ScreenScale_A":@1.5, @"LCSwitcher_ForceAutoRotate_B":@NO,
            @"LCPlus_BeadCenterYRatio":@0.6, LCPlusLegacySharedConfigUDKey:@{@"beadStyle":@"old"},
            LGColumns:@7, LGTitleX:@20, LGSpaces:pages, LGFolders:groups, LGFollowSort:@YES, LGManualPinned:@YES, LGManualOrigin:@"test", LGLastAutomatic:@"alphabetical", LGCustomizations:@{@"A":@"test"},
            @"LCAltStoreSourceURLs":@[@"https://example.org"], @"LCCustomSortOrder":@[@"A"], @"other":@YES} mutableCopy];
        if (![@{@"beadStyle":@"old"} writeToFile:LCSharedConfigLegacyPath() atomically:YES]) return 2;
        NSURL *root = [[NSURL fileURLWithPath:testFile] URLByDeletingLastPathComponent];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSURL *localApps = [root URLByAppendingPathComponent:@"scan-local"];
        NSURL *sharedApps = [root URLByAppendingPathComponent:@"scan-shared"];
        NSDictionary *(^infoFor)(NSString *) = ^NSDictionary *(NSString *name) {
            return @{@"CFBundleIdentifier":[@"org.example." stringByAppendingString:name], @"CFBundleDisplayName":name};
        };
        BOOL (^makeApp)(NSURL *, NSString *, NSDictionary *, NSDictionary *) = ^BOOL(NSURL *appsRoot, NSString *name, NSDictionary *info, NSDictionary *lcInfo) {
            NSURL *app = [appsRoot URLByAppendingPathComponent:name];
            if (![fm createDirectoryAtURL:app withIntermediateDirectories:YES attributes:nil error:nil]) return NO;
            if (info && ![info writeToURL:[app URLByAppendingPathComponent:@"Info.plist"] atomically:YES]) return NO;
            if (lcInfo && ![lcInfo writeToURL:[app URLByAppendingPathComponent:@"LCAppInfo.plist"] atomically:YES]) return NO;
            return YES;
        };
        if (!makeApp(localApps,@"A.app",infoFor(@"A"),@{@"LCDataUUID":@"A"}) ||
              !makeApp(localApps,@"B.app",infoFor(@"B"),nil) ||
              !makeApp(localApps,@"Duplicate.app",infoFor(@"local"),nil) ||
              !makeApp(localApps,@"Broken.app",nil,@{@"LCDataUUID":@"broken"}) ||
              !makeApp(sharedApps,@"C.app",infoFor(@"C"),nil) ||
              !makeApp(sharedApps,@"Duplicate.app",infoFor(@"shared"),nil) ||
              ![fm createSymbolicLinkAtURL:[sharedApps URLByAppendingPathComponent:@"Alias.app"] withDestinationURL:[localApps URLByAppendingPathComponent:@"A.app"] error:nil]) return 2;
        NSUInteger ambiguousCount = 0;
        NSArray<LCInstalledAppRecord *> *scanned = LCEnumerateInstalledApps(@[localApps,sharedApps], &ambiguousCount);
        NSMutableDictionary<NSString *, LCInstalledAppRecord *> *byFolder = [NSMutableDictionary new];
        for (LCInstalledAppRecord *record in scanned) byFolder[record.folderName] = record;
        check(scanned.count == 6 && ambiguousCount == 2 && byFolder[@"Duplicate.app"].ambiguous && !byFolder[@"Alias.app"], @"共享扫描标记重名应用并按物理路径去重");
        check(byFolder[@"C.app"].shared && !byFolder[@"A.app"].ambiguous && [byFolder[@"A.app"].metadata[@"LCDataUUID"] isEqual:@"A"], @"共享扫描保留来源根和容器元数据");
        check(!byFolder[@"Broken.app"].info && byFolder[@"Broken.app"].metadataExists, @"共享扫描保留损坏状态供调用方处理");
        NSString *unique = NSUUID.UUID.UUIDString;
        NSString *sharedID = NSUUID.UUID.UUIDString;
        NSURL *appA = [localApps URLByAppendingPathComponent:@"A.app"];
        NSArray *rootsForDelete = @[localApps, sharedApps];
        NSURL *dataRoot = [root URLByAppendingPathComponent:@"Data/Application"];
        NSURL *uniqueURL = [dataRoot URLByAppendingPathComponent:unique];
        for (NSString *folder in @[unique,sharedID])
            if (![fm createDirectoryAtURL:[dataRoot URLByAppendingPathComponent:folder] withIntermediateDirectories:YES attributes:nil error:nil]) return 2;
        NSDictionary *refs = @{@"LCContainers":@[@{@"folderName":sharedID},@{@"folderName":unique}],@"LCDataUUID":unique};
        if (!makeApp(localApps,@"A.app",infoFor(@"A"),refs) ||
            !makeApp(sharedApps,@"C.app",infoFor(@"C"),@{@"LCDataUUID":sharedID.lowercaseString})) return 2;
        check(LCContainerNames(refs).count==2 && !LCContainerNames(@{@"LCContainers":@"bad"}) &&
              !LCContainerNames(@{@"LCContainers":@[@42]}), @"容器去重及异常类型处理");
        check(!LCExclusiveDataURLs(appA,rootsForDelete,@[unique]).count, @"同一应用仍存在共享别名时保留数据");
        if (![fm removeItemAtURL:[sharedApps URLByAppendingPathComponent:@"Alias.app"] error:nil]) return 2;
        NSArray *eligible = LCExclusiveDataURLs(appA,rootsForDelete,LCContainerNames(refs));
        check(eligible.count==1 && [[eligible.firstObject path] isEqual:uniqueURL.path], @"只选择本地独占容器，保留跨目录共用数据");
        check(!LCExclusiveDataURLs(appA,rootsForDelete,@[@"..",@".",@"a/b",@""]).count, @"异常容器名不参与删除");
        NSString *linkID = NSUUID.UUID.UUIDString;
        if (![fm createSymbolicLinkAtURL:[dataRoot URLByAppendingPathComponent:linkID] withDestinationURL:uniqueURL error:nil]) return 2;
        check(!LCExclusiveDataURLs(appA,rootsForDelete,@[linkID]).count, @"跳过符号链接容器");
        if (!makeApp(localApps,@"B.app",infoFor(@"B"),@{@"isHidden":@[]})) return 2;
        BOOL badExists = NO;
        check(!LCAppPlist([localApps URLByAppendingPathComponent:@"B.app/LCAppInfo.plist"],&badExists) && badExists,
              @"损坏的隐藏标记返回读取失败，保留文件存在标记");
        check(!LCExclusiveDataURLs(appA,rootsForDelete,@[unique]).count, @"无法确认其他应用容器时保留数据");
        NSURL *rendered = [root URLByAppendingPathComponent:@"LCGridLayout/RenderedIcons-v1/a.png"];
        NSURL *custom = [root URLByAppendingPathComponent:@"LCGridLayout/Icons/x.png"];
        NSURL *wall = [root URLByAppendingPathComponent:@"LCGridLayout/background.jpg"];
        NSURL *other = [root URLByAppendingPathComponent:@"LCGridLayout/other"];
        for (NSURL *file in @[rendered, custom, wall, other]) {
            if (![fm createDirectoryAtURL:file.URLByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil] ||
                ![sample writeToURL:file atomically:YES]) return 2;
        }
        check([LGGridPreferenceKeys() containsObject:LGFolders] && [LGGridPreferenceKeys() containsObject:LGSpaces] &&
              ![LGGridPreferenceKeys() containsObject:LGTitleFont] && ![LGGridPreferenceKeys() containsObject:LGTitleX] &&
              ![LGGridPreferenceKeys() containsObject:LGManualPinned] && ![LGGridPreferenceKeys() containsObject:LGNative],
              @"备份保留分页和文件夹，排除测量缓存和旧排序开关");
        check([LGReferencedIcons(@{@"a":@{@"icon":@"one.png"}, @"b":@{@"icon":@"one.png"}, @"c":@42,
              @"d":@{@"name":@"test"}}) isEqual:[NSSet setWithObject:@"one.png"]], @"图标引用去重，跳过无图标和损坏条目");
        LGResetGridDefaults((id)store, NO);
        check(LGClearGridFiles(root,root,NO) && ![fm fileExistsAtPath:rendered.path] &&
            [fm fileExistsAtPath:custom.path] && [fm fileExistsAtPath:wall.path], @"清缓存保留自定义图标和背景");
        check(!store.values[LGTitleX] && store.values[LGColumns] && store.values[LGSpaces] &&
            store.values[LGLastAutomatic] && store.values[LGFolders] && store.values[LGFollowSort] && store.values[LGCustomizations] && store.values[@"LCPlus_ScreenScale_A"], @"仅清缓存保留个性化设置");
        check(LCReplaceSharedSettings(nil) && !store.values[@"LCPlus_ScreenScale_A"] &&
            !store.values[@"LCSwitcher_ForceAutoRotate_B"] && !store.values[@"LCPlus_BeadCenterYRatio"] &&
            !store.values[LCPlusLegacySharedConfigUDKey] && ![fm fileExistsAtPath:LCSharedConfigLegacyPath()] &&
            !LCLoadSharedConfig()[@"screenScaleFolders"], @"清除共享配置与旧版偏好");
        store.values[@"LCSwitcher_ScreenScale_OLD"] = @1.5;
        check(!LCPreferenceValueWithLegacyKey((id)store, @"LCPlus_ScreenScale_OLD"), @"重置后不再导入旧客体偏好");
        LGResetGridDefaults((id)store, YES);
        check(LGClearGridFiles(root,root,YES) && ![fm fileExistsAtPath:custom.path] &&
            ![fm fileExistsAtPath:wall.path] && [fm fileExistsAtPath:other.path], @"重置仅移除插件指定文件");
        check(!store.values[LGLastAutomatic] && !store.values[LGManualPinned] && !store.values[LGManualOrigin] && !store.values[LGFolders] && !store.values[LGFollowSort] && !store.values[LGColumns] && !store.values[LGSpaces] && !store.values[LGCustomizations] &&
            store.values[@"LCAltStoreSourceURLs"] && store.values[@"LCCustomSortOrder"] && store.values[@"other"],
            @"重置后保留宿主应用源及原生排序");
        check(LCReplaceSharedSettings(@{@"collapsedOpacity":@0.6,@"beadPinnedRight":@YES}) &&
              LCReplaceSharedSettings(@{@"collapsedOpacity":@0.4}) &&
              !LCLoadSharedConfig()[@"beadPinnedRight"] && [LCLoadSharedConfig()[@"collapsedOpacity"] isEqual:@0.4],
              @"恢复共享设置替换旧值，不保留备份中没有的选项");
        check(LCReplaceSharedSettings(nil) && LGClearGridFiles(root,root,YES), @"重复清理已删除的文件");
    }
    printf("%d 项检查，%d 项失败\n", checks, failures);
    return failures ? 1 : 0;
}
"""
with tempfile.TemporaryDirectory(prefix="lcplus-check-") as tmp:
    path = pathlib.Path(tmp) / "check.m"
    path.write_text(program, encoding="utf-8")
    binary = path.with_suffix("")
    command = ["xcrun", "--sdk", "macosx", "clang", "-Oz", "-fobjc-arc", "-fblocks",
               "-framework", "Foundation", "-framework", "QuartzCore", "-framework", "CoreGraphics", str(path), "-I", str(root), str(root / "LCAppMetadata.m"), str(root / "LCAppLaunch.m"), str(root / "Grid/LGSourceManager.m"), "-o", str(binary)]
    if subprocess.run(command).returncode:
        sys.exit(2)
    config_path = path.with_suffix(".plist")
    run = [str(binary), str(config_path)]
    result = subprocess.run(run)
    if result.returncode:
        sys.exit(result.returncode)
    writers = [subprocess.Popen([*run, str(i)]) for i in range(4)]
    results = [worker.wait() for worker in writers]
    if any(results) or plistlib.loads(config_path.read_bytes()).get("parallel") != {str(i): 9 for i in range(4)}:
        sys.exit("FAIL  进程并发写入")
    print("通过  4 个进程并发写入 40 次")
