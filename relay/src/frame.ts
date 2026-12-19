// Relay ↔ Agent 二进制帧：u8 kind ‖ u16be(headerLen) ‖ headerJSON ‖ payload（与 agent/src/frame.ts 一致）
export const KIND = { RPC_REQ: 1, RPC_RES: 2, PAIR_REQ: 3, PAIR_RES: 4 } as const
export const CHUNK = 512 * 1024

export function encodeFrame(kind: number, header: object, payload: Buffer = Buffer.alloc(0)): Buffer {
  const h = Buffer.from(JSON.stringify(header))
  const out = Buffer.allocUnsafe(3 + h.length + payload.length)
  out.writeUInt8(kind, 0)
  out.writeUInt16BE(h.length, 1)
  h.copy(out, 3)
  payload.copy(out, 3 + h.length)
  return out
}

export function decodeFrame(buf: Buffer): { kind: number; header: any; payload: Buffer } {
  if (buf.length < 3) throw new Error('frame too short')
  const len = buf.readUInt16BE(1)
  if (buf.length < 3 + len) throw new Error('frame header truncated')
  return { kind: buf.readUInt8(0), header: JSON.parse(buf.subarray(3, 3 + len).toString('utf8')), payload: buf.subarray(3 + len) }
}

/** 把一段数据切成若干帧 */
export function* chunked(kind: number, base: Record<string, unknown>, data: Buffer): Generator<Buffer> {
  const n = Math.max(1, Math.ceil(data.length / CHUNK))
  for (let i = 0; i < n; i++) {
    yield encodeFrame(kind, { ...base, chunk: i, last: i === n - 1 }, data.subarray(i * CHUNK, (i + 1) * CHUNK))
  }
}
