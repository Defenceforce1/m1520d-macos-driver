// Native transport for the M1520D platen. Protocol observations are documented in docs/scanning.md.
#include "../usb.h"
#include "CaptureResult.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <os/log.h>
#endif

#define INPUT_ENDPOINT 0x82
#define OUTPUT_ENDPOINT 0x02
#define SCAN_INTERFACE 0
#define MAX_TRANSFER 65536U
#define PREVIEW_WIDTH 1240U
#define LOCK_ATTEMPTS 10U
#define SETTINGS_RETRY_DELAY 3U
#define OPEN_ATTEMPTS 12U
#define RECOVERY_POLLS 6U
#define RETURN_WAIT_SECONDS 45U

struct ScanFormat {
    const char *name;
    unsigned output_width;
    unsigned output_height;
    unsigned capture_x_dpi;
    unsigned capture_y_dpi;
    unsigned capture_width;
    unsigned capture_lines;
    unsigned source_step;
    unsigned output_step;
};

// USB extents for an A4 platen scan, as selected by the factory driver.
static const struct ScanFormat formats[] = {
    {"75", 620, 876, 300, 300, 2496, 3512, 4, 1},
    {"100", 826, 1168, 300, 300, 2496, 3512, 3, 1},
    {"150", PREVIEW_WIDTH, 1753, 300, 300, 2496, 3512, 2, 1},
    {"200", 1653, 2337, 300, 300, 2496, 3512, 3, 2},
    {"300", 2480, 3506, 300, 300, 2496, 3507, 1, 1},
    {"600", 4960, 7012, 600, 600, 4960, 7015, 1, 1},
    {"1200", 9920, 7012, 1200, 600, 9952, 7017, 1, 1},
};

static unsigned source_extent(unsigned length, const struct ScanFormat *format)
{
    return (length * format->source_step + format->output_step - 1) / format->output_step;
}

enum ScannerStatus {
    SCANNER_READY = 0,
    SCANNER_BUSY = 2,
    SCANNER_WARMING_UP = 3,
    SCANNER_STOPPED = 9,
};

enum PageResult { PAGE_FAILED, PAGE_COMPLETE, PAGE_STOPPED, PAGE_UNFRAMED };

static volatile sig_atomic_t canceled;
static bool disconnected;
static pid_t capture_owner;
static int cancel_fd = -1;
static bool send_row_progress;

static void report_rows(const struct ScanFormat *format, size_t sensor_rows)
{
    unsigned rows = (unsigned)(sensor_rows * format->output_step / format->source_step);
    if (rows > format->output_height) rows = format->output_height;
    char message[48];
    int bytes = snprintf(message, sizeof(message), "M1520D_SCAN_ROWS %u\n", rows);
    // The parent receives the newest available progress. A slow client
    // must not hold up the USB reader or the device's release.
    if (bytes > 0 && (size_t)bytes < sizeof(message))
        (void)write(STDERR_FILENO, message, (size_t)bytes);
}

static void scan_error(const char *format, ...)
{
    char message[256];
    va_list arguments;
    va_start(arguments, format);
    int length = vsnprintf(message, sizeof(message) - 1, format, arguments);
    va_end(arguments);
    if (length < 0) return;
#ifdef __APPLE__
    os_log_error(OS_LOG_DEFAULT, "%{public}s", message);
#endif
    size_t bytes = strlen(message);
    message[bytes++] = '\n';
    (void)write(STDERR_FILENO, message, bytes);
}

static void cancel_capture(int signal_number)
{
    (void)signal_number;
    canceled = 1;
}

static bool stop_requested(void)
{
    if (!canceled && capture_owner && getppid() != capture_owner)
        canceled = 1;
    if (!canceled && cancel_fd >= 0) {
        struct pollfd item = {.fd = cancel_fd, .events = POLLIN};
        int ready = poll(&item, 1, 0);
        if (ready > 0 || (ready < 0 && errno != EINTR))
            canceled = 1;
    }
    return canceled != 0;
}

// A closed cancellation pipe can wake waits before acquisition. Once the
// platen is moving, release retries must retain their device timing.
static unsigned wait_before_capture(unsigned seconds)
{
    if (cancel_fd < 0) return sleep(seconds);
    struct pollfd item = {.fd = cancel_fd, .events = POLLIN};
    int ready = poll(&item, 1, (int)seconds * 1000);
    return ready != 0;
}

