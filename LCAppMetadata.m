#import "LCAppMetadata.h"
#import <objc/message.h>
#import <sys/stat.h>
#import <errno.h>

@interface LCPlistSnapshot : NSObject
@property(nonatomic) struct stat revision;
@property(nonatomic, copy) NSDictionary *values;
@end
@implementation LCPlistSnapshot
@end

static BOOL LCUnchanged(struct stat a, struct stat b) {
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
           a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
           a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec;
}

static NSCache<NSString *, LCPlistSnapshot *> *LCMetadataCache(void) {
    static NSCache<NSString *, LCPlistSnapshot *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        cache = [NSCache new];
        cache.countLimit = 768;
        cache.totalCostLimit = 12 * 1024 * 1024;
    });
    return cache;
}

void LCClearMetadataCache(void) {
    [LCMetadataCache() removeAllObjects];
}

// Validate once per file revision, before either UI consumes typed values.
static BOOL LCValidFields(NSDictionary *values) {
    for (NSString *key in @[@"isHidden", @"isLocked", @"isJITNeeded", @"isJITEnabled", @"doUseLCBundleId", @"classicMode"]) {
        id flag = values[key];
        if (flag && ![flag isKindOfClass:NSNumber.class] && ![flag isKindOfClass:NSString.class]) return NO;
    }
    for (NSString *key in @[@"CFBundleIdentifier", @"CFBundleDisplayName", @"CFBundleName", @"CFBundleExecutable", @"LCDataUUID"]) {
        if (values[key] && ![values[key] isKindOfClass:NSString.class]) return NO;
    }
    return !values[@"LCContainers"] || [values[@"LCContainers"] isKindOfClass:NSArray.class];
}

NSDictionary *LCAppPlist(NSURL *url, BOOL *exists) {
    NSCache *cache = LCMetadataCache();
    NSString *path = url.path;
    if (exists) *exists = YES;
    if (!path.length) return nil;
    struct stat before, after;
    if (stat(path.fileSystemRepresentation, &before)) {
        if (exists) *exists = errno != ENOENT;
        [cache removeObjectForKey:path];
        return nil;
    }
    LCPlistSnapshot *hit = [cache objectForKey:path];
    if (hit && LCUnchanged(hit.revision, before)) return hit.values;
    NSDictionary *values = [NSDictionary dictionaryWithContentsOfFile:path];
    if (!values || !LCValidFields(values) || stat(path.fileSystemRepresentation, &after) || !LCUnchanged(before, after)) return nil;
    LCPlistSnapshot *snapshot = [LCPlistSnapshot new];
    snapshot.revision = after;
    snapshot.values = values;
    [cache setObject:snapshot forKey:path cost:(NSUInteger)after.st_size];
    return values;
}

NSString *LCAppContainer(NSDictionary *meta) {
    id name = meta[@"LCDataUUID"];
    NSString *preferred = [name isKindOfClass:NSString.class] && [name length] ? name : nil;
    id list = meta[@"LCContainers"];
    // Only legacy LC records without a list implicitly own LCDataUUID.
    // An explicit empty list makes LC create a container on first launch.
    if (!list) return preferred;
    if (![list isKindOfClass:NSArray.class]) return nil;
    NSString *only = nil;
    BOOL multiple = NO;
    for (id item in list) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        id folder = item[@"folderName"];
        if (![folder isKindOfClass:NSString.class] || ![folder length]) continue;
        if ([preferred isEqual:folder]) return preferred;
        if (only && ![only isEqual:folder]) multiple = YES;
        only = folder;
    }
    return multiple ? nil : only;
}

NSArray<NSString *> *LCExplicitContainerNames(NSDictionary *meta) {
    return LCContainerNames(@{@"LCContainers":meta[@"LCContainers"] ?: @[]});
}

NSURL *LCSharedAppsRoot(void) {
    Class utils = NSClassFromString(@"LCSharedUtils");
    SEL sel = NSSelectorFromString(@"appGroupPath");
    id value = [utils respondsToSelector:sel] ? ((id (*)(id, SEL))objc_msgSend)(utils, sel) : nil;
    NSURL *group = [value isKindOfClass:NSURL.class] ? value : nil;
    if ([value isKindOfClass:NSString.class] && [value length]) group = [NSURL fileURLWithPath:value];
    if (!group) group = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:@"group.com.SideStore.SideStore"];
    return [group URLByAppendingPathComponent:@"LiveContainer/Applications"];
}

NSArray<NSURL *> *LCAppsRoots(NSURL *documents) {
    NSURL *local = [documents URLByAppendingPathComponent:@"Applications"];
    NSURL *shared = LCSharedAppsRoot();
    if (!local) return shared ? @[shared] : @[];
    if (!shared || [local.URLByResolvingSymlinksInPath.path isEqual:shared.URLByResolvingSymlinksInPath.path]) return @[local];
    return @[local, shared];
}

@implementation LCInstalledAppRecord
@end

