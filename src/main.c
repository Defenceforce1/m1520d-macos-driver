#include "lhpl.h"
#include "raster.h"
#include "tone.h"
#include "usb.h"

#include <cups/cups.h>
#include <cups/pwg.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <launch.h>
#include <netinet/in.h>
#include <pthread.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define DEFAULT_PORT 18631
#define AIRPRINT_PORT 18634
#define IDLE_SECONDS 12
#define LOG_SIZE_LIMIT (2U * 1024U * 1024U)
#define MODEL "Lenovo M1520D"
#define DRIVER "lenovo-m1520d"
#ifndef AIRPRINT_NAME
#define AIRPRINT_NAME MODEL " (AirPrint)"
#define QUEUE_NAME MODEL
#else
// Match printer-info and printer-name to the Bonjour instance, while
// preserving the hardware identity used by the AirPrint PPD generator.
#define QUEUE_NAME AIRPRINT_NAME
#endif
#define ROTATE_OPTION "m1520d-rotate-180"
#define SKIP_BLANK_OPTION "m1520d-skip-blank-pages"
#define TONER_SAVE_OPTION "m1520d-toner-save"

static const char *spool_directory;
static pthread_mutex_t status_lock = PTHREAD_MUTEX_INITIALIZER;
static struct timespec status_checked;
static bool status_checked_valid;
static bool status_last_online;

static const struct {
    m1520d_paper_type_t value;
    const char *name;
} paper_types[] = {
    {M1520D_PAPER_PLAIN, "stationery"},
    {M1520D_PAPER_RECYCLED, "stationery-recycled"},
    {M1520D_PAPER_THICK, "stationery-heavyweight"},
    {M1520D_PAPER_LABELS, "labels"},
};

static const char media_strings_en[] =
    "\"media-type.stationery\" = \"Plain Paper\";\n"
    "\"media-type.stationery-recycled\" = \"Recycled Paper\";\n"
    "\"media-type.stationery-heavyweight\" = \"Heavyweight Paper\";\n"
    "\"media-type.labels\" = \"Labels\";\n";

static const char media_strings_zh[] =
    "\"media-type.stationery\" = \"普通纸\";\n"
    "\"media-type.stationery-recycled\" = \"再生纸\";\n"
    "\"media-type.stationery-heavyweight\" = \"厚纸\";\n"
    "\"media-type.labels\" = \"标签纸\";\n";

static bool write_device(void *opaque, const void *data, size_t length)
{
    pappl_device_t *device = opaque;
    return papplDeviceWrite(device, data, length) == (ssize_t)length;
}

static bool resolve_media(const pappl_media_col_t *requested, struct m1520d_media *result)
{
    for (size_t idx = 0; idx < m1520d_media_count; ++idx) {
        const struct m1520d_media *media = &m1520d_media[idx];
        pwg_media_t *pwg = pwgMediaForPWG(media->name);
        if (pwg != NULL && pwg->width == requested->size_width && pwg->length == requested->size_length) {
            *result = *media;
            return true;
        }
    }
    return m1520d_custom_media(requested->size_width, requested->size_length, result);
}

static m1520d_paper_type_t find_paper_type(const char *type)
{
    if (!type[0] || strcmp(type, "auto") == 0)
        return M1520D_PAPER_PLAIN;
    for (size_t i = 0; i < sizeof(paper_types) / sizeof(paper_types[0]); ++i)
        if (strcmp(type, paper_types[i].name) == 0)
            return paper_types[i].value;
    return 0;
}

static bool duplex_supported(const struct m1520d_media *media, m1520d_paper_type_t type)
{
    return (type == M1520D_PAPER_PLAIN || type == M1520D_PAPER_RECYCLED) &&
        media->name && (!strcmp(media->name, "iso_a4_210x297mm") || !strcmp(media->name, "na_letter_8.5x11in"));
}

static bool validate_job_media(const pappl_media_col_t *requested, pappl_sides_t sides)
{
    if (sides == PAPPL_SIDES_ONE_SIDED)
        return true;
    struct m1520d_media media;
    return resolve_media(requested, &media) && duplex_supported(&media, find_paper_type(requested->type));
}

