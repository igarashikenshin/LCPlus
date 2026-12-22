#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Builds a safely escaped LiveContainer launch URL for an installed app.
/// The optional legacy folder alias remains available for older URL handlers.
NSURL * _Nullable LCGuestLaunchURL(NSString *scheme,
                                   NSString *folderName,
                                   NSString * _Nullable containerFolderName,
                                   BOOL includeLegacyFolderAlias);

NS_ASSUME_NONNULL_END
