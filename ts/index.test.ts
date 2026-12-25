import { describe, expect, it } from 'bun:test'
import { decodeMono16k, version } from './index.ts'

describe('zig-audio FFI', () => {
  it('returns version >= 100', () => {
    expect(version()).toBeGreaterThanOrEqual(100)
  })

  it('rejects corrupt audio bytes cleanly', () => {
    expect(() => decodeMono16k(new Uint8Array([1, 2, 3, 4]))).toThrow()
  })
})
