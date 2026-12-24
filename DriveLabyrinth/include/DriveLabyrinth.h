#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

void atd_labyrinth_clear(uint8_t *bytes, size_t len);
size_t atd_labyrinth_generate(uint8_t *output, size_t capacity);
size_t atd_labyrinth_frame(
    bool open, const uint8_t *recovery, size_t recovery_len,
    const uint8_t *header, size_t header_len, uint64_t index, uint8_t kind,
    const uint8_t *input, size_t input_len, uint8_t *output, size_t capacity);
