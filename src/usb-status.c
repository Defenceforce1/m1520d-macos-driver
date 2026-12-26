#include "usb.h"
#include "airprint-policy.h"

#include <time.h>

#define USB_PORT_NO_ERROR 0x08
#define USB_PORT_PAPER_EMPTY 0x20

static bool usb_present(libusb_context *context)
{
    libusb_device **devices = NULL;
    ssize_t count = libusb_get_device_list(context, &devices);
    bool present = false;
    for (ssize_t index = 0; index < count && !present; ++index) {
        struct libusb_device_descriptor info;
        present = libusb_get_device_descriptor(devices[index], &info) == LIBUSB_SUCCESS &&
            info.idVendor == M1520D_USB_VENDOR && info.idProduct == M1520D_USB_PRODUCT;
    }
    if (devices != NULL)
        libusb_free_device_list(devices, 1);
    return present;
}

bool m1520d_usb_present(void)
{
    libusb_context *context = NULL;
    if (libusb_init_context(&context, NULL, 0) != LIBUSB_SUCCESS) return false;
    bool present = usb_present(context);
    libusb_exit(context);
    return present;
}

static int read_port(libusb_device_handle *handle, pappl_preason_t *reasons)
{
    unsigned char status = 0;
    int count = libusb_control_transfer(handle, 0xa1, 1, 0, M1520D_PRINT_INTERFACE,
        &status, 1, 1000);
    if (count != 1) return count;
    if (status & USB_PORT_PAPER_EMPTY)
        *reasons |= PAPPL_PREASON_MEDIA_EMPTY;
    if (!(status & USB_PORT_NO_ERROR))
        *reasons |= PAPPL_PREASON_OTHER;
    return count;
}

pappl_preason_t m1520d_usb_port_status(libusb_device_handle *handle)
{
    pappl_preason_t reasons = PAPPL_PREASON_NONE;
    int count = read_port(handle, &reasons);
    if (count == LIBUSB_ERROR_NO_DEVICE) return PAPPL_PREASON_OFFLINE;
    if (count != 1 && count != LIBUSB_ERROR_PIPE) return PAPPL_PREASON_OTHER;
    return reasons;
}

m1520d_printer_status_t m1520d_usb_read_status(libusb_device_handle *handle)
{
    m1520d_printer_status_t status = m1520d_unknown_status();
    pappl_preason_t reasons = PAPPL_PREASON_NONE;
    int port = read_port(handle, &reasons);
    if (port == LIBUSB_ERROR_NO_DEVICE) return status;

    unsigned char device_id[M1520D_DEVICE_ID_SIZE];
    int count = libusb_control_transfer(handle, 0xa1, 0, 1, M1520D_PRINT_INTERFACE << 8,
        device_id, sizeof(device_id), 1000);
    if (count == LIBUSB_ERROR_NO_DEVICE) return status;
    status.reasons = reasons;
    m1520d_device_id_result_t id = count > 0 ?
        m1520d_decode_device_id(&status, device_id, (size_t)count) : M1520D_INVALID_DEVICE_ID;
    // A control-pipe STALL allows fallback to the other request. A timeout,
    // short reply or malformed status never authorizes irreversible output.
    status.readiness_known = (port == 1 || id == M1520D_DEVICE_ID_WITH_STATUS) &&
        (port == 1 || port == LIBUSB_ERROR_PIPE) &&
        (id != M1520D_INVALID_DEVICE_ID || count == LIBUSB_ERROR_PIPE);
    if (!status.readiness_known) status.reasons |= PAPPL_PREASON_OTHER;
    return status;
}

m1520d_printer_status_t m1520d_usb_status(void)
{
    m1520d_printer_status_t status = m1520d_unknown_status();
    libusb_context *context = NULL;
    if (libusb_init_context(&context, NULL, 0) != LIBUSB_SUCCESS)
        return status;
    // Both queries use endpoint zero without taking the print interface.
    // Retry briefly if the device is present but transiently busy (e.g. scan/settings open).
    libusb_device_handle *handle = NULL;
    for (unsigned attempt = 0; attempt < 3; ++attempt) {
        handle = libusb_open_device_with_vid_pid(context, M1520D_USB_VENDOR, M1520D_USB_PRODUCT);
        if (handle != NULL || !usb_present(context))
            break;
        if (attempt < 2) {
            const struct timespec delay = {.tv_nsec = 100000000};
            nanosleep(&delay, NULL);
        }
    }
    if (handle != NULL) {
        status = m1520d_usb_read_status(handle);
        libusb_close(handle);
    } else if (usb_present(context)) {
        status.reasons = PAPPL_PREASON_OTHER;
    }
    libusb_exit(context);
    return status;
}

