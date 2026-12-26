#import <UIKit/UIKit.h>
#import "LGSourceManager.h"

@interface LGSourceDetail : UIViewController
@property(nonatomic, strong) LGSourceApp *app;
@property(nonatomic, strong) UIImage *icon;
@property(nonatomic, copy) NSString *installedVersion;
@property(nonatomic, copy) NSString *installedBuild;
@property(nonatomic) BOOL installed;
@property(nonatomic) BOOL canUpdate;
@property(nonatomic) BOOL asNew;
@property(nonatomic, copy) void (^onInstall)(LGSourceApp *);
@end
