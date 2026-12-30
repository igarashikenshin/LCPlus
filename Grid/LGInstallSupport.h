#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Follows the target icon as the grid reuses cells. A negative value means waiting.
@interface LGInstallRing : UIView
- (void)setProgress:(float)value;
@end

/// 直接把来源 IPA 下载到本地，再交给 LiveContainer 的原生安装/替换确认流程。
@interface LGInstallDownloader : NSObject
@property(nonatomic, copy, nullable) void (^progressBlock)(int64_t received, int64_t expected);
@property(nonatomic, copy, nullable) void (^completionBlock)(NSURL * _Nullable fileURL, NSError * _Nullable error);
- (instancetype)initWithURL:(NSURL *)url destinationURL:(NSURL *)destinationURL;
- (void)startWithGHProxy:(BOOL)enabled;
- (void)cancel;
@end

NS_ASSUME_NONNULL_END
