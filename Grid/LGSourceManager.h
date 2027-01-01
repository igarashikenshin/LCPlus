#import <Foundation/Foundation.h>

FOUNDATION_EXPORT NSString *const LGSourceManagerDidUpdateNotification;
FOUNDATION_EXPORT NSString *const LGAltStoreSourceURLsKey;
FOUNDATION_EXPORT NSString *const LGGalleryURL;
FOUNDATION_EXPORT NSArray<NSString *> *LGSourceURLs(NSUserDefaults *defaults);
FOUNDATION_EXPORT NSUserDefaults *LGAppGroupDefaults(void);

@interface LGSourceVersion : NSObject
@property(nonatomic, copy) NSString *version;
@property(nonatomic, copy) NSString *buildVersion;
@property(nonatomic, strong) NSURL *downloadURL;
@property(nonatomic, copy) NSString *releaseNotes;
@property(nonatomic, copy) NSString *releaseDate;
@property(nonatomic, strong) NSDate *published;
@property(nonatomic, copy) NSString *minimumOS;
@property(nonatomic) int64_t downloadSize;
@end

@interface LGSourceApp : NSObject
@property(nonatomic, copy) NSString *name;
@property(nonatomic, copy) NSString *bundleId;
@property(nonatomic, copy) NSString *developerName;
@property(nonatomic, copy) NSString *summary;
@property(nonatomic, copy) NSString *subtitle;
@property(nonatomic, copy) NSArray<NSURL *> *phoneScreenshots;
@property(nonatomic, copy) NSArray<NSURL *> *padScreenshots;
@property(nonatomic, copy) NSString *sourceName;
@property(nonatomic, copy) NSArray<NSString *> *categories;
@property(nonatomic, strong) NSURL *iconURL;
@property(nonatomic, strong) LGSourceVersion *latestVersion;
@end

@interface LGSourceManager : NSObject
@property(nonatomic, copy) NSArray<LGSourceApp *> *apps;
@property(nonatomic, copy) NSDictionary<NSString *, LGSourceApp *> *appsByBundle;
@property(nonatomic, copy) NSArray<NSString *> *errors;
@property(nonatomic, assign) BOOL loading;
@property(nonatomic, assign) BOOL hasConfiguredSources;
+ (instancetype)shared;
- (void)refresh;
- (void)refreshIfNeeded;
- (void)nativeSourcesAppeared:(id)controller;
- (NSArray<NSString *> *)sourceURLs;
- (void)saveSourceURLs:(NSArray<NSString *> *)urls;
- (BOOL)isCurrentSourceList;
@end

FOUNDATION_EXPORT NSComparisonResult LGCompareVersions(NSString *a, NSString *b);
FOUNDATION_EXPORT NSURL *LGPackageURL(NSURL *url, BOOL useProxy);
FOUNDATION_EXPORT NSURL *LGResolveURL(id raw, NSURL *baseURL);
FOUNDATION_EXPORT NSComparisonResult LGCompareRelease(NSString *a, NSString *buildA, NSString *b, NSString *buildB);
FOUNDATION_EXPORT NSString *LGBuildNumber(NSDictionary *json);
FOUNDATION_EXPORT NSDictionary<NSString *, LGSourceApp *> *LGMergeSources(NSArray<LGSourceApp *> *collected);
FOUNDATION_EXPORT LGSourceVersion *LGBestVersionForApp(NSDictionary *app, NSURL *baseURL);
FOUNDATION_EXPORT NSArray<LGSourceApp *> *LGParseSourceData(NSData *data, NSURL *baseURL, NSError **outError);
