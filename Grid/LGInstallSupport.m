#import "LGInstallSupport.h"
#import <QuartzCore/QuartzCore.h>

@implementation LGInstallRing {
    CAShapeLayer *_track, *_arc;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.userInteractionEnabled = NO;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.backgroundColor = [UIColor colorWithWhite:0 alpha:0.46];
    _track = [CAShapeLayer layer];
    _arc = [CAShapeLayer layer];
    for (CAShapeLayer *line in @[_track, _arc]) {
        line.fillColor = nil;
        line.strokeColor = [UIColor colorWithWhite:1 alpha:line == _arc ? 1 : 0.32].CGColor;
        line.lineCap = kCALineCapRound;
        [self.layer addSublayer:line];
    }
    [self setProgress:-1];
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat side = MIN(self.bounds.size.width, self.bounds.size.height);
    if (side <= 0) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    UIBezierPath *path = [UIBezierPath bezierPathWithArcCenter:CGPointMake(side/2, side/2)
        radius:side*0.32 startAngle:-M_PI_2 endAngle:3*M_PI_2 clockwise:YES];
    for (CAShapeLayer *line in @[_track, _arc]) {
        line.bounds = CGRectMake(0, 0, side, side);
        line.position = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
        line.path = path.CGPath;
        line.lineWidth = MAX(1.5, side*0.065);
    }
    [CATransaction commit];
}

- (void)setProgress:(float)value {
    BOOL waiting = value < 0;
    BOOL animate = !UIAccessibilityIsReduceMotionEnabled();
    BOOL spinning = [_arc animationForKey:@"waiting"] != nil;
    if (waiting && animate && spinning) return;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CGFloat end = waiting ? 0.24 : MIN(value, 1);
    if (spinning) [_arc removeAnimationForKey:@"waiting"];
    if (waiting && animate) {
        CABasicAnimation *spin = [CABasicAnimation animationWithKeyPath:@"transform.rotation.z"];
        spin.fromValue = @0;
        spin.toValue = @(2*M_PI);
        spin.duration = 0.9;
        spin.repeatCount = HUGE_VALF;
        [_arc addAnimation:spin forKey:@"waiting"];
    }
    if (waiting || !animate || spinning || end < _arc.strokeEnd) [_arc removeAnimationForKey:@"fill"];
    else if (end > _arc.strokeEnd) {
        CABasicAnimation *fill = [CABasicAnimation animationWithKeyPath:@"strokeEnd"];
        fill.fromValue = @((_arc.presentationLayer ?: _arc).strokeEnd);
        fill.toValue = @(end);
        fill.duration = 0.12;
        [_arc addAnimation:fill forKey:@"fill"];
    }
    _arc.strokeEnd = end;
    [CATransaction commit];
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
