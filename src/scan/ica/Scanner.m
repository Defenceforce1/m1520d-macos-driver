// ICA callback contract and parameter names described in Apple's VirtualScanner sample.
#import <Foundation/Foundation.h>
#import <ICADevices/ICADevices.h>
#import <ICADevices/ICD_ScannerCalls.h>
#import <ImageCaptureCore/ImageCaptureConstants.h>
#import <ImageIO/ImageIO.h>
#import <fcntl.h>
#import <math.h>
#import <os/log.h>
#import <sys/stat.h>
#import <unistd.h>
#include "../CaptureResult.h"

extern CGImageRef M1520DICACopyImage(int32_t dpi, int32_t pixelType, int32_t threshold,
                                   int32_t x, int32_t y, int32_t width, int32_t height,
                                   int32_t (*check)(void *), int32_t (*reportRows)(void *, int32_t),
                                   void *context, int32_t *failureCode);

static NSString *const scannerName = @"Lenovo M1520D";
static const int nativeDPI = 600;
static const int platenWidth = 2550; // 8.5-inch flatbed at 300 dpi
static const int a4Width = 2480;
static const int platenHeight = 3506;
static const NSTimeInterval usbDiscoveryGracePeriod = 2.0;

@interface M1520DScanner : NSObject
@property(nonatomic, copy) NSDictionary *settings;
@property(nonatomic) BOOL sessionOpen;
@property(nonatomic) BOOL busy;
@property(nonatomic) BOOL disconnected;
@property(nonatomic) NSTimeInterval usbDiscoveredAt;
@property(nonatomic, strong) NSURL *registrationURL;
@property(nonatomic, copy) NSData *registrationToken;
@end

@implementation M1520DScanner
@end

struct CaptureProgress {
    __unsafe_unretained M1520DScanner *scanner;
    ICAObject device;
    UInt32 width;
    UInt32 height;
    UInt32 stride;
    UInt32 rowsReported;
    ICAError error;
    int32_t captureFailure;
    BOOL cancellationReported;
    BOOL reportsFileRows;
};

static int32_t checkCapture(void *context);
static int32_t reportCapturedRows(void *context, int32_t capturedRows);
static ICAError sendScanNotification(ICAObject object, CFStringRef kind, NSString *path, ICAError status);

static M1520DScanner *scannerForInfo(const ScannerObjectInfo *info)
{
    @synchronized (M1520DScanner.class) {
        return info ? (__bridge M1520DScanner *)(void *)info->privateData : nil;
    }
}

static BOOL isCurrentRegistration(M1520DScanner *scanner)
{
    @synchronized (scanner) {
        return !scanner.registrationToken ||
            [scanner.registrationToken isEqual:[NSData dataWithContentsOfURL:scanner.registrationURL]];
    }
}

static ICAError openUSB(UInt32 location, ScannerObjectInfo *info)
{
    if (!info || location == 0)
        return kICADeviceInvalidParamErr;
    M1520DScanner *scanner = [M1520DScanner new];
    scanner.usbDiscoveredAt = NSProcessInfo.processInfo.systemUptime;
    NSURL *directory = NSFileManager.defaultManager.temporaryDirectory;
    NSString *name = [NSString stringWithFormat:@"io.github.m1520d.ica-%08x.registration", location];
    scanner.registrationURL = [directory URLByAppendingPathComponent:name];
    @synchronized (M1520DScanner.class) {
        info->privateData = (__bridge_retained void *)scanner;
    }
    info->uniqueID = location;
    info->icaObjectInfo.objectType = kICADevice;
    info->icaObjectInfo.objectSubtype = kICADeviceScanner;
    strlcpy((char *)info->name, scannerName.UTF8String, sizeof(info->name));
    os_log_info(OS_LOG_DEFAULT, "M1520D ICA opened the USB device descriptor");
    return noErr;
}

static ICAError openUSBWithPath(UInt32 location, io_string_t path, ScannerObjectInfo *info)
{
    (void)path;
    return openUSB(location, info);
}

static ICAError closeUSB(ScannerObjectInfo *info)
{
    M1520DScanner *scanner = nil;
    @synchronized (M1520DScanner.class) {
        if (info) {
            scanner = (__bridge_transfer M1520DScanner *)(void *)info->privateData;
            info->privateData = NULL;
        }
    }
    if (scanner) {
        @synchronized (scanner) {
            scanner.disconnected = YES;
            scanner.sessionOpen = NO;
            scanner.settings = nil;
        }
    }
    return noErr;
}

