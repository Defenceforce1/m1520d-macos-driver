// Native transport for the M1520D platen. Protocol observations are documented in docs/scanning.md.
#include <libusb.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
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
#define OPEN_ATTEMPTS 12U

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

static volatile sig_atomic_t canceled;
static bool disconnected;

static void scan_error(const char *format, ...)
{
    char message[256];
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(message, sizeof(message), format, arguments);
    va_end(arguments);
    fprintf(stderr, "%s\n", message);
#ifdef __APPLE__
    os_log_error(OS_LOG_DEFAULT, "%{public}s", message);
#endif
}

static void cancel_capture(int signal_number)
{
    (void)signal_number;
    canceled = 1;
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
    while (offset < size) {
        int count = 0;
        size_t remaining = size - offset;
        int length = (int)(remaining > MAX_TRANSFER ? MAX_TRANSFER : remaining);
        int result = libusb_bulk_transfer(usb, ep, bytes + offset, length,
            &count, timeout);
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
    for (unsigned attempt = 0; attempt < OPEN_ATTEMPTS && !canceled; ++attempt) {
        libusb_device_handle *usb = libusb_open_device_with_vid_pid(context, 0x17ef, 0x56d0);
        if (usb) {
            int result = libusb_claim_interface(usb, SCAN_INTERFACE);
            if (result == LIBUSB_SUCCESS) return usb;
            libusb_close(usb);
            if (result != LIBUSB_ERROR_NO_DEVICE && result != LIBUSB_ERROR_BUSY &&
                result != LIBUSB_ERROR_NOT_FOUND)
                break;
        }
        if (attempt + 1 < OPEN_ATTEMPTS) nanosleep(&delay, NULL);
    }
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

static const char *status_message(int status)
{
    switch (status) {
    case SCANNER_BUSY: return "scanner busy";
    case SCANNER_WARMING_UP: return "scanner warming up";
    case SCANNER_STOPPED: return "scan stopped by the device";
    default: return "scanner command failed";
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

static bool read_page(libusb_device_handle *usb, const struct ScanFormat *format, unsigned channels,
    unsigned char *image, size_t capacity)
{
    unsigned char header[8];
    size_t received = 0;
    size_t stride = (size_t)format->capture_width * channels;
    uint64_t deadline = clock_gettime_nsec_np(CLOCK_MONOTONIC) + UINT64_C(90000000000);
    while (clock_gettime_nsec_np(CLOCK_MONOTONIC) <= deadline) {
        // Drain a canceled scan so the next capture can acquire the firmware lock.
        if (!transfer(usb, INPUT_ENDPOINT, header, sizeof(header), 15000))
            return false;
        if (header[0] == 's') {
            if (header[1] == SCANNER_READY && received >= stride * source_extent(format->output_height, format) &&
                received % stride == 0)
                return true;
            scan_error("Incomplete scan: %s (status 0x%02x, %zu bytes).",
                status_message(header[1]), header[1], received);
            return false;
        }
        uint32_t length = get_le32(header + 4);
        if (header[0] != 'd' || length == 0 || length > capacity - received) {
            scan_error("Unexpected scanner data frame.");
            return false;
        }
        if (!transfer(usb, INPUT_ENDPOINT, canceled ? image : image + received, length, 5000))
            return false;
        received += length;
    }
    scan_error("Timed out receiving flatbed scan data.");
    return false;
}

static bool capture_page(libusb_device_handle *usb, const struct ScanFormat *format, unsigned channels,
    unsigned char *image, size_t capacity)
{
    bool reopened = false;
    for (unsigned attempt = 0; attempt < LOCK_ATTEMPTS && !canceled; ++attempt) {
        int state = simple_command(usb, 0x6c);
        if (state == SCANNER_READY) {
            int configured = canceled ? -1 : configure_scan(usb, format, channels);
            bool ok = configured == SCANNER_READY && read_page(usb, format, channels, image, capacity);
            if (configured == SCANNER_READY && !ok && canceled && !disconnected)
                (void)simple_command(usb, 0x61);
            if (disconnected) return false;
            int released = simple_command(usb, 0x75);
            if (released != SCANNER_READY && released != SCANNER_BUSY)
                scan_error("Could not release flatbed scan session (status %d).", released);
            // After a reconnect the settings command can reject the lock before any image data.
            // Start one fresh session only for this explicit rejection.
            if (configured != SCANNER_BUSY || reopened ||
                (released != SCANNER_READY && released != SCANNER_BUSY))
                return ok && released == SCANNER_READY;
            reopened = true;
        } else if (state != SCANNER_BUSY && state != SCANNER_WARMING_UP) {
            scan_error("Could not open flatbed scan session: %s (status %d).", status_message(state), state);
            return false;
        }
        if (attempt + 1 < LOCK_ATTEMPTS && !canceled) sleep(1);
    }
    if (!canceled) scan_error("The scanner remained busy while opening a scan session.");
    return false;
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
    unsigned char scaled[1653 * 3]; // The widest resized row is the 200 dpi RGB row.
    for (unsigned y = 0; y < format->output_height; ++y) {
        if (canceled) return false;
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
    unsigned channels = rgb ? 3 : 1;
    signal(SIGINT, cancel_capture);
    signal(SIGTERM, cancel_capture);
    libusb_context *context = NULL;
    if (libusb_init_context(&context, NULL, 0) != LIBUSB_SUCCESS)
        return EXIT_FAILURE;
    const size_t capacity = (size_t)format->capture_width * format->capture_lines * channels;
    unsigned char *source = malloc(capacity);
    libusb_device_handle *usb = source ? open_scan_interface(context) : NULL;
    bool ok = false;
    if (usb != NULL) {
        ok = capture_page(usb, format, channels, source, capacity);
        libusb_release_interface(usb, SCAN_INTERFACE);
    } else if (!canceled) {
        scan_error("The M1520D USB scan interface is unavailable.");
    }
    if (usb != NULL) libusb_close(usb);
    libusb_exit(context);
    ok = ok && !canceled && write_image(source, format, channels);
    free(source);
    return ok && !canceled ? EXIT_SUCCESS : EXIT_FAILURE;
}
