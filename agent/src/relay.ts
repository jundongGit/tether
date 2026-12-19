// 与 Relay 的长连接：主动拨出，断线指数退避重连。手机的请求在这里解密，转给本机 API（unix socket），
// 响应加密后分片回传。协议见 PROTOCOL.md §3–§4。
import WebSocket from 'ws'
import http from 'node:http'
import { KIND, CHUNK, encodeFrame, decodeFrame } from './frame.js'
import { loadIdentity, listDevices, saveDevices, deviceById, deviceKey } from './identity.js'
import { open, seal, packFrame, unpackFrame, signEd25519, b64u, unb64u } from './crypto.js'
import { config } from './config.js'
import { API_SOCK, VERSION } from './paths.js'
import { log } from './log.js'
import { handlePair } from './pairing.js'

let ws: WebSocket | null = null
let ready = false
let backoff = 1000
const acks = new Map<string, () => void>()
const incoming = new Map<string, { deviceId: string; chunks: Buffer[]; size: number; at: number }>()
const MAX_REQUEST = 100 * 1024 * 1024

export const relayOnline = () => ready

export function startRelay() {
  connect()
  // 拼了一半的请求（Relay 那边超时或断线）定期清掉
  setInterval(() => {
    const cutoff = Date.now() - 5 * 60_000
    for (const [k, v] of incoming) if (v.at < cutoff) incoming.delete(k)
  }, 60_000).unref()
}

function connect() {
  const id = loadIdentity()!
  // 本地联调时 relay 可写成 http://127.0.0.1:8787
  const r = config().relay
  const url = /^https?:\/\//.test(r) ? r.replace(/^http/, 'ws') + '/v1/agent' : `wss://${r}/v1/agent`
  const sock = new WebSocket(url, { handshakeTimeout: 15_000, maxPayload: 4 * 1024 * 1024 })
  ws = sock
  let pingTimer: NodeJS.Timeout | null = null
  let lastSeen = Date.now()

  sock.on('open', () => { lastSeen = Date.now() })
  sock.on('ping', () => { lastSeen = Date.now() })
  sock.on('pong', () => { lastSeen = Date.now() })
  sock.on('message', (data: Buffer, isBinary) => {
    lastSeen = Date.now()
    if (isBinary) return onBinary(data).catch((e) => log.warn('[relay] ' + e.message))
    let m: any
    try { m = JSON.parse(String(data)) } catch { return }
    switch (m.t) {
      case 'challenge': {
        const sig = signEd25519(id.signPriv, unb64u(m.nonce))
        sock.send(JSON.stringify({ t: 'hello', pub: b64u(id.signPub), sig: b64u(sig), version: VERSION }))
        break
      }
      case 'ready':
        ready = true
        backoff = 1000
        log.info(`[relay] 已连接 ${config().relay}`)
        sock.send(JSON.stringify({ t: 'devices.sync', devices: listDevices().map((d) => d.id) }))
        // 自己也发心跳：家用路由器 / 公司网关会掐掉长时间无流量的连接，而且断了不一定会通知我们
        pingTimer = setInterval(() => {
          if (Date.now() - lastSeen > 75_000) return sock.terminate()
          try { sock.ping() } catch { /* 已断 */ }
        }, 25_000)
        break
      case 'ack':
        acks.get(m.rid)?.()
        break
      case 'devices.known': {
        // App 在 Mac 离线时解除了绑定：Relay 已没有的设备本地也删掉
        const known = new Set<string>(m.devices || [])
        const list = listDevices()
        const keep = list.filter((d) => known.has(d.id))
        if (keep.length !== list.length) {
          saveDevices(keep)
          log.info(`[relay] 同步设备：移除 ${list.length - keep.length} 台已在手机上解除绑定的设备`)
        }
        break
      }
      case 'device.removed': {
        const list = listDevices()
        saveDevices(list.filter((d) => d.id !== m.deviceId))
        log.info('[relay] 一台设备已在手机上解除绑定')
        break
      }
    }
  })
  sock.on('close', (code) => {
    if (pingTimer) clearInterval(pingTimer)
    const was = ready
    ready = false
    if (ws === sock) ws = null
    // 4003：签名或密钥与 Relay 记录不符，重连也没用，但仍按退避重试（用户可能在修复）
    const wait = Math.min(backoff, 30_000) * (0.75 + Math.random() * 0.5)
    backoff = Math.min(backoff * 2, 30_000)
    if (was) log.warn(`[relay] 连接断开（${code}），${Math.round(wait / 1000)} 秒后重连`)
    setTimeout(connect, wait)
  })
  sock.on('error', (e) => { if (!ready) log.warn('[relay] 连接失败：' + e.message) })
}

function send(buf: Buffer | string) {
  if (!ws || !ready) throw new Error('relay offline')
  ws.send(buf)
}

export function sendControl(o: object) {
  try { send(JSON.stringify(o)) } catch { /* 离线：推送丢弃，设备同步在重连时补 */ }
}

