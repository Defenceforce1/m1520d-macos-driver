/* Fake transport linked only into the local IPP recovery test server. */
#include "usb.h"
#include <cups/http.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <unistd.h>

static int dummy;
enum test_state {
    READY, SLOW_READY, PAPER, NO_FEED, COVER_OPEN, MEDIA_JAM, TONER_EMPTY,
    OFFLINE, OPEN_BUSY, BROKEN, PORT_TIMEOUT, PORT_STALL,
    PORT_SHORT, PORT_FAULT, ID_TIMEOUT, ID_STALL, ID_SHORT, ID_ONLY, BOTH_STALL, HOME, HOME_PORT_TIMEOUT,
};

static enum test_state mode(void)
{
    const char *path = getenv("M1520D_TEST_STATE");
    FILE *f = path ? fopen(path, "r") : NULL;
    char text[32] = {0};
    if (f) {
        (void)fgets(text, sizeof(text), f);
        fclose(f);
    }
    if (!strcmp(text, "slow-ready")) return SLOW_READY;
    if (!strcmp(text, "paper")) return PAPER;
    if (!strcmp(text, "no-feed")) return NO_FEED;
    if (!strcmp(text, "cover-open")) return COVER_OPEN;
    if (!strcmp(text, "media-jam")) return MEDIA_JAM;
    if (!strcmp(text, "toner-empty")) return TONER_EMPTY;
    if (!strcmp(text, "offline")) return OFFLINE;
    if (!strcmp(text, "open-busy")) return OPEN_BUSY;
    if (!strcmp(text, "broken")) return BROKEN;
    if (!strcmp(text, "port-timeout")) return PORT_TIMEOUT;
    if (!strcmp(text, "port-stall")) return PORT_STALL;
    if (!strcmp(text, "port-short")) return PORT_SHORT;
    if (!strcmp(text, "port-fault")) return PORT_FAULT;
    if (!strcmp(text, "id-timeout")) return ID_TIMEOUT;
    if (!strcmp(text, "id-stall")) return ID_STALL;
    if (!strcmp(text, "id-short")) return ID_SHORT;
    if (!strcmp(text, "id-only")) return ID_ONLY;
    if (!strcmp(text, "both-stall")) return BOTH_STALL;
    if (!strcmp(text, "home")) return HOME;
    if (!strcmp(text, "home-port-timeout")) return HOME_PORT_TIMEOUT;
    return strcmp(text, "ready") == 0 ? READY : OFFLINE;
}

int libusb_init_context(libusb_context **c, const struct libusb_init_option o[], int n) {
    (void)o; (void)n;
    *c = (libusb_context *)&dummy;
    return LIBUSB_SUCCESS;
}
void libusb_exit(libusb_context *c) { (void)c; }
libusb_device_handle *libusb_open_device_with_vid_pid(libusb_context *c, uint16_t vid, uint16_t pid) {
    (void)c;
    enum test_state state = mode();
    return state == OFFLINE || state == OPEN_BUSY || vid != M1520D_USB_VENDOR || pid != M1520D_USB_PRODUCT ?
        NULL : (libusb_device_handle *)&dummy;
}
libusb_device *libusb_get_device(libusb_device_handle *h) { return (libusb_device *)h; }
void libusb_close(libusb_device_handle *h) { (void)h; }
int libusb_claim_interface(libusb_device_handle *h, int n) {
    (void)h;
    return mode() != OFFLINE && n == M1520D_PRINT_INTERFACE ? 0 : LIBUSB_ERROR_NO_DEVICE;
}
int libusb_release_interface(libusb_device_handle *h, int n) { (void)h; (void)n; return 0; }
ssize_t libusb_get_device_list(libusb_context *c, libusb_device ***l) { (void)c;
    static libusb_device *devices[] = {(libusb_device *)&dummy, NULL};
    *l = devices;
    return mode() == OFFLINE ? 0 : 1; }
