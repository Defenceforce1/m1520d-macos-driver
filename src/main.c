#include "lhpl.h"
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
#include <sys/file.h>
#include <sys/stat.h>

#define DEFAULT_PORT 18631
#define MODEL "Lenovo M1520D"
#define DRIVER "lenovo-m1520d"
#define AIRPRINT_NAME MODEL " (AirPrint)"
#define ROTATE_OPTION "m1520d-rotate-180"
#define SKIP_BLANK_OPTION "m1520d-skip-blank-pages"
#define TONER_SAVE_OPTION "m1520d-toner-save"

static const char *spool_directory;

typedef enum m1520d_toner_mode {
    M1520D_TONER_OFF,
    M1520D_TONER_DRAFT,
    M1520D_TONER_ON,
} m1520d_toner_mode_t;

static const struct {
    m1520d_paper_type_t value;
    const char *name;
} paper_types[] = {
    {M1520D_PAPER_PLAIN, "stationery"},
    {M1520D_PAPER_RECYCLED, "stationery-recycled"},
    {M1520D_PAPER_THICK, "stationery-heavyweight"},
    {M1520D_PAPER_LABELS, "labels"},
};

struct raster_job {
    struct m1520d_media media;
    m1520d_paper_type_t paper_type;
    unsigned char *bitmap;
    unsigned char *first_row;
    unsigned char tone[256];
    unsigned x_dpi;
    unsigned row_scale;
    unsigned stride;
    unsigned rows;
    unsigned crop_x;
    unsigned crop_y;
    unsigned printable_width;
    bool duplex;
    bool rotate_back;
    bool rotate_pages;
    bool skip_blank;
    bool started;
    m1520d_toner_mode_t toner_mode;
    bool failed;
};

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