/** 登记新设备，等 Relay 确认已存下（确认之后才把令牌交给手机） */
export function registerDevice(deviceId: string, tokenHash: string): Promise<void> {
  const rid = Math.random().toString(36).slice(2)
  return new Promise((resolve, reject) => {
    const t = setTimeout(() => { acks.delete(rid); reject(new Error('relay 未确认')) }, 8000)
    acks.set(rid, () => { clearTimeout(t); acks.delete(rid); resolve() })
    try {
      send(JSON.stringify({ t: 'device.add', deviceId, tokenHash, rid }))
    } catch (e) {
      clearTimeout(t)
      acks.delete(rid)
      reject(e)
    }
  })
}

// ---------- 请求处理 ----------

const seenIds = new Map<string, number>()
function replayed(id: string, ts: number): boolean {
  const now = Date.now()
  if (Math.abs(now - ts) > 10 * 60_000) return true
  if (seenIds.has(id)) return true
  seenIds.set(id, now)
  if (seenIds.size > 5000) for (const [k, v] of seenIds) if (now - v > 10 * 60_000) seenIds.delete(k)
  return false
}

async function onBinary(buf: Buffer) {
  const { kind, header, payload } = decodeFrame(buf)
  if (kind === KIND.PAIR_REQ) {
    const r = await handlePair(header.devicePub, payload)
    send(encodeFrame(KIND.PAIR_RES, { rid: header.rid, status: r.status }, Buffer.from(JSON.stringify(r.body))))
    return
  }
  if (kind !== KIND.RPC_REQ) return
  let st = incoming.get(header.rid)
  if (!st) incoming.set(header.rid, (st = { deviceId: header.deviceId, chunks: [], size: 0, at: Date.now() }))
  st.chunks.push(Buffer.from(payload))
  st.size += payload.length
  if (st.size > MAX_REQUEST) return incoming.delete(header.rid)
  if (!header.last) return
  incoming.delete(header.rid)
  const out = await handleRpc(st.deviceId, Buffer.concat(st.chunks))
  const n = Math.max(1, Math.ceil(out.length / CHUNK))
  for (let i = 0; i < n; i++) send(encodeFrame(KIND.RPC_RES, { rid: header.rid, chunk: i, last: i === n - 1 }, out.subarray(i * CHUNK, (i + 1) * CHUNK)))
}

const PASS_REQ = ['content-type', 'if-none-match', 'accept', 'accept-language']
const PASS_RES = ['content-type', 'etag', 'content-disposition', 'cache-control']

/** 解密 → 转给本机 API → 加密响应。设备未知或解密失败时回空响应（App 视为未授权） */
async function handleRpc(deviceId: string, box: Buffer): Promise<Uint8Array> {
  const d = deviceById(deviceId)
  if (!d) return new Uint8Array(0)
  const key = deviceKey(d)
  let header: any, body: Uint8Array
  try {
    ;({ header, body } = unpackFrame(open(key, new Uint8Array(box), 'req:' + deviceId)))
  } catch {
    log.warn('[rpc] 解密失败')
    return new Uint8Array(0)
  }
  const reply = (s: number, h: Record<string, string>, b: Uint8Array) => seal(key, packFrame({ s, h }, b), 'res:' + header.id)
  const json = (s: number, o: object) => reply(s, { 'content-type': 'application/json' }, new TextEncoder().encode(JSON.stringify(o)))
  if (typeof header.id !== 'string' || typeof header.p !== 'string' || replayed(header.id, Number(header.ts))) return json(400, { error: '请求已过期，请检查手机时间' })
  if (!header.p.startsWith('/api/') || header.p.includes('..')) return json(404, { error: '接口不存在' })
  if (!/^(GET|POST|PATCH|PUT|DELETE)$/.test(header.m)) return json(405, { error: '不支持的方法' })

  // 记录最后活跃时间（列表显示用），一小时最多写一次盘
  if (Date.now() - d.seenAt > 3600_000) {
    const list = listDevices()
    const x = list.find((y) => y.id === d.id)
    if (x) { x.seenAt = Date.now(); saveDevices(list) }
  }

  const headers: Record<string, string> = { 'x-tether-device': deviceId }
  for (const k of PASS_REQ) if (typeof header.h?.[k] === 'string') headers[k] = header.h[k]
  if (body.length) headers['content-length'] = String(body.length)
  try {
    const r = await local(header.m, header.p, headers, body)
    const h: Record<string, string> = {}
    for (const k of PASS_RES) if (typeof r.headers[k] === 'string') h[k] = r.headers[k] as string
    return reply(r.status, h, r.body)
  } catch (e: any) {
    log.error('[rpc] 本机 API 无响应：' + e.message)
    return json(502, { error: 'Mac 端服务异常' })
  }
}

export function local(method: string, path: string, headers: Record<string, string>, body?: Uint8Array): Promise<{ status: number; headers: http.IncomingHttpHeaders; body: Buffer }> {
  return new Promise((resolve, reject) => {
    const req = http.request({ socketPath: API_SOCK, method, path, headers }, (res) => {
      const chunks: Buffer[] = []
      res.on('data', (c) => chunks.push(c))
      res.on('end', () => resolve({ status: res.statusCode || 500, headers: res.headers, body: Buffer.concat(chunks) }))
      res.on('error', reject)
    })
    req.setTimeout(290_000, () => req.destroy(new Error('timeout')))
    req.on('error', reject)
    req.end(body && body.length ? Buffer.from(body) : undefined)
  })
}
