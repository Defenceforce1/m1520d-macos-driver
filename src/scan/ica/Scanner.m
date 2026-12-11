// ICA callback contract and parameter names described in Apple's VirtualScanner sample.
#import <Foundation/Foundation.h>
#import <ICADevices/ICADevices.h>
#import <ICADevices/ICD_ScannerCalls.h>
#import <ImageCaptureCore/ImageCaptureConstants.h>
#import <ImageIO/ImageIO.h>
#import <math.h>
#import <os/log.h>

extern CFDataRef M1520DICACopyImage(int32_t dpi, int32_t pixelType, int32_t threshold,
                                   int32_t x, int32_t y, int32_t width, int32_t height,
                                   int32_t (*check)(void *), void *context);

static NSString *const scannerName = @"Lenovo M1520D";
static const int nativeDPI = 600;
static const int platenWidth = 2480;
static const int platenHeight = 3506;

@interface M1520DScanner : NSObject
@property(nonatomic, copy) NSDictionary *settings;
@property(nonatomic) BOOL sessionOpen;
@property(nonatomic) BOOL busy;
@property(nonatomic) BOOL disconnected;
@end

@implementation M1520DScanner
@end

struct CaptureProgress {
    __unsafe_unretained M1520DScanner *scanner;
    ICAObject device;
    UInt32 width;
    UInt32 height;
    UInt32 stride;
    ICAError error;
};

static int32_t checkCapture(void *context);

static M1520DScanner *scannerForInfo(const ScannerObjectInfo *info)
{
    return info ? (__bridge M1520DScanner *)(void *)info->privateData : nil;
}

static ICAError openUSB(UInt32 location, ScannerObjectInfo *info)
{
    if (!info || location == 0)
        return kICADeviceInvalidParamErr;
    M1520DScanner *scanner = [M1520DScanner new];
    info->privateData = (__bridge_retained void *)scanner;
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
    if (info && info->privateData) {
        M1520DScanner *scanner = scannerForInfo(info);
        @synchronized (scanner) {
            scanner.disconnected = YES;
            scanner.sessionOpen = NO;
            scanner.settings = nil;
        }
        CFRelease(info->privateData);
        info->privateData = NULL;
    }
    return noErr;
}

