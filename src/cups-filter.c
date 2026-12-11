#include "raster.h"
#include "printer-status.h"

#include <cups/cups.h>
#include <cups/pwg.h>
#include <cups/sidechannel.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/stat.h>
#include <unistd.h>

static void report_supplies(double timeout)
{
    // A standalone filter may have reused fd 4 for an ordinary file.
    struct stat channel;
    if (fstat(CUPS_SC_FD, &channel) < 0 || !S_ISSOCK(channel.st_mode))
        return;
    unsigned char reply[M1520D_DEVICE_ID_SIZE];
    int size = sizeof(reply) - 2;
    if (cupsSideChannelDoRequest(CUPS_SC_CMD_GET_DEVICE_ID, (char *)reply + 2, &size, timeout) != CUPS_SC_STATUS_OK ||
        size <= 0 || size > (int)sizeof(reply) - 2)
        return;

    // The USB backend returns just the textual ID. Restore the length prefix for the USB status decoder.
    size += 2;
    reply[0] = (unsigned char)(size >> 8);
    reply[1] = (unsigned char)size;
    m1520d_printer_status_t status = m1520d_unknown_status();
    m1520d_decode_device_id(&status, reply, (size_t)size);
    if (status.toner_percent < 0 && status.drum_percent < 0)
        return;

    fputs("ATTR: marker-names='\"Black Toner\"','\"Drum\"'\n"
          "ATTR: marker-types=toner,opc\n"
          "ATTR: marker-colors=#000000,none\n"
          "ATTR: marker-low-levels=5,5\n"
          "ATTR: marker-high-levels=100,100\n", stderr);
    fprintf(stderr, "ATTR: marker-levels=%d,%d\n", status.toner_percent, status.drum_percent);
}

static int command_job(const char *file)
{
    FILE *input = file ? fopen(file, "r") : stdin;
    if (!input)
        return 1;

    bool report = false;
    bool valid = true;
    char line[256];
    while (fgets(line, sizeof(line), input)) {
        char *command = line + strspn(line, " \t");
        command[strcspn(command, "\r\n")] = '\0';
        size_t length = strlen(command);
        while (length && (command[length - 1] == ' ' || command[length - 1] == '\t'))
            command[--length] = '\0';
        if (!length || *command == '#')
            continue;
        if (strcasecmp(command, "ReportLevels")) {
            valid = false;
            break;
        }
        report = true;
    }
    valid = valid && !ferror(input) && report;
    if (file)
        fclose(input);
    if (!valid) {
        fputs("ERROR: Unsupported M1520D printer command.\n", stderr);
        return 1;
    }
    report_supplies(3.0);
    return 0;
}

static bool write_file(void *output, const void *bytes, size_t count)
{
    return fwrite(bytes, 1, count, output) == count;
}

struct raster_source {
    int fd;
    const char *content_type;  // Original document submitted to CUPS.
    size_t bytes_read;
    unsigned char prefix[12];
    unsigned char pending_byte;
    bool has_pending_byte;
    bool failed;
};

static ssize_t read_raster(void *context, unsigned char *buffer, size_t length)
{
    struct raster_source *source = context;
    if (length == 0) return 0;
    ssize_t count;
    if (source->has_pending_byte) {
        buffer[0] = source->pending_byte;
        source->has_pending_byte = false;
        count = 1;
    } else {
        do {
            count = read(source->fd, buffer, length);
        } while (count < 0 && errno == EINTR);

        // libcups can read ahead on compressed streams. Hold back the last
        // byte of each read so a partial final header cannot be mistaken for
        // clean EOF just because its bytes were already buffered.
        if (count > 1 && source->bytes_read >= 4 &&
            (!memcmp(source->prefix, "RaS2", 4) || !memcmp(source->prefix, "2SaR", 4) ||
             !memcmp(source->prefix, "UNIR", 4) || !memcmp(source->prefix, "RINU", 4))) {
            source->pending_byte = buffer[--count];
            source->has_pending_byte = true;
        }
    }
    if (count < 0) source->failed = true;
    if (count <= 0) return count;
    if (source->bytes_read < sizeof(source->prefix)) {
        size_t remaining = sizeof(source->prefix) - source->bytes_read;
        size_t copy = (size_t)count < remaining ? (size_t)count : remaining;
        memcpy(source->prefix + source->bytes_read, buffer, copy);
    }
    source->bytes_read += (size_t)count;
    return count;
}

