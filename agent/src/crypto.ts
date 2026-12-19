// 端到端加密（协议见 PROTOCOL.md §1）：X25519 + HKDF-SHA256 + ChaCha20-Poly1305。
// 用 @noble（纯 JS、经过审计），不依赖运行时自带的 crypto 对这些算法的支持程度。
import { x25519, ed25519 } from '@noble/curves/ed25519.js'
import { chacha20poly1305 } from '@noble/ciphers/chacha.js'
import { hkdf } from '@noble/hashes/hkdf.js'
import { sha256 } from '@noble/hashes/sha2.js'
import { randomBytes } from '@noble/hashes/utils.js'

const enc = new TextEncoder()
export const b64u = (b: Uint8Array) => Buffer.from(b).toString('base64url')
export const unb64u = (s: string) => new Uint8Array(Buffer.from(s, 'base64url'))
export const hex = (b: Uint8Array) => Buffer.from(b).toString('hex')

export const idOf = (pub: Uint8Array) => hex(sha256(pub)).slice(0, 32)

export function deriveKey(myPriv: Uint8Array, peerPub: Uint8Array, agentId: string, deviceId: string): Uint8Array {
  const shared = x25519.getSharedSecret(myPriv, peerPub)
  return hkdf(sha256, shared, enc.encode('tether-v1'), enc.encode(`${agentId}:${deviceId}`), 32)
}

export function seal(key: Uint8Array, plain: Uint8Array, aad: string): Uint8Array {
  const nonce = randomBytes(12)
  const ct = chacha20poly1305(key, nonce, enc.encode(aad)).encrypt(plain)
  const out = new Uint8Array(12 + ct.length)
  out.set(nonce)
  out.set(ct, 12)
  return out
}

/** 校验失败抛错 */
export function open(key: Uint8Array, box: Uint8Array, aad: string): Uint8Array {
  if (box.length < 28) throw new Error('ciphertext too short')
  return chacha20poly1305(key, box.subarray(0, 12), enc.encode(aad)).decrypt(box.subarray(12))
}

export const newX25519 = () => {
  const priv = x25519.utils.randomSecretKey()
  return { priv, pub: x25519.getPublicKey(priv) }
}
export const newEd25519 = () => {
  const priv = ed25519.utils.randomSecretKey()
  return { priv, pub: ed25519.getPublicKey(priv) }
}
export const signEd25519 = (priv: Uint8Array, msg: Uint8Array) => ed25519.sign(msg, priv)
export const x25519Pub = (priv: Uint8Array) => x25519.getPublicKey(priv)
export const ed25519Pub = (priv: Uint8Array) => ed25519.getPublicKey(priv)
export { randomBytes, sha256 }

/** 明文帧：u32be(headerLen) ‖ headerJSON ‖ body（PROTOCOL.md §3） */
export function packFrame(header: object, body: Uint8Array = new Uint8Array(0)): Uint8Array {
  const h = enc.encode(JSON.stringify(header))
  const out = new Uint8Array(4 + h.length + body.length)
  new DataView(out.buffer).setUint32(0, h.length)
  out.set(h, 4)
  out.set(body, 4 + h.length)
  return out
}

export function unpackFrame(buf: Uint8Array): { header: any; body: Uint8Array } {
  if (buf.length < 4) throw new Error('frame too short')
  const len = new DataView(buf.buffer, buf.byteOffset, buf.byteLength).getUint32(0)
  if (buf.length < 4 + len) throw new Error('frame truncated')
  return { header: JSON.parse(new TextDecoder().decode(buf.subarray(4, 4 + len))), body: buf.subarray(4 + len) }
}
