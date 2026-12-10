#include "usb.h"

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int main(void)
{
    // Keep a stalled USB request from leaving the settings refresh running indefinitely.
    alarm(8);
    m1520d_printer_status_t status = m1520d_usb_status();
    alarm(0);
    // Negative values represent fields that the device did not report.
    printf("{\"offline\":%s,\"tonerPercent\":%d,\"drumPercent\":%d,\"totalPages\":%" PRId64 "}\n",
        (status.reasons & PAPPL_PREASON_OFFLINE) ? "true" : "false",
        status.toner_percent, status.drum_percent, status.total_pages);
    return EXIT_SUCCESS;
}
