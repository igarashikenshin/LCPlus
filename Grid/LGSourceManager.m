#import "LGSourceManager.h"
#import <objc/message.h>

NSString *const LGSourceManagerDidUpdateNotification = @"LCGridLayoutSourceDidUpdate";
NSString *const LGGalleryURL = @"https://raw.githubusercontent.com/bebound/AltGallery/refs/heads/master/all-apps.json";
NSString *const LGAltStoreSourceURLsKey = @"LCAltStoreSourceURLs";

@implementation LGSourceVersion
@end
@implementation LGSourceApp
@end

NSUserDefaults *LGAppGroupDefaults(void) {
    Class utils = NSClassFromString(@"LCSharedUtils");
    SEL getter = NSSelectorFromString(@"appGroupID");
    NSString *groupID = [utils respondsToSelector:getter] ? ((id (*)(id,SEL))objc_msgSend)(utils,getter) : nil;
    if (![groupID isKindOfClass:NSString.class] || groupID.length == 0) return nil;
    return [[NSUserDefaults alloc] initWithSuiteName:groupID];
}

@implementation LGSourceManager {
    NSDictionary<NSString *, NSArray<LGSourceApp *> *> *_lastBatches;
    NSArray<NSString *> *_requestedURLs;
    NSTimeInterval _lastSuccess;
    __weak id _nativeController;
    NSArray *_nativeSnapshot, *_lastWritten;
}

+ (instancetype)shared {
    static LGSourceManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        manager = [LGSourceManager new];
        manager.apps = @[];
        manager.errors = @[];
    });
    return manager;
}

NSComparisonResult LGCompareVersions(NSString *a, NSString *b) {
    if (![a isKindOfClass:NSString.class] || ![b isKindOfClass:NSString.class]) {
        return NSOrderedSame;
    }
    if (!a.length && !b.length) return NSOrderedSame;
    if (!a.length) return NSOrderedAscending;
    if (!b.length) return NSOrderedDescending;
    NSMutableArray<NSString *> *pa = [[a componentsSeparatedByString:@"."] mutableCopy];
    NSMutableArray<NSString *> *pb = [[b componentsSeparatedByString:@"."] mutableCopy];
    NSCharacterSet *nonDigits = NSCharacterSet.decimalDigitCharacterSet.invertedSet;
    while (pa.count > 1 && [pa.lastObject longLongValue] == 0 &&
           [pa.lastObject rangeOfCharacterFromSet:nonDigits].location == NSNotFound) {
        [pa removeLastObject];
    }
    while (pb.count > 1 && [pb.lastObject longLongValue] == 0 &&
           [pb.lastObject rangeOfCharacterFromSet:nonDigits].location == NSNotFound) {
        [pb removeLastObject];
    }
    NSUInteger count = MAX(pa.count, pb.count);
    BOOL hasSuffix = NO;
    for (NSUInteger i = 0; i < count; i++) {
        NSString *sa = i < pa.count ? pa[i] : @"0";
        NSString *sb = i < pb.count ? pb[i] : @"0";
        if ([sa rangeOfCharacterFromSet:nonDigits].location != NSNotFound ||
            [sb rangeOfCharacterFromSet:nonDigits].location != NSNotFound) {
            hasSuffix = YES;
        }
        long long va = sa.longLongValue;
        long long vb = sb.longLongValue;
        if (va != vb) return va > vb ? NSOrderedDescending : NSOrderedAscending;
    }
    if (hasSuffix) return [a localizedStandardCompare:b];
    return NSOrderedSame;
}

