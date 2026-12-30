#import "LGSourceDetail.h"
#import <ImageIO/ImageIO.h>

static UILabel *LGDetailText(NSString *text, UIFontTextStyle style, UIColor *color) {
    UILabel *label = [UILabel new];
    label.text = text;
    label.font = [UIFont preferredFontForTextStyle:style];
    label.textColor = color;
    label.adjustsFontForContentSizeCategory = YES;
    label.numberOfLines = 0;
    return label;
}

static UIStackView *LGVerticalStack(CGFloat gap) {
    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = gap;
    return stack;
}

NSString *LGReleaseLabel(NSString *version, NSString *build) {
    if (!version.length) return @"未知版本";
    return build.length ? [NSString stringWithFormat:@"%@ (%@)", version, build] : version;
}

UIImage *LGSourceThumbnail(NSData *data, NSInteger pixels) {
    if (!data.length) return nil;
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source) return nil;
    NSDictionary *options = @{(__bridge id)kCGImageSourceCreateThumbnailFromImageAlways:@YES,
                              (__bridge id)kCGImageSourceCreateThumbnailWithTransform:@YES,
                              (__bridge id)kCGImageSourceThumbnailMaxPixelSize:@(pixels),
                              (__bridge id)kCGImageSourceShouldCacheImmediately:@YES};
    CGImageRef thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    if (!thumb) return nil;
    UIImage *image = [UIImage imageWithCGImage:thumb];
    CGImageRelease(thumb);
    return image;
}

// Accessed on the main queue by the list, detail and install preview.
NSCache<NSString *, UIImage *> *LGSourceIcons(void) {
    static NSCache *icons;
    if (!icons) {
        icons = [NSCache new];
        icons.countLimit = 120;
    }
    return icons;
}

NSURLSessionDataTask *LGLoadSourceImage(NSURL *url, NSInteger pixels, void (^completion)(UIImage *)) {
    void (^decode)(NSData *) = ^(NSData *data) {
        UIImage *image = LGSourceThumbnail(data, pixels);
        dispatch_async(dispatch_get_main_queue(), ^{ completion(image); });
    };
    if (url.isFileURL) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ decode([NSData dataWithContentsOfURL:url]); });
        return nil;
    }
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *res, NSError *err) {
        NSInteger status = [res isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)res).statusCode : 200;
        decode(!err && status >= 200 && status < 300 ? data : nil);
    }];
    [task resume];
    return task;
}

@interface LGSourceDetail ()
@property(nonatomic, strong) UIStackView *body;
@property(nonatomic, strong) NSMutableArray<NSURLSessionDataTask *> *tasks;
@end

@implementation LGSourceDetail

- (void)dealloc {
    for (NSURLSessionDataTask *task in _tasks) [task cancel];
}

- (void)loadImage:(NSURL *)url into:(UIImageView *)view maxPixels:(NSInteger)pixels {
    if (!url) return;
    __weak UIImageView *target = view;
    NSURLSessionDataTask *task = LGLoadSourceImage(url, pixels, ^(UIImage *image) {
        if (!image) return;
        if (pixels == 240) [LGSourceIcons() setObject:image forKey:url.absoluteString];
        target.image = image;
        target.backgroundColor = UIColor.clearColor;
    });
    if (task) [self.tasks addObject:task];
}

- (void)addSection:(NSString *)title text:(NSString *)text {
    if (!text.length) return;
    UIStackView *block = LGVerticalStack(8);
    [block addArrangedSubview:LGDetailText(title, UIFontTextStyleHeadline, UIColor.labelColor)];
    [block addArrangedSubview:LGDetailText(text, UIFontTextStyleBody, UIColor.secondaryLabelColor)];
    [self.body addArrangedSubview:block];
}