static uint32_t expected_page_count(const struct raster_source *source, const cups_page_header2_t *header)
{
    uint32_t count = 0;
    if (source->bytes_read >= sizeof(source->prefix) && !memcmp(source->prefix, "UNIRAST", 8)) {
        // Apple Raster puts the number of pages in its file header, even when
        // libcups does not propagate it into the individual page headers.
        const unsigned char *bytes = source->prefix + 8;
        count = (uint32_t)bytes[0] << 24 | (uint32_t)bytes[1] << 16 | (uint32_t)bytes[2] << 8 | bytes[3];
    } else if (!strncmp(header->MediaClass, "PwgRaster", sizeof(header->MediaClass))) {
        count = header->cupsInteger[CUPS_RASTER_PWG_TotalPageCount];
    }
    return count == UINT32_MAX ? 0 : count;
}

static bool media_dimension_matches(float precise_points, unsigned whole_points, int actual, int nominal)
{
    // PWG may store only the truncated whole-point dimension (A4 is
    // 841.89 pt tall). Accept that specific representation of the named size.
    return abs(actual - nominal) <= 27 ||
        (precise_points == 0 && whole_points == (unsigned)(nominal * 72 / 2540) &&
         actual == (int)lround(whole_points * 2540.0 / 72));
}

static bool media_dimensions_match(const cups_page_header2_t *header, int width, int length, int x, int y)
{
    return media_dimension_matches(header->cupsPageSize[0], header->PageSize[0], width, x) &&
        media_dimension_matches(header->cupsPageSize[1], header->PageSize[1], length, y);
}

static bool find_media(const cups_page_header2_t *header, int width, int length, struct m1520d_media *media)
{
    for (size_t i = 0; i < m1520d_media_count; ++i) {
        pwg_media_t *known = pwgMediaForPWG(m1520d_media[i].name);
        if (!known)
            continue;
        if (!strcmp(header->cupsPageSizeName, known->pwg) ||
            (known->ppd && !strcmp(header->cupsPageSizeName, known->ppd)) ||
            media_dimensions_match(header, width, length, known->width, known->length)) {
            *media = m1520d_media[i];
            return true;
        }
    }
    return m1520d_custom_media(width, length, media);
}

static m1520d_paper_type_t paper_type(const char *value)
{
    if (!value || !*value || !strcasecmp(value, "Stationery") || !strcasecmp(value, "auto"))
        return M1520D_PAPER_PLAIN;
    if (!strcasecmp(value, "StationeryRecycled") || !strcasecmp(value, "stationery-recycled"))
        return M1520D_PAPER_RECYCLED;
    if (!strcasecmp(value, "StationeryHeavyweight") || !strcasecmp(value, "stationery-heavyweight"))
        return M1520D_PAPER_THICK;
    if (!strcasecmp(value, "Labels"))
        return M1520D_PAPER_LABELS;
    return 0;
}

static bool duplex_size(const char *name)
{
    return name && (!strcasecmp(name, "A4") || !strcasecmp(name, "Letter") ||
        !strcasecmp(name, "iso_a4_210x297mm") || !strcasecmp(name, "na_letter_8.5x11in"));
}

static bool duplex_stock(const char *name)
{
    m1520d_paper_type_t type = paper_type(name);
    return type == M1520D_PAPER_PLAIN || type == M1520D_PAPER_RECYCLED;
}