static void put_le(unsigned char *bytes, uint32_t value, unsigned count)
{
    for (unsigned index = 0; index < count; ++index)
        bytes[index] = (unsigned char)(value >> (index * 8));
}

static uint32_t get_le32(const unsigned char *data)
{
    return (uint32_t)data[0] | (uint32_t)data[1] << 8 |
        (uint32_t)data[2] << 16 | (uint32_t)data[3] << 24;
}

static void scan_settings(unsigned char packet[168], const struct ScanFormat *format,
    unsigned channels, time_t now)
{
    // The factory USB driver leaves all six reserved header bytes at zero.
    memset(packet, 0, 168);
    packet[0] = 'S';
    packet[1] = 'i';
    unsigned char *settings = packet + 8;
    // Platen dimensions in thousandths of an inch and default tone.
    const uint32_t defaults[] = {
        0, 0, 0, 0, 0,
        8500, 11692, (uint32_t)-127, 127, 1, (uint32_t)-127, 127, 1,
        0, 7, 5100, (uint32_t)-945, 1000,
    };
    for (unsigned index = 0; index < sizeof(defaults) / sizeof(defaults[0]); ++index)
        put_le(settings + index * 4, defaults[index], 4);
    struct tm utc;
    if (gmtime_r(&now, &utc) != NULL) {
        put_le(settings + 12, (uint32_t)(utc.tm_year + 1900), 2);
        settings[14] = (unsigned char)(utc.tm_mon + 1);
        settings[15] = (unsigned char)utc.tm_mday;
        settings[16] = (unsigned char)utc.tm_hour;
        settings[17] = (unsigned char)utc.tm_min;
    }
    put_le(settings + 72, channels == 1 ? 2 : 4, 4);
    put_le(settings + 76, channels * 8, 4);
    put_le(settings + 88, format->capture_x_dpi, 4);
    put_le(settings + 92, format->capture_y_dpi, 4);
    put_le(settings + 104, format->capture_width, 4);
    put_le(settings + 108, format->capture_lines, 4);
    settings[140] = 1;
    settings[148] = 1;
}

static bool transfer(libusb_device_handle *usb, unsigned char ep, unsigned char *bytes,
    size_t size, unsigned timeout)
{
    size_t offset = 0;
    bool retried_partial_read = false;
    while (offset < size) {
        int count = 0;
        size_t remaining = size - offset;
        int length = (int)(remaining > MAX_TRANSFER ? MAX_TRANSFER : remaining);
        int result = libusb_bulk_transfer(usb, ep, bytes + offset, length,
            &count, timeout);
        // A timed-out read can still consume bytes. Continue from that offset
        // once within this block. Writes are never replayed after an error.
        if (result == LIBUSB_ERROR_TIMEOUT && (ep & LIBUSB_ENDPOINT_IN) &&
            count > 0 && count <= length && !retried_partial_read) {
            retried_partial_read = true;
            offset += (size_t)count;
            continue;
        }
        if (result != LIBUSB_SUCCESS || count <= 0 || count > length) {
            if (result == LIBUSB_ERROR_NO_DEVICE) disconnected = true;
            scan_error("Scanner USB transfer on endpoint 0x%02x: %s (%zu/%zu bytes).", ep,
                libusb_error_name(result), offset, size);
            return false;
        }
        offset += (size_t)count;
    }
    return true;
}

static libusb_device_handle *open_scan_interface(libusb_context *context)
{
    const struct timespec delay = {.tv_nsec = 250000000};
    int last_error = LIBUSB_ERROR_NO_DEVICE;
    for (unsigned attempt = 0; attempt < OPEN_ATTEMPTS && !stop_requested(); ++attempt) {
        libusb_device_handle *usb = libusb_open_device_with_vid_pid(context, M1520D_USB_VENDOR, M1520D_USB_PRODUCT);
        if (usb) {
            last_error = libusb_claim_interface(usb, SCAN_INTERFACE);
            if (last_error == LIBUSB_SUCCESS) return usb;
            libusb_close(usb);
            // Darwin reports an interface held exclusively by another
            // process as ACCESS. Let that owner release it before retrying.
            if (last_error != LIBUSB_ERROR_NO_DEVICE && last_error != LIBUSB_ERROR_BUSY &&
                last_error != LIBUSB_ERROR_NOT_FOUND && last_error != LIBUSB_ERROR_ACCESS)
                break;
        }
        if (attempt + 1 < OPEN_ATTEMPTS) nanosleep(&delay, NULL);
    }
    if (!stop_requested())
        scan_error("Could not open the M1520D scan interface: %s.", libusb_error_name(last_error));
    return NULL;
}

