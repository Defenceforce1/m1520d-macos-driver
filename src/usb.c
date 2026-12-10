#include "usb.h"

#include <libusb.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define VENDOR_ID 0x17ef
#define PRODUCT_ID 0x56d0
#define PRINT_INTERFACE 1
#define USB_TIMEOUT_MS 15000
#define USB_PORT_NO_ERROR 0x08
#define USB_PORT_PAPER_EMPTY 0x20

struct connection {
    libusb_context *context;
    libusb_device_handle *handle;
    uint8_t output_endpoint;
    bool write_failed;
};

static int find_output_endpoint(libusb_device *device, uint8_t *endpoint)
{
    struct libusb_config_descriptor *config = NULL;
    int result = libusb_get_active_config_descriptor(device, &config);
    if (result != LIBUSB_SUCCESS)
        return result;
    result = LIBUSB_ERROR_NOT_FOUND;
    for (unsigned index = 0; index < config->bNumInterfaces; ++index) {
        const struct libusb_interface *interface = &config->interface[index];
        for (int alt = 0; alt < interface->num_altsetting; ++alt) {
            const struct libusb_interface_descriptor *setting = &interface->altsetting[alt];
            if (setting->bInterfaceNumber != PRINT_INTERFACE ||
                setting->bInterfaceClass != LIBUSB_CLASS_PRINTER ||
                setting->bAlternateSetting != 0)
                continue;
            for (unsigned ep = 0; ep < setting->bNumEndpoints; ++ep) {
                const struct libusb_endpoint_descriptor *descriptor = &setting->endpoint[ep];
                if ((descriptor->bmAttributes & LIBUSB_TRANSFER_TYPE_MASK) == LIBUSB_TRANSFER_TYPE_BULK &&
                    (descriptor->bEndpointAddress & LIBUSB_ENDPOINT_DIR_MASK) == LIBUSB_ENDPOINT_OUT) {
                    *endpoint = descriptor->bEndpointAddress;
                    result = LIBUSB_SUCCESS;
                }
            }
        }
    }
    libusb_free_config_descriptor(config);
    return result;
}

static void close_connection(struct connection *usb)
{
    if (usb->handle != NULL)
        libusb_close(usb->handle);
    if (usb->context != NULL)
        libusb_exit(usb->context);
}

static int connect_printer(struct connection *usb)
{
    int result = libusb_init_context(&usb->context, NULL, 0);
    if (result != LIBUSB_SUCCESS)
        return result;
    usb->handle = libusb_open_device_with_vid_pid(usb->context, VENDOR_ID, PRODUCT_ID);
    if (usb->handle == NULL)
        return LIBUSB_ERROR_NO_DEVICE;
    result = find_output_endpoint(libusb_get_device(usb->handle), &usb->output_endpoint);
    if (result != LIBUSB_SUCCESS)
        return result;
    return libusb_claim_interface(usb->handle, PRINT_INTERFACE);
}

static bool usb_present(libusb_context *context)
{
    libusb_device **devices = NULL;
    ssize_t count = libusb_get_device_list(context, &devices);
    bool present = false;
    for (ssize_t index = 0; index < count && !present; ++index) {
        struct libusb_device_descriptor info;
        present = libusb_get_device_descriptor(devices[index], &info) == LIBUSB_SUCCESS &&
            info.idVendor == VENDOR_ID && info.idProduct == PRODUCT_ID;
    }
    if (devices != NULL)
        libusb_free_device_list(devices, 1);
    return present;
}

bool m1520d_probe_usb(void)
{
    struct connection usb = {0};
    int result = connect_printer(&usb);
    if (result == LIBUSB_SUCCESS) {
        printf("Lenovo M1520D: USB printer interface ready (endpoint 0x%02x)\n", usb.output_endpoint);
        libusb_release_interface(usb.handle, PRINT_INTERFACE);
    } else {
        fprintf(stderr, "Lenovo M1520D: %s\n", libusb_error_name(result));
    }
    close_connection(&usb);
    return result == LIBUSB_SUCCESS;
}

