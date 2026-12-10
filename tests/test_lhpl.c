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

int main(void)
{
    for (size_t media = 0; media < m1520d_media_count; ++media) {
        const struct m1520d_media *paper = &m1520d_media[media];
        size_t bytes = (size_t)(paper->raster_width / 8) * paper->raster_height;
        unsigned char *bitmap = calloc(1, bytes);
        assert(bitmap != NULL);
        bitmap[101] = 0x80;
        struct output output = {0};
        assert(lhpl_start_job(write_output, &output, 2, true, 600));
        assert(strstr((const char *)output.data, "@PJL SET DUPLEX=ON\r\n") != NULL);
        assert(strstr((const char *)output.data, "@PJL SET COPIES=2\r\n") != NULL);
        assert(checksum(output.data + output.size - 64) == 0);
        size_t page = output.size;
        assert(lhpl_print_page(write_output, &output, paper, 600, bitmap));
        const unsigned char *header = output.data + page;
        assert(memcmp(header, "\033LH@sp", 6) == 0 && checksum(header) == 0);
        assert(get_le(header + 8) == paper->raster_width);
        assert(get_le(header + 12) == paper->raster_height);
        assert(get_le(header + 16) == bytes);
        uint32_t encoded_size = get_le(header + 20);
        assert(encoded_size == get_le(header + 24) && encoded_size >= 20);
        assert(page + 128 + encoded_size == output.size);
        const unsigned char *footer = header + 64 + encoded_size;
        assert(memcmp(footer, "\033LH@ep", 6) == 0 && checksum(footer) == 0);
        assert(lhpl_end_job(write_output, &output));
        free(bitmap);
    }
    printf("LHPL frames, copies, duplex header, and %zu media profiles: OK\n", m1520d_media_count);
    return 0;
}
