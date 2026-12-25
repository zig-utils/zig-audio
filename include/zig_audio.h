#ifndef ZIG_AUDIO_H
#define ZIG_AUDIO_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum zig_audio_status {
    ZIG_AUDIO_OK = 0,
    ZIG_AUDIO_INVALID_ARGUMENT = 1,
    ZIG_AUDIO_IO_ERROR = 2,
    ZIG_AUDIO_INVALID_FORMAT = 3,
    ZIG_AUDIO_UNSUPPORTED_FORMAT = 4,
    ZIG_AUDIO_OUT_OF_MEMORY = 5,
} zig_audio_status;

typedef struct zig_audio_pcm_f32 {
    float *samples;
    size_t sample_count;
    uint32_t sample_rate;
    uint16_t channels;
} zig_audio_pcm_f32;

uint32_t zig_audio_version_v1(void);
const char *zig_audio_last_error_v1(void);

zig_audio_status zig_audio_decode_mono16k_bytes_v1(
    const uint8_t *bytes,
    size_t len,
    zig_audio_pcm_f32 *out_pcm
);

void zig_audio_pcm_free_v1(zig_audio_pcm_f32 *pcm);

#ifdef __cplusplus
}
#endif

#endif /* ZIG_AUDIO_H */
