#import <Foundation/Foundation.h>
#import <ImageCaptureCore/ImageCaptureCore.h>
#import <ImageIO/ImageIO.h>

// Manual acceptance only. Never invoke a physical scan from a make target.
static BOOL isCandidate(ICDevice *device) {
    NSString *path = device.modulePath.stringByResolvingSymlinksInPath;
    return [path isEqualToString:@"/Applications/M1520D-AirPrint-QA.app/Contents/PlugIns/M1520D-Scanner.app"] &&
           [[[NSBundle bundleWithPath:path] bundleIdentifier] isEqualToString:@"io.github.m1520d.airprint-qa.ica"];
}

static CGRect pageArea(CGSize document, CGSize bed) {
    return CGRectMake(0, 0, MIN(document.width, bed.width), MIN(document.height, bed.height));
}

static BOOL validArea(CGRect area) {
    return CGPointEqualToPoint(area.origin, CGPointZero) &&
        fabs(area.size.width * 300 - 2480) < 1 && fabs(area.size.height * 300 - 3506) < 1;
}

static BOOL validPage(NSURL *url) {
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!source) return NO;
    BOOL valid = NO;
    if ([(__bridge NSString *)CGImageSourceGetType(source) isEqualToString:@"public.jpeg"] &&
        CGImageSourceGetCount(source) == 1) {
        NSDictionary *p = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
        if ([p[(__bridge NSString *)kCGImagePropertyPixelWidth] intValue] == 2480 &&
            [p[(__bridge NSString *)kCGImagePropertyPixelHeight] intValue] == 3506 &&
            fabs([p[(__bridge NSString *)kCGImagePropertyDPIWidth] doubleValue] - 300) < 0.1 &&
            fabs([p[(__bridge NSString *)kCGImagePropertyDPIHeight] doubleValue] - 300) < 0.1) {
            NSDictionary *options = @{(__bridge NSString *)kCGImageSourceShouldCacheImmediately: @YES};
            CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, (__bridge CFDictionaryRef)options);
            valid = image && CGImageGetBitsPerComponent(image) == 8 &&
                CGColorSpaceGetModel(CGImageGetColorSpace(image)) == kCGColorSpaceModelRGB &&
                CGImageSourceGetStatusAtIndex(source, 0) == kCGImageStatusComplete;
            if (image) CGImageRelease(image);
        }
    }
    CFRelease(source);
    return valid;
}

