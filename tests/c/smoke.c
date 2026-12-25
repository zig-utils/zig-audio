#include <stdio.h>
#include "zig_audio.h"

int main(void) {
    if (zig_audio_version_v1() < 100) {
        fprintf(stderr, "unexpected version: %u\n", zig_audio_version_v1());
        return 1;
    }
    zig_audio_pcm_f32 pcm = {0};
    if (zig_audio_decode_mono16k_bytes_v1(NULL, 0, &pcm) != ZIG_AUDIO_INVALID_ARGUMENT) {
        return 2;
    }
    const uint8_t junk[8] = { 1, 2, 3, 4, 5, 6, 7, 8 };
    if (zig_audio_decode_mono16k_bytes_v1(junk, sizeof junk, &pcm) == ZIG_AUDIO_OK) {
        zig_audio_pcm_free_v1(&pcm);
        return 3;
    }
    return 0;
}
