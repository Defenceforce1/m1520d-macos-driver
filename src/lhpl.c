// LHPL framing based on rastertoricohlhpl from Ricoh Universal DDST/GDI Driver Suite (MIT).
#include "lhpl.h"
#include "jbig85.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

const struct m1520d_media m1520d_media[] = {
    {"iso_a4_210x297mm", 5120, 10240, 6818, 2099, 2970},
    {"na_letter_8.5x11in", 5120, 10240, 6402, 2159, 2794},
    {"iso_a5_148x210mm", 3584, 7168, 4760, 1481, 2099},
    {"iso_a6_105x148mm", 2560, 5120, 3302, 1047, 1481},
    {"jis_b5_182x257mm", 4608, 9216, 5877, 1820, 2571},
    {"jis_b6_128x182mm", 3072, 6144, 4102, 1280, 1820},
    {"na_executive_7.25x10.5in", 4608, 9216, 6102, 1841, 2667},
    {"om_16k_185x260mm", 4608, 9216, 5943, 1848, 2599},
};
const size_t m1520d_media_count = sizeof(m1520d_media) / sizeof(m1520d_media[0]);

static unsigned round_raster_width(unsigned points, unsigned dpi)
{
    // The engine row pitch is a multiple of 512 pixels at either resolution.
    const unsigned block = 512;
    return (points * dpi + 72 * block - 1) / (72 * block) * block;
}

bool m1520d_custom_media(int width, int length, struct m1520d_media *media)
{
    // Paper dimensions use IPP units (hundredths of a millimeter).
    // Keep these bounds in sync with the advertised custom media range.
    const int min_width = 10000;
    // A macOS queue can send the minimum width rounded down to whole points.
    if (width == min_width * 72 / 2540 * 2540 / 72)
        width = min_width;
    if (width < min_width || width > 21590 || length < 12700 || length > 29700)
        return false;

    // The OEM filter takes the row pitch and sheet dimensions from whole
    // PostScript points. The printable height uses the original sheet length.
    unsigned width_points = (unsigned)width * 72 / 2540;
    unsigned length_points = (unsigned)length * 72 / 2540;
    *media = (struct m1520d_media) {
        .name = NULL,
        .raster_width = round_raster_width(width_points, M1520D_BASE_DPI),
        .raster_width_high = round_raster_width(width_points, M1520D_HIGH_DPI),
        .raster_height = ((length - 2 * M1520D_MARGIN_100TH_MM) * M1520D_BASE_DPI + 1270) / 2540,
        .width_tenth_mm = width_points * 254 / 72,
        .height_tenth_mm = length_points * 254 / 72,
    };
    return true;
}

static void store_le(unsigned char *target, uint32_t value, unsigned bytes)
{
    for (unsigned index = 0; index < bytes; ++index)
        target[index] = (unsigned char)(value >> (index * 8));
}

static bool frame(lhpl_write_fn write, void *context, unsigned char data[64])
{
    for (unsigned index = 0; index < 63; ++index)
        data[63] ^= data[index];
    return write(context, data, 64);
}

bool lhpl_start_job(lhpl_write_fn write, void *context, unsigned copies, bool duplex, unsigned dpi)
{
    if (dpi != M1520D_BASE_DPI && dpi != M1520D_HIGH_DPI)
        return false;
    char commands[320];
    int length = snprintf(commands, sizeof(commands),
        "\033%%-12345X@PJL JOB NAME=PRINTER\r\n"
        "@PJL SET DUPLEX=%s\r\n%s"
        "@PJL SET MEDIASOURCE=0\r\n"
        "@PJL SET RENDERMODE=GRAYSCALE\r\n"
        "@PJL SET RESOLUTION=%u\r\n"
        "@PJL SET BITSPERPIXEL=1\r\n"
        "@PJL SET COPIES=%u\r\n"
        "@PJL ENTER LANGUAGE=LHPL\r\n",
        duplex ? "ON" : "OFF", duplex ? "@PJL SET MDPXS=0\r\n" : "", dpi, copies);
    unsigned char start[64] = {27, 'L', 'H', '@', 's', 'j', 1};
    store_le(start + 8, copies, 2);
    return length > 0 && (size_t)length < sizeof(commands) &&
        write(context, commands, (size_t)length) && frame(write, context, start);
}

struct buffer {
    unsigned char *data;
    size_t size;
    size_t capacity;
    bool failed;
};

static void collect(unsigned char *bytes, size_t length, void *opaque)
{
    struct buffer *buffer = opaque;
    if (buffer->failed || length > UINT32_MAX - buffer->size) {
        buffer->failed = true;
        return;
    }
    size_t needed = buffer->size + length;
    if (needed > buffer->capacity) {
        size_t capacity = buffer->capacity * 2 + 4096;
        if (capacity < needed)
            capacity = needed;
        unsigned char *data = realloc(buffer->data, capacity);
        if (data == NULL) {
            buffer->failed = true;
            return;
        }
        buffer->data = data;
        buffer->capacity = capacity;
    }
    if (length != 0)
        memcpy(buffer->data + buffer->size, bytes, length);
    buffer->size = needed;
}

bool lhpl_print_page(lhpl_write_fn write, void *context, const struct m1520d_media *media,
    unsigned dpi, m1520d_paper_type_t paper_type, const unsigned char *bitmap)
{
    if ((dpi != M1520D_BASE_DPI && dpi != M1520D_HIGH_DPI) ||
        (paper_type != M1520D_PAPER_LABELS &&
         (paper_type < M1520D_PAPER_PLAIN || paper_type > M1520D_PAPER_THICK)))
        return false;
    unsigned width = m1520d_raster_width(media, dpi);
    unsigned height = media->raster_height;
    unsigned stride = width / 8;
    struct buffer compressed = {0};
    struct jbg85_enc_state encoder;
    jbg85_enc_init(&encoder, width, height, collect, &compressed);
    jbg85_enc_options(&encoder, JBG_LRLTWO, 128, 0);
    for (unsigned row = 0; row < height && !compressed.failed; ++row) {
        unsigned char *current = (unsigned char *)bitmap + (size_t)stride * row;
        jbg85_enc_lineout(&encoder, current, row >= 1 ? current - stride : NULL,
            row >= 2 ? current - 2 * stride : NULL);
    }
    unsigned char start[64] = {27, 'L', 'H', '@', 's', 'p', 2, (unsigned char)paper_type};
    store_le(start + 8, width, 4);
    store_le(start + 12, height, 4);
    store_le(start + 16, stride * height, 4);
    store_le(start + 20, (uint32_t)compressed.size, 4);
    store_le(start + 24, (uint32_t)compressed.size, 4);
    store_le(start + 42, dpi, 2);
    store_le(start + 44, media->width_tenth_mm, 2);
    store_le(start + 46, media->height_tenth_mm, 2);
    unsigned char end[64] = {27, 'L', 'H', '@', 'e', 'p'};
    bool ok = !compressed.failed && compressed.size != 0 &&
        frame(write, context, start) && write(context, compressed.data, compressed.size) &&
        frame(write, context, end);
    free(compressed.data);
    return ok;
}

bool lhpl_end_job(lhpl_write_fn write, void *context)
{
    static const char end[] = "\033%-12345X@PJL EOJ\r\n";
    return write(context, end, sizeof(end) - 1);
}