static ICAError properties(ScannerObjectInfo *info, CFMutableDictionaryRef output)
{
    if (!scannerForInfo(info) || !output)
        return kICADeviceInvalidParamErr;
    NSDictionary *device = @{
        (__bridge NSString *)kICAUserAssignedDeviceNameKey: scannerName,
        @"supportsICARawFileFormat": @YES,
        @"functionalUnitDescriptions": @[@{@"type": @0}]
    };
    [(__bridge NSMutableDictionary *)output addEntriesFromDictionary:device];
    return noErr;
}

static ICAError openSession(const ScannerObjectInfo *info, ICD_ScannerOpenSessionPB *request)
{
    (void)request;
    M1520DScanner *scanner = scannerForInfo(info);
    @synchronized (scanner) {
        if (!scanner || scanner.sessionOpen || scanner.busy || scanner.disconnected)
            return kICAInvalidSessionErr;
        // Enumeration alone must not replace a descriptor with an open session.
        NSData *token = [NSUUID.UUID.UUIDString dataUsingEncoding:NSUTF8StringEncoding];
        scanner.registrationToken =
            [token writeToURL:scanner.registrationURL options:NSDataWritingAtomic error:NULL] ? token : nil;
        scanner.sessionOpen = YES;
    }
    return noErr;
}

static ICAError closeSession(const ScannerObjectInfo *info, ICD_ScannerCloseSessionPB *request)
{
    (void)request;
    M1520DScanner *scanner = scannerForInfo(info);
    @synchronized (scanner) {
        if (!scanner || !scanner.sessionOpen)
            return kICAInvalidSessionErr;
        scanner.sessionOpen = NO;
        scanner.settings = nil;
    }
    return noErr;
}

static NSDictionary *flatbedCapabilities(void)
{
    NSArray *resolutions = @[@75, @100, @150, @200, @300, @600, @1200];
    NSDictionary *dpi = @{@"type": @"TWON_ENUMERATION", @"value": resolutions, @"default": @4, @"current": @4};
    return @{
        @"ICAP_XRESOLUTION": dpi, @"ICAP_YRESOLUTION": dpi,
        // The physical dimensions below are expressed in native pixels. Default the UI to centimeters.
        @"ICAP_UNITS": @{@"type": @"TWON_ENUMERATION", @"value": @[@0, @1, @5], @"default": @1, @"current": @2},
        @"ICAP_XNATIVERESOLUTION": @{@"type": @"TWON_ONEVALUE", @"value": @(nativeDPI)},
        @"ICAP_YNATIVERESOLUTION": @{@"type": @"TWON_ONEVALUE", @"value": @(nativeDPI)},
        @"ICAP_PHYSICALWIDTH": @{@"type": @"TWON_ONEVALUE", @"value": @(platenWidth * 2)},
        @"ICAP_PHYSICALHEIGHT": @{@"type": @"TWON_ONEVALUE", @"value": @(platenHeight * 2)},
        // TWSS_NONE allows a custom area. TWSS_A4 is the A4 document preset.
        @"ICAP_SUPPORTEDSIZES": @{@"type": @"TWON_ENUMERATION", @"value": @[@0, @1],
                                  @"default": @1, @"current": @1},
        @"ICAP_BITDEPTH": @{@"type": @"TWON_ENUMERATION", @"value": @[@1, @8], @"default": @1, @"current": @1},
        @"ICAP_PIXELTYPE": @{@"type": @"TWON_ENUMERATION", @"value": @[@0, @1, @2], @"default": @1, @"current": @1},
        @"ICAP_THRESHOLD": @{@"type": @"TWON_RANGE", @"min": @0, @"max": @255, @"stepSize": @1,
                            @"default": @128, @"current": @128},
        @"functionalUnits": @{@"availableFunctionalUnitTypes": @[@0], @"selectedFunctionalUnitType": @0},
        @"templateMeasurementUnit": @0
    };
}

static ICAError getParameters(const ScannerObjectInfo *info, ICD_ScannerGetParametersPB *request)
{
    if (!scannerForInfo(info) || !request || !request->theDict)
        return kICADeviceInvalidParamErr;
    ((__bridge NSMutableDictionary *)request->theDict)[@"device"] = flatbedCapabilities();
    return noErr;
}

static ICAError setParameters(const ScannerObjectInfo *info, ICD_ScannerSetParametersPB *request)
{
    M1520DScanner *scanner = scannerForInfo(info);
    if (!scanner || !request || !request->theDict)
        return kICADeviceInvalidParamErr;
    @synchronized (scanner) {
        if (!scanner.sessionOpen || scanner.busy)
            return kICAInvalidSessionErr;
        scanner.settings = (__bridge NSDictionary *)request->theDict;
    }
    return noErr;
}

