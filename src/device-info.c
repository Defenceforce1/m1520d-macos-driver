#include "usb.h"
#include "maintenance.h"

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int maintenance(int argc, char **argv)
{
    m1520d_maintenance_command_t command = M1520D_READ_SLEEP;
    unsigned minutes = 0;
    if (argc == 3 && strcmp(argv[1], "set-sleep") == 0) {
        char *end;
        long value = strtol(argv[2], &end, 10);
        if (end == argv[2] || *end != '\0' || value < 1 || value > 30) {
            fputs("Sleep time must be between 1 and 30 minutes.\n", stderr);
            return EXIT_FAILURE;
        }
        minutes = (unsigned)value;
        command = M1520D_WRITE_SLEEP;
    } else if (argc == 3 && strcmp(argv[2], "--confirm-replaced") == 0) {
        if (strcmp(argv[1], "reset-toner") == 0)
            command = M1520D_RESET_TONER;
        else if (strcmp(argv[1], "reset-drum") == 0)
            command = M1520D_RESET_DRUM;
        else
            return EXIT_FAILURE;
    } else if (argc != 2 || strcmp(argv[1], "get-sleep") != 0) {
        fputs("Use get-sleep, set-sleep MINUTES, reset-toner --confirm-replaced, or reset-drum --confirm-replaced.\n", stderr);
        return EXIT_FAILURE;
    }

    // Setting sleep can take three exchanges of up to 6.75 seconds each.
    // Reserve additional time for opening and closing the USB interface.
    // A supply reset can additionally require nine two-transfer status reads
    // (2 s each) plus seven 250 ms pauses, without repeating the reset.
    alarm(command == M1520D_RESET_TONER || command == M1520D_RESET_DRUM ? 32 : 26);
    int result = m1520d_usb_maintenance(command, minutes);
    alarm(0);
    if (result < 0) {
        fputs("The printer did not confirm the maintenance operation.\n", stderr);
        return EXIT_FAILURE;
    }
    if (command == M1520D_READ_SLEEP || command == M1520D_WRITE_SLEEP)
        printf("%d\n", result);
    return EXIT_SUCCESS;
}

int main(int argc, char **argv)
{
    if (argc != 1)
        return maintenance(argc, argv);
    // Keep a stalled USB request from leaving the settings refresh running indefinitely.
    alarm(8);
    m1520d_printer_status_t status = m1520d_usb_status();
    alarm(0);
    bool offline = (status.reasons & PAPPL_PREASON_OFFLINE) != 0;
    bool cover_open = (status.reasons & PAPPL_PREASON_COVER_OPEN) != 0;
    bool media_empty = (status.reasons & PAPPL_PREASON_MEDIA_EMPTY) != 0;
    bool media_needed = (status.reasons & PAPPL_PREASON_MEDIA_NEEDED) != 0;
    bool media_jam = (status.reasons & PAPPL_PREASON_MEDIA_JAM) != 0;
    bool toner_empty = (status.reasons & PAPPL_PREASON_TONER_EMPTY) != 0;
    bool toner_low = (status.reasons & PAPPL_PREASON_TONER_LOW) != 0;
    bool drum_empty = (status.reasons & PAPPL_PREASON_MARKER_SUPPLY_EMPTY) != 0;
    bool drum_low = (status.reasons & PAPPL_PREASON_MARKER_SUPPLY_LOW) != 0;
    bool status_unknown = !offline && (!status.readiness_known ||
        ((status.reasons & PAPPL_PREASON_OTHER) && !status.scanner_home_fault));
    // Negative values represent fields that the device did not report.
    printf("{\"offline\":%s,\"readinessKnown\":%s,\"idle\":%s,\"statusUnknown\":%s"
           ",\"coverOpen\":%s,\"mediaEmpty\":%s,\"mediaNeeded\":%s,\"mediaJam\":%s"
           ",\"tonerEmpty\":%s,\"tonerLow\":%s,\"drumEmpty\":%s,\"drumLow\":%s"
           ",\"scannerActive\":%s,\"tonerPercent\":%d,\"drumPercent\":%d,\"totalPages\":%" PRId64
           ",\"scannerHomeFault\":%s,\"sleeping\":%s,\"warmingUp\":%s}\n",
        offline ? "true" : "false",
        status.readiness_known ? "true" : "false",
        status.idle ? "true" : "false",
        status_unknown ? "true" : "false",
        cover_open ? "true" : "false",
        media_empty ? "true" : "false",
        media_needed ? "true" : "false",
        media_jam ? "true" : "false",
        toner_empty ? "true" : "false",
        toner_low ? "true" : "false",
        drum_empty ? "true" : "false",
        drum_low ? "true" : "false",
        status.scanner_active ? "true" : "false",
        status.toner_percent, status.drum_percent, status.total_pages,
        status.scanner_home_fault ? "true" : "false", status.sleeping ? "true" : "false",
        status.warming_up ? "true" : "false");
    return EXIT_SUCCESS;
}
