#ifndef M1520D_USB_H
#define M1520D_USB_H

#include <pappl/pappl.h>
#include <stdbool.h>

#define M1520D_URI "m1520d-usb://local/print"
#define M1520D_DEVICE_ID "MFG:Lenovo;MDL:M1520D;CMD:LHPL;CLS:PRINTER;"

void m1520d_register_usb(void);
bool m1520d_probe_usb(void);
pappl_preason_t m1520d_usb_reasons(void);
bool m1520d_usb_failed(pappl_device_t *device);

#endif
