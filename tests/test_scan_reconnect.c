#include <assert.h>
#include <errno.h>
#define main capture_main
#define libusb_bulk_transfer mock_transfer
#define libusb_control_transfer mock_control
#define libusb_init_context mock_init_context
#define libusb_open_device_with_vid_pid mock_open_device
#define libusb_claim_interface mock_claim_interface
#define libusb_release_interface mock_release_interface
#define libusb_close mock_close
#define libusb_exit mock_exit
#define nanosleep mock_nanosleep
#define write mock_write
#define sleep mock_sleep
#define getppid mock_parent_pid
#include "../src/scan/capture.c"
#undef main

enum Phase { LOCK, SETTINGS, IMAGE, RELEASE };
static unsigned queries, max_queries, cancel_on_query, query_delays;
static const int *query_results;
static bool checking_status, short_cancel, short_after_pixel, stop_footer;
static bool busy_after_probe;
static int post_cancel_code;
static unsigned post_samples;
static int stale_lock;
static int close_during_transfer = -1;
static enum Phase phase;
static const int *settings;
static unsigned setting_count, locks, configurations, releases, waits;
static unsigned empty_captures, captures;
static bool truncated, cancel_on_wait, pixel_sent;
static int release_status;
static unsigned busy_releases, release_waits;
static bool settings_write_failed, partial_frame_timeout, lose_frame, cancel_on_pixel;
static bool lose_frame_on_cancel, stop_after_settings;
static unsigned drained_pixels;
static bool owner_exits_after_header;
static pid_t parent_pid = 42;
static unsigned frame_reads;
static unsigned contexts, closed_contexts, reconnect_delays, unavailable_opens;
static unsigned exclusive_claims, row_updates;
static bool remove_on_lock, remove_on_image;

const char *libusb_error_name(int code) { (void)code; return "mock USB"; }

int mock_control(libusb_device_handle *handle, uint8_t type, uint8_t request, uint16_t value,
                 uint16_t index, unsigned char *reply, uint16_t length, unsigned timeout)
{
    assert(handle && type == 0xa1 && request == 0 && value == 1 && index == 0x100 && timeout);
    assert(length == M1520D_DEVICE_ID_SIZE);
    int code = 0;
    if (!checking_status && configurations && releases && phase == LOCK && canceled) {
        assert(releases >= configurations);
        ++post_samples;
        code = post_cancel_code;
    }
    if (checking_status) {
        assert(queries < max_queries && !configurations && !captures);
        assert(phase == LOCK || (phase == SETTINGS && locks > 0));
        code = query_results[queries++];
        if (cancel_on_query == queries) cancel_capture(SIGTERM);
        if (code < 0) return code;
        if (code == 256) {
            memset(reply, 0, length);
            return 2;
        }
    }
    unsigned char payload[12] = {[0] = 70, [9] = (unsigned char)code};
    char fields[32] = "STS:";
    assert(httpEncode64_2(fields + 4, sizeof(fields) - 4, (const char *)payload, sizeof(payload)));
    strcat(fields, ";");
    size_t size = strlen(fields) + 2;
    reply[0] = 0;
    reply[1] = (unsigned char)size;
    memcpy(reply + 2, fields, size - 2);
    return (int)size;
}

int mock_init_context(libusb_context **context, const struct libusb_init_option *options, int count)
{
    assert(!options && count == 0);
    ++contexts;
    *context = (libusb_context *)&contexts;
    return LIBUSB_SUCCESS;
}

libusb_device_handle *mock_open_device(libusb_context *context, uint16_t vendor, uint16_t product)
{
    assert(context == (libusb_context *)&contexts && vendor == 0x17ef && product == 0x56d0);
    if (unavailable_opens) {
        --unavailable_opens;
        return NULL;
    }
    return (libusb_device_handle *)&phase;
}

int mock_claim_interface(libusb_device_handle *handle, int number)
{
    assert(handle == (libusb_device_handle *)&phase && number == SCAN_INTERFACE);
    if (exclusive_claims) {
        --exclusive_claims;
        return LIBUSB_ERROR_ACCESS;
    }
    return LIBUSB_SUCCESS;
}

