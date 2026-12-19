// 在线 Agent 的连接表。每个 Agent 一条 WebSocket；RPC 与配对请求按 rid 等待响应。
import crypto from 'node:crypto'
import type { WebSocket } from 'ws'
import { z } from 'zod'
import { store } from './db.js'
import { log } from './log.js'
import { KIND, decodeFrame, chunked, encodeFrame } from './frame.js'
import { apnsConfigured, sendPush, tokenDead, tokenMismatch, type ApnsEnv } from './apns.js'

const ED25519_SPKI = Buffer.from('302a300506032b6570032100', 'hex')
export const agentIdOf = (pubRaw: Buffer) => crypto.createHash('sha256').update(pubRaw).digest('hex').slice(0, 32)
export const sha256hex = (s: string | Buffer) => crypto.createHash('sha256').update(s).digest('hex')

interface Pending {
  chunks: Buffer[]
  size: number
  resolve: (r: { status: number; body: Buffer }) => void
  reject: (e: Error) => void
  timer: NodeJS.Timeout
}

const MAX_RESPONSE = 100 * 1024 * 1024

export class AgentConn {
  private pending = new Map<string, Pending>()
  alive = true

  constructor(public ws: WebSocket, public id: string) {}

  /** 发一个 RPC（或配对）请求，等 Agent 的完整响应 */
  request(kind: number, header: Record<string, unknown>, payload: Buffer, timeoutMs: number): Promise<{ status: number; body: Buffer }> {
    const rid = crypto.randomUUID()
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(rid)
        reject(Object.assign(new Error('agent timeout'), { code: 'timeout' }))
      }, timeoutMs)
      this.pending.set(rid, { chunks: [], size: 0, resolve, reject, timer })
      try {
        if (kind === KIND.RPC_REQ) for (const f of chunked(kind, { ...header, rid }, payload)) this.ws.send(f)
        else this.ws.send(encodeFrame(kind, { ...header, rid }, payload))
      } catch (e: any) {
        clearTimeout(timer)
        this.pending.delete(rid)
        reject(e)
      }
    })
  }

  onBinary(buf: Buffer) {
    const { kind, header, payload } = decodeFrame(buf)
    const p = this.pending.get(header.rid)
    if (!p) return
    if (kind === KIND.PAIR_RES) {
      this.finish(header.rid, { status: Number(header.status) || 200, body: Buffer.from(payload) })
      return
    }
    if (kind !== KIND.RPC_RES) return
    p.chunks.push(Buffer.from(payload))
    p.size += payload.length
    if (p.size > MAX_RESPONSE) {
      clearTimeout(p.timer)
      this.pending.delete(header.rid)
      p.reject(Object.assign(new Error('response too large'), { code: 'too_large' }))
      return
    }
    if (header.last) this.finish(header.rid, { status: 200, body: Buffer.concat(p.chunks) })
  }

  private finish(rid: string, r: { status: number; body: Buffer }) {
    const p = this.pending.get(rid)
    if (!p) return
    clearTimeout(p.timer)
    this.pending.delete(rid)
    p.resolve(r)
  }

  async onControl(msg: any) {
    const m = control.safeParse(msg)
    if (!m.success) return log.warn({ agent: this.id, t: msg?.t }, 'bad control message')
    const c = m.data
    switch (c.t) {
      case 'device.add':
        store.addDevice(this.id, c.deviceId, c.tokenHash)
        this.send({ t: 'ack', rid: c.rid })
        log.info({ agent: this.id, device: c.deviceId }, 'device paired')
        break
      case 'device.remove':
        store.removeDevice(this.id, c.deviceId)
        log.info({ agent: this.id, device: c.deviceId }, 'device removed by agent')
        break
      case 'devices.sync': {
        // Relay 多出来的（Mac 上已删）删掉；回给 Agent 双方都有的，Agent 删掉 Relay 已没有的（App 端离线时解除绑定）
        const local = new Set(c.devices)
        const known: string[] = []
        for (const id of store.deviceIds(this.id)) {
          if (local.has(id)) known.push(id)
          else store.removeDevice(this.id, id)
        }
        this.send({ t: 'devices.known', devices: known })
        break
      }
      case 'push':
        await this.push(c)
        break
    }
  }

  private async push(c: z.infer<typeof pushMsg>) {
    const d = store.device(this.id, c.deviceId)
    if (!d?.apns_token || !apnsConfigured()) return
    const payload = {
      aps: {
        alert: c.alert,
        'mutable-content': 1,
        sound: 'default',
        ...(c.collapseId ? { 'thread-id': c.collapseId } : {}),
        ...(c.category ? { category: c.category } : {}),
      },
      e: c.e,
      a: this.id,
    }
    const headers: Record<string, string> = c.collapseId ? { 'apns-collapse-id': sha256hex(c.collapseId).slice(0, 32) } : {}
    const env = (d.apns_env || 'production') as ApnsEnv
    let r = await sendPush(env, d.apns_token, payload, headers)
    if (tokenMismatch(r)) {
      const other: ApnsEnv = env === 'production' ? 'sandbox' : 'production'
      r = await sendPush(other, d.apns_token, payload, headers)
      if (r.status === 200) store.setApns(this.id, d.id, d.apns_token, other)
      else if (tokenMismatch(r)) store.dropApns(d.apns_token)
    } else if (tokenDead(r)) store.dropApns(d.apns_token)
    if (r.status !== 200) log.warn({ agent: this.id, device: d.id, status: r.status, reason: r.reason }, 'push failed')
  }

  send(o: object) {
    try { this.ws.send(JSON.stringify(o)) } catch { /* 连接已断 */ }
  }

  close(reason: string) {
    for (const [, p] of this.pending) {
      clearTimeout(p.timer)
      p.reject(Object.assign(new Error(reason), { code: 'offline' }))
    }
    this.pending.clear()
  }
}

const b64url = z.string().regex(/^[A-Za-z0-9_-]+$/)
const hex32 = z.string().regex(/^[0-9a-f]{32}$/)
const pushMsg = z.object({
  t: z.literal('push'),
  deviceId: hex32,
  alert: z.object({ title: z.string().max(100), body: z.string().max(200) }),
  e: b64url.max(8000),
  collapseId: z.string().max(200).optional(),
  category: z.string().max(40).optional(),
})
const control = z.discriminatedUnion('t', [
  z.object({ t: z.literal('device.add'), deviceId: hex32, tokenHash: z.string().regex(/^[0-9a-f]{64}$/), rid: z.string().max(64) }),
  z.object({ t: z.literal('device.remove'), deviceId: hex32 }),
  z.object({ t: z.literal('devices.sync'), devices: z.array(hex32).max(200) }),
  pushMsg,
])

export const online = new Map<string, AgentConn>()

/** 握手：发 challenge，验 hello 里的 Ed25519 签名。成功返回 agentId */
export function verifyHello(nonce: Buffer, hello: any): { id: string; pub: string; version: string } | null {
  const h = z.object({ t: z.literal('hello'), pub: b64url, sig: b64url, version: z.string().max(20) }).safeParse(hello)
  if (!h.success) return null
  const raw = Buffer.from(h.data.pub, 'base64url')
  if (raw.length !== 32) return null
  try {
    const key = crypto.createPublicKey({ key: Buffer.concat([ED25519_SPKI, raw]), format: 'der', type: 'spki' })
    if (!crypto.verify(null, nonce, key, Buffer.from(h.data.sig, 'base64url'))) return null
  } catch {
    return null
  }
  return { id: agentIdOf(raw), pub: h.data.pub, version: h.data.version }
}
