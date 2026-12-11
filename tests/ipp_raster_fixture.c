#include <assert.h>
#include <cups/pwg.h>
#include <cups/raster.h>
#include <fcntl.h>
#include <stdlib.h>
#include <stdbool.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    // The accounting test uses three pages with a blank middle page.
    assert(argc == 2 || ((argc == 4 || argc == 5) && (!strcmp(argv[2], "urf") || !strcmp(argv[2], "pwg")) &&
        (!strcmp(argv[3], "two-sided-long-edge") || !strcmp(argv[3], "one-sided"))));
    unsigned pages = argc == 2 ? 1 : 3;
    if (argc == 5) {
        assert(strlen(argv[4]) == 1 && argv[4][0] >= '1' && argv[4][0] <= '4');
        pages = (unsigned)(argv[4][0] - '0');
    }
    bool pwg = argc >= 4 && !strcmp(argv[2], "pwg");
    int fd = open(argv[1], O_WRONLY | O_CREAT | O_EXCL, 0600);
    assert(fd >= 0);
    cups_raster_t *raster = cupsRasterOpen(fd, pwg ? CUPS_RASTER_WRITE_PWG : CUPS_RASTER_WRITE_APPLE);
    assert(raster != NULL);

    cups_page_header2_t header;
    assert(cupsRasterInitPWGHeader(&header, pwgMediaForPWG("iso_a4_210x297mm"),
        "sgray_8", 600, 600, argc >= 4 ? argv[3] : "one-sided", "normal"));
    header.cupsInteger[CUPS_RASTER_PWG_TotalPageCount] = pages;
    if (pwg) header.NumCopies = 2;
    unsigned char *line = malloc(header.cupsBytesPerLine);
    assert(line != NULL && header.cupsBytesPerLine > 720);
    for (unsigned page = 0; page < pages; ++page) {
        assert(cupsRasterWriteHeader2(raster, &header));
        for (unsigned y = 0; y < header.cupsHeight; ++y) {
            memset(line, 255, header.cupsBytesPerLine);
            if (page != 1 && y >= 360 && y < 720)
                memset(line + 360, 0, 360);
            assert(cupsRasterWritePixels(raster, line, header.cupsBytesPerLine) == header.cupsBytesPerLine);
        }
    }

    free(line);
    cupsRasterClose(raster);
    close(fd);
    return EXIT_SUCCESS;
}