static bool duplex_requested(int count, cups_option_t *options)
{
    const char *sides = cupsGetOption("sides", count, options);
    const char *duplex = cupsGetOption("Duplex", count, options);
    return (sides && (!strcasecmp(sides, "two-sided-long-edge") || !strcasecmp(sides, "two-sided-short-edge"))) ||
        (duplex && (!strcasecmp(duplex, "DuplexNoTumble") || !strcasecmp(duplex, "DuplexTumble")));
}

// cupsParseOptions keeps the braces around a collection, including nested media-size.
// Only unwrap one bounded, complete collection at a time.
static int collection_members(const char *value, cups_option_t **members)
{
    size_t n = strlen(value);
    if (n < 3 || n > 8192 || value[0] != '{' || value[n - 1] != '}')
        return 0;
    int depth = 0;
    for (size_t i = 1; i < n - 1; ++i) {
        if (value[i] == '{' && ++depth > 1)
            return 0;
        if (value[i] == '}' && --depth < 0)
            return 0;
    }
    if (depth)
        return 0;
    char *fields = malloc(n - 1);
    if (!fields)
        return 0;
    memcpy(fields, value + 1, n - 2);
    fields[n - 2] = '\0';
    int count = cupsParseOptions(fields, 0, members);
    free(fields);
    return count;
}

static bool duplex_collection(const char *value)
{
    cups_option_t *members = NULL;
    int count = collection_members(value, &members);
    const char *name = cupsGetOption("media-size-name", count, members);
    const char *size = cupsGetOption("media-size", count, members);
    const char *key = cupsGetOption("media-key", count, members);
    bool ok = count > 0 && (!name || duplex_size(name)) &&
        (!key || name || size || duplex_size(key)) &&
        duplex_stock(cupsGetOption("media-type", count, members)) &&
        duplex_stock(cupsGetOption("MediaType", count, members));
    if (ok && size) {
        cups_option_t *dimensions = NULL;
        int fields = collection_members(size, &dimensions);
        const char *x = cupsGetOption("x-dimension", fields, dimensions);
        const char *y = cupsGetOption("y-dimension", fields, dimensions);
        ok = x && y && ((!strcmp(x, "21000") && !strcmp(y, "29700")) ||
                        (!strcmp(x, "21590") && !strcmp(y, "27940")));
        cupsFreeOptions(fields, dimensions);
    }
    cupsFreeOptions(count, members);
    return ok;
}

static bool duplex_media_list(const char *media)
{
    // The CUPS media shorthand combines size, paper source and stock in one option.
    bool have_size = false, have_tray = false, have_stock = false;
    for (unsigned field = 0; ; ++field) {
        char name[256];
        size_t length = strcspn(media, ",");
        if (field >= 3 || length >= sizeof(name))
            return false;
        memcpy(name, media, length);
        name[length] = '\0';
        bool tray = !strcasecmp(name, "Main") || !strcasecmp(name, "Tray1") || !strcasecmp(name, "tray-1");
        if (duplex_size(name) && !have_size) have_size = true;
        else if (tray && !have_tray) have_tray = true;
        else if (*name && duplex_stock(name) && !have_stock) have_stock = true;
        else return false;
        if (!media[length])
            return have_size;
        media += length + 1;
    }
}

static bool duplex_options_supported(int count, cups_option_t *options)
{
    // The macOS rasterizer can resolve a PPD conflict by changing the raster
    // to simplex. Check the original job request before trusting its header.
    const char *size = cupsGetOption("PageSize", count, options);
    const char *region = cupsGetOption("PageRegion", count, options);
    const char *media = cupsGetOption("media", count, options);
    const char *collection = cupsGetOption("media-col", count, options);
    return (!size || duplex_size(size)) && (!region || duplex_size(region)) &&
        (!media || duplex_media_list(media)) && (!collection || duplex_collection(collection)) &&
        duplex_stock(cupsGetOption("MediaType", count, options)) &&
        duplex_stock(cupsGetOption("media-type", count, options));
}