static int simple_command(libusb_device_handle *usb, unsigned char opcode)
{
    unsigned char command[8] = {'S', opcode};
    unsigned char status[8];
    if (!transfer(usb, OUTPUT_ENDPOINT, command, sizeof(command), 2000) ||
        !transfer(usb, INPUT_ENDPOINT, status, sizeof(status), 4000) || status[0] != 's')
        return -1;
    return status[1];
}

// A separate device status field can report a scanner home fault even when
// the scanner protocol is idle. Use the existing control endpoint and decoder.
// Never claim the printer interface or apply print-only errors to the scanner.
static enum CaptureResult check_home_status(libusb_device_handle *usb, bool require_idle)
{
    unsigned char reply[M1520D_DEVICE_ID_SIZE];
    int count = libusb_control_transfer(usb, 0xa1, 0, 1, M1520D_PRINT_INTERFACE << 8,
        reply, sizeof(reply), 1000);
    if (count == LIBUSB_ERROR_NO_DEVICE) {
        disconnected = true;
        return CAPTURE_UNAVAILABLE;
    }
    m1520d_printer_status_t status = {0};
    if (count <= 0 || m1520d_decode_device_id(&status, reply, (size_t)count) != M1520D_DEVICE_ID_WITH_STATUS) {
        scan_error("Could not verify scanner home fault status (%d).", count);
        return CAPTURE_UNSETTLED;
    }
    // Factory ICA completed a whole A4 page between two E5 readings.
    // Permit the scanner handshake; its lock and settings replies still gate motion.
    if (status.scanner_active) return CAPTURE_BUSY;
    if (status.scanner_home_fault) return CAPTURE_OK;
    if (status.warming_up) return CAPTURE_WARMING_UP;
    if (status.sleeping) return CAPTURE_SLEEPING;
    // The driver recognizes some print-only conditions (e.g. an empty
    // tray). Do not interpret an unrecognized STS value as proof of idle.
    if (!status.idle && (require_idle || status.reasons == PAPPL_PREASON_NONE)) return CAPTURE_UNSETTLED;
    return CAPTURE_OK;
}

// A successful Su only acknowledges unlock. An unsolicited Sf can time
// out on this model, leaving the bulk stream unusable. Use the normal Sl
// handshake, then check the independent control endpoint BEFORE sending Si.
static enum CaptureResult check_locked_session(libusb_device_handle *usb, bool recovering, bool after_fault)
{
    unsigned consecutive = 0;
    enum CaptureResult last = CAPTURE_UNSETTLED;
    for (unsigned attempt = 0; attempt < RECOVERY_POLLS && !stop_requested(); ++attempt) {
        if (attempt && wait_before_capture(1)) return stop_requested() ? CAPTURE_CANCELLED : CAPTURE_UNSETTLED;
        if (stop_requested()) return CAPTURE_CANCELLED;
        last = check_home_status(usb, after_fault);
        if (stop_requested()) return CAPTURE_CANCELLED;
        if (last == CAPTURE_OK) {
            if (!recovering || ++consecutive == 2) return CAPTURE_OK;
        } else if (last == CAPTURE_SLEEPING || last == CAPTURE_WARMING_UP || last == CAPTURE_BUSY) {
            consecutive = 0;
        } else {
            return last;
        }
    }
    if (stop_requested()) return CAPTURE_CANCELLED;
    return last == CAPTURE_OK ? CAPTURE_UNSETTLED : last;
}

static const char *status_message(int status)
{
    switch (status) {
    case SCANNER_BUSY: return "scanner busy";
    case SCANNER_WARMING_UP: return "scanner warming up";
    case SCANNER_STOPPED: return "scan stopped by the device";
    default: return "scanner command failed";
    }
}

