#import <UIKit/UIKit.h>
#import "LGSourceManager.h"

FOUNDATION_EXPORT NSString *LGReleaseLabel(NSString *version, NSString *build);
FOUNDATION_EXPORT NSCache<NSString *, UIImage *> *LGSourceIcons(void);

FOUNDATION_EXPORT UIImage *LGSourceThumbnail(NSData *data, NSInteger pixels);

// Decodes a bounded thumbnail off the main thread and completes on the main queue.
FOUNDATION_EXPORT NSURLSessionDataTask *LGLoadSourceImage(NSURL *url, NSInteger pixels, void (^completion)(UIImage *));

@interface LGSourceDetail : UIViewController
@property(nonatomic, strong) LGSourceApp *app;

@property(nonatomic, copy) NSString *installedVersion;
@property(nonatomic, copy) NSString *installedBuild;
@property(nonatomic) BOOL installed;
@property(nonatomic) BOOL canUpdate;
@property(nonatomic, copy) void (^onInstall)(LGSourceApp *);
@end