static NSDictionary *scanValues(NSDictionary *settings)
{
    id values = settings[@"userScanArea"];
    if ([values isKindOfClass:NSArray.class] && [values count] > 1)
        values = values[1];
    return [values isKindOfClass:NSDictionary.class] ? values : settings;
}

static int parameter(NSDictionary *values, NSString *key, int fallback)
{
    id value = values[key];
    if ([value isKindOfClass:NSDictionary.class])
        value = value[@"value"];
    if (![value isKindOfClass:NSNumber.class])
        return fallback;
    double number = [value doubleValue];
    return isfinite(number) && number >= 0 && number <= 100000 ? (int)lround(number) : fallback;
}

static CGImageRef captureImage(NSDictionary *settings, BOOL overview, struct CaptureProgress *progress, int *outputDPI)
{
    NSDictionary *values = scanValues(settings);
    int dpi = overview ? 75 : parameter(values, @"ICAP_XRESOLUTION", 300);
    int pixelType = overview ? 2 : parameter(values, @"ICAP_PIXELTYPE", 1);
    int threshold = parameter(values, @"ICAP_THRESHOLD", 128);
    if (dpi <= 0 || pixelType > 2 || threshold > 255)
        return NULL;
    int x = overview ? 0 : parameter(values, @"offsetX", 0) * 300 / nativeDPI;
    int y = overview ? 0 : parameter(values, @"offsetY", 0) * 300 / nativeDPI;
    int width = overview ? platenWidth : parameter(values, @"width", a4Width * dpi / 300) * 300 / dpi;
    int height = overview ? platenHeight : parameter(values, @"height", platenHeight * dpi / 300) * 300 / dpi;
    if (x >= platenWidth || y >= platenHeight || width < 1 || height < 1 ||
        width > platenWidth + 4 || height > platenHeight + 4)
        return NULL;
    // Clip the region before reporting progress. Use the same pixel edges as
    // ScanRegion, including the square-pixel rows produced at 1200 dpi.
    width = MIN(width, platenWidth - x);
    height = MIN(height, platenHeight - y);
    int verticalDPI = MIN(dpi, nativeDPI);
    progress->width = (UInt32)((x + width) * dpi / 300 - x * dpi / 300);
    progress->height = (UInt32)(((y + height) * verticalDPI / 300 - y * verticalDPI / 300) *
        (dpi / verticalDPI));
    if (!progress->width || !progress->height)
        return NULL;
    if (progress->reportsFileRows) {
        UInt32 bitsPerPixel = pixelType == 2 ? 24u : (pixelType == 0 ? 1u : 8u);
        progress->stride = (progress->width * bitsPerPixel + 7) / 8;
    } else {
        progress->stride = progress->width * (pixelType == 2 ? (overview ? 3u : 4u) : 1u);
    }
    CGImageRef image = M1520DICACopyImage(dpi, pixelType, threshold, x, y, width, height, checkCapture,
        progress->reportsFileRows ? reportCapturedRows : NULL, progress, &progress->captureFailure);
    if (!image && progress->captureFailure == CAPTURE_CANCELLED && progress->error == noErr)
        progress->error = userCanceledErr;
    *outputDPI = dpi;
    return image;
}

