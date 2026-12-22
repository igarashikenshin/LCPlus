#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 网格内安装进度浮层：下载阶段可取消，交给 LiveContainer 安装后显示处理/签名进度。
@interface LGInstallHUD : UIView
@property(nonatomic, copy, nullable) void (^onCancel)(void);
- (instancetype)initWithTitle:(NSString *)title status:(NSString *)status;
- (void)setStatus:(NSString *)status progress:(float)progress;
- (void)setIndeterminateWithStatus:(NSString *)status;
- (void)setCancelVisible:(BOOL)visible;
- (void)dismiss;
@end

/// 直接把来源 IPA 下载到本地，再交给 LiveContainer 的原生安装/替换确认流程。
@interface LGInstallDownloader : NSObject
@property(nonatomic, copy, nullable) void (^progressBlock)(int64_t received, int64_t expected);
@property(nonatomic, copy, nullable) void (^completionBlock)(NSURL * _Nullable fileURL, NSError * _Nullable error);
- (instancetype)initWithURL:(NSURL *)url destinationURL:(NSURL *)destinationURL;
- (void)start;
- (void)cancel;
@end

NS_ASSUME_NONNULL_END
