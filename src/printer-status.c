#include "printer-status.h"

#include <cups/http.h>
#include <string.h>

// Lenovo encodes a model-specific status block in the IEEE 1284 STS field.
enum {
    TONER_OFFSET = 0,
    DRUM_OFFSET = 4,
    STATE_OFFSET = 9,
    TOTAL_PAGES_OFFSET = 80,
    DEVICE_SLEEPING = 0x02,
    DEVICE_WARMING_UP = 0x03,
    FIRST_JAM = 0xba,
    NO_FEED = 0xbd,
    LAST_JAM = 0xc0,
    COVER_OPEN = 0xc1,
    TONER_MISSING = 0xc5,
    SCANNER_HOME = 0xe5,
};

static pappl_preason_t device_reason(unsigned state)
{
    if (state == NO_FEED)
        return PAPPL_PREASON_MEDIA_NEEDED;
    if (state >= FIRST_JAM && state <= LAST_JAM)
        return PAPPL_PREASON_MEDIA_JAM;

    switch (state) {
    case 0x7f:
    case 0x80:
    case 0xc6: return PAPPL_PREASON_TONER_EMPTY;
    case 0x81: return PAPPL_PREASON_TONER_LOW;
    case 0x86: return PAPPL_PREASON_MARKER_SUPPLY_LOW;    // Drum nearing end of life.
    case 0xcc: return PAPPL_PREASON_MARKER_SUPPLY_EMPTY;  // Drum end of life.
    case SCANNER_HOME: return PAPPL_PREASON_OTHER;               // Scanner could not find home position.
    case COVER_OPEN: return PAPPL_PREASON_COVER_OPEN;
    case TONER_MISSING: return PAPPL_PREASON_MARKER_SUPPLY_EMPTY;
    default: return PAPPL_PREASON_NONE;
    }
}

m1520d_device_id_result_t m1520d_decode_device_id(m1520d_printer_status_t *status,
    const unsigned char *reply, size_t count)
{
    if (count < 2 || count > M1520D_DEVICE_ID_SIZE)
        return M1520D_INVALID_DEVICE_ID;
    // The device ID starts with a big-endian byte count including the prefix.
    size_t size = (size_t)reply[0] << 8 | reply[1];
    if (size <= 2 || size > count || memchr(reply + 2, '\0', size - 2) != NULL)
        return M1520D_INVALID_DEVICE_ID;

    char fields[M1520D_DEVICE_ID_SIZE];
    memcpy(fields, reply + 2, size - 2);
    fields[size - 2] = '\0';
    char *next = fields;
    char *field;
    while ((field = strsep(&next, ";")) != NULL) {
        if (strncmp(field, "STS:", 4) != 0)
            continue;

        const char *encoded = field + 4;
        size_t encoded_size = strlen(encoded);
        size_t valid = strspn(encoded, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/");
        size_t padding = encoded_size - valid;
        if (encoded_size < 16 || encoded_size % 4 != 0 || padding > 2 ||
            strspn(encoded + valid, "=") != padding)
            return M1520D_INVALID_DEVICE_ID;

        unsigned char payload[M1520D_DEVICE_ID_SIZE];
        int payload_size = sizeof(payload);
        if (httpDecode64_2((char *)payload, &payload_size, encoded) == NULL || payload_size <= STATE_OFFSET)
            return M1520D_INVALID_DEVICE_ID;

        unsigned state = payload[STATE_OFFSET];
        status->idle = state == 0;
        status->scanner_active = state == 0x6a || state == 0x6b || state == 0x6d;
        status->scanner_home_fault = state == SCANNER_HOME;
        status->sleeping = state == DEVICE_SLEEPING;
        status->warming_up = state == DEVICE_WARMING_UP;
        unsigned toner = payload[TONER_OFFSET];
        status->toner_percent = toner <= 100 && state != TONER_MISSING ? (int)toner : -1;
        // The OEM status utility reads DrumStatusLifeRemain and TotalCounter here.
        unsigned drum = payload[DRUM_OFFSET];
        status->drum_percent = drum <= 100 ? (int)drum : -1;
        status->total_pages = -1;
        if (payload_size >= TOTAL_PAGES_OFFSET + 4) {
            const unsigned char *counter = payload + TOTAL_PAGES_OFFSET;
            uint32_t total = (uint32_t)counter[0] | (uint32_t)counter[1] << 8 |
                (uint32_t)counter[2] << 16 | (uint32_t)counter[3] << 24;
            if (total != UINT32_MAX)
                status->total_pages = total;
        }
        pappl_preason_t reason = device_reason(state);
        if (reason != PAPPL_PREASON_NONE) {
            status->reasons &= ~PAPPL_PREASON_OTHER;
            status->reasons |= reason;
        }
        return M1520D_DEVICE_ID_WITH_STATUS;
    }
    return M1520D_DEVICE_ID_ONLY;
}

bool m1520d_status_can_start(const m1520d_printer_status_t *status)
{
    const pappl_preason_t blocking = PAPPL_PREASON_OFFLINE | PAPPL_PREASON_MEDIA_EMPTY |
        PAPPL_PREASON_MEDIA_NEEDED | PAPPL_PREASON_COVER_OPEN | PAPPL_PREASON_MEDIA_JAM |
        PAPPL_PREASON_TONER_EMPTY | PAPPL_PREASON_MARKER_SUPPLY_EMPTY;
    return status->readiness_known && !(status->reasons & blocking) &&
        (!(status->reasons & PAPPL_PREASON_OTHER) || status->scanner_home_fault);
}