int mock_release_interface(libusb_device_handle *handle, int number)
{
    return mock_claim_interface(handle, number);
}

void mock_close(libusb_device_handle *handle)
{
    assert(handle == (libusb_device_handle *)&phase);
}

void mock_exit(libusb_context *context)
{
    assert(context == (libusb_context *)&contexts);
    ++closed_contexts;
}

int mock_nanosleep(const struct timespec *delay, struct timespec *remaining)
{
    assert(delay->tv_sec == 0 && !remaining);
    if (delay->tv_nsec == 500000000)
        ++reconnect_delays;
    else
        assert(delay->tv_nsec == 250000000);
    return 0;
}

ssize_t mock_write(int fd, const void *buf, size_t count)
{
    const char expected[] = "M1520D_SCAN_ROWS 1\n";
    assert(fd == STDERR_FILENO && count > 0 && count <= 256 && ((const char *)buf)[count-1] == '\n');
    if (count >= 6 && memcmp(buf, "M1520D", 6) == 0) {
        assert(count == sizeof(expected) - 1 && memcmp(buf, expected, count) == 0);
        ++row_updates;
    }
    errno = EAGAIN;
    return -1; // A full progress pipe must not stop the acquisition.
}

pid_t mock_parent_pid(void) { return parent_pid; }

unsigned mock_sleep(unsigned seconds)
{
    if (checking_status && phase == SETTINGS) {
        assert(seconds == 1);
        ++query_delays;
        return 0;
    }
    if (seconds == 1) {
        ++release_waits;
        return 0;
    }
    assert(seconds == SETTINGS_RETRY_DELAY);
    ++waits;
    if (cancel_on_wait) cancel_capture(SIGTERM);
    return 0;
}

int mock_transfer(libusb_device_handle *usb, unsigned char endpoint, unsigned char *data,
                  int length, int *actual, unsigned timeout)
{
    assert(usb && timeout);
    *actual = length;
    if (endpoint == OUTPUT_ENDPOINT) {
        assert(data[0] == 'S');
        switch (data[1]) {
        case 0x66: abort(); // Never depend on an unlocked Sf response.
        case 0x6c:
            assert(phase == LOCK);
            ++locks;
            if (remove_on_lock) {
                remove_on_lock = false;
                *actual = 0;
                return LIBUSB_ERROR_NO_DEVICE;
            }
            break;
        case 'i':
            assert(phase == SETTINGS && length == 168);
            ++configurations;
            if (settings_write_failed) {
                *actual = 0;
                return LIBUSB_ERROR_OTHER;
            }
            break;
        case 0x75:
            if (checking_status && phase == SETTINGS && !configurations) phase = RELEASE;
            assert(phase == RELEASE);
            ++releases;
            break;
        default: abort();
        }
        return LIBUSB_SUCCESS;
    }

    assert(endpoint == INPUT_ENDPOINT);
    switch (phase) {
    case LOCK:
        assert(length == 8);
        memcpy(data, "s\0\0\0\0\0\0\0", 8);
        if (stale_lock) {
            data[1] = (unsigned char)stale_lock;
            break;
        }
        phase = SETTINGS;
        break;
    case SETTINGS:
        assert(length == 8 && configurations <= setting_count);
        memset(data, 0, 8);
        data[0] = 's';
        data[1] = (unsigned char)settings[configurations - 1];
        phase = data[1] == SCANNER_READY ? IMAGE : RELEASE;
        if (phase == IMAGE) {
            ++captures;
            if (stop_after_settings) cancel_capture(SIGTERM);
        }
        break;
    case IMAGE:
        if (remove_on_image) {
            *actual = 0;
            return LIBUSB_ERROR_NO_DEVICE;
        }
        if (lose_frame || (lose_frame_on_cancel && canceled)) {
            *actual = 0;
            return LIBUSB_ERROR_TIMEOUT;
        }
        if (partial_frame_timeout && frame_reads < 2) {
            if (++frame_reads == 1) {
                assert(length == 8);
                memcpy(data, "d\0\0\0", 4);
                *actual = 4;
                return LIBUSB_ERROR_TIMEOUT;
            }
            assert(length == 4);
            memcpy(data, "\1\0\0\0", 4);
            return LIBUSB_SUCCESS;
        }
        if (length == 1) {
            if (pixel_sent) {
                ++drained_pixels;
                data[0] = 50;
                break;
            }
            data[0] = 100;
            pixel_sent = true;
            if (close_during_transfer >= 0) {
                assert(close(close_during_transfer) == 0);
                close_during_transfer = -1;
                assert(!canceled); // No asynchronous signal inside the transfer.
            }
            if (cancel_on_pixel) cancel_capture(SIGTERM);
            break;
        }
        assert(length == 8);
        if (!truncated && !short_cancel && captures > empty_captures &&
            (!pixel_sent || (!short_after_pixel && (canceled || cancel_fd >= 0) && drained_pixels == 0))) {
            memcpy(data, "d\0\0\0\1\0\0\0", 8);
            if (owner_exits_after_header) parent_pid = 1;
        } else {
            memcpy(data, "s\0\0\0\0\0\0\0", 8);
            if (stop_footer) data[1] = SCANNER_STOPPED;
            phase = RELEASE;
        }
        break;
    case RELEASE:
        assert(length == 8);
        memset(data, 0, 8);
        data[0] = 's';
        if (releases <= busy_releases) {
            data[1] = SCANNER_BUSY;
            break;
        }
        data[1] = (unsigned char)release_status;
        phase = LOCK;
        break;
    }
    return LIBUSB_SUCCESS;
}