// Only proxy public file links. Never forward credentials or signed query strings.
NSURL *LGPackageURL(NSURL *url, BOOL useProxy) {
    if (!useProxy || ![url.scheme.lowercaseString isEqual:@"https"] || url.user || url.password ||
        url.port || url.fragment || (url.query && ![url.query isEqual:@"download=1"] &&
        ![url.query isEqual:@"raw=true"] && ![url.query isEqual:@"raw=1"])) return url;
    NSString *host = url.host.lowercaseString;
    NSArray *path = url.pathComponents;
    if ([host isEqual:@"github.com"]) {
        if (path.count < 6) return url;
        BOOL file = [path[3] isEqual:@"raw"] || [path[3] isEqual:@"blob"];
        BOOL release = path.count >= 7 && [path[3] isEqual:@"releases"] &&
            ([path[4] isEqual:@"download"] || ([path[4] isEqual:@"latest"] && [path[5] isEqual:@"download"]));
        if (!file && !release) return url;
    } else if (![host isEqual:@"raw.githubusercontent.com"] || path.count < 5) return url;
    return [NSURL URLWithString:[@"https://ghproxy.net/" stringByAppendingString:url.absoluteString]] ?: url;
}

NSURL *LGResolveURL(id raw, NSURL *baseURL) {
    if (![raw isKindOfClass:NSString.class] || ![(NSString *)raw length]) return nil;
    NSString *value = [(NSString *)raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!value.length) return nil;
    if ((!baseURL || baseURL.isFileURL) && [value hasPrefix:@"/"]) return [NSURL fileURLWithPath:value];
    NSURL *url = [NSURL URLWithString:value];
    if (url.scheme.length == 0 && baseURL) {
        url = [NSURL URLWithString:value relativeToURL:baseURL].absoluteURL;
    }
    if (url.isFileURL) return (!baseURL || baseURL.isFileURL) ? url : nil;
    NSString *scheme = url.scheme.lowercaseString;
    return ([scheme isEqual:@"https"] || [scheme isEqual:@"http"]) && url.host.length ? url : nil;
}

NSArray<NSString *> *LGSourceURLs(NSUserDefaults *defaults) {
    NSArray *stored = [defaults arrayForKey:LGAltStoreSourceURLsKey];
    if (!stored) stored = [LGAppGroupDefaults() arrayForKey:LGAltStoreSourceURLsKey];
    NSMutableOrderedSet<NSString *> *urls = [NSMutableOrderedSet orderedSet];
    for (id value in ([stored isKindOfClass:NSArray.class] ? stored : @[])) {
        if (![value isKindOfClass:NSString.class]) continue;
        NSString *raw = [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (raw.length) [urls addObject:raw];
    }
    // LC owns the list. An empty list after first use is an intentional deletion.
    NSString *seeded = @"LCPlus.didOfferAltGallery";
    if (![defaults boolForKey:seeded]) {
        if (![urls containsObject:LGGalleryURL]) {
            [urls addObject:LGGalleryURL];
            [defaults setObject:urls.array forKey:LGAltStoreSourceURLsKey];
        }
        [defaults setBool:YES forKey:seeded];
    }
    return urls.array;
}

NSString *LGBuildNumber(NSDictionary *json) {
    for (NSString *key in @[@"buildNumber", @"buildVersion"]) {
        id value = json[key];
        if ([value isKindOfClass:NSNumber.class]) return [value stringValue];
        if ([value isKindOfClass:NSString.class] && [value length]) return value;
    }
    return @"";
}

NSComparisonResult LGCompareRelease(NSString *a, NSString *buildA, NSString *b, NSString *buildB) {
    NSComparisonResult result = LGCompareVersions(a, b);
    return result == NSOrderedSame ? LGCompareVersions(buildA ?: @"", buildB ?: @"") : result;
}

static BOOL LGNewer(LGSourceVersion *a, LGSourceVersion *b) {
    return !b || LGCompareRelease(a.version, a.buildVersion, b.version, b.buildVersion) == NSOrderedDescending;
}

NSDictionary<NSString *, LGSourceApp *> *LGMergeSources(NSArray<LGSourceApp *> *collected) {
    NSMutableDictionary<NSString *, LGSourceApp *> *byID = [NSMutableDictionary new];
    for (LGSourceApp *item in collected) {
        if (item.bundleId.length && LGNewer(item.latestVersion, byID[item.bundleId].latestVersion))
            byID[item.bundleId] = item;
    }
    return byID;
}

static NSString *LGSourceText(id value) {
    return [value isKindOfClass:NSString.class] ?
        [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet] : @"";
}

static NSArray<NSString *> *LGSourceCategories(NSDictionary *app) {
    static NSDictionary *names;
    static NSCharacterSet *delimiters, *separators;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        delimiters = [NSCharacterSet characterSetWithCharactersInString:@",，;；"];
        separators = [NSCharacterSet characterSetWithCharactersInString:@" -_&"];
        names = @{@"utilities":@"工具", @"tools":@"工具", @"games":@"游戏", @"game":@"游戏",
            @"social":@"社交", @"socialnetworking":@"社交", @"entertainment":@"娱乐",
            @"music":@"音乐", @"productivity":@"效率", @"lifestyle":@"生活",
            @"photoandvideo":@"摄影与录像", @"photovideo":@"摄影与录像", @"education":@"教育",
            @"developer":@"开发工具", @"developertools":@"开发工具", @"news":@"新闻",
            @"healthandfitness":@"健康健身", @"books":@"图书", @"other":@"其他"};
    });
    if (!app[@"category"] && !app[@"categories"] && !app[@"tags"] && !app[@"tag"]) return @[@"未分类"];
    NSMutableArray *labels = [NSMutableArray new];
    NSMutableSet *seen = [NSMutableSet new];
    for (NSString *field in @[@"category", @"categories", @"tags", @"tag"]) {
        id raw = app[field];
        if (!raw) continue;
        for (id value in [raw isKindOfClass:NSArray.class] ? raw : @[raw]) {
            id text = [value isKindOfClass:NSDictionary.class] ? (value[@"name"] ?: value[@"title"]) : value;
            for (NSString *part in [LGSourceText(text) componentsSeparatedByCharactersInSet:delimiters]) {
                NSString *label = LGSourceText(part);
                if (!label.length) continue;
                NSString *key = [[label.lowercaseString componentsSeparatedByCharactersInSet:separators] componentsJoinedByString:@""];
                label = names[key] ?: label;
                if ([seen containsObject:label.lowercaseString]) continue;
                [seen addObject:label.lowercaseString];
                [labels addObject:label];
            }
        }
    }
    return labels.count ? labels : @[@"未分类"];
}