static bool duplex_raster_supported(const cups_page_header2_t *header, int width, int length)
{
    // PageSize can be rounded to integral PostScript points by the rasterizer.
    const char *name = header->cupsPageSizeName;
    bool a4 = !*name || !strcasecmp(name, "A4") || !strcasecmp(name, "iso_a4_210x297mm");
    bool letter = !*name || !strcasecmp(name, "Letter") || !strcasecmp(name, "na_letter_8.5x11in");
    return duplex_stock(header->MediaType) &&
        ((a4 && media_dimensions_match(header, width, length, 21000, 29700)) ||
         (letter && media_dimensions_match(header, width, length, 21590, 27940)));
}

static const char duplex_error[] =
    "ERROR: M1520D 双面打印仅支持 A4 或 Letter 普通纸、再生纸。请改用单面或更换纸张。\n";

static void ordered_dither(unsigned char matrix[16][16])
{
    static const unsigned quadrant[2][2] = {{0, 2}, {3, 1}};
    for (unsigned y = 0; y < 16; ++y) {
        for (unsigned x = 0; x < 16; ++x) {
            unsigned threshold = 0;
            for (unsigned bit = 0; bit < 4; ++bit)
                threshold = 4 * threshold + quadrant[(y >> bit) & 1][(x >> bit) & 1];
            matrix[y][x] = (unsigned char)threshold;
        }
    }
}

static bool encode_page(cups_raster_t *input, const cups_page_header2_t *source,
    struct raster_job *state, int width, int length, const unsigned char matrix[16][16])
{
    unsigned x_dpi = source->HWResolution[0], y_dpi = source->HWResolution[1];
    bool packed = source->cupsBitsPerPixel == 1 && source->cupsColorSpace == CUPS_CSPACE_K;
    bool gray = source->cupsBitsPerPixel == 8 && (source->cupsColorSpace == CUPS_CSPACE_K ||
        source->cupsColorSpace == CUPS_CSPACE_W || source->cupsColorSpace == CUPS_CSPACE_SW);
    if ((!packed && !gray) || source->cupsColorOrder != CUPS_ORDER_CHUNKED ||
        (x_dpi != M1520D_BASE_DPI && x_dpi != M1520D_HIGH_DPI) ||
        (y_dpi != M1520D_BASE_DPI && y_dpi != M1520D_HIGH_DPI) ||
        source->cupsWidth == 0 || source->cupsHeight == 0 || source->cupsBytesPerLine > 32768)
        return false;

    // CUPS rasterizes the PPD imageable area. Restore the symmetric white
    // margins so both transports use the same clipping and duplex geometry.
    cups_page_header2_t full = *source;
    unsigned full_width = (unsigned)lround((double)width * x_dpi / 2540.0);
    unsigned full_height = (unsigned)lround((double)length * y_dpi / 2540.0);
    // PWG can omit the fractional point sizes while retaining the full raster.
    unsigned x_tolerance = (x_dpi + 71) / 72, y_tolerance = (y_dpi + 71) / 72;
    if (source->cupsWidth > full_width + x_tolerance || source->cupsHeight > full_height + y_tolerance ||
        source->cupsBytesPerLine < (packed ? (source->cupsWidth + 7) / 8 : source->cupsWidth))
        return false;
    if (full_width < source->cupsWidth) full_width = source->cupsWidth;
    if (full_height < source->cupsHeight) full_height = source->cupsHeight;

    unsigned left = (full_width - source->cupsWidth) / 2;
    unsigned top = (full_height - source->cupsHeight) / 2;
    full.cupsWidth = full_width;
    full.cupsHeight = full_height;
    full.cupsBytesPerLine = full_width;
    full.cupsBitsPerColor = full.cupsBitsPerPixel = 8;
    unsigned char white = source->cupsColorSpace == CUPS_CSPACE_K ? 0 : 255;
    if (!m1520d_raster_start_page(state, &full, width, length))
        return false;

