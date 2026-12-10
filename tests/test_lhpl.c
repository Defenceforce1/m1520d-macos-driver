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
    unsigned width = paper->raster_width * (dpi == M1520D_HIGH_DPI ? 2 : 1);
    size_t bytes = (size_t)(width / 8) * paper->raster_height;
    unsigned char *bitmap = calloc(1, bytes);
    assert(bitmap != NULL);
    bitmap[101] = 0x80;
    struct output output = {0};
    bool duplex = paper_type != M1520D_PAPER_THICK;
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
    uint32_t encoded_size = get_le(header + 20);
    assert(encoded_size == get_le(header + 24) && encoded_size >= 20);
    assert(page + 128 + encoded_size == output.size);
    const unsigned char *footer = header + 64 + encoded_size;
    assert(memcmp(footer, "\033LH@ep", 6) == 0 && checksum(footer) == 0);
    assert(lhpl_end_job(write_output, &output));
    free(bitmap);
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
    printf("LHPL framing, three paper types, both resolutions, and %zu paper sizes: OK\n", m1520d_media_count);
    return 0;
}