static void checkReenumeration(bool fail_open, bool fail_lock, bool fail_image, unsigned claim_conflicts)
{
    const struct ScanFormat one_pixel = {"test", 1, 1, 300, 300, 1, 1, 1, 1};
    const int ready[] = {SCANNER_READY};
    unsigned char pixel = 0;
    settings = ready;
    setting_count = 1;
    phase = LOCK;
    parent_pid = 42;
    pixel_sent = false;
    locks = configurations = releases = captures = frame_reads = 0;
    contexts = closed_contexts = reconnect_delays = row_updates = 0;
    canceled = 0;
    unavailable_opens = fail_open ? OPEN_ATTEMPTS : 0;
    exclusive_claims = claim_conflicts;
    remove_on_lock = fail_lock;
    remove_on_image = fail_image;
    send_row_progress = true;
    assert(capture_from_usb(&one_pixel, 1, &pixel, 1) == (fail_image ? CAPTURE_UNAVAILABLE : CAPTURE_OK));
    assert(contexts == (fail_open || fail_lock ? 2 : 1) && contexts == closed_contexts);
    assert(reconnect_delays == (fail_open || fail_lock ? 1 : 0));
    assert(exclusive_claims == 0 && row_updates == (fail_image ? 0 : 1));
    assert(configurations == 1 && captures == 1 && releases == (fail_image ? 0 : 1));
    assert(locks == (fail_lock ? 2 : 1));
    remove_on_image = false;
    send_row_progress = false;
}

static void checkRecovery(const int *responses, unsigned count, unsigned expected_attempts,
    enum CaptureResult expected)
{
    const struct ScanFormat one_pixel = {"test", 1, short_after_pixel ? 2u : 1u, 300, 300, 1, 2, 1, 1};
    unsigned char pixels[2] = {0, 0};
    settings = responses;
    setting_count = count;
    phase = LOCK;
    parent_pid = 42;
    pixel_sent = false;
    locks = configurations = releases = waits = release_waits = captures = frame_reads = 0;
    drained_pixels = 0;
    canceled = 0;
    disconnected = false;
    assert(capture_page((libusb_device_handle *)&phase, &one_pixel, 1, pixels, sizeof(pixels)) == expected);
    assert(locks == expected_attempts && configurations == expected_attempts);
    unsigned unfinished = settings_write_failed || lose_frame || lose_frame_on_cancel ? 1 : 0;
    assert(releases == expected_attempts + busy_releases - unfinished && release_waits == busy_releases);
    assert(waits == expected_attempts - 1 + cancel_on_wait);
    assert(expected != CAPTURE_OK || pixels[0] == 100);
    if (short_cancel) {
        assert(canceled && !pixel_sent && !drained_pixels);
    } else if (cancel_on_pixel || cancel_fd >= 0 || owner_exits_after_header || stop_after_settings) {
        assert(canceled && pixel_sent);
        assert(drained_pixels == (lose_frame_on_cancel || short_after_pixel ? 0u : 1u));
    } else {
        assert(drained_pixels == 0);
    }
}

