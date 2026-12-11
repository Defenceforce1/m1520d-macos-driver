#ifndef M1520D_MAINTENANCE_H
#define M1520D_MAINTENANCE_H

typedef enum {
    M1520D_READ_SLEEP = 0x00,
    M1520D_WRITE_SLEEP = 0x01,
    M1520D_RESET_TONER = 0x19,
    M1520D_RESET_DRUM = 0x1a,
} m1520d_maintenance_command_t;

// Returns verified sleep minutes for sleep commands, zero for resets, or -1 on failure.
int m1520d_usb_maintenance(m1520d_maintenance_command_t command, unsigned minutes);

#endif