static void read_page_settings(pappl_job_t *job, struct raster_job *state)
{
    char filename[PATH_MAX];
    int length = snprintf(filename, sizeof(filename), "%s/pages.conf", spool_directory);
    FILE *file = length > 0 && (size_t)length < sizeof(filename) ? fopen(filename, "r") : NULL;
    if (file != NULL) {
        char rotation[8], blank[8], extra[2];
        int fields = fscanf(file, "%7s %7s %1s", rotation, blank, extra);
        fclose(file);
        if (fields == 2 && (!strcmp(rotation, "0") || !strcmp(rotation, "180")) &&
            (!strcmp(blank, "off") || !strcmp(blank, "on"))) {
            state->rotate_pages = !strcmp(rotation, "180");
            state->skip_blank = !strcmp(blank, "on");
        } else {
            papplLogJob(job, PAPPL_LOGLEVEL_WARN, "Invalid pages.conf. Using default page settings.");
        }
    }

    ipp_attribute_t *rotate = papplJobGetAttribute(job, ROTATE_OPTION);
    ipp_attribute_t *skip = papplJobGetAttribute(job, SKIP_BLANK_OPTION);
    if (ippGetValueTag(rotate) == IPP_TAG_BOOLEAN && ippGetCount(rotate) == 1)
        state->rotate_pages = ippGetBoolean(rotate, 0);
    if (ippGetValueTag(skip) == IPP_TAG_BOOLEAN && ippGetCount(skip) == 1)
        state->skip_blank = ippGetBoolean(skip, 0);
    // Keep every logical page in duplex jobs so front/back pairing cannot shift.
    state->skip_blank = state->skip_blank && !state->duplex;
}

static m1520d_toner_mode_t read_toner_mode(pappl_job_t *job, bool draft)
{
    ipp_attribute_t *option = papplJobGetAttribute(job, TONER_SAVE_OPTION);
    if (ippGetValueTag(option) == IPP_TAG_BOOLEAN && ippGetCount(option) == 1)
        return ippGetBoolean(option, 0) ? M1520D_TONER_ON : M1520D_TONER_OFF;

    char filename[PATH_MAX];
    int length = snprintf(filename, sizeof(filename), "%s/toner.conf", spool_directory);
    FILE *file = length > 0 && (size_t)length < sizeof(filename) ? fopen(filename, "r") : NULL;
    if (file != NULL) {
        char mode[8], extra[2];
        int fields = fscanf(file, "%7s %1s", mode, extra);
        fclose(file);
        if (fields == 1 && strcmp(mode, "on") == 0)
            return M1520D_TONER_ON;
        if (fields == 1 && strcmp(mode, "off") == 0)
            return M1520D_TONER_OFF;
        if (fields != 1 || strcmp(mode, "auto") != 0)
            papplLogJob(job, PAPPL_LOGLEVEL_WARN, "Invalid toner.conf. Using automatic toner settings.");
    }
    return draft ? M1520D_TONER_DRAFT : M1520D_TONER_OFF;
}

