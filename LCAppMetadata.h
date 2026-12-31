#import <Foundation/Foundation.h>

// Shared by the grid and sidebar. Every lookup revalidates the on-disk version.
NS_ASSUME_NONNULL_BEGIN
NSDictionary * _Nullable LCAppPlist(NSURL *url, BOOL * _Nullable exists);
NSString * _Nullable LCAppContainer(NSDictionary * _Nullable meta);
NSArray<NSString *> * _Nullable LCExplicitContainerNames(NSDictionary * _Nullable meta);
NSURL * _Nullable LCSharedAppsRoot(void);
NSArray<NSURL *> *LCAppsRoots(NSURL * _Nullable documents);
void LCClearMetadataCache(void);
/// Returns nil for malformed records, an empty list for apps without data.
NSArray<NSString *> * _Nullable LCContainerNames(NSDictionary * _Nullable metadata);
/// Only local, unshared UUID directories are eligible for deletion.
NSArray<NSURL *> *LCExclusiveDataURLs(NSURL *app, NSArray<NSURL *> *roots, NSArray<NSString *> *requested);

/// One safely enumerated app bundle from a local or shared LC Applications root.
@interface LCInstalledAppRecord : NSObject
@property(nonatomic, strong) NSURL *url;
@property(nonatomic, copy) NSString *folderName;
@property(nonatomic, strong, nullable) NSDictionary *info;
@property(nonatomic, strong, nullable) NSDictionary *metadata;
@property(nonatomic) BOOL metadataExists;
@property(nonatomic) BOOL shared;
@property(nonatomic) BOOL ambiguous;
@end

/// Enumerates physical app bundles once and marks duplicate names across roots.
/// ambiguousCount is the number of ambiguous physical bundle records.
NSArray<LCInstalledAppRecord *> *LCEnumerateInstalledApps(NSArray<NSURL *> *roots, NSUInteger * _Nullable ambiguousCount);

NS_ASSUME_NONNULL_END
