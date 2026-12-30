#import "LGInstallSupport.h"
#import "LGSourceManager.h"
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
@end

@implementation LGInstallDownloader {
    NSURL *_url, *_destinationURL;
    NSURLSession *_session;
    NSError *_finishError;
}

- (instancetype)initWithURL:(NSURL *)url destinationURL:(NSURL *)destinationURL {
    if ((self = [super init])) {
        _url = url;
        _destinationURL = destinationURL;
    }
    return self;
}

- (void)startWithGHProxy:(BOOL)enabled {
    if (_session || !self.completionBlock) return;
    NSURL *requestURL = LGPackageURL(_url, enabled);
    NSURLSessionConfiguration *configuration = [requestURL isEqual:_url] ?
        NSURLSessionConfiguration.defaultSessionConfiguration : NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    configuration.timeoutIntervalForRequest = 30;
    configuration.timeoutIntervalForResource = 20 * 60;
    _session = [NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:NSOperationQueue.mainQueue];
    [[_session downloadTaskWithURL:requestURL] resume];
}

- (void)cancel {
    if (!_session) return;
    self.progressBlock = nil;
    self.completionBlock = nil;
    [_session invalidateAndCancel];
    _session = nil;
    [NSFileManager.defaultManager removeItemAtURL:_destinationURL error:nil];
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
      didWriteData:(int64_t)bytes totalBytesWritten:(int64_t)received totalBytesExpectedToWrite:(int64_t)expected {
    if (self.progressBlock) self.progressBlock(received, expected);
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
    didFinishDownloadingToURL:(NSURL *)location {
    if (session != _session) return;
    if ([task.response isKindOfClass:NSHTTPURLResponse.class]) {
        NSInteger status = ((NSHTTPURLResponse *)task.response).statusCode;
        if (status < 200 || status >= 300) {
            _finishError = [NSError errorWithDomain:@"LCPlusInstall" code:status userInfo:@{
                NSLocalizedDescriptionKey:[NSString stringWithFormat:@"下载失败：HTTP %ld", (long)status]}];
            return;
        }
    }
    // Some proxies return a web page with HTTP 200. IPA files begin with a ZIP local header.
    if (task.originalRequest.URL && ![task.originalRequest.URL isEqual:_url]) {
        NSFileHandle *file = [NSFileHandle fileHandleForReadingFromURL:location error:nil];
        NSData *header = [file readDataUpToLength:4 error:nil];
        [file closeAndReturnError:nil];
        if (header.length != 4 || memcmp(header.bytes, "PK\003\004", 4)) {
            _finishError = [NSError errorWithDomain:@"LCPlusInstall" code:1 userInfo:@{
                NSLocalizedDescriptionKey:@"代理未返回有效的安装包"}];
            return;
        }
    }
    // The caller generates a unique destination for each download.
    NSError *error = nil;
    if (![NSFileManager.defaultManager moveItemAtURL:location toURL:_destinationURL error:&error]) _finishError = error;
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (session != _session) return;
    [session finishTasksAndInvalidate];
    _session = nil;
    BOOL proxied = task.originalRequest.URL && ![task.originalRequest.URL isEqual:_url];
    if (proxied && (_finishError || error) && error.code != NSURLErrorCancelled &&
        ![_finishError.domain isEqual:NSCocoaErrorDomain]) {
        _finishError = nil;
        if (self.progressBlock) self.progressBlock(0, -1);
        [self startWithGHProxy:NO];
        return;
    }
    void (^completion)(NSURL *, NSError *) = self.completionBlock;
    self.completionBlock = nil;
    self.progressBlock = nil;
    NSError *failure = _finishError ?: error;
    if (completion) completion(failure ? nil : _destinationURL, failure);
}

@end
