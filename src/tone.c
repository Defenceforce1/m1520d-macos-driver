#include "tone.h"

#include <errno.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

const char *const m1520d_tone_names[M1520D_TONE_BANDS] = {
    "m1520d-density-low", "m1520d-density-mid", "m1520d-density-high"
};

// Change in ink coverage at 10% intervals, estimated from original driver output at -3 and +3.
static const unsigned char density_change[M1520D_TONE_BANDS][2][11] = {
    {{0, 12, 20, 12, 8, 0, 0, 0, 0, 0, 0}, {0, 14, 12, 10, 4, 0, 0, 0, 0, 0, 0}},
    {{0, 0, 2, 10, 20, 26, 18, 8, 0, 0, 0}, {0, 0, 0, 6, 14, 18, 10, 4, 0, 0, 0}},
    {{0, 0, 0, 0, 0, 0, 6, 12, 16, 22, 0}, {0, 0, 0, 0, 0, 0, 4, 8, 14, 10, 0}},
};

bool m1520d_read_tone_settings(const char *directory, m1520d_tone_settings_t *settings)
{
    char filename[PATH_MAX];
    int length = snprintf(filename, sizeof(filename), "%s/tone.conf", directory);
    if (length < 0 || (size_t)length >= sizeof(filename))
        return false;
    FILE *file = fopen(filename, "r");
    if (file == NULL)
        return errno == ENOENT;

    char line[64];
    size_t size = fread(line, 1, sizeof(line), file);
    bool complete = size > 0 && size < sizeof(line) && !ferror(file) && memchr(line, '\0', size) == NULL;
    fclose(file);
    if (!complete)
        return false;
    line[size] = '\0';

    int values[1 + M1520D_TONE_BANDS];
    const char *next = line;
    for (size_t i = 0; i < sizeof(values) / sizeof(values[0]); ++i) {
        if (i != 0 && *next != ' ' && *next != '\t')
            return false;
        char *end;
        long value = strtol(next, &end, 10);
        int limit = i == 0 ? 100 : 3;
        if (end == next || value < -limit || value > limit)
            return false;
        values[i] = (int)value;
        next = end;
    }
    if (next[strspn(next, " \t\r\n")] != '\0')
        return false;

    settings->darkness = values[0];
    memcpy(settings->density, values + 1, sizeof(settings->density));
    return true;
}

void m1520d_build_tone_curve(unsigned char curve[256], int darkness,
    const int density[M1520D_TONE_BANDS])
{
    darkness = darkness < -100 ? -100 : darkness > 100 ? 100 : darkness;
    curve[0] = 0;
    for (int ink = 1; ink < 255; ++ink) {
        int position = ink * 10;
        int index = position / 255, fraction = position % 255;
        int distance_to_endpoint = ink < 128 ? ink : 255 - ink;
        int blend = distance_to_endpoint < 64 ? distance_to_endpoint : 64;
        // Ease the global adjustment near paper white and solid black.
        int adjusted = ink + darkness * 44 * blend / (100 * 64);
        for (int band = 0; band < M1520D_TONE_BANDS; ++band) {
            int level = density[band];
            const unsigned char *samples = density_change[band][level > 0];
            int delta = samples[index] * (255 - fraction) + samples[index + 1] * fraction;
            adjusted += delta * level / (255 * 3);
        }
        // Monotonicity keeps close gray tones in order when the controls overlap.
        if (adjusted < curve[ink - 1])
            adjusted = curve[ink - 1];
        curve[ink] = (unsigned char)(adjusted > 255 ? 255 : adjusted);
    }
    curve[255] = 255;
}

bool m1520d_keep_toner_dot(unsigned ink, unsigned x, unsigned y, bool high_resolution)
{
    // A diagonal mask over 63 positions. Match the factory driver's coverage on solid black.
    unsigned darkest = ink > 224 ? ink - 224 : 0;
    unsigned keep = high_resolution ? 63 - (ink * 25 + 127) / 255 - darkest * 9 / 31
                                    : 45 - darkest * 5 / 31;
    unsigned position = ((x + 3 * (y / 2)) % 7) * 9 + y % 9;
    return position < keep;
}
