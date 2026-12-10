#ifndef M1520D_RASTER_H
#define M1520D_RASTER_H

#include "lhpl.h"
#include "tone.h"
#include <cups/raster.h>

typedef enum m1520d_toner_mode {
    M1520D_TONER_OFF,
    M1520D_TONER_DRAFT,
    M1520D_TONER_ON,
} m1520d_toner_mode_t;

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

bool m1520d_raster_start_page(struct raster_job *state, const cups_page_header2_t *header,
    int media_width, int media_length);
bool m1520d_raster_line(struct raster_job *state, const cups_page_header2_t *header,
    const unsigned char thresholds[16], unsigned row, const unsigned char *line);
void m1520d_raster_rotate(struct raster_job *state);
bool m1520d_raster_is_blank(const struct raster_job *state);
void m1520d_raster_clear_page(struct raster_job *state);

void m1520d_raster_apply_overrides(const char *name, struct raster_job *state,
    m1520d_tone_settings_t *tone);

#endif
