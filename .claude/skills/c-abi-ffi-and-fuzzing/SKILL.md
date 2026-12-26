---
name: c-abi-ffi-and-fuzzing
description: Maintain zig-audio's versioned C99 ABI (src/capi.zig, include/zig_audio.h), zero-copy Bun FFI binding (ts/index.ts), deterministic fuzzing, benchmarks, and cross-platform releases. Use when running zig build lib, bun test ts, zig build fuzz, zig build bench, or zig build release.
---

# C ABI, Bun FFI, fuzzing, and releases for zig-audio

## 1. Build and verify commands

```bash
zig build test --summary all           # Zig unit tests + C smoke test (tests/c)
zig build lib -Doptimize=fast          # static + shared libzig-audio + include/zig_audio.h
bun test ts                            # Bun FFI tests against zig-out
zig build fuzz -Dfuzz-iterations=100000 -Dfuzz-seed=1
zig build bench -- zig-out/bench.json
zig build release                      # cross-compiled CLI release binaries
bun scripts/check-pin.ts               # verify Zig 0.17.1 & package version pin
```

## 2. ABI & commit conventions

- Keep [`src/capi.zig`](../../../src/capi.zig), [`include/zig_audio.h`](../../../include/zig_audio.h),
  and [`ts/index.ts`](../../../ts/index.ts) strictly synchronized on any ABI change.
- Push small conventional commits directly to `origin/main` as the human author,
  with no `Co-Authored-By` trailers.
