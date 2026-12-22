#import "LCAppLaunch.h"

NSURL *LCGuestLaunchURL(NSString *scheme,
                        NSString *folderName,
                        NSString *containerFolderName,
                        BOOL includeLegacyFolderAlias) {
    if (![scheme isKindOfClass:NSString.class] || !scheme.length ||
        ![folderName isKindOfClass:NSString.class] || !folderName.length) return nil;
    NSURLComponents *components = [NSURLComponents new];
    components.scheme = scheme;
    components.host = @"livecontainer-launch";
    NSMutableArray<NSURLQueryItem *> *items = [NSMutableArray arrayWithObject:
        [NSURLQueryItem queryItemWithName:@"bundle-name" value:folderName]];
    if (containerFolderName != nil) {
        [items addObject:[NSURLQueryItem queryItemWithName:@"container-folder-name" value:containerFolderName]];
    }
    if (includeLegacyFolderAlias) {
        [items addObject:[NSURLQueryItem queryItemWithName:@"folder-name" value:folderName]];
    }
    components.queryItems = items;
    return components.URL;
}
