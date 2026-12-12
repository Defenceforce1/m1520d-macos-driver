/* Use the system CUPS client library to query and submit to the loopback fixture. */
#include <assert.h>
#include <cups/cups.h>
#include <stdio.h>
#include <string.h>

// Check the actual IPP values. ipptool escapes '[' in human-readable output.
static int check_uri(const char *uri)
{
    char scheme[16], user[16], host[64], path[128], strings[256];
    int port;
    if (httpSeparateURI(HTTP_URI_CODING_ALL, uri, scheme, sizeof(scheme), user, sizeof(user),
                        host, sizeof(host), &port, path, sizeof(path)) < HTTP_URI_STATUS_OK ||
        (strcmp(host, "127.0.0.1") && strcmp(host, "::1")) || port <= 1024) return 2;
    http_t *http = httpConnect2(host, port, NULL, AF_UNSPEC, HTTP_ENCRYPTION_NEVER, 1, 4000, NULL);
    if (!http) return 3;
    ipp_t *request = ippNewRequest(IPP_OP_GET_PRINTER_ATTRIBUTES);
    ippAddString(request, IPP_TAG_OPERATION, IPP_TAG_URI, "printer-uri", NULL, uri);
    ipp_t *response = cupsDoRequest(http, request, path);
    if (!response) { httpClose(http); return 4; }
    const char *service = ippGetString(ippFindAttribute(response, "printer-uri-supported", IPP_TAG_URI), 0, NULL);
    const char *media = ippGetString(ippFindAttribute(response, "printer-strings-uri", IPP_TAG_URI), 0, NULL);
    snprintf(strings, sizeof(strings), "http://%s:%d/", strchr(host, ':') ? "[::1]" : host, port);
    int status = service && !strcmp(service, uri) && media && !strncmp(media, strings, strlen(strings)) ? 0 : 5;
    if (status) fprintf(stderr, "Expected %s and %s, received %s and %s\n", uri, strings, service, media);
    ippDelete(response);
    httpClose(http);
    return status;
}

int main(int argc, char **argv)
{
    if (argc == 3 && !strcmp(argv[1], "--verify-uri")) return check_uri(argv[2]);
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
