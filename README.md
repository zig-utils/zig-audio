# zig-audio

High-performance, zero-dependency pure-Zig audio codec, DSP, FFT, resampler, and capture library with a versioned C99 ABI (`libzig-audio`) and zero-copy Bun FFI binding.

## Highlights

- **Pure-Zig Audio Codecs & Containers**: WAV / RF64 (`PCM 8/16/24/32`, `IEEE Float 32/64`, `u-law`, `A-law`, `EXTENSIBLE`), FLAC, MP3 (MPEG-1/2/2.5 Layer III), OGG (Vorbis & Opus), MP4/M4A (AAC-LC & ALAC), WebM/Matroska, AIFF, CAF, plus metadata & writers.
- **DSP & Exact Speech Front-End**: Anti-aliased 32-tap windowed-sinc polyphase resampler, power-of-2 SIMD FFT, exact 400-point mixed-radix SIMD FFT (`RealFft400`), biquad filters, loudness metering, and voice activity / silence detection.
- **Every Language Surface**: Native Zig module (`audio`), versioned C99 ABI (`include/zig_audio.h`), zero-copy Bun FFI (`ts/index.ts`), and 7-platform Pantry releases.

## Requirements

- Zig `0.17.1`. `pantry install` provides it from `deps.yaml`.
- Bun 1.3.14 or newer, for the TypeScript/FFI binding and its tests.

## Testing

```sh
zig build test --summary all
zig build lib -Doptimize=fast
bun test ts
bun scripts/check-pin.ts
```

## License

MIT
