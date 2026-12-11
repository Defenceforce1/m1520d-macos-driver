#include <assert.h>
#include <cups/pwg.h>
#include <cups/raster.h>
#include <fcntl.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    assert(argc == 2);
    int fd = open(argv[1], O_WRONLY | O_CREAT | O_EXCL, 0600);
    assert(fd >= 0);
    cups_raster_t *raster = cupsRasterOpen(fd, CUPS_RASTER_WRITE_APPLE);
    assert(raster != NULL);

    cups_page_header2_t header;
    assert(cupsRasterInitPWGHeader(&header, pwgMediaForPWG("iso_a4_210x297mm"),
        "sgray_8", 600, 600, "one-sided", "normal"));
    header.cupsInteger[CUPS_RASTER_PWG_TotalPageCount] = 1;
    unsigned char *line = malloc(header.cupsBytesPerLine);
    assert(line != NULL && header.cupsBytesPerLine > 720);
    assert(cupsRasterWriteHeader2(raster, &header));
    for (unsigned y = 0; y < header.cupsHeight; ++y) {
        memset(line, 255, header.cupsBytesPerLine);
        if (y >= 360 && y < 720)
            memset(line + 360, 0, 360);
        assert(cupsRasterWritePixels(raster, line, header.cupsBytesPerLine) == header.cupsBytesPerLine);
    }

    free(line);
    cupsRasterClose(raster);
    close(fd);
    return EXIT_SUCCESS;
}
