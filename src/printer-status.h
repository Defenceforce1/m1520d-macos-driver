#ifndef M1520D_PRINTER_STATUS_H
#define M1520D_PRINTER_STATUS_H

#include <pappl/pappl.h>

#define M1520D_DEVICE_ID_SIZE 1024

typedef struct m1520d_printer_status {
    pappl_preason_t reasons;
    int toner_percent;  // 0–100, or -1 if unavailable.
} m1520d_printer_status_t;

void m1520d_decode_device_id(m1520d_printer_status_t *status, const unsigned char *reply, size_t count);

#endif
