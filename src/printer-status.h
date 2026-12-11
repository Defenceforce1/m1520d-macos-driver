#ifndef M1520D_PRINTER_STATUS_H
#define M1520D_PRINTER_STATUS_H

#include <pappl/pappl.h>
#include <stdbool.h>
#include <stdint.h>

#define M1520D_DEVICE_ID_SIZE 1024

typedef struct m1520d_printer_status {
    pappl_preason_t reasons;
    int toner_percent;  // 0–100, or -1 if unavailable.
    int drum_percent;   // 0–100, or -1 if unavailable.
    int64_t total_pages; // Device lifetime counter, or -1 if unavailable.
    bool readiness_known;
    bool idle; // Explicit STS 0x00. An unknown device code is not an idle sample.
    bool scanner_home_fault;
    bool scanner_active; // STS observed during original ICA scan and carriage return.
    bool sleeping; // IEEE 1284 STS, not the scanner protocol's busy code.
    bool warming_up;
} m1520d_printer_status_t;

static inline m1520d_printer_status_t m1520d_unknown_status(void)
{
    return (m1520d_printer_status_t){.reasons = PAPPL_PREASON_OFFLINE,
        .toner_percent = -1, .drum_percent = -1, .total_pages = -1};
}

bool m1520d_status_can_start(const m1520d_printer_status_t *status);

typedef enum {
    M1520D_INVALID_DEVICE_ID,
    M1520D_DEVICE_ID_ONLY,
    M1520D_DEVICE_ID_WITH_STATUS,
} m1520d_device_id_result_t;

m1520d_device_id_result_t m1520d_decode_device_id(m1520d_printer_status_t *status,
    const unsigned char *reply, size_t count);

#endif
