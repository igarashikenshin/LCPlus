#import "LGInstallSupport.h"
#import <QuartzCore/QuartzCore.h>

@implementation LGInstallHUD {
    UILabel *_titleLabel;
    UILabel *_statusLabel;
    UIProgressView *_progressView;
    UIActivityIndicatorView *_spinner;
    UIButton *_cancelButton;
    UIView *_progressRow;
}

- (instancetype)initWithTitle:(NSString *)title status:(NSString *)status {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    self.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.38];

    UIView *card = [UIView new];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    card.layer.cornerRadius = 18.0;
    card.layer.cornerCurve = kCACornerCurveContinuous;
    card.layer.shadowColor = [UIColor blackColor].CGColor;
    card.layer.shadowOpacity = 0.18;
    card.layer.shadowRadius = 24.0;
    card.layer.shadowOffset = CGSizeMake(0.0, 8.0);
    [self addSubview:card];

    UIStackView *stack = [UIStackView new];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.alignment = UIStackViewAlignmentFill;
    stack.spacing = 12.0;
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:stack];

    _titleLabel = [UILabel new];
    _titleLabel.text = title;
    _titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleHeadline];
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _titleLabel.numberOfLines = 0;
    _titleLabel.adjustsFontForContentSizeCategory = YES;
    [stack addArrangedSubview:_titleLabel];

    _statusLabel = [UILabel new];
    _statusLabel.text = status;
    _statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    _statusLabel.textColor = [UIColor secondaryLabelColor];
    _statusLabel.textAlignment = NSTextAlignmentCenter;
    _statusLabel.numberOfLines = 0;
    _statusLabel.adjustsFontForContentSizeCategory = YES;
    [stack addArrangedSubview:_statusLabel];

    _progressRow = [UIView new];
    _progressRow.translatesAutoresizingMaskIntoConstraints = NO;
    [_progressRow.heightAnchor constraintEqualToConstant:24.0].active = YES;
    [stack addArrangedSubview:_progressRow];

    _progressView = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    _progressView.translatesAutoresizingMaskIntoConstraints = NO;
    _progressView.progressTintColor = [UIColor systemBlueColor];
    [_progressRow addSubview:_progressView];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.translatesAutoresizingMaskIntoConstraints = NO;
    _spinner.hidesWhenStopped = YES;
    [_progressRow addSubview:_spinner];

    [NSLayoutConstraint activateConstraints:@[
        [_progressView.leadingAnchor constraintEqualToAnchor:_progressRow.leadingAnchor],
        [_progressView.trailingAnchor constraintEqualToAnchor:_progressRow.trailingAnchor],
        [_progressView.centerYAnchor constraintEqualToAnchor:_progressRow.centerYAnchor],
        [_spinner.centerXAnchor constraintEqualToAnchor:_progressRow.centerXAnchor],
        [_spinner.centerYAnchor constraintEqualToAnchor:_progressRow.centerYAnchor],
    ]];

    _cancelButton = [UIButton buttonWithType:UIButtonTypeSystem];
    UIButtonConfiguration *buttonConfig = [UIButtonConfiguration plainButtonConfiguration];
    buttonConfig.title = @"取消下载";
    buttonConfig.baseForegroundColor = [UIColor systemRedColor];
    _cancelButton.configuration = buttonConfig;
    _cancelButton.translatesAutoresizingMaskIntoConstraints = NO;
    _cancelButton.accessibilityIdentifier = @"LGInstallCancel";
    [_cancelButton addTarget:self action:@selector(cancelTapped) forControlEvents:UIControlEventTouchUpInside];
    [stack addArrangedSubview:_cancelButton];

    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:card.topAnchor constant:22.0],
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20.0],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20.0],
        [stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-14.0],
        [card.widthAnchor constraintEqualToConstant:300.0],
        [card.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
    ]];

    _progressView.progress = 0.0;
    _cancelButton.hidden = NO;
    return self;
}

- (void)setStatus:(NSString *)status progress:(float)progress {
    _statusLabel.text = status;
    _progressView.hidden = NO;
    [_spinner stopAnimating];
    _progressView.progress = MIN(1.0f, MAX(0.0f, progress));
}