static CFMutableDictionaryRef notification(ICAObject object, CFStringRef kind)
{
    CFMutableDictionaryRef dictionary = CFDictionaryCreateMutable(NULL, 0,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionarySetValue(dictionary, kICANotificationICAObjectKey, (__bridge CFNumberRef)@(object));
    CFDictionarySetValue(dictionary, kICANotificationTypeKey, kind);
    return dictionary;
}

static void reportCancellation(struct CaptureProgress *progress)
{
    if (progress->cancellationReported)
        return;
    progress->cancellationReported =
        sendScanNotification(progress->device, kICANotificationTypeTransactionCanceled, nil, noErr) == noErr;
    if (progress->cancellationReported)
        os_log_info(OS_LOG_DEFAULT, "M1520D ICA cancellation acknowledged");
}

static ICAError reportProgress(struct CaptureProgress *progress, UInt32 rows)
{
    M1520DScanner *scanner = progress->scanner;
    @synchronized (scanner) {
        if (scanner.disconnected)
            progress->error = kICADeviceNotFoundErr;
        else if (!scanner.sessionOpen)
            progress->error = userCanceledErr;
    }
    if (progress->error == noErr && !isCurrentRegistration(scanner))
        progress->error = userCanceledErr;
    if (progress->error != noErr)
        return progress->error;

    CFMutableDictionaryRef dictionary = notification(progress->device, kICANotificationTypeScanProgressStatus);
    if (ICDAddImageInfoToNotificationDictionary(dictionary, progress->width, progress->height,
        progress->stride, progress->rowsReported, rows, 0, NULL) == noErr) {
        ICASendNotificationPB event = {.notificationDictionary = dictionary};
        ICAError status = ICDSendNotificationAndWaitForReply(&event);
        if (status == noErr)
            progress->rowsReported += rows;
        ICAError reply = status == noErr ? (ICAError)event.replyCode : status;
        if (reply == userCanceledErr) {
            progress->error = userCanceledErr;
            // Acknowledge the click while the USB helper stops and releases the current scan.
            reportCancellation(progress);
        } else if (reply == kICAInvalidObjectErr || reply == kICAInvalidSessionErr ||
                   reply == kICADeviceNotFoundErr) {
            // A retired ICA session cannot accept further progress or a page.
            progress->error = userCanceledErr;
        }
    }
    CFRelease(dictionary);
    return progress->error;
}

static int32_t checkCapture(void *context)
{
    return reportProgress(context, 0);
}

static int32_t reportCapturedRows(void *context, int32_t capturedRows)
{
    struct CaptureProgress *progress = context;
    // Reserve completion for the encoded raster, after acquisition succeeds.
    UInt32 rows = MIN((UInt32)MAX(capturedRows, 0), progress->height - 1);
    return rows > progress->rowsReported ?
        reportProgress(progress, rows - progress->rowsReported) : progress->error;
}

// ImageCaptureCore uses the subtype to localize its error. Use Apple's
// translations when available and a fixed device-specific fallback otherwise.
static CFStringRef captureErrorSubtype(int32_t failure)
{
    switch (failure) {
    case CAPTURE_BUSY: return CFSTR("kICAErrStrScannerBusyErr");
    case CAPTURE_WARMING_UP: return CFSTR("kICAErrStrScannerWarmingUpErr");
    case CAPTURE_UNAVAILABLE: return CFSTR("kICAErrStrScannerComErr");
    case CAPTURE_HOME_FAULT: return CFSTR("M1520D 扫描器无法归位（0xE5）。请停止扫描，重启后仍报错请联系售后。");
    case CAPTURE_SLEEPING: return CFSTR("M1520D 仍在休眠。请唤醒设备，确认面板就绪后再试。");
    case CAPTURE_SLEEPING_AFTER_HOME_FAULT: return CFSTR("M1520D 仍在休眠，上次报告的归位故障（0xE5）尚未确认恢复。可短按一次电源键唤醒后再试。");
    case CAPTURE_UNSETTLED: return CFSTR("M1520D 未确认扫描器就绪，本次未启动扫描。如有异响，请停止试扫。");
    case CAPTURE_STOPPED: return CFSTR("M1520D 已停止本次扫描，请查看设备面板。");
    default: return CFSTR("kICAErrStrScanErr");
    }
}

static ICAError sendScanEvent(ICAObject object, CFStringRef kind, NSString *path, ICAError status,
                              CFStringRef subtype)
{
    CFMutableDictionaryRef dictionary = notification(object, kind);
    if (path)
        CFDictionarySetValue(dictionary, kICANotificationScannerDocumentNameKey, (__bridge CFStringRef)path);
    if (status != noErr)
        CFDictionarySetValue(dictionary, kICAErrorKey, (__bridge CFNumberRef)@(status));
    if (subtype)
        CFDictionarySetValue(dictionary, kICANotificationSubTypeKey, subtype);
    ICASendNotificationPB event = {.notificationDictionary = dictionary};
    ICAError result = ICDSendNotification(&event);
    CFRelease(dictionary);
    return result;
}

static ICAError sendScanNotification(ICAObject object, CFStringRef kind, NSString *path, ICAError status)
{
    return sendScanEvent(object, kind, path, status, NULL);
}

static ICAError deliverFile(struct CaptureProgress *progress, NSString *path, BOOL raw)
{
    // ImageKit finishes the result row asynchronously. ScanDone can discard
    // that row even after PageDone has delivered a valid, readable URL.
    struct stat original;
    const char *file = path.fileSystemRepresentation;
    BOOL watchFile = !raw && file && lstat(file, &original) == 0;
    ICAError result = sendScanNotification(progress->device, kICANotificationTypeScannerPageDone,
                                           path, noErr);
    if (result != noErr)
        return result;

    // ImageKit normally replaces the encoded file during postprocessing.
    // Raw scans and clients that keep the original have no such signal.
    // Bound the wait by page size, and leave time for the main-thread update.
    double pixels = (double)progress->width * progress->height;
    NSTimeInterval limit = MIN(3.0, 0.2 + pixels / 50000000.0);
    NSProcessInfo *clock = NSProcessInfo.processInfo;
    NSTimeInterval deadline = clock.systemUptime + limit;
    M1520DScanner *scanner = progress->scanner;
    while (clock.systemUptime < deadline) {
        @synchronized (scanner) {
            if (scanner.disconnected || !scanner.sessionOpen)
                break;
        }
        if (watchFile) {
            struct stat current;
            if (lstat(file, &current) == 0 &&
                (current.st_dev != original.st_dev || current.st_ino != original.st_ino)) {
                [NSThread sleepForTimeInterval:0.05];
                break;
            }
        }
        [NSThread sleepForTimeInterval:0.02];
    }
    return noErr;
}

static void packRGB(unsigned char *pixels, size_t count)
{
    for (size_t pixel = 0; pixel < count; ++pixel)
        memmove(pixels + pixel * 3, pixels + pixel * 4, 3);
}

static ICAError sendOverview(ICAObject object, CGImageRef image)
{
    size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    size_t stride = width * 3;
    CGColorSpaceRef colors = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, width * 4, colors,
        kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(colors);
    if (!context)
        return kICADeviceMemoryAllocationErr;
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
    // The ICA overview notification expects packed RGB with no padding byte per pixel.
    unsigned char *bitmap = CGBitmapContextGetData(context);
    packRGB(bitmap, width * height);
    CFMutableDictionaryRef dictionary = notification(object, kICANotificationTypeScanProgressStatus);
    ICAError result = ICDAddImageInfoToNotificationDictionary(dictionary, (UInt32)width, (UInt32)height,
        (UInt32)stride, 0, (UInt32)height, (UInt32)(stride * height), bitmap);
    if (result == noErr) {
        ICASendNotificationPB event = {.notificationDictionary = dictionary};
        result = ICDSendNotificationAndWaitForReply(&event);
        if (result == noErr && event.replyCode == (UInt32)userCanceledErr)
            result = userCanceledErr;
    }
    CFRelease(dictionary);
    CGContextRelease(context);
    return result;
}

static ICAError sendImageBands(ICAObject object, CGImageRef image)
{
    unsigned width = (unsigned)CGImageGetWidth(image), height = (unsigned)CGImageGetHeight(image);
    BOOL color = CGColorSpaceGetModel(CGImageGetColorSpace(image)) == kCGColorSpaceModelRGB;
    unsigned stride = width * (color ? 4u : 1u);
    CGColorSpaceRef colors = color ? CGColorSpaceCreateDeviceRGB() : CGColorSpaceCreateDeviceGray();
    CGBitmapInfo layout = color ? kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big : (CGBitmapInfo)kCGImageAlphaNone;
    CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, stride, colors, layout);
    CGColorSpaceRelease(colors);
    if (!context)
        return kICADeviceMemoryAllocationErr;
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
    unsigned rowLimit = 512 * 1024 / stride;
    unsigned char *bitmap = CGBitmapContextGetData(context);
    ICAError result = noErr;
    for (unsigned y = 0; y < height && result == noErr;) {
        unsigned rows = MIN(height - y, rowLimit);
        CFMutableDictionaryRef dictionary = notification(object, kICANotificationTypeScanProgressStatus);
        result = ICDAddBandInfoToNotificationDictionary(dictionary, width, height, color ? 32 : 8, 8,
            color ? 3 : 1, 0, color ? 2 : 1, stride, y, rows, stride * rows, bitmap + (size_t)y * stride);
        if (result == noErr) {
            ICASendNotificationPB event = {.notificationDictionary = dictionary};
            result = ICDSendNotificationAndWaitForReply(&event);
            if (result == noErr && event.replyCode == (UInt32)userCanceledErr)
                result = userCanceledErr;
        }
        CFRelease(dictionary);
        y += rows;
    }
    CGContextRelease(context);
    return result;
}