- (void)addPreviews {
    BOOL pad = self.traitCollection.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    NSArray<NSURL *> *images = pad ? self.app.padScreenshots : self.app.phoneScreenshots;
    if (!images.count) images = pad ? self.app.phoneScreenshots : self.app.padScreenshots;
    if (!images.count) return;
    UIStackView *block = LGVerticalStack(10);
    [block addArrangedSubview:LGDetailText(@"应用截图", UIFontTextStyleHeadline, UIColor.labelColor)];
    UIScrollView *scroller = [UIScrollView new];
    scroller.showsHorizontalScrollIndicator = NO;
    scroller.decelerationRate = UIScrollViewDecelerationRateFast;
    [block addArrangedSubview:scroller];
    [scroller.heightAnchor constraintEqualToConstant:280].active = YES;
    UIStackView *strip = [UIStackView new];
    strip.translatesAutoresizingMaskIntoConstraints = NO;
    strip.spacing = 12;
    [scroller addSubview:strip];
    UILayoutGuide *guide = scroller.contentLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [strip.topAnchor constraintEqualToAnchor:guide.topAnchor],
        [strip.bottomAnchor constraintEqualToAnchor:guide.bottomAnchor],
        [strip.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor],
        [strip.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor],
        [strip.heightAnchor constraintEqualToAnchor:scroller.frameLayoutGuide.heightAnchor]
    ]];
    for (NSURL *url in images) {
        UIImageView *preview = [UIImageView new];
        preview.contentMode = UIViewContentModeScaleAspectFit;
        preview.clipsToBounds = YES;
        preview.backgroundColor = UIColor.secondarySystemFillColor;
        preview.layer.cornerRadius = 14;
        preview.layer.cornerCurve = kCACornerCurveContinuous;
        [strip addArrangedSubview:preview];
        [preview.widthAnchor constraintEqualToConstant:images == self.app.padScreenshots ? 212 : 142].active = YES;
        [self loadImage:url into:preview maxPixels:840];
    }
    [self.body addArrangedSubview:block];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"应用详情";
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.tasks = [NSMutableArray new];
    UIScrollView *scroll = [UIScrollView new];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    [self.view addSubview:scroll];
    self.body = LGVerticalStack(24);
    self.body.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:self.body];
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    UILayoutGuide *content = scroll.contentLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        [self.body.topAnchor constraintEqualToAnchor:content.topAnchor constant:18],
        [self.body.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
        [self.body.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
        [self.body.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-32],
        [self.body.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor constant:-40]
    ]];
    LGSourceApp *app = self.app;
    LGSourceVersion *release = app.latestVersion;
    UIImage *cached = app.iconURL ? [LGSourceIcons() objectForKey:app.iconURL.absoluteString] : nil;
    UIImageView *icon = [[UIImageView alloc] initWithImage:cached ?: [UIImage systemImageNamed:@"app.fill"]];
    icon.tintColor = UIColor.secondaryLabelColor;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.layer.cornerRadius = 18;
    icon.layer.cornerCurve = kCACornerCurveContinuous;
    icon.clipsToBounds = YES;
    [icon.widthAnchor constraintEqualToConstant:80].active = YES;
    [icon.heightAnchor constraintEqualToConstant:80].active = YES;
    if (!cached) [self loadImage:app.iconURL into:icon maxPixels:240];
    UIStackView *names = LGVerticalStack(5);
    [names addArrangedSubview:LGDetailText(app.name, UIFontTextStyleTitle2, UIColor.labelColor)];
    if (app.developerName.length) [names addArrangedSubview:LGDetailText(app.developerName, UIFontTextStyleSubheadline, UIColor.secondaryLabelColor)];
    if (app.subtitle.length) [names addArrangedSubview:LGDetailText(app.subtitle, UIFontTextStyleFootnote, UIColor.secondaryLabelColor)];
    UIStackView *header = [[UIStackView alloc] initWithArrangedSubviews:@[icon,names]];
    header.alignment = UIStackViewAlignmentCenter;
    header.spacing = 16;
    [self.body addArrangedSubview:header];
    UIStackView *actions = LGVerticalStack(10);
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    BOOL available = !self.installed || self.canUpdate;
    UIButtonConfiguration *config = available ? UIButtonConfiguration.filledButtonConfiguration : UIButtonConfiguration.grayButtonConfiguration;
    config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    config.buttonSize = UIButtonConfigurationSizeLarge;
    config.title = available ? [NSString stringWithFormat:@"%@ %@", self.installed ? @"更新至" : @"安装",release.version] : @"已是最新版本";
    button.configuration = config;
    button.enabled = available;
    button.accessibilityIdentifier = @"LGSourceDetailInstall";
    [button addTarget:self action:@selector(confirmInstall) forControlEvents:UIControlEventTouchUpInside];
    [actions addArrangedSubview:button];
    if (self.installed) {
        NSString *current = [@"已安装 " stringByAppendingString:LGReleaseLabel(self.installedVersion,self.installedBuild)];
        UILabel *label = LGDetailText(current, UIFontTextStyleFootnote, UIColor.secondaryLabelColor);
        label.textAlignment = NSTextAlignmentCenter;
        [actions addArrangedSubview:label];
    }
    [self.body addArrangedSubview:actions];
    [self addPreviews];
    [self addSection:@"应用简介" text:app.summary];
    [self addSection:@"本次更新" text:release.releaseNotes];
    NSMutableArray *rows = [NSMutableArray arrayWithObjects:
        [@"来源    " stringByAppendingString:app.sourceName.length ? app.sourceName : @"未知"],
        [@"版本    " stringByAppendingString:LGReleaseLabel(release.version,release.buildVersion)], nil];
    if (app.categories.count) [rows addObject:[@"分类    " stringByAppendingString:[app.categories componentsJoinedByString:@" · "]]];
    if (release.releaseDate.length) [rows addObject:[@"发布日期    " stringByAppendingString:[release.releaseDate componentsSeparatedByString:@"T"].firstObject]];
    if (release.downloadSize > 0) [rows addObject:[@"下载大小    " stringByAppendingString:[NSByteCountFormatter stringFromByteCount:release.downloadSize countStyle:NSByteCountFormatterCountStyleFile]]];
    if (release.minimumOS.length) [rows addObject:[@"最低系统    iOS " stringByAppendingString:release.minimumOS]];
    [rows addObject:[@"标识符    " stringByAppendingString:app.bundleId]];
    [self addSection:@"应用信息" text:[rows componentsJoinedByString:@"\n\n"]];
}

- (void)confirmInstall {
    if (self.presentedViewController || (self.installed && !self.canUpdate)) return;
    NSString *title = self.installed ? @"覆盖更新" : @"安装应用";
    LGSourceApp *app = self.app;
    NSString *message = [NSString stringWithFormat:@"%@\n版本 %@\n来源 %@", app.name,
                         LGReleaseLabel(app.latestVersion.version, app.latestVersion.buildVersion), app.sourceName];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:self.installed ? @"更新" : @"安装" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        UIViewController *store = weakSelf.tabBarController ?: weakSelf.navigationController;
        void (^install)(LGSourceApp *) = weakSelf.onInstall;
        if (!store.presentingViewController || !install) return;
        [store.presentingViewController dismissViewControllerAnimated:YES completion:^{ install(app); }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
@end