    unsigned char *source_row = malloc(source->cupsBytesPerLine);
    unsigned char *full_row = malloc(full_width);
    bool ok = source_row && full_row;
    for (unsigned y = 0; ok && y < full_height; ++y) {
        memset(full_row, white, full_width);
        if (y >= top && y - top < source->cupsHeight) {
            if (cupsRasterReadPixels(input, source_row, source->cupsBytesPerLine) != source->cupsBytesPerLine) {
                ok = false;
                break;
            }
            if (packed) {
                for (unsigned x = 0; x < source->cupsWidth; ++x)
                    full_row[left + x] = source_row[x / 8] & (0x80u >> (x % 8)) ? 255 : 0;
            } else {
                memcpy(full_row + left, source_row, source->cupsWidth);
            }
        }
        ok = m1520d_raster_line(state, &full, matrix[(y / state->row_scale) % 16], y, full_row);
    }
    free(full_row);
    free(source_row);
    return ok && state->rows == state->media.raster_height;
}

static unsigned raster_copies(const struct raster_source *source, const cups_page_header2_t *header,
    unsigned requested_copies)
{
    // macOS expands copies when rendering a document to Apple Raster, whose
    // file format has no copy count. Direct Apple Raster submissions use IPP.
    if (!memcmp(source->prefix, "UNIRAST", 8) &&
        source->content_type && strcmp(source->content_type, "image/urf") != 0)
        return 1;
    return header->NumCopies ? header->NumCopies : requested_copies;
}