static BOOL writeICARaster(FILE *file, CGImageRef image, int dpi, struct CaptureProgress *progress)
{
    size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    BOOL color = CGColorSpaceGetModel(CGImageGetColorSpace(image)) == kCGColorSpaceModelRGB;
    BOOL mono = CGImageGetBitsPerPixel(image) == 1;
    size_t stride = color ? width * 3 : mono ? (width + 7) / 8 : width;
    size_t drawStride = color ? width * 4 : width;
    const size_t bandRows = 32;
    CGColorSpaceRef colors = CGColorSpaceCreateWithName(color ? kCGColorSpaceSRGB : kCGColorSpaceGenericGrayGamma2_2);
    CGBitmapInfo layout = color ? kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big :
        (CGBitmapInfo)kCGImageAlphaNone;
    CGContextRef context = CGBitmapContextCreate(NULL, width, bandRows, 8, drawStride, colors, layout);
    CGColorSpaceRelease(colors);
    if (!context)
        return NO;

    ICARawFileHeader header = {
        .imageDataOffset = sizeof(header), .version = 1, .imageWidth = (UInt32)width,
        .imageHeight = (UInt32)height, .bytesPerRow = (UInt32)stride, .numberOfComponents = color ? 3 : 1,
        .bitsPerComponent = mono ? 1 : 8, .bitsPerPixel = color ? 24 : mono ? 1 : 8,
        .cgColorSpaceModel = color ? kCGColorSpaceModelRGB : kCGColorSpaceModelMonochrome,
        .bitmapInfo = kCGImageAlphaNone, .orientation = 1, .dpi = (UInt32)dpi
    };
    // ImageKit uses this ColorSync descriptor to read the RGB or gray backing raster.
    snprintf(header.colorSyncModeStr, sizeof(header.colorSyncModeStr), "scanner.reflective.%s.%u",
        color ? "RGB" : "Gray", (unsigned)header.bitsPerComponent);

    BOOL ok = fwrite(&header, sizeof(header), 1, file) == 1;
    unsigned char *pixels = CGBitmapContextGetData(context);
    for (size_t top = 0; ok && top < height; top += bandRows) {
        if (top % (bandRows * 16) == 0 && checkCapture(progress) != noErr) {
            ok = NO;
            break;
        }
        size_t rows = MIN(height - top, bandRows);
        CGImageRef band = CGImageCreateWithImageInRect(image, CGRectMake(0, top, width, rows));
        if (!band) {
            ok = NO;
            break;
        }
        CGContextDrawImage(context, CGRectMake(0, bandRows - rows, width, rows), band);
        CGImageRelease(band);
        if (color)
            packRGB(pixels, width * rows);
        if (mono) {
            for (size_t row = 0; row < rows; ++row) {
                for (size_t x = 0; x < width; x += 8) {
                    unsigned char value = 0;
                    for (size_t bit = 0; bit < 8 && x + bit < width; ++bit)
                        if (pixels[row * width + x + bit] >= 128)
                            value |= 0x80 >> bit;
                    pixels[row * stride + x / 8] = value;
                }
            }
        }
        ok = fwrite(pixels, stride, rows, file) == rows;
    }
    CGContextRelease(context);
    return ok;
}

