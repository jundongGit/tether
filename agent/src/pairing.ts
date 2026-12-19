// 配对（PROTOCOL.md §2）：`tether pair` 开一个 10 分钟的窗口和一次性密钥，手机扫码后完成交换。
import crypto from 'node:crypto'
import { loadIdentity, listDevices, saveDevices, type Device } from './identity.js'
import { deriveKey, open, seal, idOf, b64u, unb64u, randomBytes } from './crypto.js'
import { config } from './config.js'
import { VERSION } from './paths.js'
import { registerDevice } from './relay.js'
import { log } from './log.js'

const WINDOW_MS = 10 * 60_000
const MAX_DEVICES = 10
let windowOpen: { secret: Uint8Array; expiresAt: number } | null = null
// 演示模式（App Store 审核用）：固定密钥、窗口常开、不限设备数
const DEMO_SECRET = process.env.TETHER_DEMO_SECRET ? unb64u(process.env.TETHER_DEMO_SECRET) : null

export function openPairing(): { url: string; expiresAt: number } {
  const secret = DEMO_SECRET || randomBytes(16)
  windowOpen = { secret, expiresAt: DEMO_SECRET ? Number.MAX_SAFE_INTEGER : Date.now() + WINDOW_MS }
  return { url: pairingUrl(secret), expiresAt: windowOpen.expiresAt }
}

export function pairingUrl(secret: Uint8Array): string {
  const id = loadIdentity()!
  const q = new URLSearchParams({
    v: '1',
    r: process.env.TETHER_PUBLIC_RELAY || config().relay,   // 演示容器经内网连中转，但给手机的是公网地址
    a: id.agentId,
    k: b64u(id.boxPub),
    s: b64u(secret),
    n: Buffer.from(config().macName).toString('base64url'),
  })
  return `tether://pair?${q}`
}

export const pairingState = () => (windowOpen && windowOpen.expiresAt > Date.now() ? { expiresAt: windowOpen.expiresAt } : null)
export function closePairing() { if (!DEMO_SECRET) windowOpen = null }

const fail = (status: number, error: string) => ({ status, body: { error } })

export async function handlePair(devicePubB64: string, payload: Buffer): Promise<{ status: number; body: object }> {
  const id = loadIdentity()!
  let req: { devicePub: string; box: string }
  try { req = JSON.parse(payload.toString('utf8')) } catch { return fail(400, '请求无效') }
  if (req.devicePub !== devicePubB64) return fail(400, '请求无效')
  const devicePub = unb64u(req.devicePub)
  if (devicePub.length !== 32) return fail(400, '请求无效')
  const deviceId = idOf(devicePub)
  const key = deriveKey(id.boxPriv, devicePub, id.agentId, deviceId)
  let info: { secret: string; name?: string; model?: string }
  try {
    info = JSON.parse(new TextDecoder().decode(open(key, unb64u(req.box), 'pair-req:' + deviceId)))
  } catch {
    return fail(403, '配对码无效')
  }
  const w = windowOpen
  if (!w || w.expiresAt < Date.now()) return fail(403, '配对码已过期，请在 Mac 上重新执行 tether pair')
  const got = Buffer.from(unb64u(String(info.secret || '')))
  if (got.length !== w.secret.length || !crypto.timingSafeEqual(got, Buffer.from(w.secret))) return fail(403, '配对码无效')
  const list = listDevices().filter((d) => d.id !== deviceId)
  if (list.length >= MAX_DEVICES && !DEMO_SECRET) return fail(409, `最多配对 ${MAX_DEVICES} 台设备，请先在 Mac 上执行 tether devices 移除不用的`)

  const relayToken = b64u(randomBytes(32))
  const tokenHash = crypto.createHash('sha256').update(relayToken).digest('hex')
  try {
    await registerDevice(deviceId, tokenHash)
  } catch (e: any) {
    log.error('[pair] relay 登记失败：' + e.message)
    return fail(503, '中转服务器未确认，请重试')
  }
  const device: Device = {
    id: deviceId,
    pub: req.devicePub,
    key: b64u(key),
    name: String(info.name || 'iPhone').slice(0, 60),
    model: String(info.model || '').slice(0, 40),
    addedAt: Date.now(),
    seenAt: Date.now(),
    notify: 'all',
  }
  // 演示模式不留设备记录以外的东西；设备数过多时淘汰最早的
  const next = [...list, device]
  saveDevices(DEMO_SECRET && next.length > 500 ? next.slice(-500) : next)
  closePairing()
  log.info(`[pair] 已配对：${device.name}`)
  const box = seal(key, new TextEncoder().encode(JSON.stringify({ relayToken, macName: config().macName, agentVersion: VERSION })), 'pair-res:' + deviceId)
  return { status: 200, body: { box: b64u(box) } }
}