NSArray<LCInstalledAppRecord *> *LCEnumerateInstalledApps(NSArray<NSURL *> *roots, NSUInteger *ambiguousCount) {
    NSMutableArray<LCInstalledAppRecord *> *candidates = [NSMutableArray new];
    NSMutableSet<NSString *> *seenPaths = [NSMutableSet new];
    NSMutableSet<NSString *> *seenFolders = [NSMutableSet new];
    NSMutableSet<NSString *> *ambiguousFolders = [NSMutableSet new];
    NSFileManager *fm = NSFileManager.defaultManager;

    for (NSUInteger rootIndex = 0; rootIndex < roots.count; rootIndex++) {
        NSURL *root = roots[rootIndex];
        NSArray<NSURL *> *contents = [fm contentsOfDirectoryAtURL:root
                                      includingPropertiesForKeys:nil
                                                         options:NSDirectoryEnumerationSkipsHiddenFiles
                                                           error:nil] ?: @[];
        for (NSURL *url in contents) {
            NSString *folder = url.lastPathComponent;
            if (![url.pathExtension isEqualToString:@"app"]) continue;
            NSString *resolved = url.URLByResolvingSymlinksInPath.path;
            if (!resolved.length || [seenPaths containsObject:resolved]) continue;
            [seenPaths addObject:resolved];
            if ([seenFolders containsObject:folder]) [ambiguousFolders addObject:folder];
            [seenFolders addObject:folder];

            LCInstalledAppRecord *record = [LCInstalledAppRecord new];
            record.url = url;
            record.folderName = folder;
            record.shared = rootIndex > 0;
            [candidates addObject:record];
        }
    }

    NSUInteger ambiguousRecords = 0;
    for (LCInstalledAppRecord *record in candidates) {
        record.ambiguous = [ambiguousFolders containsObject:record.folderName];
        if (record.ambiguous) ambiguousRecords++;
        record.info = LCAppPlist([record.url URLByAppendingPathComponent:@"Info.plist"], NULL);
        BOOL exists = NO;
        record.metadata = LCAppPlist([record.url URLByAppendingPathComponent:@"LCAppInfo.plist"], &exists);
        record.metadataExists = exists;
    }
    if (ambiguousCount) *ambiguousCount = ambiguousRecords;
    return candidates;
}

NSArray<NSString *> *LCContainerNames(NSDictionary *metadata) {
    id rows = metadata[@"LCContainers"];
    if (rows && ![rows isKindOfClass:NSArray.class]) return nil;
    NSMutableOrderedSet *names = [NSMutableOrderedSet new];
    for (id row in rows) {
        NSString *name = [row isKindOfClass:NSDictionary.class] ? row[@"folderName"] : nil;
        if (![name isKindOfClass:NSString.class] || !name.length) return nil;
        [names addObject:name];
    }
    NSString *primary = metadata[@"LCDataUUID"];
    if (primary && ![primary isKindOfClass:NSString.class]) return nil;
    if (primary.length) [names addObject:primary];
    return names.array;
}

NSArray<NSURL *> *LCExclusiveDataURLs(NSURL *app, NSArray<NSURL *> *roots, NSArray<NSString *> *requested) {
    if (!requested.count || ![app.URLByDeletingLastPathComponent.URLByResolvingSymlinksInPath.path isEqual:roots.firstObject.URLByResolvingSymlinksInPath.path]) return @[];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableSet *used = [NSMutableSet new];
    for (NSURL *root in roots) {
        NSError *error = nil;
        NSArray *items = [fm contentsOfDirectoryAtURL:root includingPropertiesForKeys:nil options:0 error:&error];
        if (!items && error.code != NSFileReadNoSuchFileError) return @[];
        for (NSURL *url in items) {
            if (![url.pathExtension.lowercaseString isEqual:@"app"]) continue;
            if (root == roots.firstObject && [url.lastPathComponent isEqual:app.lastPathComponent]) continue;
            BOOL exists = NO;
            NSDictionary *meta = LCAppPlist([url URLByAppendingPathComponent:@"LCAppInfo.plist"], &exists);
            if (exists && !meta) return @[];
            NSArray *names = LCContainerNames(meta);
            if (!names) return @[];
            for (NSString *name in names) [used addObject:name.lowercaseString];
        }
    }
    NSURL *base = roots.firstObject.URLByDeletingLastPathComponent;
    NSURL *data = [base URLByAppendingPathComponent:@"Data/Application"];
    NSURL *expected = [base.URLByResolvingSymlinksInPath URLByAppendingPathComponent:@"Data/Application"];
    if (![data.URLByResolvingSymlinksInPath.path isEqual:expected.path]) return @[];
    NSMutableArray *result = [NSMutableArray new];
    for (NSString *name in requested) {
        if (name.length != 36 || ![[NSUUID alloc] initWithUUIDString:name] || [used containsObject:name.lowercaseString]) continue;
        NSURL *url = [data URLByAppendingPathComponent:name];
        NSDictionary *attributes = [fm attributesOfItemAtPath:url.path error:nil];
        if ([attributes[NSFileType] isEqual:NSFileTypeDirectory]) [result addObject:url];
    }
    return result;
}