static bool start_job(pappl_job_t *job, pappl_pr_options_t *options, pappl_device_t *device)
{
    (void)device;
    struct m1520d_media media;
    if (!resolve_media(&options->media, &media)) {
        papplLogJob(job, PAPPL_LOGLEVEL_ERROR, "Unsupported paper size: %s", options->media.size_name);
        return false;
    }
    m1520d_paper_type_t paper_type = find_paper_type(options->media.type);
    if (paper_type == 0) {
        papplLogJob(job, PAPPL_LOGLEVEL_ERROR, "Unsupported paper type: %s", options->media.type);
        return false;
    }
    bool duplex = options->sides != PAPPL_SIDES_ONE_SIDED;
    if (duplex && !duplex_supported(&media, paper_type)) {
        papplLogJob(job, PAPPL_LOGLEVEL_ERROR, "Automatic duplex requires A4 or Letter plain or recycled paper.");
        return false;
    }
    struct raster_job *state = calloc(1, sizeof(*state));
    if (state == NULL)
        return false;
    state->media = media;
    state->paper_type = paper_type;
    state->duplex = duplex;
    // The M1520D reverses the back-side feed for long-edge jobs.
    state->rotate_back = options->sides == PAPPL_SIDES_TWO_SIDED_LONG_EDGE;
    state->toner_mode = read_toner_mode(job, options->print_quality == IPP_QUALITY_DRAFT);
    read_page_settings(job, state);
    m1520d_tone_settings_t tone_settings = {0};
    if (!m1520d_read_tone_settings(spool_directory, &tone_settings))
        papplLogJob(job, PAPPL_LOGLEVEL_WARN, "Invalid tone.conf. Using neutral local tone settings.");
    for (size_t i = 0; i < M1520D_TONE_BANDS; ++i) {
        const char *value = cupsGetOption(m1520d_tone_names[i], options->num_vendor, options->vendor);
        if (value != NULL) {
            char *end;
            long level = strtol(value, &end, 10);
            if (end == value || *end != '\0' || level < -3 || level > 3) {
                papplLogJob(job, PAPPL_LOGLEVEL_ERROR, "%s must be between -3 and 3.", m1520d_tone_names[i]);
                free(state);
                return false;
            }
            int total = tone_settings.density[i] + (int)level;
            tone_settings.density[i] = total < -3 ? -3 : total > 3 ? 3 : total;
        }
    }
    m1520d_raster_apply_overrides(papplJobGetName(job), state, &tone_settings);
    int darkness = tone_settings.darkness + options->print_darkness + 2 * (options->darkness_configured - 50);
    m1520d_build_tone_curve(state->tone, darkness, tone_settings.density);
    papplJobSetData(job, state);
    return true;
}

static bool start_page(pappl_job_t *job, pappl_pr_options_t *options,
    pappl_device_t *device, unsigned page)
{
    (void)device;
    (void)page;
    const cups_page_header2_t *header = &options->header;
    if (m1520d_raster_start_page(papplJobGetData(job), header,
        options->media.size_width, options->media.size_length))
        return true;
    papplLogJob(job, PAPPL_LOGLEVEL_ERROR, "Unsupported page: %s, %ux%ux%u, %ux%u dpi",
        options->media.size_name, header->cupsWidth, header->cupsHeight,
        header->cupsBitsPerPixel, header->HWResolution[0], header->HWResolution[1]);
    return false;
}

static bool raster_line(pappl_job_t *job, pappl_pr_options_t *options,
    pappl_device_t *device, unsigned row, const unsigned char *line)
{
    (void)device;
    struct raster_job *state = papplJobGetData(job);
    if (state->failed)
        return false;
    return m1520d_raster_line(state, &options->header, options->dither[(row / state->row_scale) % 16],
        row, line);
}

static void report_usb_error(pappl_job_t *job)
{
    if (papplJobIsCanceled(job))
        return;
    papplJobSetReasons(job, PAPPL_JREASON_ABORTED_BY_SYSTEM | PAPPL_JREASON_ERRORS_DETECTED,
        PAPPL_JREASON_NONE);
    papplJobSetMessage(job, "USB transfer interrupted. Check the printed pages before submitting again.");
}

static bool end_page(pappl_job_t *job, pappl_pr_options_t *options,
    pappl_device_t *device, unsigned page)
{
    struct raster_job *state = papplJobGetData(job);
    bool sent = false;
    bool ok = !state->failed && state->rows == state->media.raster_height;
    if (ok && !papplJobIsCanceled(job)) {
        if (state->skip_blank && m1520d_raster_is_blank(state)) {
            papplLogJob(job, PAPPL_LOGLEVEL_INFO, "Skipped blank page %u.", page + 1);
        } else {
            if (!state->started) {
                unsigned copies = options->copies > 0 && options->copies <= 99 ? (unsigned)options->copies : 1;
                ok = m1520d_usb_wait_for_ready(job, device);
                if (ok)
                    ok = papplJobStartOutput(job);
                if (ok) {
                    state->started = true;
                    ok = lhpl_start_job(write_device, device, copies, state->duplex, state->x_dpi);
                }
            }
            bool rotate_back = state->rotate_back && page % 2 == 1;
            if (ok && state->rotate_pages != rotate_back)
                m1520d_raster_rotate(state);
            if (ok) {
                ok = lhpl_print_page(write_device, device, &state->media, state->x_dpi, state->paper_type, state->bitmap);
                // PAPPL may buffer small writes. Count the page only after the USB transfer.
                papplDeviceFlush(device);
                sent = ok;
            }
        }
    }
    if (state->started && m1520d_usb_failed(device)) {
        report_usb_error(job);
        ok = false;
    }
    m1520d_raster_clear_page(state);
    options->raster_page_skipped = !sent || !ok;
    state->failed = !ok;
    return ok;
}

