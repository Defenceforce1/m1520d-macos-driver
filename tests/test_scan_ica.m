#import <assert.h>
#import <sys/stat.h>
#define main scanner_main
#define ICDSendNotification testNotification
#define ICDSendNotificationAndWaitForReply testProgress
#import "../src/scan/ica/Scanner.m"
#undef main

static BOOL overviewExpected, rawExpected, cancelRaw, cancelDuringCapture, edgeCropExpected;
static BOOL failCapture;
static int32_t captureFailure;
static NSString *expectedDetail;
static unsigned terminalReplies, errorNotifications;
static unsigned rawPolls;
static unsigned overviews, pages;
static unsigned cancellations, fileProgressBands;
static const unsigned char markers[4][3] = {{255, 0, 0}, {0, 255, 0}, {0, 0, 255}, {255, 255, 0}};
static NSString *outputPath, *readyPath, *scanDirectory;
static NSSet<NSString *> *filesBeforeScan;
static M1520DScanner *activeScanner;
static BOOL rejectRawDelivery;
static ICAError notificationFailure;
static dispatch_semaphore_t pendingResult;

static void checkSavedPageProgress(CFDictionaryRef dict)
{
    assert(activeScanner.busy && !overviewExpected && !readyPath);
    NSDictionary *image = (__bridge NSDictionary *)CFDictionaryGetValue(dict, kICANotificationImageKey);
    size_t width = [image[(__bridge NSString *)kICANotificationImageWidthKey] unsignedIntValue];
    size_t height = [image[(__bridge NSString *)kICANotificationImageHeightKey] unsignedIntValue];
    size_t rows = [image[(__bridge NSString *)kICANotificationImageNumberOfRowsKey] unsignedIntValue];
    assert(!image[(__bridge NSString *)kICANotificationImageDataKey] && rows == height);
    assert([image[(__bridge NSString *)kICANotificationImageStartRowKey] unsignedIntValue] == 0);
    assert(rawExpected ? width == 17 && height == 70 : width == 4 && height == 4);
    NSArray *contents = [NSFileManager.defaultManager contentsOfDirectoryAtPath:scanDirectory error:NULL];
    NSMutableSet *newFiles = [NSMutableSet setWithArray:contents];
    [newFiles minusSet:filesBeforeScan];
    assert(newFiles.count == 1);
    readyPath = [scanDirectory stringByAppendingPathComponent:newFiles.anyObject];
    assert([NSData dataWithContentsOfFile:readyPath].length > 0);
    ++fileProgressBands;
}

ICAError testNotification(ICASendNotificationPB *event)
{
    CFDictionaryRef dict = event->notificationDictionary;
    CFStringRef kind = CFDictionaryGetValue(dict, kICANotificationTypeKey);
    // The final update uses the same acknowledged progress as acquisition.
    assert(!CFEqual(kind, kICANotificationTypeScanProgressStatus));
    if (CFEqual(kind, kICANotificationTypeDeviceStatusError)) {
        assert(!overviewExpected && activeScanner.busy);
        assert(!CFDictionaryContainsKey(dict, kICANotificationScannerDocumentNameKey));
        assert([(__bridge NSNumber *)CFDictionaryGetValue(dict, kICAErrorKey) intValue] != noErr);
        NSString *detail = (__bridge NSString *)CFDictionaryGetValue(dict, kICANotificationSubTypeKey);
        assert(expectedDetail ? [detail containsString:expectedDetail] : [detail isEqualToString:@"kICAErrStrScanErr"]);
        ++errorNotifications;
    } else if (CFEqual(kind, kICANotificationTypeScannerPageDone)) {
        assert(activeScanner.busy);
        NSString *path = (__bridge NSString *)CFDictionaryGetValue(dict, kICANotificationScannerDocumentNameKey);
        if (path) {
            assert([readyPath isEqualToString:path]);
            readyPath = nil;
        }
        if (rejectRawDelivery)
            return kICADeviceInternalErr;
        outputPath = path;
        assert((outputPath == nil) == overviewExpected);
        if (pendingResult) {
            // Model the host replacing a finished JPEG before binding the
            // row to its final URL. An immediate ScanDone loses the row.
            assert(path && !rawExpected);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 40 * NSEC_PER_MSEC),
                           dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSData *data = [NSData dataWithContentsOfFile:path];
                assert(data.length && [data writeToFile:path options:NSDataWritingAtomic error:NULL]);
                dispatch_semaphore_signal(pendingResult);
            });
        }
        ++pages;
    } else if (CFEqual(kind, kICANotificationTypeTransactionCanceled)) {
        assert(activeScanner.busy);
        assert(!readyPath);
        ++cancellations;
    } else if (CFEqual(kind, kICANotificationTypeScannerScanDone)) {
        ++terminalReplies;
        assert(activeScanner.busy);
        if (pendingResult) {
            assert(dispatch_semaphore_wait(pendingResult, DISPATCH_TIME_NOW) == 0);
            pendingResult = nil;
        }
    }
    return noErr;
}

