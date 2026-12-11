#include "maintenance.h"
#include "usb.h"

#include <string.h>
#include <time.h>

static void wait_for_reply(void)
{
    const struct timespec delay = { .tv_nsec = 250000000 };
    nanosleep(&delay, NULL);
}

static int exchange(libusb_device_handle *usb, m1520d_maintenance_command_t command, unsigned value)
{
    bool read = command == M1520D_READ_SLEEP;
    unsigned char request[] = {0x4d, 0x3c, 0x2b, 0x1a, 7, 1, read ? 3 : 4, 0, 0x13, 1,
        (unsigned char)command, (unsigned char)value};
    uint16_t index = M1520D_PRINT_INTERFACE << 8;
    int outgoing = read ? 11 : 12, incoming = read ? 12 : 11;
    if (libusb_control_transfer(usb, 0x41, 0x4d, 0x3c2b, index, request, outgoing, 1000) != outgoing)
        return -1;

    // Poll only for a reply. Retrying a write could execute it twice.
    for (unsigned attempt = 0; attempt < 8; ++attempt) {
        unsigned char reply[12] = {0};
        int length = libusb_control_transfer(usb, 0xc1, 0, 0, index, reply, incoming, 500);
        if (length == incoming && memcmp(reply, request, 6) == 0 &&
            reply[6] == incoming - 8 && reply[7] == 0 && reply[8] == (read ? 0x13 : 0x0d) && reply[9] == 1) {
            if (reply[10] != 0)
                return -1;
            return read ? reply[11] : 0;
        }
        if (length == LIBUSB_ERROR_NO_DEVICE)
            break;
        if (attempt + 1 < 8) wait_for_reply();
    }
    return -1;
}

static int supply_level(libusb_device_handle *usb, m1520d_maintenance_command_t command)
{
    m1520d_printer_status_t status = m1520d_usb_read_status(usb);
    return command == M1520D_RESET_TONER ? status.toner_percent : status.drum_percent;
}

static int reset_supply(libusb_device_handle *usb, m1520d_maintenance_command_t command)
{
    if (supply_level(usb, command) < 0 || exchange(usb, command, 0) < 0)
        return -1;
    for (unsigned attempt = 0; attempt < 3; ++attempt) {
        if (supply_level(usb, command) == 100)
            return 0;
        if (attempt + 1 < 3) wait_for_reply();
    }
    return -1;
}

static int maintain(libusb_device_handle *usb, m1520d_maintenance_command_t command, unsigned minutes)
{
    if (command == M1520D_RESET_TONER || command == M1520D_RESET_DRUM)
        return reset_supply(usb, command);
    int current = exchange(usb, M1520D_READ_SLEEP, 0);
    if (current < 1 || current > 30)
        return -1;
    if (command == M1520D_READ_SLEEP)
        return current;
    if (exchange(usb, command, minutes) < 0)
        return -1;
    return exchange(usb, M1520D_READ_SLEEP, 0) == (int)minutes ? (int)minutes : -1;
}

int m1520d_usb_maintenance(m1520d_maintenance_command_t command, unsigned minutes)
{
    if (command != M1520D_READ_SLEEP && command != M1520D_WRITE_SLEEP &&
        command != M1520D_RESET_TONER && command != M1520D_RESET_DRUM)
        return -1;
    if (command == M1520D_WRITE_SLEEP && (minutes < 1 || minutes > 30))
        return -1;
    libusb_context *context = NULL;
    if (libusb_init_context(&context, NULL, 0) != LIBUSB_SUCCESS)
        return -1;
    libusb_device_handle *usb = libusb_open_device_with_vid_pid(context, M1520D_USB_VENDOR, M1520D_USB_PRODUCT);
    int current = -1;
    if (usb != NULL && libusb_claim_interface(usb, M1520D_PRINT_INTERFACE) == LIBUSB_SUCCESS) {
        current = maintain(usb, command, minutes);
        libusb_release_interface(usb, M1520D_PRINT_INTERFACE);
    }
    if (usb != NULL)
        libusb_close(usb);
    libusb_exit(context);
    return current;
}