static void checkIdle(const int *responses, unsigned count, enum CaptureResult expected, unsigned expected_locks, bool recovering)
{
    const struct ScanFormat one_pixel = {"test", 1, 1, 300, 300, 1, 1, 1, 1};
    const int ready[] = {busy_after_probe ? SCANNER_BUSY : SCANNER_READY};
    unsigned char pixel = 0;
    checking_status = true;
    settings = ready;
    setting_count = 1;
    phase = LOCK;
    pixel_sent = false;
    locks = configurations = releases = captures = contexts = closed_contexts = 0;
    queries = query_delays = canceled = 0;
    query_results = responses;
    max_queries = count;
    if (recovering) assert(setenv("M1520D_SCAN_AFTER_CANCEL", "1", 1) == 0);
    assert(capture_from_usb(&one_pixel, 1, &pixel, 1) == expected);
    assert(unsetenv("M1520D_SCAN_AFTER_CANCEL") == 0);
    assert(queries == count);
    assert(contexts == 1 && closed_contexts == 1);
    assert(locks == expected_locks);
    assert(configurations == (expected == CAPTURE_OK || busy_after_probe));
    assert(captures == (expected == CAPTURE_OK));
    assert(releases == (expected_locks && !stale_lock && !disconnected));
    checking_status = false;
}

