#ifndef M1520D_AIRPRINT_POLICY_H
#define M1520D_AIRPRINT_POLICY_H
#include <stdbool.h>
#include <stddef.h>

bool m1520d_remote_client(int fd);
bool m1520d_allow_client(int fd);
bool m1520d_usb_present(void);
bool m1520d_spool_allow(const char *spool, size_t total, size_t bytes, size_t *reservation);
void m1520d_spool_release(size_t *reservation);
#endif