static NSArray<NSURL *> *LGSourceScreenshots(id items, NSURL *baseURL) {
    if (![items isKindOfClass:NSArray.class]) return @[];
    NSMutableOrderedSet *urls = [NSMutableOrderedSet new];
    for (id item in items) {
        id raw = [item isKindOfClass:NSDictionary.class] ? (item[@"imageURL"] ?: item[@"url"]) : item;
        NSURL *url = LGResolveURL(raw, baseURL);
        if (url) [urls addObject:url];
        if (urls.count == 10) break;
    }
    return urls.array;
}

static void LGReadVersionDetails(LGSourceVersion *release, NSDictionary *row, BOOL legacy) {
    NSString *notes = LGSourceText(row[@"versionDescription"]);
    if (!notes.length && !legacy) notes = LGSourceText(row[@"localizedDescription"]);
    if (!notes.length) notes = LGSourceText(row[@"releaseNotes"]);
    release.releaseNotes = notes;
    release.releaseDate = LGSourceText(row[legacy ? @"versionDate" : @"date"]);
    if (!release.releaseDate.length) release.releaseDate = LGSourceText(row[@"date"]);
    id size = row[@"size"];
    if ([size isKindOfClass:NSString.class] || [size isKindOfClass:NSNumber.class])
        release.downloadSize = MAX(0, [size longLongValue]);
}

static NSDate *LGPublishedDate(NSString *text) {
    if (!text.length) return nil;
    static NSISO8601DateFormatter *plain, *fraction;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        plain = [NSISO8601DateFormatter new];
        fraction = [NSISO8601DateFormatter new];
        fraction.formatOptions |= NSISO8601DateFormatWithFractionalSeconds;
    });
    if (text.length == 10) text = [text stringByAppendingString:@"T00:00:00Z"];
    return [([text containsString:@"."] ? fraction : plain) dateFromString:text];
}

