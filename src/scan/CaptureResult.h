#ifndef M1520D_CAPTURE_RESULT_H
#define M1520D_CAPTURE_RESULT_H

#include <stdlib.h>

// Keep in sync with ScanCaptureFailure in ScanRaster.swift.
enum CaptureResult {
    CAPTURE_REOPEN = -1, // Internal: the USB connection vanished before starting a scan.
    CAPTURE_OK = EXIT_SUCCESS,
    CAPTURE_FAILED = EXIT_FAILURE,
    CAPTURE_BUSY = 20,
    CAPTURE_WARMING_UP = 21,
    CAPTURE_STOPPED = 22,
    CAPTURE_UNAVAILABLE = 23,
    CAPTURE_CANCELLED = 24, // No scan started, or a whole page was drained and released.
    CAPTURE_UNSETTLED = 25,
    CAPTURE_HOME_FAULT = 26,
    CAPTURE_SLEEPING = 27,
    CAPTURE_SLEEPING_AFTER_HOME_FAULT = 28, // Added by the host when it retained an earlier device fault.
};

#endif