ICAError testProgress(ICASendNotificationPB *event)
{
    if (notificationFailure != noErr)
        return notificationFailure;
    NSDictionary *image = (__bridge NSDictionary *)CFDictionaryGetValue(
        event->notificationDictionary, kICANotificationImageKey);
    if (cancelRaw && ++rawPolls == 2) {
        if (cancelDuringCapture)
            assert([image[(__bridge NSString *)kICANotificationImageNumberOfRowsKey] unsignedIntValue] == 2);
        event->replyCode = (UInt32)userCanceledErr;
        return noErr;
    }
    unsigned rows = [image[(__bridge NSString *)kICANotificationImageNumberOfRowsKey] unsignedIntValue];
    if (!rows)
        return noErr;
    if (!overviewExpected) {
        checkSavedPageProgress(event->notificationDictionary);
        return noErr;
    }

    size_t width = [image[(__bridge NSString *)kICANotificationImageWidthKey] unsignedIntValue];
    size_t height = [image[(__bridge NSString *)kICANotificationImageHeightKey] unsignedIntValue];
    size_t stride = [image[(__bridge NSString *)kICANotificationImageBytesPerRowKey] unsignedIntValue];
    NSData *data = image[(__bridge NSString *)kICANotificationImageDataKey];
    assert(width == 637 && height == 876 && stride == width * 3);
    assert(data.length == stride * height);
    const unsigned char *pixels = data.bytes;
    size_t corners[] = {0, stride - 3, (height - 1) * stride, height * stride - 3};
    for (unsigned corner = 0; corner < 4; ++corner)
        assert(memcmp(pixels + corners[corner], markers[corner], 3) == 0);
    ++overviews;
    return noErr;
}

