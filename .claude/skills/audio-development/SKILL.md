---
name: audio-development
description: Develop zig-audio — pure-Zig audio codecs (WAV/RF64, FLAC, MP3, OGG Vorbis/Opus, M4A AAC-LC/ALAC, WebM, AIFF, CAF), SIMD FFT (including RealFft400), windowed-sinc resampler, DSP effects, and capture I/O. Use when editing src/codecs/, src/formats/, src/dsp/, src/processing/, src/encoding/, src/io/, or supporting downstream zig-speech-recognition.
---

# zig-audio development

`zig-audio` is a zero-dependency, pure-Zig audio codec, container, DSP, FFT,
resampler, and capture library (Zig `0.17.1`, pinned across `build.zig.zon`,
`deps.yaml`, CI, and `README.md`) consumed directly by `zig-speech-recognition`
via the Pantry registry.

## 1. Architecture map

- Core & entry: [`src/audio.zig`](../../../src/audio.zig), [`src/core/`](../../../src/core/) (`types.zig`, `frame.zig`, `error.zig`), [`src/cpu.zig`](../../../src/cpu.zig)
- Pure-Zig decoders & containers: [`src/codecs/`](../../../src/codecs/) (`mp3_decoder.zig`, `aac_decoder.zig`, `opus_decoder.zig`, `vorbis_decoder.zig`), [`src/formats/`](../../../src/formats/) (`flac.zig`, `flac_writer.zig`, `m4a.zig`, `matroska.zig`, `aiff.zig`, `caf.zig`, `aac.zig`, `ape.zig`, `dsd.zig`, `midi.zig`)
- DSP, FFT & resampling: [`src/dsp/simd_fft.zig`](../../../src/dsp/simd_fft.zig) (power-of-2 SIMD FFT + exact 400-pt mixed-radix `RealFft400`), [`src/processing/`](../../../src/processing/) (`fft.zig`, `converter.zig`, `effects.zig`, `equalizer.zig`, `limiter.zig`, `channels.zig`, `convolution.zig`)
- Analysis, encoding & capture: [`src/analysis/`](../../../src/analysis/), [`src/encoding/`](../../../src/encoding/), [`src/io/`](../../../src/io/) (`coreaudio.zig`, `alsa.zig`, `wasapi.zig`, `recorder.zig`), [`src/metadata/`](../../../src/metadata/)

## 2. Invariants

- **Whisper/ASR numerical contract:** `RealFft400` and the 32-tap windowed-sinc
  polyphase resampler (to 16 kHz) feed `zig-speech-recognition`; never break
  STFT windowing, scaling, or sample-rate conversion accuracy.
- **Untrusted audio safety:** All container/codec bitstreams must bound header
  sizes, frame lengths, channel counts, and sample allocations with zero panics
  or leaks under `std.testing.allocator` and `-Doptimize=safe`.

## 3. Core commands

```bash
zig build test --summary all
zig build test -Dtest-filter=<substr>
zig build test -Doptimize=safe
bun scripts/check-pin.ts
```
