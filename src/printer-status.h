#ifndef M1520D_PRINTER_STATUS_H
#define M1520D_PRINTER_STATUS_H

#include <pappl/pappl.h>
#include <stdint.h>

#define M1520D_DEVICE_ID_SIZE 1024

typedef struct m1520d_printer_status {
    pappl_preason_t reasons;
    int toner_percent;  // 0–100, or -1 if unavailable.
    int drum_percent;   // 0–100, or -1 if unavailable.
    int64_t total_pages; // Device lifetime counter, or -1 if unavailable.
} m1520d_printer_status_t;

static inline m1520d_printer_status_t m1520d_unknown_status(void)
{
    return (m1520d_printer_status_t){.reasons = PAPPL_PREASON_OFFLINE,
        .toner_percent = -1, .drum_percent = -1, .total_pages = -1};
}

void m1520d_decode_device_id(m1520d_printer_status_t *status, const unsigned char *reply, size_t count);

#endif
