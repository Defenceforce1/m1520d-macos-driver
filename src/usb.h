#ifndef M1520D_USB_H
#define M1520D_USB_H

#include "printer-status.h"

#include <stdbool.h>
#include <libusb.h>

#define M1520D_URI "m1520d-usb://local/print"
#define M1520D_DEVICE_ID "MFG:Lenovo;MDL:M1520D;CMD:LHPL;CLS:PRINTER;"
#define M1520D_USB_VENDOR 0x17ef
#define M1520D_USB_PRODUCT 0x56d0
#define M1520D_PRINT_INTERFACE 1

void m1520d_register_usb(void);
bool m1520d_probe_usb(void);
m1520d_printer_status_t m1520d_usb_status(void);
pappl_preason_t m1520d_usb_port_status(libusb_device_handle *handle);
bool m1520d_usb_failed(pappl_device_t *device);

#endif