static NSString *saveICARaw(CGImageRef image, int dpi, NSDictionary *settings, NSString *folder,
                            struct CaptureProgress *progress)
{
    // The client requested an ICA backing file and will encode and save the final document.
    NSString *extension = settings[@"document extension"];
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"] invertedSet];
    if (![extension isKindOfClass:NSString.class] || !extension.length || extension.length > 12 ||
        [extension rangeOfCharacterFromSet:invalid].location != NSNotFound)
        extension = @"raw";
    NSString *pattern = [folder stringByAppendingPathComponent:
        [@".M1520D-XXXXXX" stringByAppendingPathExtension:extension]];
    char *path = strdup(pattern.fileSystemRepresentation);
    if (!path)
        return nil;
    int descriptor = mkstemps(path, (int)extension.length + 1);
    NSString *output = nil;
    if (descriptor >= 0) {
        FILE *file = fdopen(descriptor, "wb");
        BOOL ok = file && writeICARaster(file, image, dpi, progress);
        if (file) {
            if (fclose(file) != 0) ok = NO;
        } else {
            close(descriptor);
        }
        if (ok && checkCapture(progress) == noErr)
            output = [NSFileManager.defaultManager stringWithFileSystemRepresentation:path length:strlen(path)];
        if (!output)
            unlink(path);
    }
    free(path);
    return output;
}

