#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct AtdArchiveSession AtdArchiveSession;
typedef struct AtdSpaceSession AtdSpaceSession;

void atd_labyrinth_clear(uint8_t *bytes, size_t len);
size_t atd_labyrinth_generate(uint8_t *output, size_t capacity);
AtdArchiveSession *atd_labyrinth_archive_session_new(
    const uint8_t *recovery, size_t recovery_len,
    const uint8_t *header, size_t header_len);
size_t atd_labyrinth_archive_session_frame(
    const AtdArchiveSession *session, bool open,
    uint64_t index, uint8_t kind,
    const uint8_t *input, size_t input_len,
    uint8_t *output, size_t capacity);
void atd_labyrinth_archive_session_free(AtdArchiveSession *session);
size_t atd_labyrinth_frame(
    bool open, const uint8_t *recovery, size_t recovery_len,
    const uint8_t *header, size_t header_len, uint64_t index, uint8_t kind,
    const uint8_t *input, size_t input_len, uint8_t *output, size_t capacity);
AtdSpaceSession *atd_labyrinth_space_session_new(
    const uint8_t *recovery, size_t recovery_len,
    const uint8_t *salt, size_t salt_len,
    const uint8_t *space_uri, size_t space_uri_len);
size_t atd_labyrinth_space_session_rkey(
    const AtdSpaceSession *session,
    const uint8_t *label, size_t label_len,
    uint8_t *output, size_t capacity);
size_t atd_labyrinth_space_session_aead(
    const AtdSpaceSession *session, bool open,
    const uint8_t *aad, size_t aad_len,
    const uint8_t *input, size_t input_len,
    uint8_t *output, size_t capacity);
void atd_labyrinth_space_session_free(AtdSpaceSession *session);
size_t atd_labyrinth_space_rkey(
    const uint8_t *recovery, size_t recovery_len,
    const uint8_t *salt, size_t salt_len,
    const uint8_t *space_uri, size_t space_uri_len,
    const uint8_t *label, size_t label_len,
    uint8_t *output, size_t capacity);
size_t atd_labyrinth_space_aead(
    bool open, const uint8_t *recovery, size_t recovery_len,
    const uint8_t *salt, size_t salt_len,
    const uint8_t *space_uri, size_t space_uri_len,
    const uint8_t *aad, size_t aad_len,
    const uint8_t *input, size_t input_len,
    uint8_t *output, size_t capacity);
size_t atd_labyrinth_v3_wrapping_key(
    const uint8_t *recovery, size_t recovery_len,
    const uint8_t *salt, size_t salt_len,
    const uint8_t *space_uri, size_t space_uri_len,
    uint8_t *output, size_t capacity);
size_t atd_labyrinth_v3_aead(
    bool open, const uint8_t *key, size_t key_len,
    const uint8_t *aad, size_t aad_len,
    const uint8_t *input, size_t input_len,
    uint8_t *output, size_t capacity);
