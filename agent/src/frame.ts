// Relay ↔ Agent 二进制帧（与 relay/src/frame.ts 一致）：u8 kind ‖ u16be(headerLen) ‖ headerJSON ‖ payload
export const KIND = { RPC_REQ: 1, RPC_RES: 2, PAIR_REQ: 3, PAIR_RES: 4 } as const
export const CHUNK = 512 * 1024

export function encodeFrame(kind: number, header: object, payload: Uint8Array = new Uint8Array(0)): Buffer {
  const h = Buffer.from(JSON.stringify(header))
  const out = Buffer.allocUnsafe(3 + h.length + payload.length)
  out.writeUInt8(kind, 0)
  out.writeUInt16BE(h.length, 1)
  h.copy(out, 3)
  Buffer.from(payload.buffer, payload.byteOffset, payload.byteLength).copy(out, 3 + h.length)
  return out
}

export function decodeFrame(buf: Buffer): { kind: number; header: any; payload: Buffer } {
  const len = buf.readUInt16BE(1)
  return { kind: buf.readUInt8(0), header: JSON.parse(buf.subarray(3, 3 + len).toString('utf8')), payload: buf.subarray(3 + len) }
}