static enum CaptureResult capture_failure(int status)
{
    switch (status) {
    case SCANNER_BUSY: return CAPTURE_BUSY;
    case SCANNER_WARMING_UP: return CAPTURE_WARMING_UP;
    case SCANNER_STOPPED: return CAPTURE_STOPPED;
    default: return CAPTURE_FAILED;
    }
}

static int configure_scan(libusb_device_handle *usb, const struct ScanFormat *format, unsigned channels)
{
    unsigned char settings[168], header[8];
    scan_settings(settings, format, channels, time(NULL));
    if (!transfer(usb, OUTPUT_ENDPOINT, settings, sizeof(settings), 3000) ||
        !transfer(usb, INPUT_ENDPOINT, header, sizeof(header), 6000))
        return -1;
    if (header[0] != 's' || header[1] != SCANNER_READY)
        scan_error("Scanner rejected scan settings (0x%02x 0x%02x 0x%02x).",
            header[0], header[1], header[2]);
    return header[0] == 's' ? header[1] : -1;
}

static enum PageResult read_page(libusb_device_handle *usb, const struct ScanFormat *format,
    unsigned channels, unsigned char *image, size_t capacity)
{
    unsigned char header[8];
    size_t received = 0;
    size_t stride = (size_t)format->capture_width * channels;
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + UINT64_C(240000000000);
    uint64_t next_progress = 0;
    while (clock_gettime_nsec_np(CLOCK_MONOTONIC) <= deadline) {
        // Let the platen finish its normal movement after client cancellation.
        // A firmware abort can leave the next page displaced with a dark tail.
        if (!transfer(usb, INPUT_ENDPOINT, header, sizeof(header), 15000))
            return PAGE_UNFRAMED;
        if (header[0] == 's') {
            if (header[1] == SCANNER_STOPPED) return PAGE_STOPPED;
            // Cancellation discards pixels, not framing or row-count checks.
            // A short 'ready' page is not a successful drain.
            if (header[1] == SCANNER_READY && received >= stride * source_extent(format->output_height, format) &&
                received % stride == 0)
                return PAGE_COMPLETE;
            if (header[1] == SCANNER_READY && received == 0) {
                scan_error("Scanner completed the session without sending any image data.");
                return PAGE_FAILED;
            }
            scan_error("Incomplete scan: %s (status 0x%02x, %zu bytes).",
                status_message(header[1]), header[1], received);
            return PAGE_FAILED;
        }
        uint32_t length = get_le32(header + 4);
        if (header[0] != 'd' || length == 0 || length > capacity - received) {
            scan_error("Unexpected scanner data frame.");
            return PAGE_UNFRAMED;
        }
        if (!transfer(usb, INPUT_ENDPOINT, stop_requested() ? image : image + received, length, 5000))
            return PAGE_UNFRAMED;
        received += length;
        if (send_row_progress && !stop_requested()) {
            uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC);
            if (now >= next_progress) {
                report_rows(format, received / stride);
                next_progress = now + UINT64_C(200000000);
            }
        }
    }
    scan_error("Timed out receiving flatbed scan data.");
    return PAGE_UNFRAMED;
}