LGSourceVersion *LGBestVersionForApp(NSDictionary *app, NSURL *baseURL) {
    NSArray *versions = [app[@"versions"] isKindOfClass:NSArray.class] ? app[@"versions"] : @[];
    LGSourceVersion *best = nil;
    BOOL incompatible = NO;
    for (NSUInteger i = 0; i <= versions.count; i++) {
        BOOL legacy = i == versions.count;
        if (legacy && (best || incompatible)) break;
        NSDictionary *row = legacy ? app : versions[i];
        if (![row isKindOfClass:NSDictionary.class]) continue;
        NSString *version = LGSourceText(row[@"version"]);
        NSURL *download = LGResolveURL(row[@"downloadURL"], baseURL);
        if (!version.length || !download) continue;
        NSString *minimum = LGSourceText(row[@"minOSVersion"]);
        if (!minimum.length) minimum = LGSourceText(app[@"minOSVersion"]);
        if (minimum.length) {
            NSArray *parts = [minimum componentsSeparatedByString:@"."];
            NSOperatingSystemVersion required = { [parts.firstObject integerValue],
                parts.count > 1 ? [parts[1] integerValue] : 0, parts.count > 2 ? [parts[2] integerValue] : 0 };
            if (![NSProcessInfo.processInfo isOperatingSystemAtLeastVersion:required]) {
                incompatible = YES;
                continue;
            }
        }
        LGSourceVersion *candidate = [LGSourceVersion new];
        candidate.version = version;
        candidate.buildVersion = LGBuildNumber(row);
        candidate.downloadURL = download;
        if (!LGNewer(candidate, best)) continue;
        candidate.minimumOS = minimum;
        LGReadVersionDetails(candidate, row, legacy);
        best = candidate;
    }
    if (best && !best.releaseDate.length) best.releaseDate = LGSourceText(app[@"versionDate"]);
    best.published = LGPublishedDate(best.releaseDate);
    return best;
}

NSArray<LGSourceApp *> *LGParseSourceData(NSData *data, NSURL *baseURL, NSError **outError) {
    if (!data.length) {
        if (outError) *outError = [NSError errorWithDomain:@"LCGridLayoutSource" code:1 userInfo:@{NSLocalizedDescriptionKey:@"源返回了空内容"}];
        return nil;
    }
    id rootObject = nil;
    @try {
        rootObject = [NSJSONSerialization JSONObjectWithData:data options:0 error:outError];
    } @catch (__unused NSException *e) {
        rootObject = nil;
    }
    if (![rootObject isKindOfClass:NSDictionary.class]) {
        if (outError && !*outError) *outError = [NSError errorWithDomain:@"LCGridLayoutSource" code:2 userInfo:@{NSLocalizedDescriptionKey:@"源不是有效的 JSON 对象"}];
        return nil;
    }
    NSDictionary *root = (NSDictionary *)rootObject;
    NSString *sourceName = [root[@"name"] isKindOfClass:NSString.class] ? root[@"name"] : (baseURL.host.length ? baseURL.host : baseURL.lastPathComponent);
    id rawApps = root[@"apps"];
    if (![rawApps isKindOfClass:NSArray.class]) {
        if (outError) *outError = [NSError errorWithDomain:@"LCGridLayoutSource" code:3 userInfo:@{NSLocalizedDescriptionKey:@"源缺少有效的 apps 列表"}];
        return nil;
    }
    NSMutableArray<LGSourceApp *> *apps = [NSMutableArray array];
    for (id item in (NSArray *)rawApps) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSDictionary *app = (NSDictionary *)item;
        NSString *bundleId = [app[@"bundleIdentifier"] isKindOfClass:NSString.class] ? app[@"bundleIdentifier"] : nil;
        if (!bundleId.length) continue;
        LGSourceVersion *version = LGBestVersionForApp(app, baseURL);
        if (!version) continue;
        LGSourceApp *entry = [LGSourceApp new];
        entry.bundleId = bundleId;
        entry.categories = LGSourceCategories(app);
        entry.name = [app[@"name"] isKindOfClass:NSString.class] && [app[@"name"] length] ? app[@"name"] : bundleId;
        entry.developerName = [app[@"developerName"] isKindOfClass:NSString.class] ? app[@"developerName"] : @"";
        entry.sourceName = sourceName ?: @"";
        entry.iconURL = LGResolveURL(app[@"iconURL"], baseURL);
        entry.summary = LGSourceText(app[@"localizedDescription"]);
        if (!entry.summary.length) entry.summary = LGSourceText(app[@"description"]);
        entry.subtitle = LGSourceText(app[@"subtitle"]);
        id shots = app[@"screenshots"];
        if ([shots isKindOfClass:NSDictionary.class]) {
            entry.phoneScreenshots = LGSourceScreenshots(shots[@"iphone"], baseURL);
            entry.padScreenshots = LGSourceScreenshots(shots[@"ipad"], baseURL);
        } else {
            entry.phoneScreenshots = LGSourceScreenshots(shots, baseURL);
        }
        if (!entry.phoneScreenshots.count) entry.phoneScreenshots = LGSourceScreenshots(app[@"screenshotURLs"], baseURL);
        entry.latestVersion = version;
        [apps addObject:entry];
    }
    return apps;
}

