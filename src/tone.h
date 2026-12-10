#ifndef M1520D_TONE_H
#define M1520D_TONE_H

#include <stdbool.h>

#define M1520D_TONE_BANDS 3

typedef struct m1520d_tone_settings {
    int darkness;
    int density[M1520D_TONE_BANDS];
} m1520d_tone_settings_t;

extern const char *const m1520d_tone_names[M1520D_TONE_BANDS];

bool m1520d_read_tone_settings(const char *directory, m1520d_tone_settings_t *settings);

// Curve input and output are the amount of black, from 0 to 255.
void m1520d_build_tone_curve(unsigned char curve[256], int darkness,
    const int density[M1520D_TONE_BANDS]);

bool m1520d_keep_toner_dot(unsigned ink, unsigned x, unsigned y, bool high_resolution);

#endif