CGImageRef M1520DICACopyImage(int32_t dpi, int32_t pixelType, int32_t threshold,
    int32_t x, int32_t y, int32_t width, int32_t height, int32_t (*check)(void *),
    int32_t (*reportRows)(void *, int32_t), void *context, int32_t *failureCode)
{
    (void)threshold;
    if (dpi == 600 || dpi == 1200)
        assert(x == dpi / 600 && y == dpi / 600 && width == 501 && height == 703);
    if (overviewExpected)
        assert(dpi == 75 && pixelType == 2 && x == 0 && y == 0 && width == 637 && height == 876 && !reportRows);
    if (edgeCropExpected)
        assert(dpi == 75 && x == 636 && y == 874 && width == 1 && height == 2);
    ICAError initialStatus = check(context);
    if (notificationFailure != noErr) {
        assert(initialStatus == userCanceledErr);
        return NULL;
    }
    assert(initialStatus == noErr);
    if (failCapture) {
        *failureCode = captureFailure;
        return NULL;
    }
    if (cancelDuringCapture) {
        unsigned previous = cancellations;
        assert(reportRows && reportRows(context, 2) == userCanceledErr);
        assert(cancellations == previous + 1 && activeScanner.busy);
        return NULL;
    }

    size_t columns = overviewExpected ? 637 : rawExpected ? 17 : 4;
    size_t rows = overviewExpected ? 876 : rawExpected ? 70 : 4;
    size_t stride = columns * 3;
    NSMutableData *raster = [NSMutableData dataWithLength:stride * rows];
    unsigned char *pixels = raster.mutableBytes;
    size_t corners[] = {0, stride - 3, (rows - 1) * stride, rows * stride - 3};
    for (unsigned corner = 0; corner < 4; ++corner)
        memcpy(pixels + corners[corner], markers[corner], 3);
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)raster);
    CGColorSpaceRef colors = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGImageRef image = CGImageCreate(columns, rows, 8, 24, stride, colors, (CGBitmapInfo)kCGImageAlphaNone,
        provider, NULL, false, kCGRenderingIntentDefault);
    assert(image);
    CGColorSpaceRelease(colors);
    CGDataProviderRelease(provider);
    return image;
}

static ICAError scanToFolder(const ScannerObjectInfo *info, ICD_ScannerStartPB *job)
{
    filesBeforeScan = [NSSet setWithArray:
        [NSFileManager.defaultManager contentsOfDirectoryAtPath:scanDirectory error:NULL]];
    return startScan(info, job);
}

