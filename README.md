# zig-audio

High-performance, zero-dependency pure-Zig audio codec, DSP, FFT, resampler, and capture library with a versioned C99 ABI (`libzig-audio`) and zero-copy Bun FFI binding.

## Highlights

- **Pure-Zig Audio Codecs & Containers**: WAV / RF64 (`PCM 8/16/24/32`, `IEEE Float 32/64`, `u-law`, `A-law`, `EXTENSIBLE`), FLAC, MP3 (MPEG-1/2/2.5 Layer III), OGG (Vorbis & Opus), MP4/M4A (AAC-LC & ALAC), WebM/Matroska, AIFF, CAF, plus metadata & writers.
- **DSP & Exact Speech Front-End**: Anti-aliased 32-tap windowed-sinc polyphase resampler, power-of-2 SIMD FFT, exact 400-point mixed-radix SIMD FFT (`RealFft400`), biquad filters, loudness metering, and voice activity / silence detection.
- **Every Language Surface**: Native Zig module (`audio`), versioned C99 ABI (`include/zig_audio.h`), zero-copy Bun FFI (`ts/index.ts`), and 7-platform Pantry releases.

## Requirements

- Zig `0.17.1`. `pantry install` provides it from `deps.yaml`.
- Bun 1.3.14 or newer, for the TypeScript/FFI binding and its tests.

## Incremental decoding

Call `audio.decodeCompressedReader(allocator, &reader.interface, sink)` for
a forward-only source. Use a buffered `std.Io.Reader` with at least 12 bytes
of capacity. The reader can deliver arbitrarily short reads. It consumes
FLAC, MP3, ADTS AAC, Ogg Opus or Vorbis, WebM with laced or unlaced Opus blocks, and
fast-start or fragmented MP4 with forward-ordered audio. No total byte limit
applies. Set `PcmSink.track_id` to select an MP4 or WebM track. By default
the first supported audio track is used. Seekable MP4 inputs page sample tables
from the source. Individual Ogg packets, retained forward-only MP4 indexes,
fragment headers and MP4 access units are limited to 16 MiB each. WebM track entries and Opus blocks are limited to 1 MiB each.
The forward-only reader returns `error.SeekRequired` for a trailing MP4 index
or a backward offset.

For non-seekable MP4 that may have a trailing index, opt in to temporary
storage with `audio.codecs.aac.decodeM4aPipe(allocator, input, options, sink)`.
Pass a buffered `*std.Io.Reader` and `Mp4PipeOptions` with `.io`, an optional
`.temp_dir` path (defaults to `/tmp` on POSIX and `TEMP` on Windows) and an
optional atomic `.cancelled` flag. Only media payloads preceding the movie
index are written to disk. Decoding can begin once the index arrives.
The private file is unlinked before writing on POSIX or opened with
delete-on-close on Windows. The decoder closes it on every exit, including
callback errors, cancellation and truncated input. Cancellation flags are
checked between reads and packets. Use cancellable I/O to interrupt a blocked
read. Forward-ordered input uses no scratch file.

For seekable MP4 files, use `audio.codecs.aac.decodeM4aFile(allocator, &reader, sink)`
with a positional `std.Io.File.Reader`. For AIFF or AIFC, `audio.AiffHeader.read`
leaves the reader at the first sound frame.

Call `audio.decodeCompressed(allocator, encoded_bytes, sink)` for FLAC, MP3, Ogg Vorbis,
Ogg Opus, WebM Opus, ADTS AAC and MP4/M4A AAC, ALAC or PCM. The encoded container
must remain available during the call. It can be a read-only memory mapping.

`audio.PcmSink` takes a context pointer and a `writeFn` of type
`*const fn (*anyopaque, []const f32, audio.PcmFormat) anyerror!void`.
Each callback receives complete frames of interleaved native floats and a format
with `channels` and `sample_rate`. Consume or copy the samples before returning.
An error stops decoding immediately. A later failure can occur after earlier
blocks have been delivered. Decoder scratch depends on the codec, headers and
largest packet or frame. The caller controls how much output to retain.

Use `audio.Audio.loadFromMemory` when you need an owned full recording.

## Testing

```sh
zig build test --summary all
zig build lib -Doptimize=fast
bun test ts
bun scripts/check-pin.ts
```

## License

MIT