static bool open_usb(pappl_device_t *device, const char *uri, const char *name)
{
    (void)name;
    if (strcmp(uri, M1520D_URI) != 0)
        return false;
    struct connection *usb = calloc(1, sizeof(*usb));
    if (usb == NULL)
        return false;
    int result = connect_printer(usb);
    if (result != LIBUSB_SUCCESS) {
        papplDeviceError(device, "M1520D USB open: %s", libusb_error_name(result));
        close_connection(usb);
        free(usb);
        return false;
    }
    papplDeviceSetData(device, usb);
    return true;
}

static void close_usb(pappl_device_t *device)
{
    struct connection *usb = papplDeviceGetData(device);
    libusb_release_interface(usb->handle, PRINT_INTERFACE);
    close_connection(usb);
    free(usb);
}

static ssize_t write_usb(pappl_device_t *device, const void *input, size_t size)
{
    struct connection *usb = papplDeviceGetData(device);
    const unsigned char *data = input;
    size_t written = 0;
    while (written < size) {
        size_t remaining = size - written;
        int chunk = remaining > 16384 ? 16384 : (int)remaining;
        int sent = 0;
        int result = libusb_bulk_transfer(usb->handle, usb->output_endpoint,
            (unsigned char *)(data + written), chunk, &sent, USB_TIMEOUT_MS);
        if (result != LIBUSB_SUCCESS || sent <= 0) {
            papplDeviceError(device, "M1520D USB write: %s", libusb_error_name(result));
            usb->write_failed = true;
            return -1;
        }
        written += (size_t)sent;
    }
    return (ssize_t)written;
}

bool m1520d_usb_failed(pappl_device_t *device)
{
    struct connection *usb = papplDeviceGetData(device);
    return usb == NULL || usb->write_failed;
}

static pappl_preason_t port_status(libusb_device_handle *handle)
{
    unsigned char status = 0;
    int count = libusb_control_transfer(handle, 0xa1, 1, 0, PRINT_INTERFACE,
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

m1520d_printer_status_t m1520d_usb_status(void)
{
    m1520d_printer_status_t status = {.reasons = PAPPL_PREASON_OFFLINE, .toner_percent = -1};
    struct connection usb = {0};
    if (libusb_init_context(&usb.context, NULL, 0) != LIBUSB_SUCCESS)
        return status;
    // Both queries use endpoint zero without taking the print interface.
    usb.handle = libusb_open_device_with_vid_pid(usb.context, VENDOR_ID, PRODUCT_ID);
    if (usb.handle != NULL) {
        status.reasons = port_status(usb.handle);
        if (!(status.reasons & PAPPL_PREASON_OFFLINE)) {
            unsigned char device_id[M1520D_DEVICE_ID_SIZE];
            int count = libusb_control_transfer(usb.handle, 0xa1, 0, 1, PRINT_INTERFACE << 8,
                device_id, sizeof(device_id), 1000);
            if (count > 0)
                m1520d_decode_device_id(&status, device_id, (size_t)count);
            else if (count == LIBUSB_ERROR_NO_DEVICE)
                status.reasons = PAPPL_PREASON_OFFLINE;
        }
    } else if (usb_present(usb.context)) {
        status.reasons = PAPPL_PREASON_NONE;
    }
    close_connection(&usb);
    return status;
}

static pappl_preason_t usb_status(pappl_device_t *device)
{
    struct connection *usb = papplDeviceGetData(device);
    return port_status(usb->handle);
}

static char *usb_id(pappl_device_t *device, char *buffer, size_t length)
{
    (void)device;
    snprintf(buffer, length, "%s", M1520D_DEVICE_ID);
    return buffer;
}

void m1520d_register_usb(void)
{
    papplDeviceAddScheme("m1520d-usb", PAPPL_DEVTYPE_CUSTOM_LOCAL, NULL, open_usb,
        close_usb, NULL, write_usb, usb_status, usb_id);
}
