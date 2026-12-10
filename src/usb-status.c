#include "usb.h"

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

pappl_preason_t m1520d_usb_port_status(libusb_device_handle *handle)
{
    unsigned char status = 0;
    int count = libusb_control_transfer(handle, 0xa1, 1, 0, M1520D_PRINT_INTERFACE,
        &status, 1, 1000);
    if (count != 1)
        return count == LIBUSB_ERROR_NO_DEVICE ? PAPPL_PREASON_OFFLINE : PAPPL_PREASON_NONE;
    pappl_preason_t reasons = PAPPL_PREASON_NONE;
    if (status & USB_PORT_PAPER_EMPTY)
        reasons |= PAPPL_PREASON_MEDIA_EMPTY;
    if (!(status & USB_PORT_NO_ERROR))
        reasons |= PAPPL_PREASON_OTHER;
    return reasons;
}

m1520d_printer_status_t m1520d_usb_read_status(libusb_device_handle *handle)
{
    m1520d_printer_status_t status = m1520d_unknown_status();
    status.reasons = m1520d_usb_port_status(handle);
    if (!(status.reasons & PAPPL_PREASON_OFFLINE)) {
        unsigned char device_id[M1520D_DEVICE_ID_SIZE];
        int count = libusb_control_transfer(handle, 0xa1, 0, 1, M1520D_PRINT_INTERFACE << 8,
            device_id, sizeof(device_id), 1000);
        if (count > 0)
            m1520d_decode_device_id(&status, device_id, (size_t)count);
        else if (count == LIBUSB_ERROR_NO_DEVICE)
            status.reasons = PAPPL_PREASON_OFFLINE;
    }
    return status;
}

m1520d_printer_status_t m1520d_usb_status(void)
{
    m1520d_printer_status_t status = m1520d_unknown_status();
    libusb_context *context = NULL;
    if (libusb_init_context(&context, NULL, 0) != LIBUSB_SUCCESS)
        return status;
    // Both queries use endpoint zero without taking the print interface.
    libusb_device_handle *handle = libusb_open_device_with_vid_pid(context, M1520D_USB_VENDOR, M1520D_USB_PRODUCT);
    if (handle != NULL) {
        status = m1520d_usb_read_status(handle);
        libusb_close(handle);
    } else if (usb_present(context)) {
        status.reasons = PAPPL_PREASON_NONE;
    }
    libusb_exit(context);
    return status;
}