@interface Watch : NSObject <ICDeviceBrowserDelegate,ICScannerDeviceDelegate>
@property (strong) ICScannerDevice *scanner;
@property (strong) NSURL *dest;
@property BOOL done,started,received,completed;
@end
@implementation Watch
- (void)deviceBrowser:(ICDeviceBrowser *)b didAddDevice:(ICDevice *)d moreComing:(BOOL)more {
    if (self.scanner || ![d.name localizedCaseInsensitiveContainsString:@"M1520D"]) return;
    NSLog(@"ICA path %@",d.modulePath);
    if (!isCandidate(d)) return;
    self.scanner=(ICScannerDevice *)d;
    d.delegate=self;
    [d requestOpenSession];
}
- (void)deviceBrowser:(ICDeviceBrowser *)b didRemoveDevice:(ICDevice *)d moreGoing:(BOOL)more {}
- (void)didRemoveDevice:(ICDevice *)d {self.done=YES;}
- (void)device:(ICDevice *)d didOpenSessionWithError:(NSError *)err {
    NSLog(@"open %@",err); if(err) self.done=YES;
}
- (void)device:(ICDevice *)d didCloseSessionWithError:(NSError *)err {self.done=YES;}
- (void)deviceDidBecomeReady:(ICDevice *)d {
    [self performSelector:@selector(whenReady:) withObject:d afterDelay:1.0];
}
- (void)scannerDeviceDidBecomeAvailable:(ICScannerDevice *)d {
    [self performSelector:@selector(whenReady:) withObject:d afterDelay:1.0];
}
- (void)whenReady:(ICDevice *)d {
    ICScannerDevice *s=self.scanner;
    if(self.started || d!=s || !s.hasOpenSession)return;
    ICScannerFunctionalUnitFlatbed *f=(id)s.selectedFunctionalUnit;
    if(!f || f.type!=ICScannerFunctionalUnitTypeFlatbed || f.scanInProgress || f.overviewScanInProgress ||
       ![f.supportedDocumentTypes containsIndex:ICScannerDocumentTypeA4])return;
    self.started=YES;
    if(self.dest) s.downloadsDirectory=self.dest;
    s.transferMode=ICScannerTransferModeFileBased;
    s.documentName=@"M1520D-QA";
    s.documentUTI=@"public.jpeg";
    f.measurementUnit=ICScannerMeasurementUnitInches;
    f.pixelDataType=ICScannerPixelDataTypeRGB;
    f.bitDepth=ICScannerBitDepth8Bits;
    f.resolution=300;
    f.documentType=ICScannerDocumentTypeA4;
    // Setting documentType alone can leave a zero-by-zero selection.
    f.scanArea=pageArea(f.documentSize,f.physicalSize);
    if(!isCandidate(s) || f.measurementUnit!=ICScannerMeasurementUnitInches ||
       f.resolution!=300 || f.pixelDataType!=ICScannerPixelDataTypeRGB || !validArea(f.scanArea)) {
        [s requestCloseSession];
        return;
    }
    NSLog(@"Validated A4, 300 dpi");
    if(self.dest) [s requestScan];
    else { self.completed=YES; [s requestCloseSession]; }
}
- (void)scannerDevice:(ICScannerDevice *)s didScanToURL:(NSURL *)url {
    if(!self.dest || ![url.URLByDeletingLastPathComponent.URLByResolvingSymlinksInPath.path
                       isEqualToString:self.dest.URLByResolvingSymlinksInPath.path]) return;
    self.received=validPage(url);
}
- (void)scannerDevice:(ICScannerDevice *)s didCompleteScanWithError:(NSError *)err {
    self.completed = !err && self.received;
    NSLog(@"A4 JPEG delivered and verified: %d",self.completed);
    [s requestCloseSession];
}
@end
int main(int argc, char **argv) {
 @autoreleasepool {
    if(argc==3 && !strcmp(argv[1],"--check-file"))
        return validPage([NSURL fileURLWithPath:@(argv[2])]) ? 0 : 1;
    if(argc==2 && !strcmp(argv[1],"--self-test")) {
        CGRect a4=pageArea(CGSizeMake(210/25.4,297/25.4),CGSizeMake(8.5,3506/300.0));
        return validArea(a4) && !validArea(CGRectZero) && !validArea(CGRectMake(0,0,8.5,11)) ? 0 : 1;
    }
    BOOL scan=argc==3 && !strcmp(argv[1],"--scan-once");
    if(!scan && !(argc==2 && !strcmp(argv[1],"--check-area")))return 2;
    ICDeviceBrowser *b=[ICDeviceBrowser new];
    Watch *w=[Watch new];
    if(scan) {
        NSURL *dest=[NSURL fileURLWithPath:@(argv[2]) isDirectory:YES];
        NSArray *contents=[NSFileManager.defaultManager contentsOfDirectoryAtPath:dest.path error:NULL];
        if(!contents || contents.count)return 2;
        w.dest=dest;
    }
    b.delegate=w;
    b.browsedDeviceTypeMask=(ICDeviceTypeMask)(ICDeviceTypeMaskScanner|ICDeviceLocationTypeMaskLocal);
    [b start];
    NSTimeInterval start=NSProcessInfo.processInfo.systemUptime;
    while(!w.done && NSProcessInfo.processInfo.systemUptime-start<(w.started?100:12))
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.15]];
    if(w.scanner.hasOpenSession)[w.scanner requestCloseSession];
    [b stop];
    return w.done && w.completed ? 0 : 1;
 }
}
