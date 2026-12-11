// Run the production helper as a separate child with a synthetic platen.
// Fail on a second claim before release, an abort command or a truncated frame.
#include <assert.h>
#include "../src/scan/capture.c"

static int directory = -1, platen = -1, pending, payload;
static unsigned width, lines, rows, step, locks;
static unsigned home_checks;

const char *libusb_error_name(int code) { (void)code; return "mock USB"; }

int libusb_init_context(libusb_context **context, const struct libusb_init_option *options, int count)
{
    const char *path = getenv("M1520D_MOCK_SCAN_DIR");
    assert(path && cancel_fd == STDIN_FILENO && !count && !options);
    directory = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW);
    assert(directory >= 0);
    *context = (void *)&rows;
    return 0;
}

libusb_device_handle *libusb_open_device_with_vid_pid(libusb_context *context, uint16_t vendor, uint16_t product)
{
    assert(context && vendor == 0x17ef && product == 0x56d0);
    return (void *)&width;
}

int libusb_claim_interface(libusb_device_handle *handle, int number)
{
    assert(handle && number == SCAN_INTERFACE);
    platen = openat(directory, "platen", O_EXLOCK | O_CREAT | O_RDWR | O_NONBLOCK | O_NOFOLLOW, 0600);
    assert(platen >= 0);
    return 0;
}

int libusb_release_interface(libusb_device_handle *handle, int number)
{
    assert(handle && number == SCAN_INTERFACE && rows == lines && !pending);
    assert(close(platen) == 0);
    return 0;
}

void libusb_close(libusb_device_handle *handle) { assert(handle); }
void libusb_exit(libusb_context *context) { assert(context && close(directory) == 0); }

int libusb_control_transfer(libusb_device_handle *handle, uint8_t type, uint8_t request,
                            uint16_t value, uint16_t index, unsigned char *reply, uint16_t length,
                            unsigned timeout)
{
    assert(handle && type == 0xa1 && !request && value == 1 && index == 0x100 && timeout);
    if (width) {
        assert(locks == 1 && canceled && rows == lines && home_checks == 1 && !pending);
        assert(faccessat(directory, "releases", F_OK, 0) == 0);
    } else {
        assert(locks == (home_checks != 0) && home_checks < 3 && !pending);
    }
    assert(length == M1520D_DEVICE_ID_SIZE);
    ++home_checks;
    // A paper feed issue must not prevent a flatbed scan.
    static const char fields[] = "STS:RgAAAAAAAAAAvQAA;";
    reply[0] = 0;
    reply[1] = sizeof(fields) + 1;
    memcpy(reply + 2, fields, sizeof(fields) - 1);
    return sizeof(fields) + 1;
}

int libusb_bulk_transfer(libusb_device_handle *handle, unsigned char ep, unsigned char *data,
                         int length, int *actual, unsigned timeout)
{
    assert(handle && timeout);
    *actual = length;
    if (ep == OUTPUT_ENDPOINT) {
        assert(!pending && data[0] == 'S');
        pending = data[1];
        if (pending == 'i') {
            assert(locks == 1 && home_checks == (getenv("M1520D_SCAN_AFTER_CANCEL") ? 3u : 1u));
            assert(!width && length == 168 && get_le32(data + 80) == 4);
            width = get_le32(data + 112);
            lines = get_le32(data + 116);
            assert(width == 2496 || width == 4960 || (width == 2560 && getenv("M1520D_SCAN_FULL_WIDTH")));
        } else if (pending == 0x75) {
            assert(rows == lines);
            int fd = openat(directory, "releases", O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0600);
            assert(fd >= 0 && dprintf(fd, "%u %u %d\n", width, rows, (int)canceled) > 0);
            assert(close(fd) == 0);
        } else {
            assert(pending == 0x6c && home_checks == 1 && !locks);
            ++locks;
            assert((getenv("M1520D_SCAN_AFTER_CANCEL") != NULL) == (faccessat(directory, "releases", F_OK, 0) == 0));
        }
    } else {
        assert(ep == INPUT_ENDPOINT);
        if (pending || rows == lines) {
            assert(length == 8);
            memset(data, 0, 8);
            data[0] = 's';
            pending = 0;
        } else if (!payload) {
            if (rows == 4 && width == 4960) {
                struct timespec delay = {.tv_nsec = 540000000};
                assert(nanosleep(&delay, NULL) == 0);
            }
            assert(length == 8);
            step = lines - rows < 4 ? lines - rows : 4;
            memset(data, 0, 8);
            data[0] = 'd';
            payload = step * width * 3;
            put_le(data + 4, payload, 4);
        } else {
            assert(length == payload);
            // Mark the first and last eight output lines. The final sensor
            // row is padding and must never replace the lower paper edge.
            for (unsigned i = 0; i < step; ++i) {
                unsigned y = rows + i;
                int value = y < 8 ? 32 : 222;
                if (width == 2496 && y >= 3498) value = y < 3506 ? 112 : 0;
                memset(data + i * width * 3, value, width * 3);
                if (width == 2560) memset(data + (i * width + 2480) * 3, 73, (width - 2480) * 3);
            }
            rows += step;
            payload = 0;
        }
    }
    return 0;
}
