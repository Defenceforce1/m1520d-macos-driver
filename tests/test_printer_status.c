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

static m1520d_printer_status_t decode_payload(const unsigned char *payload, size_t count,
    pappl_preason_t usb_reasons)
{
    char encoded[160], fields[192];
    assert(httpEncode64_2(encoded, sizeof(encoded), (const char *)payload, (int)count) != NULL);
    snprintf(fields, sizeof(fields), "MDL:M1520D;STS:%s;", encoded);
    unsigned char reply[M1520D_DEVICE_ID_SIZE];
    size_t size = device_id(reply, fields);
    m1520d_printer_status_t status = m1520d_unknown_status();
    status.reasons = usb_reasons;
    m1520d_decode_device_id(&status, reply, size);
    return status;
}

static void check_status(unsigned char toner, unsigned char state,
    pappl_preason_t usb_reasons, int level, pappl_preason_t reasons)
{
    const unsigned char payload[108] = {[0] = toner, [9] = state};
    m1520d_printer_status_t status = decode_payload(payload, sizeof(payload), usb_reasons);
    assert(status.idle == (state == 0));
    assert(status.sleeping == (state == 0x02));
    assert(status.warming_up == (state == 0x03));
    assert(status.scanner_home_fault == (state == 0xe5));
    assert(status.toner_percent == level);
    assert(status.reasons == reasons);
}

static void check_consumables(void)
{
    unsigned char payload[108] = {[0] = 70, [4] = 100, [9] = 2,
        [80] = 0x9d, [81] = 0x02, [82] = 0x03, [83] = 0x81};
    m1520d_printer_status_t status = decode_payload(payload, sizeof(payload), PAPPL_PREASON_NONE);
    assert(status.drum_percent == 100 && status.total_pages == 0x8103029d);

    status = decode_payload(payload, 83, PAPPL_PREASON_NONE);
    assert(status.drum_percent == 100 && status.total_pages == -1);

    payload[4] = 255;
    memset(payload + 80, 255, 4);
    status = decode_payload(payload, sizeof(payload), PAPPL_PREASON_NONE);
    assert(status.drum_percent == -1 && status.total_pages == -1);

    payload[4] = 0;
    memset(payload + 80, 0, 4);
    status = decode_payload(payload, sizeof(payload), PAPPL_PREASON_NONE);
    assert(status.drum_percent == 0 && status.total_pages == 0);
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
    m1520d_printer_status_t status = m1520d_unknown_status();
    status.reasons = reasons;
    unsigned char reply[M1520D_DEVICE_ID_SIZE];
    for (size_t i = 0; i < sizeof(fields) / sizeof(fields[0]); ++i)
        m1520d_decode_device_id(&status, reply, device_id(reply, fields[i]));

    size_t size = device_id(reply, "STS:RgAAAAAAAAAAAgAA;");
    m1520d_decode_device_id(&status, reply, 1);
    m1520d_decode_device_id(&status, reply, size - 1);
    reply[5] = '\0';
    m1520d_decode_device_id(&status, reply, size);
    assert(status.toner_percent == -1 && status.reasons == reasons);
    assert(status.drum_percent == -1 && status.total_pages == -1);
}

static void check_readiness(void)
{
    m1520d_printer_status_t status = m1520d_unknown_status();
    assert(!m1520d_status_can_start(&status));
    status.reasons = PAPPL_PREASON_NONE;
    assert(!m1520d_status_can_start(&status));
    status.readiness_known = true;
    assert(m1520d_status_can_start(&status));
    status.reasons = PAPPL_PREASON_OTHER;
    assert(!m1520d_status_can_start(&status));
    status.scanner_home_fault = true;
    assert(!m1520d_status_can_start(&status));
    status.reasons = PAPPL_PREASON_NONE;
    assert(m1520d_status_can_start(&status));
    status.reasons |= PAPPL_PREASON_MEDIA_EMPTY;
    assert(!m1520d_status_can_start(&status));
    status.reasons = PAPPL_PREASON_MARKER_SUPPLY_EMPTY;
    assert(!m1520d_status_can_start(&status));
}

int main(void)
{
    check_status(70, 0, PAPPL_PREASON_NONE, 70, PAPPL_PREASON_NONE);
    check_status(70, 3, PAPPL_PREASON_NONE, 70, PAPPL_PREASON_NONE);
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
    check_status(70, 0xe5, PAPPL_PREASON_NONE, 70, PAPPL_PREASON_NONE);
    check_status(70, 0xe5, PAPPL_PREASON_OTHER, 70, PAPPL_PREASON_NONE);
    check_status(70, 0xe5, PAPPL_PREASON_OTHER | PAPPL_PREASON_MEDIA_EMPTY, 70, PAPPL_PREASON_MEDIA_EMPTY);
    for (unsigned char state = 0xba; state <= 0xc0; ++state)
        check_status(70, state, PAPPL_PREASON_OTHER | PAPPL_PREASON_MEDIA_EMPTY, 70,
            (state == 0xbd ? PAPPL_PREASON_MEDIA_NEEDED : PAPPL_PREASON_MEDIA_JAM) | PAPPL_PREASON_MEDIA_EMPTY);
    check_invalid();
    check_readiness();
    check_consumables();
    puts("IEEE 1284 fault states, toner and drum levels, and lifetime page count: OK");
    return 0;
}
