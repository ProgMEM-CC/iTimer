/* itimer_ffi.h — Swift-visible declarations for libitimer_ffi.a
 *
 * iOS 27 self-pairing (RemotePairing host, SideInstaller-style) and clock
 * pushes over the RSD TLS-PSK tunnel. See rust-core/src/lib.rs for the
 * semantics of each call.
 */

#ifndef ITIMER_FFI_H
#define ITIMER_FFI_H

#include <stdint.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct ITFFIError {
    int32_t code;
    int32_t sub_code;
    const char *message;
} ITFFIError;

typedef struct ITRpPairingFile ITRpPairingFile;
typedef struct ITPairableHost ITPairableHost;

typedef struct ITPairedDevice {
    char *name;
    char *model;
    char *udid;
} ITPairedDevice;

typedef void (*ITPinCallback)(const char *pin, void *context);

void it_error_free(ITFFIError *err);
void it_string_free(char *ptr);
void it_data_free(uint8_t *ptr, size_t len);

/* RP pairing file persistence */
ITFFIError *it_rp_file_generate(const char *sending_host,
                                ITRpPairingFile **out);
ITFFIError *it_rp_file_read(const uint8_t *data, size_t len,
                            ITRpPairingFile **out);
ITFFIError *it_rp_file_write(const ITRpPairingFile *handle,
                             uint8_t **out_data, size_t *out_len);
ITFFIError *it_rp_file_identifier(const ITRpPairingFile *handle,
                                  char **out);
void it_rp_file_free(ITRpPairingFile *handle);

/* Self-pairing host (iOS 27) */
ITFFIError *it_pair_host_prepare(const char *name,
                                 ITRpPairingFile *pairing_file,   /* nullable */
                                 const uint8_t *alt_irk,           /* nullable, 16 bytes */
                                 ITPairableHost **out_handle,
                                 char **out_service_id,
                                 uint8_t **out_txt_data,
                                 size_t *out_txt_len,
                                 uint8_t *out_host_alt_irk);       /* nullable, 16 bytes */
ITFFIError *it_pair_host_accept_fd(ITPairableHost *handle,
                                   int fd,
                                   ITPinCallback pin_cb,          /* nullable */
                                   void *context,                  /* nullable */
                                   ITPairedDevice *out_peer,      /* nullable */
                                   ITRpPairingFile **pairing_file_out);
void it_pair_host_free(ITPairableHost *handle);

/* One-shot clock push over the RSD TLS-PSK tunnel */
ITFFIError *it_push_time(const char *ip,
                         uint16_t port,
                         ITRpPairingFile *pairing_file,
                         double epoch,
                         const char *tz);                        /* nullable */

#ifdef __cplusplus
}
#endif

#endif /* ITIMER_FFI_H */
