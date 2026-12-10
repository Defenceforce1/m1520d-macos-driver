// Native transport for the M1520D platen. Protocol observations are documented in docs/scanning.md.
#include <libusb.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define INPUT_ENDPOINT 0x82
#define OUTPUT_ENDPOINT 0x02
#define SCAN_INTERFACE 0
#define MAX_FRAME 65536U
#define CAPTURE_DPI 300U
#define WIDTH 1240U
#define HEIGHT 1753U
#define CAPTURE_STRIDE 2496U
#define CAPTURE_LINES 3512U

enum ScannerStatus {
    SCANNER_READY = 0,
    SCANNER_NOT_LOCKED = 2,
    SCANNER_WARMING_UP = 3,
    SCANNER_STOPPED = 9,
};

static volatile sig_atomic_t canceled;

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

static void scan_settings(unsigned char packet[168], time_t now)
{
    // The factory USB driver leaves all six reserved header bytes at zero.
    memset(packet, 0, 168);
    packet[0] = 'S';
    packet[1] = 'i';
    unsigned char *settings = packet + 8;
    // Platen dimensions in thousandths of an inch, default tone, and 8-bit grayscale.
    const uint32_t defaults[] = {
        0, 0, 0, 0, 0,
        8500, 11692, (uint32_t)-127, 127, 1, (uint32_t)-127, 127, 1,
        0, 7, 5100, (uint32_t)-945, 1000, 2, 8,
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
    put_le(settings + 88, CAPTURE_DPI, 4);
    put_le(settings + 92, CAPTURE_DPI, 4);
    put_le(settings + 104, CAPTURE_STRIDE, 4);
    put_le(settings + 108, CAPTURE_LINES, 4);
    settings[140] = 1;
    settings[148] = 1;
}

static bool transfer(libusb_device_handle *usb, unsigned char ep, unsigned char *bytes,
    size_t size, unsigned timeout)
{
    size_t offset = 0;
    while (offset < size) {
        int count = 0;
        int result = libusb_bulk_transfer(usb, ep, bytes + offset, (int)(size - offset),
            &count, timeout);
        if (result != LIBUSB_SUCCESS || count <= 0) {
            fprintf(stderr, "Scanner USB transfer: %s (%zu/%zu bytes).\n",
                libusb_error_name(result), offset, size);
            return false;
        }
        offset += (size_t)count;
    }
    return true;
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
    case SCANNER_NOT_LOCKED: return "scan session not locked";
    case SCANNER_WARMING_UP: return "scanner warming up";
    case SCANNER_STOPPED: return "scan stopped by the device";
    default: return "scanner command failed";
    }
}

static bool scan_page(libusb_device_handle *usb, unsigned char *image, size_t capacity)
{
    unsigned char settings[168], header[8];
    scan_settings(settings, time(NULL));
    if (!transfer(usb, OUTPUT_ENDPOINT, settings, sizeof(settings), 3000) ||
        !transfer(usb, INPUT_ENDPOINT, header, sizeof(header), 6000))
        return false;
    if (header[0] != 's' || header[1] != SCANNER_READY) {
        fprintf(stderr, "Scanner rejected scan settings (0x%02x 0x%02x 0x%02x).\n",
            header[0], header[1], header[2]);
        return false;
    }
    size_t received = 0;
    time_t deadline = time(NULL) + 60;
    while (time(NULL) <= deadline) {
        // Drain a canceled scan so the next capture can acquire the firmware lock.
        if (!transfer(usb, INPUT_ENDPOINT, header, sizeof(header), 15000))
            return false;
        if (header[0] == 's') {
            if (header[1] == SCANNER_READY && received >= (size_t)CAPTURE_STRIDE * HEIGHT * 2 &&
                received % CAPTURE_STRIDE == 0)
                return true;
            fprintf(stderr, "Incomplete scan: %s (status 0x%02x, %zu bytes).\n",
                status_message(header[1]), header[1], received);
            return false;
        }
        uint32_t length = get_le32(header + 4);
        if (header[0] != 'd' || length == 0 || length > MAX_FRAME || length > capacity - received) {
            fputs("Unexpected scanner data frame.\n", stderr);
            return false;
        }
        if (!transfer(usb, INPUT_ENDPOINT, image + received, length, 5000))
            return false;
        received += length;
    }
    return false;
}

static bool scale_image(const unsigned char *source, unsigned char *image)
{
    bool has_sample = false;
    for (unsigned y = 0; y < HEIGHT; ++y) {
        const unsigned char *top = source + (size_t)y * CAPTURE_STRIDE * 2;
        const unsigned char *bottom = top + CAPTURE_STRIDE;
        unsigned char *row = image + (size_t)y * WIDTH;
        for (unsigned x = 0; x < WIDTH; ++x) {
            unsigned sum = (unsigned)top[2 * x] + top[2 * x + 1] + bottom[2 * x] + bottom[2 * x + 1];
            row[x] = (unsigned char)((sum + 2) / 4);
            has_sample |= sum != 0;
        }
    }
    return has_sample;
}

int main(int argc, char **argv)
{
    if (argc != 1) {
        fprintf(stderr, "Usage: %s > scan.pgm\n", argv[0]);
        return EXIT_FAILURE;
    }
    signal(SIGINT, cancel_capture);
    signal(SIGTERM, cancel_capture);
    libusb_context *context = NULL;
    if (libusb_init_context(&context, NULL, 0) != LIBUSB_SUCCESS)
        return EXIT_FAILURE;
    libusb_device_handle *usb = libusb_open_device_with_vid_pid(context, 0x17ef, 0x56d0);
    const size_t capacity = (size_t)CAPTURE_STRIDE * CAPTURE_LINES;
    unsigned char *source = malloc(capacity);
    bool ok = false;
    if (usb != NULL && source != NULL && libusb_claim_interface(usb, SCAN_INTERFACE) == LIBUSB_SUCCESS) {
        int state = -1;
        for (unsigned attempt = 0; attempt < 4 && !canceled; ++attempt) {
            state = simple_command(usb, 0x6c);
            if (state != SCANNER_NOT_LOCKED && state != SCANNER_WARMING_UP)
                break;
            sleep(1);
        }
        if (state == SCANNER_READY) {
            ok = scan_page(usb, source, capacity);
            if (!ok && canceled) (void)simple_command(usb, 0x61);
            ok = simple_command(usb, 0x75) == SCANNER_READY && ok;
        } else {
            fprintf(stderr, "Could not open flatbed scan session: %s (status %d).\n",
                status_message(state), state);
        }
        libusb_release_interface(usb, SCAN_INTERFACE);
    } else {
        fputs("The M1520D USB scan interface is unavailable.\n", stderr);
    }
    if (usb != NULL) libusb_close(usb);
    libusb_exit(context);
    if (ok && !canceled) {
        unsigned char *image = malloc((size_t)WIDTH * HEIGHT);
        if (image == NULL) {
            ok = false;
        } else if (!scale_image(source, image)) {
            fputs("The scanner returned only zero-valued pixels.\n", stderr);
            ok = false;
        } else {
            ok = printf("P5\n%u %u\n255\n", WIDTH, HEIGHT) >= 0 &&
                fwrite(image, 1, (size_t)WIDTH * HEIGHT, stdout) == (size_t)WIDTH * HEIGHT &&
                fflush(stdout) == 0;
        }
        free(image);
    }
    free(source);
    return ok && !canceled ? EXIT_SUCCESS : EXIT_FAILURE;
}