static enum CaptureResult capture_page(libusb_device_handle *usb, const struct ScanFormat *format,
    unsigned channels, unsigned char *image, size_t capacity)
{
    const char *recover = getenv("M1520D_SCAN_AFTER_CANCEL");
    const char *fault = getenv("M1520D_SCAN_AFTER_HOME_FAULT");
    bool after_fault = fault && !strcmp(fault, "1");
    bool recovering = after_fault || (recover && !strcmp(recover, "1"));
    int state = SCANNER_BUSY;
    for (unsigned attempt = 0; attempt < LOCK_ATTEMPTS && !stop_requested(); ++attempt) {
        enum CaptureResult before = check_home_status(usb, after_fault);
        if (stop_requested()) return CAPTURE_CANCELLED;
        // The printer can report carriage return well after it unlocks USB.
        // Wait using control reads only, without spending a scanner lock attempt.
        for (unsigned elapsed = 0; before == CAPTURE_BUSY && recovering &&
             elapsed < RETURN_WAIT_SECONDS; ++elapsed) {
            wait_before_capture(1);
            if (stop_requested()) return CAPTURE_CANCELLED;
            before = check_home_status(usb, after_fault);
        }
        if (before == CAPTURE_UNAVAILABLE) return recovering ? before : CAPTURE_REOPEN;
        if (before != CAPTURE_OK && before != CAPTURE_SLEEPING && before != CAPTURE_WARMING_UP)
            return before;
        unsigned delay = 1;
        state = simple_command(usb, 0x6c);
        if (state == SCANNER_READY) {
            enum CaptureResult check = (recovering || before != CAPTURE_OK) ?
                check_locked_session(usb, recovering, after_fault) : CAPTURE_OK;
            if (disconnected) return CAPTURE_UNAVAILABLE;
            bool skipped = stop_requested() || check != CAPTURE_OK;
            int configured = skipped ? SCANNER_STOPPED : configure_scan(usb, format, channels);
            if (configured < 0)
                return disconnected ? CAPTURE_UNAVAILABLE : CAPTURE_FAILED;
            enum PageResult page = configured == SCANNER_READY ?
                read_page(usb, format, channels, image, capacity) : PAGE_FAILED;
            // After a partial frame or a missing settings response, an ensuing
            // bulk read could consume image bytes as the reply to a new command.
            if (disconnected || page == PAGE_UNFRAMED)
                return disconnected ? CAPTURE_UNAVAILABLE : CAPTURE_FAILED;
            bool retry_settings = configured == SCANNER_BUSY || configured == SCANNER_WARMING_UP;
            int released = simple_command(usb, 0x75);
            // Confirm the release before requesting another lock. An accepted
            // scan is never submitted again, including an empty completed scan.
            if (skipped || page == PAGE_COMPLETE || page == PAGE_STOPPED || retry_settings) {
                for (unsigned retry = 0; retry < 2 && released == SCANNER_BUSY; ++retry) {
                    sleep(1);
                    released = simple_command(usb, 0x75);
                }
            }
            if (released != SCANNER_READY) {
                scan_error("Could not release flatbed scan session (status %d).", released);
                return disconnected ? CAPTURE_UNAVAILABLE : capture_failure(released);
            }
            if (skipped) return stop_requested() ? CAPTURE_CANCELLED : check;
            if (retry_settings && stop_requested()) return CAPTURE_CANCELLED;
            if (retry_settings) {
                state = configured;
            } else {
                if (page == PAGE_COMPLETE) {
                    if (!stop_requested()) return CAPTURE_OK;
                    // One passive sample immediately after Su, while this
                    // helper still owns the session lock. Never start a probe
                    // scan, wait for a motor or infer home from a successful Su.
                    enum CaptureResult post = check_home_status(usb, false);
                    if (post == CAPTURE_UNAVAILABLE ||
                        post == CAPTURE_UNSETTLED) return post;
                    return CAPTURE_CANCELLED;
                }
                if (page == PAGE_STOPPED) return CAPTURE_STOPPED;
                return configured == SCANNER_READY ? CAPTURE_FAILED : capture_failure(configured);
            }
            delay = SETTINGS_RETRY_DELAY;
        } else if (state != SCANNER_BUSY && state != SCANNER_WARMING_UP) {
            scan_error("Could not open flatbed scan session: %s (status %d).", status_message(state), state);
            // A USB removal during the lock command cannot start the motor.
            return disconnected ? (recovering ? CAPTURE_UNAVAILABLE : CAPTURE_REOPEN) : capture_failure(state);
        }
        // A new busy response invalidates the idle samples. Do not let a
        // queued recovery turn into automatic lock/settings retries.
        // Warm-up explicitly declined the request. Allow a bounded wake-up
        // interval; a busy scanner or a partially accepted page is never replayed.
        if (recovering && !(state == SCANNER_WARMING_UP && attempt < 3)) {
            if (stop_requested()) return CAPTURE_CANCELLED;
            return state == SCANNER_WARMING_UP ? CAPTURE_WARMING_UP : CAPTURE_UNSETTLED;
        }
        if (attempt + 1 < LOCK_ATTEMPTS && !stop_requested()) wait_before_capture(delay);
    }
    if (!stop_requested()) scan_error("The scanner did not become ready: %s.", status_message(state));
    return canceled ? CAPTURE_CANCELLED : capture_failure(state);
}