static NSString *saveImage(CGImageRef image, int dpi, NSDictionary *settings, struct CaptureProgress *progress)
{
    NSString *folder = settings[@"document folder"];
    if (![folder isKindOfClass:NSString.class] || ![folder isAbsolutePath])
        return nil;
    NSString *filename = settings[@"document name"];
    if (![filename isKindOfClass:NSString.class] || !filename.length || filename.isAbsolutePath || ![filename.lastPathComponent isEqualToString:filename] ||
        [filename isEqualToString:@"."] || [filename isEqualToString:@".."])
        filename = @"M1520D Scan";

    NSString *format = settings[@"document format"];
    NSDictionary *formats = @{@"public.jpeg": @[@"jpeg", @"jpg", @"jpe"], @"public.png": @[@"png"],
                               @"public.tiff": @[@"tiff", @"tif"], @"com.adobe.pdf": @[@"pdf"]};
    NSArray<NSString *> *extensions = [format isKindOfClass:NSString.class] ? formats[format] : nil;
    if (!extensions) {
        format = @"public.tiff";
        extensions = formats[format];
    }
    NSString *requested = settings[@"document extension"];
    NSString *extension = [requested isKindOfClass:NSString.class] &&
        [extensions containsObject:requested.lowercaseString] ? requested : extensions.firstObject;
    NSMutableData *data = [NSMutableData new];
    if ([format isEqualToString:@"com.adobe.pdf"]) {
        CGDataConsumerRef consumer = CGDataConsumerCreateWithCFData((__bridge CFMutableDataRef)data);
        if (!consumer)
            return nil;
        CGRect paper = CGRectMake(0, 0, CGImageGetWidth(image) * 72.0 / dpi, CGImageGetHeight(image) * 72.0 / dpi);
        CGContextRef pdf = CGPDFContextCreate(consumer, &paper, NULL);
        CGDataConsumerRelease(consumer);
        if (!pdf)
            return nil;
        CGPDFContextBeginPage(pdf, NULL);
        CGContextDrawImage(pdf, paper, image);
        CGPDFContextEndPage(pdf);
        CGPDFContextClose(pdf);
        CGContextRelease(pdf);
    } else {
        CGImageDestinationRef writer = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data,
            (__bridge CFStringRef)format, 1, NULL);
        if (!writer)
            return nil;
        NSMutableDictionary *metadata = [@{(__bridge NSString *)kCGImagePropertyDPIWidth: @(dpi),
                                    (__bridge NSString *)kCGImagePropertyDPIHeight: @(dpi)} mutableCopy];
        if ([format isEqualToString:@"public.jpeg"])
            metadata[(__bridge NSString *)kCGImageDestinationLossyCompressionQuality] = @0.9;
        if ([format isEqualToString:@"public.tiff"])
            metadata[(__bridge NSString *)kCGImagePropertyTIFFDictionary] =
                @{(__bridge NSString *)kCGImagePropertyTIFFCompression: @5}; // LZW
        CGImageDestinationAddImage(writer, image, (__bridge CFDictionaryRef)metadata);
        BOOL ok = CGImageDestinationFinalize(writer);
        CFRelease(writer);
        if (!ok)
            return nil;
    }
    if (checkCapture(progress) != noErr)
        return nil;
    for (unsigned index = 0; index < 1000; ++index) {
        NSString *base = index ? [NSString stringWithFormat:@"%@ %u", filename, index] : filename;
        NSString *path = [folder stringByAppendingPathComponent:[base stringByAppendingPathExtension:extension]];
        NSError *error = nil;
        if ([data writeToFile:path options:NSDataWritingWithoutOverwriting error:&error])
            return path;
        if (error.code != NSFileWriteFileExistsError || ![error.domain isEqualToString:NSCocoaErrorDomain])
            return nil;
    }
    return nil;
}

