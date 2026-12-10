#include "lhpl.h"

#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct output {
    unsigned char data[65536];
    size_t size;
};

static bool write_output(void *context, const void *data, size_t length)
{
    struct output *output = context;
    if (length > sizeof(output->data) - output->size)
        return false;
    memcpy(output->data + output->size, data, length);
    output->size += length;
    return true;
}

static uint32_t get_le(const unsigned char *data)
{
    return (uint32_t)data[0] | (uint32_t)data[1] << 8 |
        (uint32_t)data[2] << 16 | (uint32_t)data[3] << 24;
}

static unsigned char checksum(const unsigned char *frame)
{
    unsigned char result = 0;
    for (unsigned index = 0; index < 64; ++index)
        result ^= frame[index];
    return result;
}

static void check_page(const struct m1520d_media *paper, unsigned dpi, m1520d_paper_type_t paper_type)
{
    unsigned width = m1520d_raster_width(paper, dpi);
    size_t bytes = (size_t)(width / 8) * paper->raster_height;
    unsigned char *bitmap = calloc(1, bytes);
    assert(bitmap != NULL);
    bitmap[101] = 0x80;
    struct output output = {0};
    bool duplex = paper_type == M1520D_PAPER_PLAIN || paper_type == M1520D_PAPER_RECYCLED;
    assert(lhpl_start_job(write_output, &output, 2, duplex, dpi));
    assert(strstr((const char *)output.data, duplex ? "@PJL SET DUPLEX=ON\r\n" : "@PJL SET DUPLEX=OFF\r\n") != NULL);
    assert(strstr((const char *)output.data, "@PJL SET COPIES=2\r\n") != NULL);
    char resolution[48];
    snprintf(resolution, sizeof(resolution), "@PJL SET RESOLUTION=%u\r\n", dpi);
    assert(strstr((const char *)output.data, resolution) != NULL);
    assert(checksum(output.data + output.size - 64) == 0);
    size_t page = output.size;
    assert(lhpl_print_page(write_output, &output, paper, dpi, paper_type, bitmap));
    const unsigned char *header = output.data + page;
    assert(memcmp(header, "\033LH@sp", 6) == 0 && checksum(header) == 0);
    assert(header[7] == paper_type);
    assert(get_le(header + 8) == width);
    assert(get_le(header + 12) == paper->raster_height);
    assert(get_le(header + 16) == bytes);
    assert((get_le(header + 42) & 0xffffu) == dpi);
    assert((get_le(header + 44) & 0xffffu) == paper->width_tenth_mm);
    assert((get_le(header + 46) & 0xffffu) == paper->height_tenth_mm);
    uint32_t encoded_size = get_le(header + 20);
    assert(encoded_size == get_le(header + 24) && encoded_size >= 20);
    assert(page + 128 + encoded_size == output.size);
    const unsigned char *footer = header + 64 + encoded_size;
    assert(memcmp(footer, "\033LH@ep", 6) == 0 && checksum(footer) == 0);
    assert(lhpl_end_job(write_output, &output));
    free(bitmap);
}

static void check_custom_media(void)
{
    // Reference frames produced by the Lenovo M1520D Mac filter.
    const struct {
        int width, length;
        unsigned standard_pitch, high_pitch, raster_height, sheet_width, sheet_length;
    } cases[] = {
        {10000, 12700, 2560, 5120, 2802, 998, 1270},
        {9983, 12700, 2560, 5120, 2802, 998, 1270},
        {10842, 13000, 2560, 5120, 2872, 1083, 1298},
        {10900, 17300, 3072, 5632, 3888, 1086, 1728},
        {11922, 15124, 3072, 5632, 3374, 1188, 1509},
        {11928, 15124, 3072, 6144, 3374, 1192, 1509},
        {21590, 29700, 5120, 10240, 6817, 2159, 2966},
    };
    struct m1520d_media paper;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i) {
        assert(m1520d_custom_media(cases[i].width, cases[i].length, &paper));
        assert(paper.raster_width == cases[i].standard_pitch);
        assert(paper.raster_width_high == cases[i].high_pitch);
        assert(paper.raster_height == cases[i].raster_height);
        assert(paper.width_tenth_mm == cases[i].sheet_width);
        assert(paper.height_tenth_mm == cases[i].sheet_length);
        check_page(&paper, M1520D_BASE_DPI, M1520D_PAPER_PLAIN);
        check_page(&paper, M1520D_HIGH_DPI, M1520D_PAPER_PLAIN);
    }
    assert(!m1520d_custom_media(9999, 12700, &paper));
    assert(!m1520d_custom_media(21600, 29700, &paper));
    assert(!m1520d_custom_media(10000, 12699, &paper));
    assert(!m1520d_custom_media(21590, 29701, &paper));
}

int main(void)
{
    for (size_t media = 0; media < m1520d_media_count; ++media) {
        check_page(&m1520d_media[media], M1520D_BASE_DPI, M1520D_PAPER_PLAIN);
        check_page(&m1520d_media[media], M1520D_HIGH_DPI, M1520D_PAPER_PLAIN);
    }
    assert(M1520D_PAPER_PLAIN == 1 && M1520D_PAPER_RECYCLED == 2 && M1520D_PAPER_THICK == 3);
    check_page(&m1520d_media[0], M1520D_BASE_DPI, M1520D_PAPER_RECYCLED);
    check_page(&m1520d_media[0], M1520D_HIGH_DPI, M1520D_PAPER_THICK);
    assert(M1520D_PAPER_LABELS == 5);
    check_page(&m1520d_media[0], M1520D_BASE_DPI, M1520D_PAPER_LABELS);
    check_page(&m1520d_media[0], M1520D_HIGH_DPI, M1520D_PAPER_LABELS);
    check_custom_media();
    printf("LHPL framing, four paper types, both resolutions, and %zu named sizes plus custom media: OK\n", m1520d_media_count);
    return 0;
}