static enum CaptureResult capture_from_usb(const struct ScanFormat *format, unsigned channels,
    unsigned char *image, size_t capacity)
{
    const struct timespec reconnect_delay = {.tv_nsec = 500000000};
    for (unsigned attempt = 0; attempt < 2 && !stop_requested(); ++attempt) {
        libusb_context *context = NULL;
        int initialized = libusb_init_context(&context, NULL, 0);
        if (initialized != LIBUSB_SUCCESS) {
            scan_error("Could not initialize USB scanning: %s.", libusb_error_name(initialized));
            return CAPTURE_FAILED;
        }
        disconnected = false;
        libusb_device_handle *usb = open_scan_interface(context);
        enum CaptureResult result = CAPTURE_REOPEN;
        if (usb != NULL) {
            result = capture_page(usb, format, channels, image, capacity);
            int released = libusb_release_interface(usb, SCAN_INTERFACE);
            if (released != LIBUSB_SUCCESS && (result == CAPTURE_CANCELLED || result == CAPTURE_OK)) {
                scan_error("Could not release scanner USB interface: %s.", libusb_error_name(released));
                result = CAPTURE_UNAVAILABLE;
            }
            libusb_close(usb);
        }
        libusb_exit(context);
        if (result != CAPTURE_REOPEN) return result;
        // Darwin can enumerate a replacement while libusb still refers to the
        // first attachment. Retry with a fresh context, before scan settings only.
        if (!attempt && !stop_requested()) nanosleep(&reconnect_delay, NULL);
    }
    return stop_requested() ? CAPTURE_CANCELLED : CAPTURE_UNAVAILABLE;
}

static bool has_scan_samples(const unsigned char *source, const struct ScanFormat *format, unsigned channels)
{
    size_t stride = (size_t)format->capture_width * channels;
    size_t valid_bytes = (size_t)source_extent(format->output_width, format) * channels;
    for (unsigned y = 0; y < source_extent(format->output_height, format); ++y) {
        const unsigned char *row = source + y * stride;
        for (size_t x = 0; x < valid_bytes; ++x) {
            if (row[x] != 0) return true;
        }
    }
    return false;
}

// Average the source area covered by each output pixel, including fractional edge samples.
static void resize_row(unsigned char *target, const unsigned char *source, size_t stride,
    const struct ScanFormat *format, unsigned y, unsigned channels)
{
    unsigned step = format->source_step, unit = format->output_step;
    unsigned top = y * step, bottom = top + step;
    for (unsigned x = 0; x < format->output_width; ++x) {
        unsigned left = x * step, right = left + step;
        unsigned total[3] = {0};
        for (unsigned sy = top / unit; sy * unit < bottom; ++sy) {
            unsigned y1 = sy * unit < top ? top : sy * unit;
            unsigned y2 = (sy + 1) * unit > bottom ? bottom : (sy + 1) * unit;
            const unsigned char *row = source + sy * stride;
            for (unsigned sx = left / unit; sx * unit < right; ++sx) {
                unsigned x1 = sx * unit < left ? left : sx * unit;
                unsigned x2 = (sx + 1) * unit > right ? right : (sx + 1) * unit;
                unsigned weight = (x2 - x1) * (y2 - y1);
                for (unsigned c = 0; c < channels; ++c)
                    total[c] += row[sx * channels + c] * weight;
            }
        }
        unsigned area = step * step;
        for (unsigned c = 0; c < channels; ++c)
            target[x * channels + c] = (unsigned char)((total[c] + area / 2) / area);
    }
}

static bool write_image(const unsigned char *source, const struct ScanFormat *format, unsigned channels)
{
    if (!has_scan_samples(source, format, channels)) {
        scan_error("The scanner returned only zero-valued pixels.");
        return false;
    }
    if (printf("P%c\n%u %u\n255\n", channels == 1 ? '5' : '6',
        format->output_width, format->output_height) < 0)
        return false;

    size_t stride = (size_t)format->capture_width * channels;
    size_t row_size = (size_t)format->output_width * channels;
    unsigned char scaled[1700 * 3]; // The widest resized row is the 200 dpi RGB row.
    if (format->source_step != format->output_step && row_size > sizeof(scaled)) return false;
    for (unsigned y = 0; y < format->output_height; ++y) {
        if (stop_requested()) return false;
        const unsigned char *row = source + y * stride;
        if (format->source_step != format->output_step) {
            resize_row(scaled, source, stride, format, y, channels);
            row = scaled;
        }
        if (fwrite(row, 1, row_size, stdout) != row_size) return false;
    }
    return fflush(stdout) == 0;
}