int main(void)
{
    assert(unsetenv("M1520D_SCAN_AFTER_CANCEL") == 0);
    const int settling[] = {SCANNER_BUSY, SCANNER_WARMING_UP, SCANNER_BUSY, SCANNER_READY};
    const int ready[] = {SCANNER_READY};
    const int settling_then_empty[] = {SCANNER_BUSY, SCANNER_READY};
    int busy[LOCK_ATTEMPTS];
    for (unsigned index = 0; index < LOCK_ATTEMPTS; ++index)
        busy[index] = SCANNER_BUSY;
    checkRecovery(settling, 4, 4, CAPTURE_OK);
    checkRecovery(busy, LOCK_ATTEMPTS, LOCK_ATTEMPTS, CAPTURE_BUSY);
    empty_captures = 1;
    checkRecovery(settling_then_empty, 2, 2, CAPTURE_FAILED);
    empty_captures = 0;
    truncated = true;
    checkRecovery(ready, 1, 1, CAPTURE_FAILED);
    truncated = false;
    busy_releases = 2;
    checkRecovery(ready, 1, 1, CAPTURE_OK);
    checkRecovery(settling, 4, 4, CAPTURE_OK);
    release_status = SCANNER_BUSY;
    checkRecovery(settling, 4, 1, CAPTURE_BUSY);
    busy_releases = 0;
    release_status = SCANNER_STOPPED;
    checkRecovery(settling, 4, 1, CAPTURE_STOPPED);
    release_status = SCANNER_READY;
    cancel_on_wait = true;
    checkRecovery(settling, 4, 1, CAPTURE_CANCELLED);
    cancel_on_wait = false;
    cancel_on_pixel = true;
    checkRecovery(ready, 1, 1, CAPTURE_CANCELLED);
    short_after_pixel = true;
    checkRecovery(ready, 1, 1, CAPTURE_FAILED);
    short_after_pixel = false;
    release_status = SCANNER_STOPPED;
    checkRecovery(ready, 1, 1, CAPTURE_STOPPED);
    release_status = SCANNER_READY;
    stop_footer = true;
    checkRecovery(ready, 1, 1, CAPTURE_STOPPED);
    stop_footer = false;
    busy_releases = 2;
    checkRecovery(ready, 1, 1, CAPTURE_CANCELLED);
    release_status = SCANNER_BUSY;
    checkRecovery(ready, 1, 1, CAPTURE_BUSY);
    release_status = SCANNER_READY;
    busy_releases = 0;
    lose_frame_on_cancel = true;
    checkRecovery(ready, 1, 1, CAPTURE_FAILED);
    lose_frame_on_cancel = false;
    cancel_on_pixel = false;
    int channel[2];
    assert(pipe(channel) == 0);
    cancel_fd = channel[0];
    close_during_transfer = channel[1];
    checkRecovery(ready, 1, 1, CAPTURE_CANCELLED);
    assert(close_during_transfer == -1 && releases == 1 && configurations == 1);
    assert(close(cancel_fd) == 0);
    cancel_fd = -1;
    checkRecovery(ready, 1, 1, CAPTURE_OK);
    stop_after_settings = true;
    checkRecovery(ready, 1, 1, CAPTURE_CANCELLED);
    short_cancel = true;
    checkRecovery(ready, 1, 1, CAPTURE_FAILED);
    short_cancel = false;
    stop_after_settings = false;
    checkRecovery(ready, 1, 1, CAPTURE_OK);
    partial_frame_timeout = true;
    checkRecovery(ready, 1, 1, CAPTURE_OK);
    partial_frame_timeout = false;
    lose_frame = true;
    checkRecovery(ready, 1, 1, CAPTURE_FAILED);
    lose_frame = false;
    settings_write_failed = true;
    checkRecovery(ready, 1, 1, CAPTURE_FAILED);
    settings_write_failed = false;
    checkReenumeration(true, false, false, 0);
    checkReenumeration(false, true, false, 0);
    checkReenumeration(false, false, true, 0);
    checkReenumeration(false, false, false, 3);
    checkIdle((int[]){0xe5}, 1, CAPTURE_OK, 1, false);
    assert(setenv("M1520D_SCAN_AFTER_HOME_FAULT", "1", 1) == 0);
    checkIdle((int[]){0xe5, 0xe5, 0xe5}, 3, CAPTURE_OK, 1, true);
    checkIdle((int[]){2, 0xe5, 0xe5}, 3, CAPTURE_OK, 1, true);
    checkIdle((int[]){3, 0xe5, 0xe5}, 3, CAPTURE_OK, 1, true);
    checkIdle((int[]){0xbd}, 1, CAPTURE_UNSETTLED, 0, true);
    checkIdle((int[]){0, 0, 0xe5}, 3, CAPTURE_OK, 1, true);
    checkIdle((int[]){0, 0, 0xbd}, 3, CAPTURE_UNSETTLED, 1, true);
    checkIdle((int[]){0, 0, 0}, 3, CAPTURE_OK, 1, true);
    assert(unsetenv("M1520D_SCAN_AFTER_HOME_FAULT") == 0);
    cancel_on_pixel = true;
    post_cancel_code = 0xe5;
    post_samples = 0;
    checkRecovery(ready, 1, 1, CAPTURE_CANCELLED);
    assert(post_samples == 1);
    post_cancel_code = 0x6d;
    checkRecovery(ready, 1, 1, CAPTURE_CANCELLED);
    post_cancel_code = 0;
    cancel_on_pixel = false;
    int returning[16];
    for (unsigned i = 0; i < 16; ++i) returning[i] = i < 13 ? 0x6d : 0xe5;
    checkIdle(returning, 16, CAPTURE_OK, 1, true);
    int still_busy[RETURN_WAIT_SECONDS + 1];
    for (unsigned i = 0; i <= RETURN_WAIT_SECONDS; ++i) still_busy[i] = 0x6d;
    checkIdle(still_busy, RETURN_WAIT_SECONDS + 1, CAPTURE_BUSY, 0, true);
    checkIdle((int[]){2, 0xe5}, 2, CAPTURE_OK, 1, false);
    checkIdle((int[]){2, 0}, 2, CAPTURE_OK, 1, false);
    checkIdle((int[]){0, 0, 0}, 3, CAPTURE_OK, 1, true);
    checkIdle((int[]){2, 3, 0, 0}, 4, CAPTURE_OK, 1, true);
    checkIdle((int[]){0, 0, 3, 0, 0}, 5, CAPTURE_OK, 1, true);
    checkIdle((int[]){0xbd, 0xbd, 0xbd}, 3, CAPTURE_OK, 1, true);
    checkIdle((int[]){0xe5, 0xe5, 0xe5}, 3, CAPTURE_OK, 1, true);
    checkIdle((int[]){0, 0, 0xe5}, 3, CAPTURE_OK, 1, true);
    checkIdle((int[]){2, 3, 0xe5, 0xe5}, 4, CAPTURE_OK, 1, true);
    checkIdle((int[]){2, 2, 2, 2, 2, 2, 2}, 7, CAPTURE_SLEEPING, 1, true);
    checkIdle((int[]){3, 3, 3, 3, 3, 3, 3}, 7, CAPTURE_WARMING_UP, 1, true);
    checkIdle((int[]){0, 2, 2, 3, 0, 2, 0}, 7, CAPTURE_UNSETTLED, 1, true);
    checkIdle((int[]){0, 0xee}, 2, CAPTURE_UNSETTLED, 1, true);
    checkIdle((int[]){256}, 1, CAPTURE_UNSETTLED, 0, true);
    checkIdle((int[]){0, 256}, 2, CAPTURE_UNSETTLED, 1, true);
    checkIdle((int[]){LIBUSB_ERROR_TIMEOUT}, 1, CAPTURE_UNSETTLED, 0, true);
    checkIdle((int[]){0, LIBUSB_ERROR_TIMEOUT}, 2, CAPTURE_UNSETTLED, 1, true);
    checkIdle((int[]){LIBUSB_ERROR_NO_DEVICE}, 1, CAPTURE_UNAVAILABLE, 0, true);
    checkIdle((int[]){0, LIBUSB_ERROR_NO_DEVICE}, 2, CAPTURE_UNAVAILABLE, 1, true);
    stale_lock = SCANNER_BUSY;
    checkIdle((int[]){0}, 1, CAPTURE_UNSETTLED, 1, true);
    stale_lock = SCANNER_WARMING_UP;
    checkIdle((int[]){2, 3, 3, 3}, 4, CAPTURE_WARMING_UP, 4, true);
    stale_lock = 0;
    release_status = SCANNER_STOPPED;
    checkIdle((int[]){0, 0xe5, 0xee}, 3, CAPTURE_STOPPED, 1, true);
    release_status = SCANNER_READY;
    busy_after_probe = true;
    checkIdle((int[]){0, 0, 0}, 3, CAPTURE_UNSETTLED, 1, true);
    busy_after_probe = false;
    cancel_on_query = 1;
    checkIdle((int[]){0}, 1, CAPTURE_CANCELLED, 0, true);
    cancel_on_query = 2;
    checkIdle((int[]){0, 0}, 2, CAPTURE_CANCELLED, 1, true);
    cancel_on_query = 0;
    puts("Flatbed preflight, post-cancel stability, no Sf, E5 admission and scanner refusal: OK");
    capture_owner = 42;
    owner_exits_after_header = true;
    checkRecovery(ready, 1, 1, CAPTURE_CANCELLED);
    locks = 0;
    canceled = 0;
    const struct ScanFormat empty = {0};
    assert(capture_page((libusb_device_handle *)&phase, &empty, 1, NULL, 0) == CAPTURE_CANCELLED);
    assert(canceled && locks == 0);
    puts("USB re-enumeration, cancel drain through normal page end, release and retry: OK");
}