static bool raster_matches_media(const cups_page_header2_t *header, const pappl_media_col_t *media)
{
    unsigned x_dpi = header->HWResolution[0], y_dpi = header->HWResolution[1];
    // Allow one PostScript point of rounding in the client's rasterizer.
    unsigned width = (unsigned)media->size_width * x_dpi / 2540;
    unsigned length = (unsigned)media->size_length * y_dpi / 2540;
    unsigned x_tolerance = (x_dpi + 71) / 72, y_tolerance = (y_dpi + 71) / 72;
    return header->cupsWidth >= width - x_tolerance && header->cupsWidth <= width + x_tolerance &&
        header->cupsHeight >= length - y_tolerance && header->cupsHeight <= length + y_tolerance;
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

// The macOS driverless backend forwards the document title, but drops custom
// IPP template attributes. Use a strictly bounded suffix for the PDF workflow.
static void apply_workflow_settings(pappl_job_t *job, struct raster_job *state,
    m1520d_tone_settings_t *tone)
{
    const char *name = papplJobGetName(job);
    const char *suffix = name ? strrchr(name, '[') : NULL;
    int toner, rotate, blank, color, darkness, low, middle, high, end = 0;
    if (!suffix || sscanf(suffix, "[M1520D/1:%2d,%2d,%2d,%1d,%4d,%2d,%2d,%2d]%n",
        &toner, &rotate, &blank, &color, &darkness, &low, &middle, &high, &end) != 8 ||
        end == 0 || suffix[end] != '\0' ||
        toner < -1 || toner > 1 || rotate < -1 || rotate > 1 || blank < -1 || blank > 1 ||
        color < 0 || color > 1 || darkness < -100 || darkness > 100 ||
        low < -3 || low > 3 || middle < -3 || middle > 3 || high < -3 || high > 3)
        return;

    if (toner >= 0)
        state->toner_mode = toner ? M1520D_TONER_ON : M1520D_TONER_OFF;
    if (rotate >= 0)
        state->rotate_pages = rotate != 0;
    if (blank >= 0)
        state->skip_blank = blank && !state->duplex;
    if (color)
        *tone = (m1520d_tone_settings_t){.darkness = darkness, .density = {low, middle, high}};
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
    if (duplex && (paper_type == M1520D_PAPER_THICK || paper_type == M1520D_PAPER_LABELS)) {
        papplLogJob(job, PAPPL_LOGLEVEL_ERROR, "Thick paper and labels support one-sided printing only.");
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
    if (duplex && (media.name == NULL || (strcmp(media.name, "iso_a4_210x297mm") != 0 &&
        strcmp(media.name, "na_letter_8.5x11in") != 0))) {
        papplLogJob(job, PAPPL_LOGLEVEL_ERROR, "Automatic duplex requires A4 or Letter paper.");
        free(state);
        return false;
    }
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
    apply_workflow_settings(job, state, &tone_settings);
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
    struct raster_job *state = papplJobGetData(job);
    const struct m1520d_media *media = &state->media;
    const cups_page_header2_t *header = &options->header;
    unsigned x_dpi = header->HWResolution[0], y_dpi = header->HWResolution[1];
    unsigned row_scale = y_dpi == M1520D_HIGH_DPI ? 2 : 1;
    unsigned crop_x = (M1520D_MARGIN_100TH_MM * x_dpi + 1270) / 2540;
    unsigned engine_width = m1520d_raster_width(media, x_dpi);
    bool mono = header->cupsColorSpace == CUPS_CSPACE_K;
    bool gray = header->cupsColorSpace == CUPS_CSPACE_SW || header->cupsColorSpace == CUPS_CSPACE_W;
    bool packed_black = header->cupsBitsPerPixel == 1 && mono;
    bool grayscale = header->cupsBitsPerPixel == 8 && (mono || gray);
    if ((!packed_black && !grayscale) ||
        (x_dpi != M1520D_BASE_DPI && x_dpi != M1520D_HIGH_DPI) ||
        (y_dpi != M1520D_BASE_DPI && !(x_dpi == M1520D_HIGH_DPI && y_dpi == M1520D_HIGH_DPI)) ||
        (state->x_dpi != 0 && state->x_dpi != x_dpi) ||
        header->cupsHeight < media->raster_height * row_scale ||
        header->cupsWidth <= 2 * crop_x || header->cupsWidth - 2 * crop_x > engine_width ||
        (media->name != NULL && header->cupsWidth > engine_width) ||
        (media->name == NULL && !raster_matches_media(header, &options->media))) {
        papplLogJob(job, PAPPL_LOGLEVEL_ERROR, "Unsupported page: %s, %ux%ux%u, %ux%u dpi",
            options->media.size_name, header->cupsWidth, header->cupsHeight,
            header->cupsBitsPerPixel, header->HWResolution[0], header->HWResolution[1]);
        state->failed = true;
        return false;
    }
    state->stride = engine_width / 8;
    state->row_scale = row_scale;
    state->crop_x = crop_x;
    state->crop_y = (header->cupsHeight - media->raster_height * row_scale) / 2;
    state->printable_width = header->cupsWidth - 2 * state->crop_x;
    state->rows = 0;
    state->bitmap = calloc(media->raster_height, state->stride);
    if (row_scale == 2)
        state->first_row = malloc(state->printable_width);
    state->failed = state->bitmap == NULL || (row_scale == 2 && state->first_row == NULL);
    state->x_dpi = x_dpi;
    return !state->failed;
}

static bool raster_line(pappl_job_t *job, pappl_pr_options_t *options,
    pappl_device_t *device, unsigned row, const unsigned char *line)
{
    (void)device;
    struct raster_job *state = papplJobGetData(job);
    if (state->failed)
        return false;
    if (row < state->crop_y || row - state->crop_y >= state->media.raster_height * state->row_scale)
        return true;
    unsigned input_y = row - state->crop_y;
    unsigned y = input_y / state->row_scale;
    bool first = state->row_scale == 2 && input_y % 2 == 0;
    bool packed = options->header.cupsBitsPerPixel == 1;
    bool black_space = options->header.cupsColorSpace == CUPS_CSPACE_K;
    unsigned white = black_space ? 0u : 255u;
    const unsigned char *thresholds = options->dither[(row / state->row_scale) % 16];
    unsigned char *target = state->bitmap + (size_t)y * state->stride;
    for (unsigned x = 0; x < state->printable_width; ++x) {
        unsigned source = x + state->crop_x;
        unsigned value = packed ? 255u * !!(line[source / 8] & (0x80u >> (source % 8))) : line[source];
        if (first) {
            state->first_row[x] = (unsigned char)value;
            continue;
        }
        // Apple Raster delivers square pixels. Average vertical pairs before halftoning.
        if (state->row_scale == 2)
            value = (value + state->first_row[x] + 1) / 2;
        value = black_space ? state->tone[value] : 255u - state->tone[255u - value];
        unsigned threshold = thresholds[source % 16];
        bool black = value == 255u - white ||
            (value != white && (black_space ? value > threshold : value <= threshold));
        if (!black)
            continue;
        unsigned ink = black_space ? value : 255u - value;
        if (state->toner_mode == M1520D_TONER_DRAFT && (x + 3 * y) % 8 == 0)
            continue;
        if (state->toner_mode == M1520D_TONER_ON &&
            !m1520d_keep_toner_dot(ink, x, y, state->x_dpi == M1520D_HIGH_DPI))
            continue;
        target[x / 8] |= (unsigned char)(0x80u >> (x % 8));
    }
    if (!first)
        ++state->rows;
    return true;
}

static void rotate_image(struct raster_job *state)
{
    // Rotate only the printable rectangle, excluding the engine's padded columns.
    unsigned width = state->printable_width;
    unsigned height = state->media.raster_height;
    unsigned stride = state->stride;
    for (size_t index = 0; index < (size_t)width * height / 2; ++index) {
        unsigned x = (unsigned)(index % width);
        unsigned y = (unsigned)(index / width);
        unsigned opposite_x = width - 1 - x;
        unsigned opposite_y = height - 1 - y;
        unsigned char *first = state->bitmap + (size_t)y * stride + x / 8;
        unsigned char *last = state->bitmap + (size_t)opposite_y * stride + opposite_x / 8;
        unsigned char a = (unsigned char)(0x80u >> (x % 8));
        unsigned char b = (unsigned char)(0x80u >> (opposite_x % 8));
        if (!!(*first & a) != !!(*last & b)) {
            *first ^= a;
            *last ^= b;
        }
    }
}

static bool page_is_blank(const struct raster_job *state)
{
    size_t size = (size_t)state->stride * state->media.raster_height;
    for (size_t i = 0; i < size; ++i)
        if (state->bitmap[i] != 0)
            return false;
    return true;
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
        if (state->skip_blank && page_is_blank(state)) {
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
                rotate_image(state);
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
    free(state->bitmap);
    state->bitmap = NULL;
    free(state->first_row);
    state->first_row = NULL;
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
        ok = !m1520d_usb_failed(device) && lhpl_end_job(write_device, device);
        papplDeviceFlush(device);
        if (m1520d_usb_failed(device)) {
            report_usb_error(job);
            ok = false;
        }
    }
    ok = ok && !state->failed;
    free(state->bitmap);
    free(state->first_row);
    free(state);
    papplJobSetData(job, NULL);
    return ok;
}

static bool printer_status(pappl_printer_t *printer)
{
    m1520d_printer_status_t status = m1520d_usb_status();
    papplPrinterSetReasons(printer, status.reasons, M1520D_USB_PRINTER_REASONS);
    pappl_supply_t supplies[] = {
        {.color = PAPPL_SUPPLY_COLOR_BLACK, .description = "Black Toner", .is_consumed = true,
         .level = status.toner_percent, .type = PAPPL_SUPPLY_TYPE_TONER_CARTRIDGE},
        {.color = PAPPL_SUPPLY_COLOR_NO_COLOR, .description = "Drum", .is_consumed = true,
         .level = status.drum_percent, .type = PAPPL_SUPPLY_TYPE_OPC},
    };
    papplPrinterSetSupplies(printer, status.toner_percent >= 0 || status.drum_percent >= 0 ? 2 : 0, supplies);
    return !(status.reasons & PAPPL_PREASON_OFFLINE);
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
    driver->sides_default = PAPPL_SIDES_ONE_SIDED;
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

int main(int argc, char **argv)
{
    if (argc == 2 && strcmp(argv[1], "probe") == 0)
        return m1520d_probe_usb() ? EXIT_SUCCESS : EXIT_FAILURE;
    bool airprint = argc > 1 && strcmp(argv[1], "airprint") == 0;
    if ((argc != 3 && argc != 4) || (!airprint && strcmp(argv[1], "serve") != 0)) {
        fprintf(stderr, "Usage: %s probe | {serve|airprint} SPOOL_DIRECTORY [PORT]\n", argv[0]);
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
    pappl_system_t *system = papplSystemCreate(PAPPL_SOPTIONS_NO_TLS, MODEL, (int)port,
        airprint ? "_universal,_print" : NULL, argv[2], "-", PAPPL_LOGLEVEL_INFO, NULL, false);
    if (system == NULL)
        return EXIT_FAILURE;
    if (!papplSystemAddListeners(system, airprint ? NULL : "127.0.0.1")) {
        papplSystemDelete(system);
        return EXIT_FAILURE;
    }
    papplSystemSetMaxClients(system, 16);
    m1520d_register_usb();
    pappl_pr_driver_t drivers[] = {{DRIVER, MODEL, M1520D_DEVICE_ID, NULL}};
    papplSystemSetPrinterDrivers(system, 1, drivers, NULL, NULL, driver_callback, NULL);
    pappl_printer_t *printer = papplPrinterCreate(system, 1, MODEL, DRIVER,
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