static ICAError startScan(const ScannerObjectInfo *info, ICD_ScannerStartPB *request)
{
    M1520DScanner *scanner = scannerForInfo(info);
    ICAObject device = info ? info->icaObject : 0;
    NSDictionary *settings;
    @synchronized (scanner) {
        if (!scanner || !scanner.sessionOpen || scanner.busy || !scanner.settings)
            return kICAInvalidSessionErr;
        scanner.busy = YES;
        settings = scanner.settings;
    }

    NSDictionary *values = scanValues(settings);
    BOOL overview = parameter(values, @"progressNotificationWithData", 0) != 0;
    BOOL banded = parameter(values, @"progressNotificationWithScanData", 0) != 0;
    BOOL raw = [values[@"document format"] isEqual:(__bridge NSString *)kICUTTypeRaw];
    int dpi = 0;
    struct CaptureProgress progress = {.scanner = scanner, .device = device, .reportsFileRows = !overview && !banded};
    // macOS may open a provisional USB descriptor and remove it again during enumeration.
    NSTimeInterval graceRemaining = scanner.usbDiscoveredAt + usbDiscoveryGracePeriod -
        NSProcessInfo.processInfo.systemUptime;
    if (overview && graceRemaining > 0)
        [NSThread sleepForTimeInterval:graceRemaining];
    CGImageRef image = NULL;
    if (isCurrentRegistration(scanner))
        image = captureImage(settings, overview, &progress, &dpi);
    else {
        os_log_info(OS_LOG_DEFAULT, "M1520D ICA skipped a superseded USB descriptor");
        progress.error = userCanceledErr;
    }
    ICAError result = progress.error != noErr ? progress.error : kICADeviceInternalErr;
    if (image) {
        if (overview) {
            result = sendOverview(device, image);
            if (result == noErr)
                result = sendScanNotification(device, kICANotificationTypeScannerPageDone, nil, noErr);
        } else if (banded) {
            result = sendImageBands(device, image);
            if (result == noErr)
                result = sendScanNotification(device, kICANotificationTypeScannerPageDone, nil, noErr);
        } else {
            // Use the dimensions of the actual raster for the file handoff.
            progress.width = (UInt32)CGImageGetWidth(image);
            progress.height = (UInt32)CGImageGetHeight(image);
            BOOL color = CGColorSpaceGetModel(CGImageGetColorSpace(image)) == kCGColorSpaceModelRGB;
            size_t bitsPerPixel = color ? 24 : CGImageGetBitsPerPixel(image) == 1 ? 1 : 8;
            progress.stride = (UInt32)((progress.width * bitsPerPixel + 7) / 8);
            NSString *folder = values[@"document folder"];
            NSString *path = nil;
            if (raw && [folder isKindOfClass:NSString.class] && folder.isAbsolutePath)
                path = saveICARaw(image, dpi, values, folder, &progress);
            else if (!raw)
                path = saveImage(image, dpi, values, &progress);
            // The client may decode a second full-size raster as soon as
            // PageDone arrives. Drop our copy before handing off the file.
            CGImageRelease(image);
            image = NULL;
            if (path) {
                // ImageKit resolves result rows to files when they are registered.
                // Publish completion once the file exists and wait for the client
                // before sending PageDone, as with progress during acquisition.
                result = reportProgress(&progress, progress.height - MIN(progress.height, progress.rowsReported));
                if (result == noErr)
                    result = deliverFile(&progress, path, raw);
                if (raw && result != noErr)
                    [NSFileManager.defaultManager removeItemAtPath:path error:NULL];
                os_log(OS_LOG_DEFAULT, "M1520D ICA page delivery (%{public}s): %d",
                    raw ? "raw backing file" : "encoded image", (int)result);
            } else {
                result = progress.error != noErr ? progress.error : kICADeviceInternalErr;
            }
        }
        if (image)
            CGImageRelease(image);
    }
    if (result != noErr && result != userCanceledErr) {
        os_log_error(OS_LOG_DEFAULT, "M1520D ICA scan failed with status %d", (int)result);
        // For a file scan, ImageCaptureCore can report nil to didCompleteScanWithError
        // even when the start request failed. Give it a separate device error event.
        // The overview path already presents its own error. Avoid duplicate alerts
        // on overview failures, cancellation, hot-unplug or a superseded session.
        BOOL active;
        @synchronized (scanner) { active = scanner.sessionOpen && !scanner.disconnected; }
        if (!overview && active && isCurrentRegistration(scanner) && result != kICADeviceNotFoundErr) {
            ICAError sent = sendScanEvent(device, kICANotificationTypeDeviceStatusError, nil, result,
                                         captureErrorSubtype(progress.captureFailure));
            if (sent != noErr)
                os_log_error(OS_LOG_DEFAULT, "M1520D ICA error notification failed: %d", (int)sent);
        }
        // Don't send ScanDone on failure. It can make ImageKit treat an empty job as success.
        result = overview ? ICReturnScannerFailedToCompleteOverviewScan :
            ICReturnScannerFailedToCompleteScan;
        if (request)
            request->header.err = result;
    } else {
        if (result == userCanceledErr)
            reportCancellation(&progress);
        if (request && result == noErr)
            request->header.err = noErr;
        sendScanNotification(device, kICANotificationTypeScannerScanDone, nil, result);
        if (result == userCanceledErr)
            os_log_info(OS_LOG_DEFAULT, "M1520D ICA cancellation complete");
    }
    // Keep this session busy through the terminal reply. A new job must not
    // overtake the current job's ScanDone notification.
    @synchronized (scanner) { scanner.busy = NO; }
    return result;
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        os_log_info(OS_LOG_DEFAULT, "M1520D ICA module launched");
        gICDScannerCallbackFunctions.f_ICD_ScannerOpenUSBDevice = openUSB;
        gICDScannerCallbackFunctions.f_ICD_ScannerOpenUSBDeviceWithIORegPath = openUSBWithPath;
        gICDScannerCallbackFunctions.f_ICD_ScannerCloseDevice = closeUSB;
        gICDScannerCallbackFunctions.f_ICD_ScannerAddPropertiesToCFDictionary = properties;
        gICDScannerCallbackFunctions.f_ICD_ScannerOpenSession = openSession;
        gICDScannerCallbackFunctions.f_ICD_ScannerCloseSession = closeSession;
        gICDScannerCallbackFunctions.f_ICD_ScannerGetParameters = getParameters;
        gICDScannerCallbackFunctions.f_ICD_ScannerSetParameters = setParameters;
        gICDScannerCallbackFunctions.f_ICD_ScannerStart = startScan;
        return ICD_ScannerMain(argc, argv);
    }
}