static bool end_job(pappl_job_t *job, pappl_pr_options_t *options, pappl_device_t *device)
{
    (void)options;
    struct raster_job *state = papplJobGetData(job);
    bool ok = true;
    if (state->started) {
        // Some AirPrint clients supply the back already. Complete only a
        // pending front, without counting the synthetic back as a document page.
        ok = !m1520d_usb_failed(device);
        if (ok && state->duplex && !state->failed && !papplJobIsCanceled(job) &&
            papplJobGetState(job) == IPP_JSTATE_PROCESSING &&
            (papplJobGetImpressionsCompleted(job) & 1)) {
            unsigned char *back = calloc(state->media.raster_height, state->stride);
            ok = back && lhpl_print_page(write_device, device, &state->media, state->x_dpi,
                state->paper_type, back);
            free(back);
        }
        if (!m1520d_usb_failed(device))
            ok = lhpl_end_job(write_device, device) && ok;
        papplDeviceFlush(device);
        if (m1520d_usb_failed(device)) {
            report_usb_error(job);
            ok = false;
        }
    }
    ok = ok && !state->failed;
    m1520d_raster_clear_page(state);
    free(state);
    papplJobSetData(job, NULL);
    pthread_mutex_lock(&status_lock);
    status_checked_valid = false;
    pthread_mutex_unlock(&status_lock);
    return ok;
}

static bool printer_status(pappl_printer_t *printer)
{
    pthread_mutex_lock(&status_lock);
    struct timespec now = {0};
    if (status_checked_valid && clock_gettime(CLOCK_MONOTONIC, &now) == 0) {
        int64_t elapsed_ms = (int64_t)(now.tv_sec - status_checked.tv_sec) * 1000 +
            (now.tv_nsec - status_checked.tv_nsec) / 1000000;
        if (elapsed_ms >= 0 && elapsed_ms < 1000) {
            bool online = status_last_online;
            pthread_mutex_unlock(&status_lock);
            return online;
        }
    }
    m1520d_printer_status_t status = m1520d_usb_status();
    papplPrinterSetReasons(printer, status.reasons, M1520D_USB_PRINTER_REASONS);
    pappl_supply_t supplies[] = {
        {.color = PAPPL_SUPPLY_COLOR_BLACK, .description = "Black Toner", .is_consumed = true,
         .level = status.toner_percent, .type = PAPPL_SUPPLY_TYPE_TONER_CARTRIDGE},
        {.color = PAPPL_SUPPLY_COLOR_NO_COLOR, .description = "Drum", .is_consumed = true,
         .level = status.drum_percent, .type = PAPPL_SUPPLY_TYPE_OPC},
    };
    papplPrinterSetSupplies(printer, status.toner_percent >= 0 || status.drum_percent >= 0 ? 2 : 0, supplies);
    bool online = !(status.reasons & PAPPL_PREASON_OFFLINE);
    if (clock_gettime(CLOCK_MONOTONIC, &status_checked) == 0)
        status_checked_valid = true;
    status_last_online = online;
    pthread_mutex_unlock(&status_lock);
    return online;
}

