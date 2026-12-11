#include "raster.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static bool raster_matches_media(const cups_page_header2_t *header, int media_width, int media_length)
{
    unsigned x_dpi = header->HWResolution[0], y_dpi = header->HWResolution[1];
    // Allow one PostScript point of rounding in the client's rasterizer.
    unsigned width = (unsigned)media_width * x_dpi / 2540;
    unsigned length = (unsigned)media_length * y_dpi / 2540;
    unsigned x_tolerance = (x_dpi + 71) / 72, y_tolerance = (y_dpi + 71) / 72;
    return header->cupsWidth >= width - x_tolerance && header->cupsWidth <= width + x_tolerance &&
        header->cupsHeight >= length - y_tolerance && header->cupsHeight <= length + y_tolerance;
}

bool m1520d_raster_start_page(struct raster_job *state, const cups_page_header2_t *header,
    int media_width, int media_length)
{
    const struct m1520d_media *media = &state->media;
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
        (media->name == NULL && !raster_matches_media(header, media_width, media_length))) {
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

bool m1520d_raster_line(struct raster_job *state, const cups_page_header2_t *header,
    const unsigned char thresholds[16], unsigned row, const unsigned char *line)
{
    if (state->failed)
        return false;
    if (row < state->crop_y || row - state->crop_y >= state->media.raster_height * state->row_scale)
        return true;
    unsigned input_y = row - state->crop_y;
    unsigned y = input_y / state->row_scale;
    bool first = state->row_scale == 2 && input_y % 2 == 0;
    bool packed = header->cupsBitsPerPixel == 1;
    bool black_space = header->cupsColorSpace == CUPS_CSPACE_K;
    unsigned white = black_space ? 0u : 255u;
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

static unsigned char reverse_byte(unsigned char value)
{
    value = (unsigned char)((value >> 4) | (value << 4));
    value = (unsigned char)(((value & 0x33u) << 2) | ((value & 0xccu) >> 2));
    return (unsigned char)(((value & 0x55u) << 1) | ((value & 0xaau) >> 1));
}

void m1520d_raster_rotate(struct raster_job *state)
{
    // Rotate only the printable rectangle, excluding the engine's padded columns.
    unsigned width = state->printable_width;
    unsigned height = state->media.raster_height;
    unsigned stride = state->stride;
    if (width % 8 == 0) {
        const unsigned bytes = width / 8;
        for (unsigned y = 0; y < (height + 1) / 2; ++y) {
            unsigned char *first = state->bitmap + (size_t)y * stride;
            unsigned char *last = state->bitmap + (size_t)(height - 1 - y) * stride;
            unsigned count = first == last ? (bytes + 1) / 2 : bytes;
            for (unsigned x = 0; x < count; ++x) {
                unsigned char *opposite = last + bytes - 1 - x;
                unsigned char a = first[x], b = *opposite;
                first[x] = reverse_byte(b);
                *opposite = reverse_byte(a);
            }
        }
        return;
    }

    for (unsigned y = 0; y < (height + 1) / 2; ++y) {
        unsigned char *first = state->bitmap + (size_t)y * stride;
        unsigned char *last = state->bitmap + (size_t)(height - 1 - y) * stride;
        unsigned count = first == last ? width / 2 : width;
        for (unsigned x = 0; x < count; ++x) {
            unsigned opposite_x = width - 1 - x;
            unsigned char a = (unsigned char)(0x80u >> (x % 8));
            unsigned char b = (unsigned char)(0x80u >> (opposite_x % 8));
            if (!!(first[x / 8] & a) != !!(last[opposite_x / 8] & b)) {
                first[x / 8] ^= a;
                last[opposite_x / 8] ^= b;
            }
        }
    }
}

bool m1520d_raster_is_blank(const struct raster_job *state)
{
    static const unsigned char zero[4096] = {0};
    size_t size = (size_t)state->stride * state->media.raster_height;
    const unsigned char *row = state->bitmap;
    while (size > sizeof(zero)) {
        if (memcmp(row, zero, sizeof(zero)) != 0)
            return false;
        row += sizeof(zero);
        size -= sizeof(zero);
    }
    return size == 0 || memcmp(row, zero, size) == 0;
}

void m1520d_raster_clear_page(struct raster_job *state)
{
    free(state->bitmap);
    free(state->first_row);
    state->bitmap = NULL;
    state->first_row = NULL;
}

// The macOS driverless backend forwards the document title, but drops custom
// IPP template attributes. Use a strictly bounded suffix for the PDF workflow.
void m1520d_raster_apply_overrides(const char *name, struct raster_job *state,
    m1520d_tone_settings_t *tone)
{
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
