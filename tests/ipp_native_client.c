/* Use the system CUPS client library to query and submit to the loopback fixture. */
#include <assert.h>
#include <cups/cups.h>
#include <stdio.h>
#include <string.h>

int main(int argc, char **argv)
{
    assert(argc == 3 && !strncmp(argv[1], "ipp://127.0.0.1:", 16));
    FILE *fixture = fopen(argv[2], "rb");
    assert(fixture);
    cups_dest_t *dest = cupsGetDestWithURI("M1520D-QA", argv[1]);
    assert(dest);
    http_t *connection = cupsConnectDest(dest, CUPS_DEST_FLAGS_DEVICE, 4000, NULL, NULL, 0, NULL, NULL);
    assert(connection);
    cups_dinfo_t *info = cupsCopyDestInfo(connection, dest);
    assert(info);

    cups_size_t a4;
    assert(cupsGetDestMediaByName(connection, dest, info, "iso_a4_210x297mm", 0, &a4));
    assert(a4.width == 21000 && a4.length == 29700);
    assert(cupsCheckDestSupported(connection, dest, info, "media-type", "stationery-recycled"));
    assert(cupsCheckDestSupported(connection, dest, info, "sides", "two-sided-long-edge"));
    assert(cupsCheckDestSupported(connection, dest, info, "print-quality", "4"));
    assert(cupsCheckDestSupported(connection, dest, info, "copies", "2"));

    cups_option_t *options = NULL;
    int count = cupsAddOption("media-col",
        "{media-size={x-dimension=21000 y-dimension=29700} media-type=stationery-recycled}", 0, &options);
    count = cupsAddOption("sides", "two-sided-long-edge", count, &options);
    count = cupsAddOption("print-quality", "4", count, &options);
    count = cupsAddOption("copies", "2", count, &options);
    int job_id = 0;
    assert(cupsCreateDestJob(connection, dest, info, &job_id, "M1520D native-client QA", count, options) == IPP_STATUS_OK);
    assert(job_id > 0);
    assert(cupsStartDestDocument(connection, dest, info, job_id, "QA raster", "image/urf",
                                0, NULL, 1) == HTTP_STATUS_CONTINUE);
    char buffer[8192];
    size_t length;
    while ((length = fread(buffer, 1, sizeof(buffer), fixture)) > 0)
        assert(cupsWriteRequestData(connection, buffer, length) == HTTP_STATUS_CONTINUE);
    assert(!ferror(fixture));
    assert(cupsFinishDestDocument(connection, dest, info) == IPP_STATUS_OK);
    printf("%d\n", job_id);

    cupsFreeOptions(count, options);
    cupsFreeDestInfo(info);
    httpClose(connection);
    cupsFreeDests(1, dest);
    fclose(fixture);
    return 0;
}