static bool driver_callback(pappl_system_t *system, const char *name, const char *uri,
    const char *device_id, pappl_pr_driver_data_t *driver, ipp_t **attributes, void *data)
{
    (void)system;
    (void)device_id;
    (void)data;
    if (strcmp(name, DRIVER) != 0 || strcmp(uri, M1520D_URI) != 0)
        return false;
    snprintf(driver->make_and_model, sizeof(driver->make_and_model), "%s", MODEL);
    driver->status_cb = printer_status;
    driver->max_copies = 99;
    driver->validate_media_cb = validate_job_media;
    driver->rstartjob_cb = start_job;
    driver->rstartpage_cb = start_page;
    driver->rwriteline_cb = raster_line;
    driver->rendpage_cb = end_page;
    driver->rendjob_cb = end_job;
    driver->kind = PAPPL_KIND_DOCUMENT;
    driver->ppm = 22;
    driver->quality_default = IPP_QUALITY_NORMAL;
    driver->darkness_supported = 50;
    driver->num_vendor = M1520D_TONE_BANDS + 3;
    for (size_t i = 0; i < M1520D_TONE_BANDS; ++i)
        driver->vendor[i] = m1520d_tone_names[i];
    driver->vendor[M1520D_TONE_BANDS] = ROTATE_OPTION;
    driver->vendor[M1520D_TONE_BANDS + 1] = SKIP_BLANK_OPTION;
    driver->vendor[M1520D_TONE_BANDS + 2] = TONER_SAVE_OPTION;
    driver->color_supported = driver->color_default = PAPPL_COLOR_MODE_MONOCHROME;
    driver->raster_types = PAPPL_PWG_RASTER_TYPE_BLACK_1 | PAPPL_PWG_RASTER_TYPE_SGRAY_8;
    driver->force_raster_type = PAPPL_PWG_RASTER_TYPE_NONE;
    driver->num_resolution = 2;
    driver->x_resolution[0] = driver->y_resolution[0] = M1520D_BASE_DPI;
    driver->x_resolution[1] = M1520D_HIGH_DPI;
    driver->y_resolution[1] = M1520D_BASE_DPI;
    driver->x_default = driver->y_default = M1520D_BASE_DPI;
    driver->duplex = PAPPL_DUPLEX_NORMAL;
    driver->sides_supported = PAPPL_SIDES_ONE_SIDED | PAPPL_SIDES_TWO_SIDED_LONG_EDGE |
        PAPPL_SIDES_TWO_SIDED_SHORT_EDGE;
    driver->sides_default = PAPPL_SIDES_TWO_SIDED_LONG_EDGE;
    driver->left_right = driver->bottom_top = M1520D_MARGIN_100TH_MM;
    driver->num_media = (int)m1520d_media_count;
    for (size_t idx = 0; idx < m1520d_media_count; ++idx)
        driver->media[idx] = m1520d_media[idx].name;
    driver->media[driver->num_media++] = "custom_min_100x127mm";
    driver->media[driver->num_media++] = "custom_max_215.9x297mm";
    driver->num_source = driver->num_bin = 1;
    driver->source[0] = "main";
    driver->num_type = (int)(sizeof(paper_types) / sizeof(paper_types[0]));
    for (int i = 0; i < driver->num_type; ++i)
        driver->type[i] = paper_types[i].name;
    driver->bin[0] = "face-down";
    pappl_media_col_t *ready = &driver->media_ready[0];
    pwg_media_t *a4 = pwgMediaForPWG(m1520d_media[0].name);
    snprintf(ready->size_name, sizeof(ready->size_name), "%s", a4->pwg);
    snprintf(ready->source, sizeof(ready->source), "%s", driver->source[0]);
    snprintf(ready->type, sizeof(ready->type), "%s", driver->type[0]);
    ready->size_width = a4->width;
    ready->size_length = a4->length;
    ready->left_margin = ready->right_margin = M1520D_MARGIN_100TH_MM;
    ready->top_margin = ready->bottom_margin = M1520D_MARGIN_100TH_MM;
    driver->media_default = *ready;
    *attributes = ippNew();
    if (*attributes == NULL)
        return false;
    // Expose quality as a standard setting only. Advertising the same
    // values as job presets creates a second submenu in Apple's print panel.
    for (size_t i = 0; i < M1520D_TONE_BANDS; ++i) {
        char name[64];
        snprintf(name, sizeof(name), "%s-default", m1520d_tone_names[i]);
        ippAddInteger(*attributes, IPP_TAG_PRINTER, IPP_TAG_INTEGER, name, 0);
        snprintf(name, sizeof(name), "%s-supported", m1520d_tone_names[i]);
        ippAddRange(*attributes, IPP_TAG_PRINTER, name, -3, 3);
    }
    ippAddBoolean(*attributes, IPP_TAG_PRINTER, ROTATE_OPTION "-default", false);
    ippAddBoolean(*attributes, IPP_TAG_PRINTER, ROTATE_OPTION "-supported", true);
    ippAddBoolean(*attributes, IPP_TAG_PRINTER, SKIP_BLANK_OPTION "-default", false);
    ippAddBoolean(*attributes, IPP_TAG_PRINTER, SKIP_BLANK_OPTION "-supported", true);
    ippAddBoolean(*attributes, IPP_TAG_PRINTER, TONER_SAVE_OPTION "-default", false);
    ippAddBoolean(*attributes, IPP_TAG_PRINTER, TONER_SAVE_OPTION "-supported", true);
    const char *processing[] = {"print-color-mode", "print-content-optimize", "print-darkness", "printer-resolution",
        m1520d_tone_names[0], m1520d_tone_names[1], m1520d_tone_names[2], ROTATE_OPTION, SKIP_BLANK_OPTION, TONER_SAVE_OPTION};
    ippAddStrings(*attributes, IPP_TAG_PRINTER, IPP_TAG_KEYWORD, "print-processing-attributes-supported",
        sizeof(processing) / sizeof(processing[0]), NULL, processing);
    return true;
}

