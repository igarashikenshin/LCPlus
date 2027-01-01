//
//  LCPlus.h
//  LiveContainer 单任务 & 多任务全能侧边栏切换器插件 (Tweak)
//
//  功能：
//  - 注入到 LiveContainer 单任务（经典单开）客态应用中
//  - 屏幕侧边提供极简半透明磁吸悬浮微珠，支持拖拽、边缘吸附与闲置自动半隐
//  - 点击滑出磨砂玻璃风格抽屉侧边栏，罗列全部已安装的沙盒应用与运行状态
//  - 支持一键平滑无缝切入其他应用，或一键安全退出返回 LiveContainer 宿主主页
//  - 零外部依赖，纯原生 UIKit 实现，轻量、安全、即插即用
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#define LCPLUS_VERSION "1.0.13"

NS_ASSUME_NONNULL_BEGIN

// MARK: - 沙盒应用元数据模型

@interface LCPlusAppInfo : NSObject

@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *folderName;
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, copy) NSString *dataUUID;
@property (nonatomic, strong, nullable) UIImage *icon;
@property (nonatomic, assign) BOOL isJITEnabled;

- (instancetype)initWithName:(NSString *)name
                  folderName:(NSString *)folderName
                    dataUUID:(NSString *)dataUUID
                        icon:(nullable UIImage *)icon
                isJITEnabled:(BOOL)isJITEnabled;

@end

// MARK: - 插件核心中枢 (公开调度 API)

@interface LCPlus : NSObject

/// 单例对象
+ (instancetype)sharedManager;

/// 在当前 WindowScene 上安装/挂载悬浮微珠与侧边栏（若尚未初始化）
+ (void)setupIfNeeded;

/// 扫描已安装应用列表；includeBlocked 为 YES 时包含手动屏蔽应用；
/// 网格会话已解锁隐藏应用时，同时包含 LiveContainer 隐藏应用
+ (NSArray<LCPlusAppInfo *> *)scanInstalledAppsIncludingBlocked:(BOOL)includeBlocked;

/// 网格会话中已解锁隐藏应用时，其他管理列表也允许显示这些应用
+ (void)setHiddenAppsUnlocked:(BOOL)unlocked;
+ (BOOL)hiddenAppsUnlocked;

/// 当前宿主中真正在运行的多任务会话 dataUUID（LC 虚拟窗口 / 窗口模式）
+ (NSSet<NSString *> *)runningMultitaskDataUUIDs;

/// 将正在运行的多任务应用窗口带到前台（不切换、不最小化）
+ (BOOL)bringRunningGuestToFrontWithDataUUID:(NSString *)dataUUID;

/// 关闭指定 dataUUID 的运行中多任务应用窗口
+ (BOOL)closeRunningGuestWithDataUUID:(NSString *)dataUUID;

/// 从当前顶层界面打开微珠设置页
+ (void)presentSettingsFromTopViewController;

/// 多任务宿主模式下直接启动一个客态应用到多任务舞台（不经过 SwiftUI 深链应用查找）
+ (BOOL)launchGuestInMultitaskWithFolderName:(NSString *)folderName
                                      appName:(NSString *)appName
                                     dataUUID:(nullable NSString *)dataUUID
                                        isJIT:(BOOL)isJIT;

/// 打开单个应用的 LCPlus 设置页（自动旋转、屏幕缩放、侧边栏显示）
+ (void)presentAppSettingsForFolder:(NSString *)folderName
                           bundleId:(nullable NSString *)bundleId
                            appName:(nullable NSString *)appName;

/// 展示无缝平滑交接 HUD 并热交接切入目标沙盒应用
+ (void)presentTransitionAndSwitchToApp:(LCPlusAppInfo *)app
                             completion:(nullable void (^)(BOOL finished))completion;

/// 展示无缝平滑交接 HUD 并安全退出客态返回 LiveContainer 宿主主页
+ (void)presentTransitionAndReturnHomeWithCompletion:(nullable void (^)(BOOL finished))completion;

/// 获取 LiveContainer / 宿主的真实 Documents 根目录
+ (NSString *)realHostDocumentsDirectory;

/// 获取当前正在运行的客态应用的文件夹名（如 "YouTube.app"）
+ (NSString *)currentGuestFolderName;

/// 获取宿主主程序的 Bundle Identifier
+ (NSString *)hostBundleIdentifier;

/// 判断当前进程是否正处于 LiveContainer 沙盒客态运行环境
+ (BOOL)isContainerGuestRunning;

@end

NS_ASSUME_NONNULL_END