static ICAError properties(ScannerObjectInfo *info, CFMutableDictionaryRef output)
{
    if (!scannerForInfo(info) || !output)
        return kICADeviceInvalidParamErr;
    NSDictionary *device = @{
        (__bridge NSString *)kICAUserAssignedDeviceNameKey: scannerName,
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
    int width = overview ? platenWidth : parameter(values, @"width", platenWidth * dpi / 300) * 300 / dpi;
    int height = overview ? platenHeight : parameter(values, @"height", platenHeight * dpi / 300) * 300 / dpi;
    if (x >= platenWidth || y >= platenHeight || width < 1 || height < 1 ||
        width > platenWidth + 4 || height > platenHeight + 4)
        return NULL;
    progress->width = (UInt32)(width * dpi / 300);
    progress->height = (UInt32)(height * dpi / 300);
    progress->stride = progress->width * (pixelType == 2 ? 4u : 1u);
    CFDataRef data = M1520DICACopyImage(dpi, pixelType, threshold, x, y, width, height, checkCapture, progress);
    if (!data)
        return NULL;
    CGImageSourceRef source = CGImageSourceCreateWithData(data, NULL);
    CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
    if (source)
        CFRelease(source);
    CFRelease(data);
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

static int32_t checkCapture(void *context)
{
    struct CaptureProgress *progress = context;
    M1520DScanner *scanner = progress->scanner;
    @synchronized (scanner) {
        if (scanner.disconnected)
            progress->error = kICADeviceNotFoundErr;
        else if (!scanner.sessionOpen)
            progress->error = userCanceledErr;
    }
    if (progress->error != noErr)
        return progress->error;

    // Image Capture supplies its cancellation reply on a scan progress notification.
    // No image rows have been delivered while the USB capture is still running.
    CFMutableDictionaryRef dictionary = notification(progress->device, kICANotificationTypeScanProgressStatus);
    if (ICDAddImageInfoToNotificationDictionary(dictionary, progress->width, progress->height,
        progress->stride, 0, 0, 0, NULL) == noErr) {
        ICASendNotificationPB event = {.notificationDictionary = dictionary};
        if (ICDSendNotificationAndWaitForReply(&event) == noErr && event.replyCode == (UInt32)userCanceledErr)
            progress->error = userCanceledErr;
    }
    CFRelease(dictionary);
    return progress->error;
}

static ICAError sendScanNotification(ICAObject object, CFStringRef kind, NSString *path, ICAError status)
{
    CFMutableDictionaryRef dictionary = notification(object, kind);
    if (path)
        CFDictionarySetValue(dictionary, kICANotificationScannerDocumentNameKey, (__bridge CFStringRef)path);
    if (status != noErr)
        CFDictionarySetValue(dictionary, kICAErrorKey, (__bridge CFNumberRef)@(status));
    ICASendNotificationPB event = {.notificationDictionary = dictionary};
    ICAError result = ICDSendNotification(&event);
    CFRelease(dictionary);
    return result;
}

static ICAError sendOverview(ICAObject object, CGImageRef image)
{
    size_t width = CGImageGetWidth(image), height = CGImageGetHeight(image);
    size_t stride = width * 4;
    CGColorSpaceRef colors = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, stride, colors,
        kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(colors);
    if (!context)
        return kICADeviceMemoryAllocationErr;
    CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
    CFMutableDictionaryRef dictionary = notification(object, kICANotificationTypeScanProgressStatus);
    ICAError result = ICDAddImageInfoToNotificationDictionary(dictionary, (UInt32)width, (UInt32)height,
        (UInt32)stride, 0, (UInt32)height, (UInt32)(stride * height), CGBitmapContextGetData(context));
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

static NSString *saveImage(CGImageRef image, int dpi, NSDictionary *settings)
{
    NSString *folder = settings[@"document folder"];
    if (![folder isKindOfClass:NSString.class] || ![folder isAbsolutePath])
        return nil;
    NSString *filename = settings[@"document name"];
    if (![filename isKindOfClass:NSString.class] || !filename.length || ![filename.lastPathComponent isEqualToString:filename] ||
        [filename isEqualToString:@"."] || [filename isEqualToString:@".."])
        filename = @"M1520D Scan";

    NSString *format = settings[@"document format"];
    NSDictionary *formats = @{@"public.jpeg": @"jpg", @"public.png": @"png", @"public.tiff": @"tiff",
                               @"com.adobe.pdf": @"pdf"};
    NSString *extension = [format isKindOfClass:NSString.class] ? formats[format] : nil;
    if (!extension) {
        format = @"public.tiff";
        extension = @"tiff";
    }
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
        NSDictionary *metadata = @{(__bridge NSString *)kCGImagePropertyDPIWidth: @(dpi),
                                    (__bridge NSString *)kCGImagePropertyDPIHeight: @(dpi)};
        CGImageDestinationAddImage(writer, image, (__bridge CFDictionaryRef)metadata);
        BOOL ok = CGImageDestinationFinalize(writer);
        CFRelease(writer);
        if (!ok)
            return nil;
    }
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
    int dpi = 0;
    struct CaptureProgress progress = {.scanner = scanner, .device = device};
    CGImageRef image = captureImage(settings, overview, &progress, &dpi);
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
            NSString *path = saveImage(image, dpi, values);
            if (path)
                result = sendScanNotification(device, kICANotificationTypeScannerPageDone, path, noErr);
        }
        CGImageRelease(image);
    }
    @synchronized (scanner) { scanner.busy = NO; }
    if (result != noErr && result != userCanceledErr) {
        os_log_error(OS_LOG_DEFAULT, "M1520D ICA scan failed with status %d", (int)result);
        // A ScanDone notification ends the request successfully in Image Capture Core,
        // even with an error key. Fail the start request so ImageKit can reset its scan controls.
        ICAError failure = overview ? ICReturnScannerFailedToCompleteOverviewScan :
            ICReturnScannerFailedToCompleteScan;
        if (request)
            request->header.err = failure;
        return failure;
    }
    sendScanNotification(device, kICANotificationTypeScannerScanDone, nil, result);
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