static bool activate_print_listener(pappl_system_t *system, const char *name,
    int port, uint32_t bind_address, bool required)
{
    int *fds = NULL;
    size_t count = 0;
    int error = launch_activate_socket(name, &fds, &count);
    if (error == ENOENT && !required)
        return true;
    if (error != 0) {
        fprintf(stderr, "Unable to activate %s: %s\n", name, strerror(error));
        return false;
    }

    bool shared = bind_address == INADDR_ANY;
    bool adopted = count == 1 || (shared && count == 2);
    bool v4 = false, v6 = false;
    for (size_t i = 0; adopted && i < count; ++i) {
        struct sockaddr_storage address = {0};
        socklen_t len = sizeof(address);
        if (getsockname(fds[i], (struct sockaddr *)&address, &len) != 0) {
            adopted = false;
        } else if (address.ss_family == AF_INET && !v4) {
            struct sockaddr_in *a = (struct sockaddr_in *)&address;
            v4 = a->sin_addr.s_addr == htonl(bind_address) && a->sin_port == htons(port);
            adopted = v4;
        } else if (shared && address.ss_family == AF_INET6 && !v6) {
            struct sockaddr_in6 *a = (struct sockaddr_in6 *)&address;
            v6 = IN6_IS_ADDR_UNSPECIFIED(&a->sin6_addr) && a->sin6_port == htons(port);
            adopted = v6;
        } else {
            adopted = false;
        }
    }
    // A previous 1.0.0 plist may wake the new binary during migration.
    adopted = adopted && v4;
    for (size_t i = 0; i < count; ++i) {
        if (!adopted || !papplSystemAdoptListener(system, fds[i], IDLE_SECONDS)) {
            close(fds[i]);
            adopted = false;
        }
    }
    if (!adopted)
        fprintf(stderr, "Unexpected activation socket for %s.\n", name);
    free(fds);
    return adopted;
}

