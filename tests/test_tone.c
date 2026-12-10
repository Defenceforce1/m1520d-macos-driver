#include "tone.h"

#include <assert.h>
#include <stdio.h>

static void check_curve(const unsigned char curve[256])
{
    assert(curve[0] == 0 && curve[255] == 255);
    for (int ink = 1; ink < 256; ++ink)
        assert(curve[ink] >= curve[ink - 1]);
}

int main(void)
{
    unsigned normal_dots = 0, high_dots = 0;
    for (unsigned y = 0; y < 9; ++y)
        for (unsigned x = 0; x < 7; ++x) {
            normal_dots += m1520d_keep_toner_dot(255, x, y, false);
            high_dots += m1520d_keep_toner_dot(255, x, y, true);
        }
    assert(normal_dots == 40 && high_dots == 29);

    unsigned char curve[256];
    int density[M1520D_TONE_BANDS] = {0};
    m1520d_build_tone_curve(curve, 0, density);
    for (int ink = 0; ink < 256; ++ink)
        assert(curve[ink] == ink);

    m1520d_build_tone_curve(curve, 100, density);
    assert(curve[128] == 172);
    check_curve(curve);
    m1520d_build_tone_curve(curve, -100, density);
    assert(curve[128] == 84);
    check_curve(curve);

    const unsigned int samples[] = {51, 128, 204};
    for (int band = 0; band < M1520D_TONE_BANDS; ++band) {
        for (int level = -3; level <= 3; level += 6) {
            density[band] = level;
            m1520d_build_tone_curve(curve, 0, density);
            check_curve(curve);
            int change = curve[samples[band]] - (int)samples[band];
            assert(change * level > 0);
            assert(curve[samples[(band + 1) % M1520D_TONE_BANDS]] == samples[(band + 1) % M1520D_TONE_BANDS]);
        }
        density[band] = 0;
    }

    for (int low = -3; low <= 3; ++low)
        for (int mid = -3; mid <= 3; ++mid)
            for (int high = -3; high <= 3; ++high) {
                const int settings[M1520D_TONE_BANDS] = {low, mid, high};
                m1520d_build_tone_curve(curve, 100, settings);
                check_curve(curve);
                m1520d_build_tone_curve(curve, -100, settings);
                check_curve(curve);
            }
    puts("Tone settings, band isolation, black and white endpoints, and toner saving: OK");
    return 0;
}