int main(void)
{
    @autoreleasepool {
        ScannerObjectInfo info = {.icaObject = 1};
        UInt32 location = (UInt32)getpid();
        assert(openUSB(location, &info) == noErr && openSession(&info, NULL) == noErr);
        NSMutableDictionary *device = [NSMutableDictionary dictionary];
        assert(properties(&info, (__bridge CFMutableDictionaryRef)device) == noErr &&
            [device[@"supportsICARawFileFormat"] boolValue]);
        M1520DScanner *scanner = scannerForInfo(&info);
        activeScanner = scanner;
        ICD_ScannerStartPB job = {0};
        overviewExpected = YES;
        // A saved crop must not reduce the area of a fresh overview.
        scanner.settings = @{@"progressNotificationWithData": @1, @"offsetX": @50,
                             @"offsetY": @60, @"width": @40, @"height": @30};
        failCapture = YES;
        assert(startScan(&info, &job) == ICReturnScannerFailedToCompleteOverviewScan);
        assert(job.header.err == ICReturnScannerFailedToCompleteOverviewScan && !scanner.busy);
        assert(terminalReplies == 0 && errorNotifications == 0 && overviews == 0 && pages == 0);
        failCapture = NO;
        assert(startScan(&info, &job) == noErr && overviews == 1 && pages == 1);
        assert(job.header.err == noErr && terminalReplies == 1);
        NSDictionary *a4 = flatbedCapabilities()[@"ICAP_SUPPORTEDSIZES"];
        NSArray *sizes = a4[@"value"];
        assert([sizes[[a4[@"current"] unsignedIntValue]] isEqual:@1]);

        overviewExpected = NO;
        // ImageCaptureCore may leave scanArea empty even after selecting A4.
        // Never treat a zero-sized selection as permission to scan the entire bed.
        struct CaptureProgress page = {.scanner = scanner, .device = info.icaObject};
        int pageDPI = 0;
        assert(!captureImage(@{@"ICAP_XRESOLUTION": @300, @"width": @0, @"height": @0},
                             NO, &page, &pageDPI));
        assert(pageDPI == 0);
        NSDictionary *fullPage = @{@"ICAP_XRESOLUTION": @300, @"ICAP_PIXELTYPE": @2,
                                   @"width": @2480, @"height": @3506};
        CGImageRef mockPage = captureImage(fullPage, NO, &page, &pageDPI);
        assert(mockPage && pageDPI == 300 && page.width == 2480 && page.height == 3506);
        CGImageRelease(mockPage);
        for (NSNumber *resolution in @[@200, @300, @600, @1200]) {
            int d = resolution.intValue;
            unsigned w = d <= 300 ? 2480 * d / 300 : 501;
            unsigned h = d <= 300 ? 3506 * d / 300 : 703;
            struct CaptureProgress temp = {.scanner = scanner, .device = info.icaObject};
            int out = 0;
            CGImageRef m = captureImage(@{@"ICAP_XRESOLUTION":resolution, @"width":@(w), @"height":@(h),
                @"offsetX":@(d > 300), @"offsetY":@(d > 300)}, NO, &temp, &out);
            assert(m && out == d && temp.width == w && temp.height == h);
            CGImageRelease(m);
        }
        edgeCropExpected = YES;
        NSDictionary *edgeCrop = @{@"ICAP_XRESOLUTION": @75, @"offsetX": @5094,
                                   @"offsetY": @6998, @"width": @8, @"height": @8};
        struct CaptureProgress clipped = {.scanner = scanner, .device = info.icaObject};
        int clippedDPI = 0;
        CGImageRef clippedImage = captureImage(edgeCrop, NO, &clipped, &clippedDPI);
        assert(clippedImage && clippedDPI == 75 && clipped.width == 1 && clipped.height == 2);
        NSString *directory = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSFileManager *files = NSFileManager.defaultManager;
        assert([files createDirectoryAtPath:directory withIntermediateDirectories:NO
                                  attributes:nil error:NULL]);
        for (NSString *type in @[@"public.jpeg", @"public.png", @"public.tiff", @"com.adobe.pdf"]) {
            NSString *path = saveImage(clippedImage, 300, @{@"document folder": directory,
                                        @"document name": @"Encoded", @"document format": type}, &clipped);
            assert(path);
            NSData *encoded = [NSData dataWithContentsOfFile:path];
            assert([files removeItemAtPath:path error:NULL]);
            assert(encoded.length > 0);
            if ([type isEqual:@"com.adobe.pdf"]) {
                CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)encoded);
                CGPDFDocumentRef pdf = CGPDFDocumentCreateWithProvider(provider);
                assert(pdf && CGPDFDocumentGetNumberOfPages(pdf) == 1);
                CGRect box = CGPDFPageGetBoxRect(CGPDFDocumentGetPage(pdf, 1), kCGPDFMediaBox);
                assert(fabs(box.size.width - CGImageGetWidth(clippedImage)*72.0/300) < 0.01);
                CGPDFDocumentRelease(pdf);
                CGDataProviderRelease(provider);
            } else {
                CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)encoded, NULL);
                assert(source && [(__bridge NSString *)CGImageSourceGetType(source) isEqual:type]);
                CGImageRef decoded = CGImageSourceCreateImageAtIndex(source, 0, NULL);
                assert(decoded && CGImageGetWidth(decoded) == CGImageGetWidth(clippedImage) &&
                       CGImageGetHeight(decoded) == CGImageGetHeight(clippedImage));
                NSDictionary *metadata = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
                assert(fabs([metadata[(__bridge NSString *)kCGImagePropertyDPIWidth] doubleValue] - 300) < 1);
                if ([type isEqual:@"public.tiff"])
                    assert([metadata[(__bridge NSString *)kCGImagePropertyTIFFDictionary]
                                    [(__bridge NSString *)kCGImagePropertyTIFFCompression] intValue] == 5);
                CGImageRelease(decoded);
                CFRelease(source);
            }
        }
        CGImageRelease(clippedImage);
        edgeCropExpected = NO;
        scanDirectory = directory;
        NSMutableDictionary *settings = [@{@"document folder": directory, @"document name": @"Scan",
                                          @"document format": @"public.jpeg"} mutableCopy];
        scanner.settings = settings;
        failCapture = YES;
        assert(scanToFolder(&info, &job) == ICReturnScannerFailedToCompleteScan);
        assert(job.header.err == ICReturnScannerFailedToCompleteScan && !scanner.busy);
        assert(terminalReplies == 1 && errorNotifications == 1 && pages == 1 &&
               ![files contentsOfDirectoryAtPath:directory error:NULL].count);
        failCapture = NO;
        pendingResult = dispatch_semaphore_create(0);
        assert(scanToFolder(&info, &job) == noErr && [outputPath.lastPathComponent isEqual:@"Scan.jpeg"]);
        assert(!pendingResult);
        settings[@"document extension"] = @"jpg";
        scanner.settings = settings;
        NSTimeInterval start = NSProcessInfo.processInfo.systemUptime;
        assert(scanToFolder(&info, &job) == noErr && [outputPath.lastPathComponent isEqual:@"Scan.jpg"]);
        assert(NSProcessInfo.processInfo.systemUptime - start < 2.0);
        settings[@"document extension"] = @"../pdf";
        scanner.settings = settings;
        assert(scanToFolder(&info, &job) == noErr && [outputPath.lastPathComponent isEqual:@"Scan 1.jpeg"]);
        assert([files contentsOfDirectoryAtPath:directory error:NULL].count == 3 && pages == 4 && fileProgressBands == 3);

        cancelRaw = cancelDuringCapture = YES;
        scanner.settings = settings;
        assert(scanToFolder(&info, &job) == userCanceledErr && cancellations == 1);
        assert([files contentsOfDirectoryAtPath:directory error:NULL].count == 3 && pages == 4);
        cancelDuringCapture = NO;
        rawPolls = 0;
        assert(scanToFolder(&info, &job) == userCanceledErr && cancellations == 2);
        assert([files contentsOfDirectoryAtPath:directory error:NULL].count == 3 && pages == 4);
        rawPolls = 0;

        rawExpected = YES;
        settings[@"document format"] = (__bridge NSString *)kICUTTypeRaw;
        settings[@"document extension"] = @"icraw";
        scanner.settings = settings;
        assert(scanToFolder(&info, &job) == userCanceledErr && cancellations == 3 && fileProgressBands == 3);
        assert([files contentsOfDirectoryAtPath:directory error:NULL].count == 3 && pages == 4);
        cancelRaw = NO;
        rejectRawDelivery = YES;
        assert(errorNotifications == 1);
        assert(scanToFolder(&info, &job) == ICReturnScannerFailedToCompleteScan);
        assert(errorNotifications == 2);
        assert(job.header.err == ICReturnScannerFailedToCompleteScan && !scanner.busy);
        assert([files contentsOfDirectoryAtPath:directory error:NULL].count == 3 && pages == 4);
        rejectRawDelivery = NO;
        assert(scanToFolder(&info, &job) == noErr && [outputPath.pathExtension isEqual:@"icraw"]);
        assert(job.header.err == noErr && !scanner.busy);
        assert([files contentsOfDirectoryAtPath:directory error:NULL].count == 4 && pages == 5 && fileProgressBands == 5);
        struct stat infoOnDisk;
        assert(stat(outputPath.fileSystemRepresentation, &infoOnDisk) == 0 &&
            (infoOnDisk.st_mode & 0777) == 0600);
        NSData *rawFile = [NSData dataWithContentsOfFile:outputPath];
        ICARawFileHeader header;
        [rawFile getBytes:&header length:sizeof(header)];
        assert(header.version == 1 && header.dpi == 300 && header.orientation == 1);
        assert(header.imageWidth == 17 && header.imageHeight == 70 && header.bytesPerRow == 51);
        assert(header.numberOfComponents == 3 && header.bitsPerPixel == 24);
        assert(strcmp(header.colorSyncModeStr, "scanner.reflective.RGB.8") == 0);
        assert(rawFile.length == sizeof(header) + 70 * 51 && header.imageDataOffset == sizeof(header));
        const unsigned char *pixels = (const unsigned char *)rawFile.bytes + header.imageDataOffset;
        size_t corners[] = {0, 51 - 3, 69 * 51, 70 * 51 - 3};
        for (unsigned corner = 0; corner < 4; ++corner)
            assert(memcmp(pixels + corners[corner], markers[corner], 3) == 0);

        failCapture = YES;
        NSDictionary *reasons = @{@(CAPTURE_BUSY): @"kICAErrStrScannerBusyErr",
            @(CAPTURE_WARMING_UP): @"kICAErrStrScannerWarmingUpErr",
            @(CAPTURE_UNAVAILABLE): @"kICAErrStrScannerComErr",
            @(CAPTURE_HOME_FAULT): @"0xE5", @(CAPTURE_SLEEPING): @"休眠",
            @(CAPTURE_SLEEPING_AFTER_HOME_FAULT): @"上次报告的归位故障（0xE5）",
            @(CAPTURE_UNSETTLED): @"未启动扫描", @(CAPTURE_STOPPED): @"停止本次扫描"};
        for (NSNumber *code in reasons) {
            unsigned prior = errorNotifications;
            captureFailure = code.intValue;
            expectedDetail = reasons[code];
            assert(scanToFolder(&info, &job) == ICReturnScannerFailedToCompleteScan);
            assert(!scanner.busy && errorNotifications == prior + 1 && pages == 5);
        }
        expectedDetail = nil;
        unsigned errorsBeforeCancel = errorNotifications;
        captureFailure = CAPTURE_CANCELLED;
        assert(scanToFolder(&info, &job) == userCanceledErr && cancellations == 4 && pages == 5);
        assert(!scanner.busy && errorNotifications == errorsBeforeCancel);
        failCapture = NO;
        assert([files contentsOfDirectoryAtPath:directory error:NULL].count == 4);
        unsigned priorErrors = errorNotifications;
        puts("ICA: a single specific notification per failure, no phantom results: OK");
        ScannerObjectInfo replacement = {.icaObject = 2};
        assert(openUSB(location, &replacement) == noErr);
        assert(isCurrentRegistration(scanner));
        notificationFailure = kICAInvalidSessionErr;
        assert(scanToFolder(&info, &job) == userCanceledErr && cancellations == 5 && pages == 5);
        notificationFailure = userCanceledErr;
        assert(scanToFolder(&info, &job) == userCanceledErr && cancellations == 6 && pages == 5);
        notificationFailure = noErr;
        assert(openSession(&replacement, NULL) == noErr);
        M1520DScanner *replacementScanner = scannerForInfo(&replacement);
        assert(!isCurrentRegistration(scanner) && isCurrentRegistration(replacementScanner));
        assert(scanToFolder(&info, &job) == userCanceledErr && cancellations == 7 && pages == 5);
        assert(errorNotifications == priorErrors);
        assert(closeSession(&replacement, NULL) == noErr && closeUSB(&replacement) == noErr);
        assert([files removeItemAtURL:scanner.registrationURL error:NULL]);
        assert([files removeItemAtPath:directory error:NULL]);
        assert(closeSession(&info, NULL) == noErr && closeUSB(&info) == noErr);
        ScannerObjectInfo descriptor = {0};
        ScannerObjectInfo *shared = &descriptor;
        dispatch_apply(2, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t worker) {
            for (unsigned i = 0; i < 2000; ++i) {
                @autoreleasepool {
                    if (!worker) {
                        assert(openUSB(location, shared) == noErr);
                        assert(closeUSB(shared) == noErr);
                    } else {
                        M1520DScanner *snapshot = scannerForInfo(shared);
                        if (snapshot) assert(snapshot.registrationURL != nil);
                    }
                }
            }
        });
        puts("ICA A4 edges, file-page progress and delivery, private raw files and cancellation acknowledgement: OK");
    }
}