- (void)setIndeterminateWithStatus:(NSString *)status {
    _statusLabel.text = status;
    _progressView.hidden = YES;
    [_spinner startAnimating];
}

- (void)setCancelVisible:(BOOL)visible {
    _cancelButton.hidden = !visible;
    _cancelButton.enabled = visible;
}

- (void)cancelTapped {
    void (^cancel)(void) = self.onCancel;
    if (cancel) cancel();
}

- (void)dismiss {
    self.onCancel = nil;
    [self removeFromSuperview];
}

@end

@interface LGInstallDownloader () <NSURLSessionDownloadDelegate>
@property(nonatomic, strong) NSURL *url;
@property(nonatomic, strong) NSURL *destinationURL;
@property(nonatomic, strong, nullable) NSURLSession *session;
@property(nonatomic, strong, nullable) NSURLSessionDownloadTask *task;
@property(nonatomic, strong, nullable) NSURL *downloadedURL;
@property(nonatomic, strong, nullable) NSError *finishError;
@property(nonatomic, assign) BOOL reported;
@property(nonatomic, assign) BOOL cancelled;
@end

@implementation LGInstallDownloader

- (instancetype)initWithURL:(NSURL *)url destinationURL:(NSURL *)destinationURL {
    self = [super init];
    if (!self) return nil;
    _url = url;
    _destinationURL = destinationURL;
    return self;
}

- (void)start {
    if (self.session || self.reported || self.cancelled) return;
    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration defaultSessionConfiguration];
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    configuration.timeoutIntervalForRequest = 30.0;
    configuration.timeoutIntervalForResource = 60.0 * 20.0;
    self.session = [NSURLSession sessionWithConfiguration:configuration
                                                 delegate:self
                                            delegateQueue:[NSOperationQueue mainQueue]];
    self.task = [self.session downloadTaskWithURL:self.url];
    [self.task resume];
}

- (void)cancel {
    if (self.cancelled || self.reported) return;
    self.cancelled = YES;
    self.progressBlock = nil;
    self.completionBlock = nil;
    [self.task cancel];
    self.task = nil;
    [self.session invalidateAndCancel];
    self.session = nil;
    [[NSFileManager defaultManager] removeItemAtURL:self.destinationURL error:nil];
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten
 totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    void (^progress)(int64_t, int64_t) = self.progressBlock;
    if (progress) progress(totalBytesWritten, totalBytesExpectedToWrite);
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location {
    if (self.cancelled) return;
    NSHTTPURLResponse *response = nil;
    if ([downloadTask.response isKindOfClass:NSHTTPURLResponse.class]) {
        response = (NSHTTPURLResponse *)downloadTask.response;
    }
    if (response && (response.statusCode < 200 || response.statusCode >= 300)) {
        self.finishError = [NSError errorWithDomain:@"LCPlusInstall"
                                               code:response.statusCode
                                           userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"下载失败：HTTP %ld", (long)response.statusCode]}];
        return;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtURL:self.destinationURL error:nil];
    NSError *moveError = nil;
    if ([fm moveItemAtURL:location toURL:self.destinationURL error:&moveError]) {
        self.downloadedURL = self.destinationURL;
    } else {
        self.finishError = moveError ?: [NSError errorWithDomain:@"LCPlusInstall"
                                                           code:-1
                                                       userInfo:@{NSLocalizedDescriptionKey: @"无法保存下载的安装包。"}];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (self.cancelled) {
        [session invalidateAndCancel];
        return;
    }
    if (self.reported) return;
    self.reported = YES;

    NSError *finalError = self.finishError ?: error;
    NSURL *fileURL = self.downloadedURL;
    if (finalError) fileURL = nil;
    if (!fileURL) {
        [[NSFileManager defaultManager] removeItemAtURL:self.destinationURL error:nil];
    }

    void (^completion)(NSURL *, NSError *) = self.completionBlock;
    self.completionBlock = nil;
    self.progressBlock = nil;
    self.task = nil;
    [session invalidateAndCancel];
    self.session = nil;

    if (completion) completion(fileURL, finalError);
}

@end