static bool filter(cups_raster_t *input, struct raster_source *source, FILE *buffer, const char *title,
    unsigned requested_copies, int count, cups_option_t *parsed, bool *duplex_conflict,
    unsigned *sides_per_copy, unsigned *device_copies)
{
    bool request_duplex = duplex_requested(count, parsed);
    unsigned char matrix[16][16];
    ordered_dither(matrix);

    const char *quality = cupsGetOption("cupsPrintQuality", count, parsed);
    const char *ipp_quality = cupsGetOption("print-quality", count, parsed);
    const char *stock = cupsGetOption("MediaType", count, parsed);
    if (!stock)
        stock = cupsGetOption("media-type", count, parsed);
    m1520d_paper_type_t requested_stock = stock ? paper_type(stock) : 0;
    bool stock_specified = stock != NULL;
    if (!stock) {
        cups_option_t *members = NULL;
        const char *collection = cupsGetOption("media-col", count, parsed);
        if (collection) {
            int fields = collection_members(collection, &members);
            const char *type = cupsGetOption("media-type", fields, members);
            if (type) {
                stock_specified = true;
                requested_stock = paper_type(type);
            }
            cupsFreeOptions(fields, members);
        }
        const char *media = cupsGetOption("media", count, parsed);
        while (!stock_specified && media && *media) {
            char token[256];
            size_t n = strcspn(media, ",");
            if (n && n < sizeof(token)) {
                memcpy(token, media, n);
                token[n] = 0;
                requested_stock = paper_type(token);
                stock_specified = requested_stock != 0;
            }
            media = media[n] ? media + n + 1 : NULL;
        }
    }
    bool draft = (quality && !strcasecmp(quality, "draft")) || (ipp_quality && !strcmp(ipp_quality, "3"));
    struct raster_job state = {.toner_mode = draft ? M1520D_TONER_DRAFT : M1520D_TONER_OFF};
    const char *toner = cupsGetOption("m1520d-toner", count, parsed);
    if (toner && !strcmp(toner, "on"))
        state.toner_mode = M1520D_TONER_ON;
    else if (toner && !strcmp(toner, "off"))
        state.toner_mode = M1520D_TONER_OFF;
    const char *rotation = cupsGetOption("m1520d-rotation", count, parsed);
    const char *skip = cupsGetOption("m1520d-skip-blank", count, parsed);
    state.rotate_pages = rotation && !strcmp(rotation, "180");
    m1520d_tone_settings_t tone = {0};
    const char *tone_option = cupsGetOption("m1520d-tone", count, parsed);
    int darkness, low, middle, high, end = 0;
    if (tone_option && sscanf(tone_option, "%4d:%2d:%2d:%2d%n", &darkness, &low, &middle, &high, &end) == 4 &&
        end && tone_option[end] == '\0' && darkness >= -100 && darkness <= 100 &&
        low >= -3 && low <= 3 && middle >= -3 && middle <= 3 && high >= -3 && high <= 3)
        tone = (m1520d_tone_settings_t){.darkness = darkness, .density = {low, middle, high}};
    cups_page_header2_t header;
    bool ok = true;
    uint32_t pages = 0, expected_pages = 0;
    unsigned job_copies = 0, emitted = 0;
    while (ok) {
        size_t before_header = source->bytes_read;
        if (!cupsRasterReadHeader2(input, &header)) {
            // A short final header and clean EOF can both return zero, with
            // no error string. Check for bytes consumed trying the header.
            ok = !source->failed && !source->has_pending_byte &&
                source->bytes_read == before_header && !cupsRasterErrorString();
            break;
        }
        unsigned page_copies = raster_copies(source, &header, requested_copies);
        if (pages == 0) {
            expected_pages = expected_page_count(source, &header);
            job_copies = page_copies;
        }
        if (page_copies == 0 || page_copies > 99 || page_copies != job_copies ||
            (expected_pages && pages >= expected_pages)) {
            ok = false;
            break;
        }
        header.MediaType[sizeof(header.MediaType) - 1] = '\0';
        header.cupsPageSizeName[sizeof(header.cupsPageSizeName) - 1] = '\0';
        float page_width = header.cupsPageSize[0] > 0 ? header.cupsPageSize[0] : header.PageSize[0];
        float page_length = header.cupsPageSize[1] > 0 ? header.cupsPageSize[1] : header.PageSize[1];
        if (!isfinite(page_width) || !isfinite(page_length) ||
            page_width < 280 || page_width > 613 || page_length < 359 || page_length > 843) {
            ok = false;
            break;
        }
        int width = (int)lround(page_width * 2540.0 / 72);
        int length = (int)lround(page_length * 2540.0 / 72);
        bool duplex = header.Duplex, rotate_back = duplex && !header.Tumble;
        if ((duplex || request_duplex) && (!duplex_raster_supported(&header, width, length) ||
            (pages == 0 && !request_duplex && !duplex_options_supported(count, parsed)))) {
            *duplex_conflict = true;
            return false;
        }
        if (pages == 0) {
            state.duplex = duplex;
            state.rotate_back = rotate_back;
            state.skip_blank = !duplex && skip && !strcmp(skip, "on");
            m1520d_raster_apply_overrides(title, &state, &tone);
            m1520d_build_tone_curve(state.tone, tone.darkness, tone.density);
        }

        state.paper_type = stock_specified ? requested_stock : paper_type(header.MediaType);
        ok = state.paper_type && duplex == state.duplex && rotate_back == state.rotate_back &&
            find_media(&header, width, length, &state.media);
        if (ok && duplex)
            ok = state.paper_type <= M1520D_PAPER_RECYCLED && duplex_size(state.media.name);
        if (ok)
            ok = encode_page(input, &header, &state, width, length, matrix);
        if (ok && (!state.skip_blank || !m1520d_raster_is_blank(&state))) {
            if (!state.started) {
                ok = lhpl_start_job(write_file, buffer, job_copies, duplex, state.x_dpi);
                state.started = ok;
            }
            if (ok && state.rotate_pages != (state.rotate_back && pages % 2 == 1))
                m1520d_raster_rotate(&state);
            if (ok)
                ok = lhpl_print_page(write_file, buffer, &state.media, state.x_dpi, state.paper_type, state.bitmap);
            if (ok) ++emitted;
        }
        m1520d_raster_clear_page(&state);
        ++pages;
    }
    if (!ok || pages == 0 || (expected_pages && pages != expected_pages))
        return false;
    // The engine buffers the front of a duplex sheet until it receives the
    // back. Finish an odd job with a white raster matching its last page.
    if (state.duplex && (emitted & 1)) {
        unsigned char *back = calloc(state.media.raster_height, state.stride);
        if (!back) return false;
        ok = lhpl_print_page(write_file, buffer, &state.media, state.x_dpi, state.paper_type, back);
        free(back);
        if (!ok) return false;
        ++emitted;
    }
    *device_copies = job_copies;
    *sides_per_copy = emitted;
    return !state.started || lhpl_end_job(write_file, buffer);
}

