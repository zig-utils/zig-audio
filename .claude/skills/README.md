# Project skills

Packaged workflows for developing and verifying `zig-audio`.

| Skill | Use it for |
| --- | --- |
| [`audio-development`](audio-development/SKILL.md) | Pure-Zig decoders/containers, `RealFft400`/sinc resampler DSP, capture I/O, downstream `zig-speech-recognition` contracts. |
| [`c-abi-ffi-and-fuzzing`](c-abi-ffi-and-fuzzing/SKILL.md) | `zig build lib`, C99 ABI (`include/zig_audio.h`), Bun FFI `ts/`, fuzzing, benchmarks, pin checks. |

`.agents/skills` symlinks to this directory so all agent tools share one copy.