int main(int argc, char **argv)
{
    if (argc == 2 && strcmp(argv[1], "probe") == 0)
        return m1520d_probe_usb() ? EXIT_SUCCESS : EXIT_FAILURE;
    bool airprint = argc > 1 && strcmp(argv[1], "airprint") == 0;
    // With just one launchd socket the final lookup consumes the check-in.
    // Avoid a second lookup in local-only mode (can return ESRCH).
    bool local_activation = argc > 1 && strcmp(argv[1], "activate-local") == 0;
    bool shared_activation = argc > 1 && strcmp(argv[1], "activate-shared") == 0;
    bool activated = local_activation || shared_activation || (argc > 1 && strcmp(argv[1], "activate") == 0);
    if ((argc != 3 && argc != 4) || (!airprint && !activated && strcmp(argv[1], "serve") != 0)) {
        fprintf(stderr, "Usage: %s probe | {serve|airprint|activate|activate-local|activate-shared} SPOOL_DIRECTORY [PORT]\n", argv[0]);
        return EXIT_FAILURE;
    }
    char *end = NULL;
    long port = argc == 4 ? strtol(argv[3], &end, 10) : DEFAULT_PORT;
    if ((argc == 4 && (*argv[3] == '\0' || *end != '\0')) || port < 1024 || port > 65535) {
        fputs("Choose a port from 1024 to 65535.\n", stderr);
        return EXIT_FAILURE;
    }
    umask(0077);
    spool_directory = argv[2];
    if (mkdir(argv[2], 0700) != 0 && errno != EEXIST) {
        perror("spool directory");
        return EXIT_FAILURE;
    }
    char lock_path[PATH_MAX];
    int lock_length = snprintf(lock_path, sizeof(lock_path), "%s/.service-lock", spool_directory);
    int lock = lock_length > 0 && (size_t)lock_length < sizeof(lock_path) ?
        open(lock_path, O_CREAT | O_NOFOLLOW | O_CLOEXEC | O_RDWR, 0600) : -1;
    if (lock < 0 || flock(lock, LOCK_EX | LOCK_NB) != 0) {
        fputs("Unable to lock the M1520D print queue. Check for another running service.\n", stderr);
        return EXIT_FAILURE;
    }
    const char *managed_log = getenv("M1520D_MANAGED_LOG");
    bool log_to_spool = activated || (managed_log && strcmp(managed_log, "1") == 0);
    char log_path[PATH_MAX];
    if (log_to_spool) {
        int length = snprintf(log_path, sizeof(log_path), "%s/printer.log", spool_directory);
        // Leave room for PAPPL's rotated ".O" suffix.
        if (length <= 0 || (size_t)length + sizeof(".O") > sizeof(log_path)) {
            fputs("The printer log path is too long.\n", stderr);
            return EXIT_FAILURE;
        }
    }
    // launchd publishes QUEUE_NAME on our behalf. Keep PAPPL's own DNS-SD
    // registration off and still answer the name requested by PrintCore.
    pappl_soptions_t options = PAPPL_SOPTIONS_NO_TLS;
    if (shared_activation)
        options |= PAPPL_SOPTIONS_EXTERNAL_DNSSD;
    pappl_system_t *system = papplSystemCreate(options, MODEL, (int)port,
        airprint ? "_universal,_print" : NULL, argv[2], log_to_spool ? log_path : "-", PAPPL_LOGLEVEL_INFO, NULL, false);
    if (system == NULL)
        return EXIT_FAILURE;
    papplSystemSetMaxLogSize(system, log_to_spool ? LOG_SIZE_LIMIT : 0);
    // AirPrint clients can omit the port from Host. Use the same listening
    // and advertised port so PAPPL's fallback URI is reachable on the LAN.
    bool listening = shared_activation ?
        activate_print_listener(system, "Listener", (int)port, INADDR_ANY, true) :
        activated ?
        activate_print_listener(system, "Listener", (int)port, INADDR_LOOPBACK, true) &&
        (local_activation || activate_print_listener(system, "AirPrint", AIRPRINT_PORT, INADDR_ANY, false)) :
        papplSystemAddListeners(system, airprint ? NULL : "127.0.0.1");
    if (!listening) {
        papplSystemDelete(system);
        return EXIT_FAILURE;
    }
    papplSystemSetMaxClients(system, 16);
    papplSystemAddStringsData(system, "/m1520d-media-en.strings", "en", media_strings_en);
    papplSystemAddStringsData(system, "/m1520d-media-zh.strings", "zh", media_strings_zh);
    m1520d_register_usb();
    pappl_pr_driver_t drivers[] = {{DRIVER, MODEL, M1520D_DEVICE_ID, NULL}};
    papplSystemSetPrinterDrivers(system, 1, drivers, NULL, NULL, driver_callback, NULL);
    pappl_printer_t *printer = papplPrinterCreate(system, 1, QUEUE_NAME, DRIVER,
        M1520D_DEVICE_ID, M1520D_URI);
    if (printer == NULL) {
        papplSystemDelete(system);
        return EXIT_FAILURE;
    }
    papplPrinterSetDNSSDName(printer, airprint ? AIRPRINT_NAME : NULL);
    papplPrinterSetMaxActiveJobs(printer, 8);
    if (!papplPrinterEnableQueueRecovery(printer)) {
        fputs("Unable to read or create the M1520D recovery queue.\n", stderr);
        papplSystemDelete(system);
        return EXIT_FAILURE;
    }
    papplSystemSetDNSSDName(system, NULL);
    papplSystemSetDefaultPrinterID(system, 1);
    papplSystemRun(system);
    papplSystemDelete(system);
    close(lock);
    return EXIT_SUCCESS;
}