static FILE *job_buffer(void)
{
    char path[1024];
    int fd = cupsTempFd(path, sizeof(path));
    if (fd < 0) return NULL;
    if (unlink(path) == 0) {
        FILE *file = fdopen(fd, "w+b");
        if (file) return file;
    }
    close(fd);
    return NULL;
}

int main(int argc, char **argv)
{
    if (argc != 6 && argc != 7) {
        fprintf(stderr, "ERROR: Expected CUPS job-id user title copies options [file].\n");
        return 1;
    }
    const char *content_type = getenv("CONTENT_TYPE");
    if (content_type && !strcmp(content_type, "application/vnd.cups-command"))
        return command_job(argc == 7 ? argv[6] : NULL);

    cups_option_t *parsed = NULL;
    int count = cupsParseOptions(argv[5], 0, &parsed);
    if (duplex_requested(count, parsed) && !duplex_options_supported(count, parsed)) {
        fputs(duplex_error, stderr);
        cupsFreeOptions(count, parsed);
        return 1;
    }

    int fd = argc == 7 ? open(argv[6], O_RDONLY | O_CLOEXEC) : STDIN_FILENO;
    struct raster_source source = {.fd = fd, .content_type = content_type};
    cups_raster_t *input = fd < 0 ? NULL : cupsRasterOpenIO(read_raster, &source, CUPS_RASTER_READ);
    FILE *buffer = input ? job_buffer() : NULL;
    char *end;
    unsigned long copies = strtoul(argv[4], &end, 10);
    bool duplex_conflict = false;
    unsigned sides_per_copy = 0, device_copies = 0;
    bool ok = buffer && end != argv[4] && *end == '\0' && copies > 0 && copies <= 99 &&
        filter(input, &source, buffer, argv[3], (unsigned)copies, count, parsed, &duplex_conflict, &sides_per_copy, &device_copies) &&
        fseek(buffer, 0, SEEK_SET) == 0;
    cupsFreeOptions(count, parsed);
    if (ok) {
        report_supplies(0.25);
        unsigned char bytes[32768];
        size_t count;
        while ((count = fread(bytes, 1, sizeof(bytes), buffer)) != 0 && ok)
            ok = write_file(stdout, bytes, count);
        ok = ok && !ferror(buffer) && fflush(stdout) == 0;
    }
    // Direct raster submissions have no upstream document renderer to account
    // for impressions. macOS CUPS derives duplex sheets from pairs of sides.
    if (ok && content_type && (!strcmp(content_type, "image/urf") ||
                              !strcmp(content_type, "image/pwg-raster"))) {
        for (unsigned side = 0; side < sides_per_copy; ++side)
            fprintf(stderr, "PAGE: %u %u\n", side + 1, device_copies);
    }
    if (!ok)
        fputs(duplex_conflict ? duplex_error : "ERROR: Unsupported or interrupted M1520D raster job.\n", stderr);
    if (buffer)
        fclose(buffer);
    if (input)
        cupsRasterClose(input);
    if (fd >= 0 && fd != STDIN_FILENO)
        close(fd);
    return ok ? 0 : 1;
}