void libusb_free_device_list(libusb_device **l, int unref) { (void)l; (void)unref; }
int libusb_get_device_descriptor(libusb_device *d, struct libusb_device_descriptor *desc) {
    (void)d;
    memset(desc, 0, sizeof(*desc));
    desc->idVendor = M1520D_USB_VENDOR;
    desc->idProduct = M1520D_USB_PRODUCT;
    return LIBUSB_SUCCESS;
}
int libusb_get_active_config_descriptor(libusb_device *d, struct libusb_config_descriptor **c) {
    (void)d;
    static const struct libusb_endpoint_descriptor endpoint = {.bEndpointAddress=1, .bmAttributes=2};
    static const struct libusb_interface_descriptor alt = {
        .bInterfaceNumber=1, .bNumEndpoints=1, .bInterfaceClass=LIBUSB_CLASS_PRINTER, .endpoint=&endpoint};
    static const struct libusb_interface iface = {.altsetting=&alt, .num_altsetting=1};
    static struct libusb_config_descriptor config = {.bNumInterfaces=1, .interface=&iface};
    *c = &config;
    return 0;
}
void libusb_free_config_descriptor(struct libusb_config_descriptor *c) { (void)c; }
int libusb_control_transfer(libusb_device_handle *h, uint8_t t, uint8_t r, uint16_t v, uint16_t i,
                            unsigned char *data, uint16_t n, unsigned int timeout) {
    (void)h; (void)v; (void)i; (void)timeout;
    enum test_state state = mode();
    if (state == OFFLINE) return LIBUSB_ERROR_NO_DEVICE;
    if (state == SLOW_READY) usleep(350000);
    if (t != 0xa1) return LIBUSB_ERROR_NOT_SUPPORTED;
    if (r == 1 && n == 1) {
        if (state == PORT_TIMEOUT || state == HOME_PORT_TIMEOUT) return LIBUSB_ERROR_TIMEOUT;
        if (state == PORT_STALL || state == BOTH_STALL) return LIBUSB_ERROR_PIPE;
        if (state == PORT_SHORT) return 0;
        data[0] = state == PAPER ? 0x38 : state == PORT_FAULT || state == HOME ? 0x00 : 0x18;
        return 1;
    }
    if (r == 0 && n > 160) {
        if (state == ID_TIMEOUT) return LIBUSB_ERROR_TIMEOUT;
        if (state == ID_STALL || state == BOTH_STALL) return LIBUSB_ERROR_PIPE;
        if (state == ID_SHORT) { data[0] = 0; data[1] = 200; return 2; }
        if (state == ID_ONLY) {
            const char *id = "MDL:M1520D;";
            data[0] = 0; data[1] = (unsigned char)(strlen(id) + 2);
            memcpy(data + 2, id, strlen(id));
            return data[1];
        }
        unsigned char device_state = 2;
        if (state == NO_FEED) device_state = 0xbd;
        else if (state == COVER_OPEN) device_state = 0xc1;
        else if (state == MEDIA_JAM) device_state = 0xba;
        else if (state == TONER_EMPTY) device_state = 0x80;
        else if (state == HOME || state == HOME_PORT_TIMEOUT) device_state = 0xe5;
        else if (state == READY || state == SLOW_READY) device_state = 0x00;
        unsigned char status[108] = {[0]=state == TONER_EMPTY ? 0 : 70,[4]=100,[9]=device_state};
        char encoded[160];
        httpEncode64_2(encoded, sizeof(encoded), (char *)status, sizeof(status));
        int size = snprintf((char *)data + 2, n - 2, "MDL:M1520D;STS:%s;", encoded) + 2;
        data[0] = (unsigned char)(size >> 8);
        data[1] = (unsigned char)size;
        return size;
    }
    return LIBUSB_ERROR_INVALID_PARAM;
}
int libusb_bulk_transfer(libusb_device_handle *h, unsigned char ep, unsigned char *b, int n,
                         int *sent, unsigned int timeout) {
    (void)h; (void)ep; (void)timeout;
    *sent = 0;
    enum test_state state = mode();
    if (state == OFFLINE) return LIBUSB_ERROR_NO_DEVICE;
    if (state == SLOW_READY) usleep(350000);
    FILE *f = fopen(getenv("M1520D_TEST_OUTPUT"), "ab");
    if (!f) return LIBUSB_ERROR_IO;
    *sent = (int)fwrite(b, 1, (size_t)(state == BROKEN && n > 11 ? 11 : n), f);
    int rc = fclose(f);
    return rc || state == BROKEN ? LIBUSB_ERROR_NO_DEVICE : LIBUSB_SUCCESS;
}
const char *libusb_error_name(int n) { return n ? "simulated USB error" : "success"; }
