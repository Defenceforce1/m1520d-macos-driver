#ifndef M1520D_LHPL_H
#define M1520D_LHPL_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define M1520D_BASE_DPI 600u
#define M1520D_HIGH_DPI 1200u
#define M1520D_MARGIN_100TH_MM 420

typedef enum m1520d_paper_type {
    M1520D_PAPER_PLAIN = 1,
    M1520D_PAPER_RECYCLED = 2,
    M1520D_PAPER_THICK = 3,
    M1520D_PAPER_LABELS = 5,
} m1520d_paper_type_t;

struct m1520d_media {
    const char *name;
    unsigned raster_width;
    unsigned raster_width_high;
    unsigned raster_height;
    uint16_t width_tenth_mm;
    uint16_t height_tenth_mm;
};

extern const struct m1520d_media m1520d_media[];
extern const size_t m1520d_media_count;

bool m1520d_custom_media(int width, int length, struct m1520d_media *media);

static inline unsigned m1520d_raster_width(const struct m1520d_media *media, unsigned dpi)
{
    return dpi == M1520D_HIGH_DPI ? media->raster_width_high : media->raster_width;
}

typedef bool (*lhpl_write_fn)(void *context, const void *data, size_t length);

bool lhpl_start_job(lhpl_write_fn write, void *context, unsigned copies, bool duplex, unsigned dpi);
bool lhpl_print_page(lhpl_write_fn write, void *context, const struct m1520d_media *media,
    unsigned dpi, m1520d_paper_type_t paper_type, const unsigned char *bitmap);
bool lhpl_end_job(lhpl_write_fn write, void *context);

#endif
