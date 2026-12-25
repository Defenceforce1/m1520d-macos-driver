#include "usb.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define USB_TIMEOUT_MS 15000

struct connection {
    libusb_context *context;
    libusb_device_handle *handle;
    uint8_t output_endpoint;
    bool claimed;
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
            if (setting->bInterfaceNumber != M1520D_PRINT_INTERFACE ||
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
    if (usb->claimed)
        libusb_release_interface(usb->handle, M1520D_PRINT_INTERFACE);
    if (usb->handle != NULL)
        libusb_close(usb->handle);
    if (usb->context != NULL)
        libusb_exit(usb->context);
    usb->claimed = false;
    usb->handle = NULL;
    usb->context = NULL;
}

static int connect_printer(struct connection *usb)
{
    int result = libusb_init_context(&usb->context, NULL, 0);
    if (result != LIBUSB_SUCCESS)
        return result;
    usb->handle = libusb_open_device_with_vid_pid(usb->context, M1520D_USB_VENDOR, M1520D_USB_PRODUCT);
    if (usb->handle == NULL)
        return LIBUSB_ERROR_NO_DEVICE;
    result = find_output_endpoint(libusb_get_device(usb->handle), &usb->output_endpoint);
    if (result != LIBUSB_SUCCESS)
        return result;
    result = libusb_claim_interface(usb->handle, M1520D_PRINT_INTERFACE);
    if (result == LIBUSB_SUCCESS) {
        usb->claimed = true;
        usb->write_failed = false;
    }
    return result;
}

bool m1520d_probe_usb(void)
{
    struct connection usb = {0};
    int result = connect_printer(&usb);
    if (result == LIBUSB_SUCCESS) {
        printf("Lenovo M1520D: USB printer interface ready (endpoint 0x%02x)\n", usb.output_endpoint);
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
    close_connection(usb);
    free(usb);
}

bool m1520d_usb_wait_for_ready(pappl_job_t *job, pappl_device_t *device)
{
    struct connection *usb = papplDeviceGetData(device);
    pappl_printer_t *printer = papplJobGetPrinter(job);
    pappl_system_t *system = papplPrinterGetSystem(printer);
    pappl_preason_t previous = papplPrinterGetReasons(printer);
    bool waiting = false;
    unsigned offline_seconds = 0;

    while (!papplJobIsCanceled(job) && !papplSystemIsShutdown(system)) {
        if (usb->write_failed || usb->handle == NULL) {
            close_connection(usb);
            if (connect_printer(usb) != LIBUSB_SUCCESS)
                close_connection(usb);
        }
        m1520d_printer_status_t status = usb->handle != NULL ?
            m1520d_usb_read_status(usb->handle) : m1520d_unknown_status();
        pappl_preason_t reasons = status.reasons;
        if (status.scanner_home_fault && m1520d_status_can_start(&status))
            reasons &= ~PAPPL_PREASON_OTHER;
        if ((previous & M1520D_USB_PRINTER_REASONS) != reasons) {
            papplPrinterSetReasons(printer, reasons, M1520D_USB_PRINTER_REASONS);
            papplSystemAddEvent(system, printer, NULL, PAPPL_EVENT_PRINTER_STATE_CHANGED, NULL);
            previous = reasons;
        }
        if (m1520d_status_can_start(&status))
            break;
        if (!waiting) {
            papplJobSetReasons(job, PAPPL_JREASON_PRINTER_STOPPED, PAPPL_JREASON_NONE);
            papplLogJob(job, PAPPL_LOGLEVEL_INFO, "Waiting for the USB printer to confirm it is ready.");
            waiting = true;
        }
        if (reasons & PAPPL_PREASON_OFFLINE) {
            close_connection(usb);
            if (offline_seconds < 30) offline_seconds++;
        } else {
            offline_seconds = 0;
        }
        // Back off only when disconnected, never during paper/cover recovery.
        sleep(offline_seconds >= 30 ? 4 : 1);
    }
    if (waiting)
        papplJobSetReasons(job, PAPPL_JREASON_NONE, PAPPL_JREASON_PRINTER_STOPPED);
    return !papplJobIsCanceled(job) && !papplSystemIsShutdown(system);
}

static ssize_t write_usb(pappl_device_t *device, const void *input, size_t size)
{
    struct connection *usb = papplDeviceGetData(device);
    if (usb->write_failed || usb->handle == NULL)
        return -1;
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

static pappl_preason_t usb_status(pappl_device_t *device)
{
    struct connection *usb = papplDeviceGetData(device);
    return usb->handle != NULL ? m1520d_usb_port_status(usb->handle) : PAPPL_PREASON_OFFLINE;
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
