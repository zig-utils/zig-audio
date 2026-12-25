import { existsSync } from 'node:fs'
import { arch, platform } from 'node:os'
import { join } from 'node:path'
import { CString, dlopen, FFIType, ptr, read, suffix } from 'bun:ffi'

const NAME = 'zig-audio'
const LIB_FILE = suffix === 'dll' ? `${NAME}.dll` : `lib${NAME}.${suffix}`

export function platformSlug(): string | null {
  const key = `${platform()}-${arch()}`
  const slugs: Record<string, string> = {
    'darwin-arm64': 'darwin-arm64',
    'darwin-x64': 'darwin-x64',
    'linux-arm64': 'linux-arm64',
    'linux-x64': 'linux-x64',
    'win32-x64': 'windows-x64',
    'win32-arm64': 'windows-arm64',
    'freebsd-x64': 'freebsd-x64',
  }
  return slugs[key] ?? null
}

export function candidatePaths(root = join(import.meta.dir, '..')): string[] {
  const slug = platformSlug()
  const paths = [join(root, 'zig-out', 'lib', LIB_FILE), join(root, 'zig-out', 'bin', LIB_FILE)]
  if (slug) paths.push(join(root, 'prebuilt', slug, LIB_FILE))
  return paths
}

const symbols = {
  zig_audio_version_v1: { args: [], returns: FFIType.u32 },
  zig_audio_last_error_v1: { args: [], returns: FFIType.ptr },
  zig_audio_decode_mono16k_bytes_v1: { args: [FFIType.ptr, FFIType.u64, FFIType.ptr], returns: FFIType.i32 },
  zig_audio_pcm_free_v1: { args: [FFIType.ptr], returns: FFIType.void },
} as const

function load() {
  const paths = candidatePaths()
  const found = paths.find(p => existsSync(p))
  if (!found) {
    throw new Error(`zig-audio: no native library for ${platform()}-${arch()}. Looked in:\n${paths.map(p => `  ${p}`).join('\n')}`)
  }
  return dlopen(found, symbols)
}

const lib = load()

export function version(): number {
  return lib.symbols.zig_audio_version_v1()
}

export function decodeMono16k(bytes: Uint8Array): Float32Array {
  // struct zig_audio_pcm_f32 (24 bytes): float* (8), size_t (8), u32 (4), u16 (2), pad (2)
  const outBuf = new ArrayBuffer(24)
  const view = new DataView(outBuf)
  const status = lib.symbols.zig_audio_decode_mono16k_bytes_v1(ptr(bytes), bytes.length, ptr(outBuf))
  if (status !== 0) {
    const errPtr = lib.symbols.zig_audio_last_error_v1()
    const detail = errPtr ? new CString(errPtr).toString() : ''
    throw new Error(`zig-audio decode failed (status ${status})${detail ? `: ${detail}` : ''}`)
  }
  const samplesPtr = Number(view.getBigUint64(0, true))
  const count = Number(view.getBigUint64(8, true))
  try {
    const result = new Float32Array(count)
    for (let i = 0; i < count; i++) {
      result[i] = read.f32(samplesPtr as any, i * 4)
    }
    return result
  }
  finally {
    lib.symbols.zig_audio_pcm_free_v1(ptr(outBuf))
  }
}