int main(int argc, char **argv)
{
    const struct ScanFormat *format = NULL;
    const char *dpi = argc == 3 ? argv[1] : "150";
    for (size_t i = 0; i < sizeof(formats) / sizeof(formats[0]); ++i) {
        if (strcmp(dpi, formats[i].name) == 0) format = &formats[i];
    }
    const char *mode = argc == 3 ? argv[2] : "gray";
    bool rgb = strcmp(mode, "rgb") == 0;
    if ((argc != 1 && argc != 3) || format == NULL || (!rgb && strcmp(mode, "gray") != 0)) {
        fprintf(stderr, "Usage: %s [75|100|150|200|300|600|1200 gray|rgb] > scan.pnm\n", argv[0]);
        return EXIT_FAILURE;
    }
    struct ScanFormat full;
    const char *platen = getenv("M1520D_SCAN_FULL_WIDTH");
    if (platen && !strcmp(platen, "1")) {
        full = *format;
        // The OEM platen is 8.5 inches wide. Request full aligned USB rows
        // and deliver only the active pixels, including the strip beside A4.
        full.output_width = 2550u * (unsigned)atoi(dpi) / 300u;
        unsigned active = 2550u * full.capture_x_dpi / 300u;
        full.capture_width = (active + 31u) / 32u * 32u;
        format = &full;
    }
    unsigned channels = rgb ? 3 : 1;
    const char *owner = getenv("M1520D_SCAN_OWNER_PID");
    if (owner != NULL) {
        char *end;
        long pid = strtol(owner, &end, 10);
        if (end == owner || *end != '\0' || pid <= 1 || pid > INT_MAX) {
            scan_error("Invalid scanner capture owner.");
            return CAPTURE_FAILED;
        }
        capture_owner = (pid_t)pid;
    }
    const char *cancel_pipe = getenv("M1520D_SCAN_CANCEL_PIPE");
    if (cancel_pipe && !strcmp(cancel_pipe, "1")) {
        struct stat channel;
        if (!capture_owner || fstat(STDIN_FILENO, &channel) != 0 || !S_ISFIFO(channel.st_mode))
            return CAPTURE_FAILED;
        cancel_fd = STDIN_FILENO;
        signal(SIGPIPE, SIG_IGN);
    }
    if (stop_requested()) return CAPTURE_CANCELLED;
    signal(SIGINT, cancel_capture);
    signal(SIGTERM, cancel_capture);
    const char *row_progress = getenv("M1520D_SCAN_ROW_PROGRESS");
    struct stat status;
    if (row_progress && strcmp(row_progress, "1") == 0 &&
        fstat(STDERR_FILENO, &status) == 0 && S_ISFIFO(status.st_mode)) {
        int flags = fcntl(STDERR_FILENO, F_GETFL);
        send_row_progress = flags >= 0 && fcntl(STDERR_FILENO, F_SETFL, flags | O_NONBLOCK) == 0;
        if (send_row_progress) signal(SIGPIPE, SIG_IGN);
    }
    const size_t capacity = (size_t)format->capture_width * format->capture_lines * channels;
    unsigned char *source = malloc(capacity);
    if (source == NULL) {
        scan_error("Could not allocate the M1520D scan raster.");
        return CAPTURE_FAILED;
    }
    enum CaptureResult result = capture_from_usb(format, channels, source, capacity);
    if (result == CAPTURE_OK && !stop_requested() && !write_image(source, format, channels)) {
        if (ferror(stdout) && !stop_requested())
            scan_error("Could not write raster output.");
        result = stop_requested() ? CAPTURE_CANCELLED : CAPTURE_FAILED;
    }
#ifdef __APPLE__
    if (stop_requested()) os_log_info(OS_LOG_DEFAULT, "M1520D capture ended after cancellation.");
#endif
    free(source);
    return canceled && result == CAPTURE_OK ? CAPTURE_CANCELLED : result;
}
