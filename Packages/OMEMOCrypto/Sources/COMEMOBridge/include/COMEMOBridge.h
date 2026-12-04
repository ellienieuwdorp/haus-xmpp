#ifndef OMEMO_BRIDGE_H
#define OMEMO_BRIDGE_H
#include <lifetimebound.h>
#include <ptrcheck.h>
#include <stddef.h>
#include <stdint.h>
// Swift imports an input marked OM_INPUT as a Span that carries the length.
#define OM_INPUT(length) __counted_by(length) __noescape
typedef struct om_engine om_engine;
typedef struct om_bytes {
  uint8_t *data;
  size_t length;
} om_bytes;
void om_bytes_free(om_bytes *bytes);
int om_engine_create(om_engine **out, int version, uint32_t device);
void om_engine_free(om_engine *engine);
int om_generate(om_engine *, uint32_t prekey_count);
int om_generate_shared_identity(om_engine *, om_engine *source,
                                uint32_t prekey_count);
int om_replenish(om_engine *, uint32_t first_id, uint32_t count);
size_t om_record_count(om_engine *);
const char *om_record_name(om_engine *, size_t index);
// Names and values in list order, valid until the next write.
size_t om_record_list(om_engine *, const char **names, const uint8_t **values,
                      size_t *lengths, size_t capacity);
size_t om_prekey_count(om_engine *);
// Every record write after begin is undone by revert or kept by keep; one
// change at a time.
int om_change_begin(om_engine *);
void om_change_keep(om_engine *);
int om_change_revert(om_engine *);
int om_record_read(om_engine *, const char *key, om_bytes *out);
int om_record_write(om_engine *, const char *key,
                    const uint8_t *OM_INPUT(length) bytes, size_t length);
int om_public(om_engine *, int kind, uint32_t id,
              om_bytes *out); // 0 identity, 1 signed, 2 signature, 3 prekey
int om_establish(om_engine *, const char *jid, uint32_t device,
                 const uint8_t *OM_INPUT(identity_len) identity,
                 size_t identity_len,
                 const uint8_t *OM_INPUT(signed_len) signed_key,
                 size_t signed_len, uint32_t signed_id,
                 const uint8_t *OM_INPUT(sig_len) sig, size_t sig_len,
                 const uint8_t *OM_INPUT(prekey_len) prekey, size_t prekey_len,
                 uint32_t prekey_id);
int om_has_session(om_engine *, const char *jid, uint32_t device);
int om_encrypt(om_engine *, const char *jid, uint32_t device,
               const uint8_t *OM_INPUT(length) input, size_t length,
               om_bytes *out, int *is_prekey);
int om_decrypt(om_engine *, const char *jid, uint32_t device,
               const uint8_t *OM_INPUT(length) input, size_t length,
               int is_prekey, om_bytes *out);
int om_trust(om_engine *, const char *jid, uint32_t device,
             const uint8_t *OM_INPUT(length) identity, size_t length,
             int reset);
int om_equal(const uint8_t *OM_INPUT(length) a,
             const uint8_t *OM_INPUT(length) b, size_t length);
int om_rotate_signed_key(om_engine *, uint32_t id, uint64_t timestamp);
void om_delete_signed_key(om_engine *, uint32_t id);
int om_fingerprint(int version, const uint8_t *OM_INPUT(length) identity,
                   size_t length, om_bytes *out);
int om_sign(om_engine *, const uint8_t *OM_INPUT(length) input, size_t length,
            om_bytes *out);
int om_verify(int version, const uint8_t *OM_INPUT(identity_len) identity,
              size_t identity_len, const uint8_t *OM_INPUT(message_len) message,
              size_t message_len,
              const uint8_t *OM_INPUT(signature_len) signature,
              size_t signature_len);
int om_aes_cbc(int encrypt, const uint8_t *OM_INPUT(key_len) key,
               size_t key_len, const uint8_t *OM_INPUT(16) iv,
               const uint8_t *OM_INPUT(input_len) input, size_t input_len,
               om_bytes *out);
#endif