// LC's source view loads once and later persists its entire cached array.
// Apply its edits to the current list without resurrecting locally removed URLs.
- (void)nativeSourcesAppeared:(id)controller {
    if (_nativeController == controller) return;
    _nativeController = controller;
    _nativeSnapshot = LGSourceURLs(NSUserDefaults.standardUserDefaults);
    _lastWritten = nil;
}

- (NSArray<NSString *> *)sourceURLs {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    NSArray *stored = LGSourceURLs(defaults);
    if (!_nativeController || [_lastWritten isEqual:stored]) return stored;
    NSArray *base = _nativeSnapshot;
    _nativeSnapshot = stored;
    if (!_lastWritten || [base isEqual:_lastWritten]) { _lastWritten = nil; return stored; }
    NSMutableOrderedSet *merged = [NSMutableOrderedSet orderedSetWithArray:_lastWritten];
    for (NSString *url in base) if (![stored containsObject:url]) [merged removeObject:url];
    for (NSString *url in stored) if (![base containsObject:url]) [merged addObject:url];
    _lastWritten = merged.array;
    if (![stored isEqual:_lastWritten]) [defaults setObject:_lastWritten forKey:LGAltStoreSourceURLsKey];
    return _lastWritten;
}

- (void)saveSourceURLs:(NSArray<NSString *> *)urls {
    if (_nativeController) _lastWritten = urls.copy;
    [NSUserDefaults.standardUserDefaults setObject:urls forKey:LGAltStoreSourceURLsKey];
    [self refresh];
}

- (BOOL)isCurrentSourceList {
    return [_requestedURLs isEqual:self.sourceURLs];
}

- (void)refreshIfNeeded {
    if (self.isCurrentSourceList && (self.loading || (_lastSuccess && NSProcessInfo.processInfo.systemUptime - _lastSuccess < 60))) return;
    [self refresh];
}

static NSDictionary *LGIndexBatches(NSArray *urls, NSDictionary *batches, NSArray **sorted) {
    NSMutableArray *collected = [NSMutableArray new];
    for (NSString *source in urls)
        if (batches[source]) [collected addObjectsFromArray:batches[source]];
    NSDictionary *index = LGMergeSources(collected);
    *sorted = [index.allValues sortedArrayUsingComparator:^NSComparisonResult(LGSourceApp *a, LGSourceApp *b) {
        NSComparisonResult order = [a.name localizedCaseInsensitiveCompare:b.name];
        return order == NSOrderedSame ? [a.bundleId compare:b.bundleId] : order;
    }];
    return index;
}

