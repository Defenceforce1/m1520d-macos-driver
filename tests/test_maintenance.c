#include "maintenance.h"
#include "usb.h"

#include <assert.h>
#include <stdio.h>
#include <string.h>

static int sleep_minutes = 1;
static unsigned opcode, reads, writes, toner_resets, drum_resets;
static bool claimed, reject_write, lose_read_reply, wrong_readback, preserve_supply;
static int toner = 25, drum = 50;
static unsigned char token;

int libusb_init_context(libusb_context **context, const struct libusb_init_option options[], int count)
{
    assert(!options && count == 0);
    *context = (libusb_context *)&token;
    return LIBUSB_SUCCESS;
}

void libusb_exit(libusb_context *context)
{
    assert(context == (libusb_context *)&token && !claimed);
}

libusb_device_handle *libusb_open_device_with_vid_pid(libusb_context *context, uint16_t vendor, uint16_t product)
{
    assert(context == (libusb_context *)&token && vendor == 0x17ef && product == 0x56d0);
    return (libusb_device_handle *)&token;
}

void libusb_close(libusb_device_handle *usb)
{
    assert(usb == (libusb_device_handle *)&token && !claimed);
}

int libusb_claim_interface(libusb_device_handle *usb, int interface_number)
{
    assert(usb == (libusb_device_handle *)&token && interface_number == 1 && !claimed);
    claimed = true;
    return LIBUSB_SUCCESS;
}

int libusb_release_interface(libusb_device_handle *usb, int interface_number)
{
    assert(usb == (libusb_device_handle *)&token && interface_number == 1 && claimed);
    claimed = false;
    return LIBUSB_SUCCESS;
}

m1520d_printer_status_t m1520d_usb_read_status(libusb_device_handle *usb)
{
    assert(usb == (libusb_device_handle *)&token && claimed);
    return (m1520d_printer_status_t){.toner_percent = toner, .drum_percent = drum};
}

int libusb_control_transfer(libusb_device_handle *usb, uint8_t type, uint8_t request,
    uint16_t value, uint16_t index, unsigned char *data, uint16_t length, unsigned int timeout)
{
    static const unsigned char expected[] = {0x4d, 0x3c, 0x2b, 0x1a, 7, 1};
    assert(usb == (libusb_device_handle *)&token && claimed && index == 0x100 && timeout > 0);
    if (type == 0x41) {
        assert(request == 0x4d && value == 0x3c2b && length >= 11);
        assert(memcmp(data, expected, sizeof(expected)) == 0 &&
               data[6] == length - 8 && data[7] == 0 && data[8] == 0x13 && data[9] == 1);
        opcode = data[10];
        if (opcode == 0) {
            assert(length == 11);
            ++reads;
        } else {
            assert(length == 12);
            ++writes;
            if (opcode == 1) {
                assert(data[11] >= 1 && data[11] <= 30);
                if (!reject_write && !wrong_readback)
                    sleep_minutes = data[11];
            } else {
                assert(data[11] == 0 && (opcode == 0x19 || opcode == 0x1a));
                if (opcode == 0x19) {
                    ++toner_resets;
                    if (!reject_write && !preserve_supply) toner = 100;
                } else {
                    ++drum_resets;
                    if (!reject_write && !preserve_supply) drum = 100;
                }
            }
        }
        return length;
    }

    assert(type == 0xc1 && request == 0 && value == 0 && length == (opcode == 0 ? 12 : 11));
    if (opcode == 0 && lose_read_reply)
        return LIBUSB_ERROR_NO_DEVICE;
    memcpy(data, expected, sizeof(expected));
    data[6] = (unsigned char)(length - 8);
    data[7] = 0;
    data[8] = opcode == 0 ? 0x13 : 0x0d;
    data[9] = 1;
    data[10] = opcode != 0 && reject_write ? 3 : 0;
    if (opcode == 0)
        data[11] = (unsigned char)sleep_minutes;
    return length;
}

int main(void)
{
    assert(m1520d_usb_maintenance(M1520D_READ_SLEEP, 0) == 1);
    assert(m1520d_usb_maintenance(M1520D_WRITE_SLEEP, 12) == 12);
    assert(reads == 3 && writes == 1 && sleep_minutes == 12);
    lose_read_reply = true;
    assert(m1520d_usb_maintenance(M1520D_RESET_TONER, 0) == 0);
    assert(toner == 100 && drum == 50);
    assert(m1520d_usb_maintenance(M1520D_RESET_DRUM, 0) == 0);
    assert(toner_resets == 1 && drum_resets == 1 && drum == 100 && reads == 3);
    lose_read_reply = false;
    reject_write = true;
    assert(m1520d_usb_maintenance(M1520D_WRITE_SLEEP, 22) == -1);
    assert(writes == 4 && sleep_minutes == 12);
    reject_write = false;
    wrong_readback = true;
    assert(m1520d_usb_maintenance(M1520D_WRITE_SLEEP, 20) == -1 && writes == 5);
    drum = -1;
    assert(m1520d_usb_maintenance(M1520D_RESET_DRUM, 0) == -1);
    assert(writes == 5 && drum_resets == 1);
    toner = 40;
    preserve_supply = true;
    assert(m1520d_usb_maintenance(M1520D_RESET_TONER, 0) == -1);
    assert(writes == 6 && toner_resets == 2 && toner == 40);
    assert(m1520d_usb_maintenance(M1520D_WRITE_SLEEP, 31) == -1 && writes == 6);
    puts("Sleep readback, individual consumable resets, rejected writes and unsupported devices: OK");
    return 0;
}
