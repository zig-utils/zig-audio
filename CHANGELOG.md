# Changelog

## 0.1.1

- Added synchronous PCM block delivery for compressed audio, with shared decoding for the existing owning APIs.
- Removed recording-length packet lists and MP4 sample table copies from the decoder path.
- Added 32-bit FLAC frame support and fixed Ogg page lengths with large segment tables.

## 0.1.0

- Initial standalone Pantry release of `zig-audio` promoted from Home's audio library.
- Full pure-Zig audio decoders (WAV/RF64, FLAC, MP3, OGG/Vorbis, OGG/Opus, MP4/M4A AAC-LC/ALAC, WebM, AIFF).
- Exact 400-point mixed-radix SIMD FFT (`RealFft400`), anti-aliased windowed-sinc resampler, versioned C99 ABI, and Bun FFI binding.
