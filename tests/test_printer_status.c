#include "printer-status.h"

#include <assert.h>
#include <cups/http.h>
#include <stdio.h>
#include <string.h>

static size_t device_id(unsigned char reply[M1520D_DEVICE_ID_SIZE], const char *fields)
{
    size_t size = strlen(fields) + 2;
    assert(size <= M1520D_DEVICE_ID_SIZE);
    reply[0] = (unsigned char)(size >> 8);
    reply[1] = (unsigned char)size;
    memcpy(reply + 2, fields, size - 2);
    return size;
}

static void check_status(unsigned char toner, unsigned char state,
    pappl_preason_t usb_reasons, int level, pappl_preason_t reasons)
{
    const unsigned char payload[108] = {[0] = toner, [9] = state};
    char encoded[160], fields[192];
    assert(httpEncode64_2(encoded, sizeof(encoded), (const char *)payload, sizeof(payload)) != NULL);
    snprintf(fields, sizeof(fields), "MDL:M1520D;STS:%s;", encoded);
    unsigned char reply[M1520D_DEVICE_ID_SIZE];
    size_t size = device_id(reply, fields);
    m1520d_printer_status_t status = {.reasons = usb_reasons, .toner_percent = -1};
    m1520d_decode_device_id(&status, reply, size);
    assert(status.toner_percent == level);
    assert(status.reasons == reasons);
}

static void check_invalid(void)
{
    const char *const fields[] = {
        "MDL:M1520D;XSTS:RgAAAAAAAAAAAgAA;",
        "STS:RgAA;",
        "STS:RgAAAAAAAAAAAgA;",
        "STS:RgAAAAAAAAAAAg!A;",
        "STS:RgAAAAAAAAAAA===;",
        "STS:RgAAAAAAAAAA=AA=;",
    };
    const pappl_preason_t reasons = PAPPL_PREASON_MEDIA_EMPTY | PAPPL_PREASON_OTHER;
    m1520d_printer_status_t status = {.reasons = reasons, .toner_percent = -1};
    unsigned char reply[M1520D_DEVICE_ID_SIZE];
    for (size_t i = 0; i < sizeof(fields) / sizeof(fields[0]); ++i)
        m1520d_decode_device_id(&status, reply, device_id(reply, fields[i]));

    size_t size = device_id(reply, "STS:RgAAAAAAAAAAAgAA;");
    m1520d_decode_device_id(&status, reply, 1);
    m1520d_decode_device_id(&status, reply, size - 1);
    reply[5] = '\0';
    m1520d_decode_device_id(&status, reply, size);
    assert(status.toner_percent == -1 && status.reasons == reasons);
}

int main(void)
{
    check_status(70, 2, PAPPL_PREASON_NONE, 70, PAPPL_PREASON_NONE);
    check_status(100, 2, PAPPL_PREASON_MEDIA_EMPTY, 100, PAPPL_PREASON_MEDIA_EMPTY);
    check_status(255, 0xee, PAPPL_PREASON_OTHER, -1, PAPPL_PREASON_OTHER);
    check_status(0, 0x7f, PAPPL_PREASON_OTHER, 0, PAPPL_PREASON_TONER_EMPTY);
    check_status(0, 0x80, PAPPL_PREASON_OTHER, 0, PAPPL_PREASON_TONER_EMPTY);
    check_status(0, 0xc6, PAPPL_PREASON_OTHER, 0, PAPPL_PREASON_TONER_EMPTY);
    check_status(10, 0x81, PAPPL_PREASON_OTHER, 10, PAPPL_PREASON_TONER_LOW);
    check_status(62, 0x86, PAPPL_PREASON_NONE, 62, PAPPL_PREASON_MARKER_SUPPLY_LOW);
    check_status(62, 0xcc, PAPPL_PREASON_OTHER, 62, PAPPL_PREASON_MARKER_SUPPLY_EMPTY);
    check_status(62, 0xc1, PAPPL_PREASON_OTHER, 62, PAPPL_PREASON_COVER_OPEN);
    check_status(62, 0xc5, PAPPL_PREASON_OTHER, -1, PAPPL_PREASON_MARKER_SUPPLY_EMPTY);
    check_status(70, 0xe5, PAPPL_PREASON_NONE, 70, PAPPL_PREASON_OTHER);
    for (unsigned char state = 0xba; state <= 0xc0; ++state)
        check_status(70, state, PAPPL_PREASON_OTHER | PAPPL_PREASON_MEDIA_EMPTY, 70,
            PAPPL_PREASON_MEDIA_JAM | PAPPL_PREASON_MEDIA_EMPTY);
    check_invalid();
    puts("IEEE 1284 status parsing, toner levels, and printer faults: OK");
    return 0;
}