- (void)refresh {
    NSArray<NSString *> *rawSources = self.sourceURLs;
    BOOL changed = ![rawSources isEqual:_requestedURLs];
    if (self.loading && !changed) return;
    _requestedURLs = rawSources;
    _lastSuccess = 0;
    self.hasConfiguredSources = self.loading = rawSources.count > 0;
    if (changed) {
        // Immediately revoke removed sources, including during another refresh.
        NSMutableDictionary *retained = [NSMutableDictionary new];
        for (NSString *url in rawSources) if (_lastBatches[url]) retained[url] = _lastBatches[url];
        _lastBatches = retained;
        NSArray *rows;
        self.appsByBundle = LGIndexBatches(rawSources, retained, &rows);
        self.apps = rows;
        self.errors = rawSources.count ? @[] : @[@"请在「探索 → 软件源」添加 AltStore 或 SideStore 源"];
        [NSNotificationCenter.defaultCenter postNotificationName:LGSourceManagerDidUpdateNotification object:self];
    }
    if (!rawSources.count) return;
    NSDictionary *previous = _lastBatches;
    NSMutableDictionary<NSString *, NSArray<LGSourceApp *> *> *batches = [NSMutableDictionary new];
    NSMutableArray<NSString *> *errors = [NSMutableArray array];
    NSLock *lock = [NSLock new];
    dispatch_group_t group = dispatch_group_create();

    void (^finishSource)(NSData *, NSError *, NSURL *, NSUInteger) = ^(NSData *data, NSError *error, NSURL *url, NSUInteger index) {
        NSError *parseError = nil;
        NSArray<LGSourceApp *> *apps = nil;
        if (!error) apps = LGParseSourceData(data, url, &parseError);
        NSString *source = rawSources[index];
        [lock lock];
        if (!apps) {
            apps = previous[source];
            NSString *message = error.localizedDescription ?: parseError.localizedDescription ?: @"无法读取源";
            [errors addObject:[NSString stringWithFormat:@"%@：%@%@", url.host.length ? url.host : url.lastPathComponent,
                               message, apps ? @"（沿用上次成功结果）" : @""]];
        }
        if (apps) batches[source] = apps;
        [lock unlock];
        dispatch_group_leave(group);
    };

    for (NSUInteger index = 0; index < rawSources.count; index++) {
        NSString *raw = rawSources[index];
        NSURL *url = LGResolveURL(raw, nil);
        if (!url) {
            [lock lock];
            [errors addObject:[NSString stringWithFormat:@"无效的源地址：%@", raw]];
            [lock unlock];
            continue;
        }
        dispatch_group_enter(group);
        if (url.isFileURL) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSError *readError = nil;
                NSData *data = [NSData dataWithContentsOfURL:url options:0 error:&readError];
                finishSource(data, readError, url, index);
            });
        } else {
            NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
            request.cachePolicy = NSURLRequestReloadRevalidatingCacheData;
            request.timeoutInterval = 20.0;
            NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                if (!error && [response isKindOfClass:NSHTTPURLResponse.class]) {
                    NSInteger status = ((NSHTTPURLResponse *)response).statusCode;
                    if (status < 200 || status >= 300) {
                        error = [NSError errorWithDomain:@"LCGridLayoutSource" code:status userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"HTTP %ld", (long)status]}];
                    }
                }
                finishSource(data, error, response.URL ?: url, index);
            }];
            [task resume];
        }
    }

    dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray *apps;
        NSDictionary *index = LGIndexBatches(rawSources, batches, &apps);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->_requestedURLs != rawSources) return;
            if (!self.isCurrentSourceList) {
                self.loading = NO;
                [self refresh];
                return;
            }
            self->_lastBatches = batches;
            if (!errors.count) self->_lastSuccess = NSProcessInfo.processInfo.systemUptime;
            self.appsByBundle = index;
            self.apps = apps;
            self.errors = errors;
            self.loading = NO;
            [[NSNotificationCenter defaultCenter] postNotificationName:LGSourceManagerDidUpdateNotification object:self];
        });
    });
}

@end
