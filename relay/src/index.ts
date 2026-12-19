// Tether Relay：App 与用户 Mac 之间的密文转发站。协议见 ../PROTOCOL.md
import express from 'express'
import http from 'node:http'
import path from 'node:path'
import fs from 'node:fs'
import crypto from 'node:crypto'
import { WebSocketServer } from 'ws'
import { z } from 'zod'
import { store } from './db.js'
import { log } from './log.js'
import { KIND } from './frame.js'
import { AgentConn, online, verifyHello, sha256hex } from './agents.js'
import { apnsConfigured } from './apns.js'

const PORT = Number(process.env.PORT || 8080)
const DATA_DIR = process.env.DATA_DIR || path.resolve('data')
const SITE_DIR = process.env.SITE_DIR || path.resolve('../site')
const MAX_BODY = 96 * 1024 * 1024

const app = express()
app.disable('x-powered-by')
// Cloudflare → cloudflared → 容器，一层代理
app.set('trust proxy', Number(process.env.TRUST_PROXY || 1))

// ---------- 简单限流（内存，按 key 计） ----------
const buckets = new Map<string, { n: number; reset: number }>()
function limited(key: string, max: number, windowMs: number): boolean {
  const now = Date.now()
  const b = buckets.get(key)
  if (!b || b.reset < now) {
    buckets.set(key, { n: 1, reset: now + windowMs })
    return false
  }
  return ++b.n > max
}
setInterval(() => {
  const now = Date.now()
  for (const [k, b] of buckets) if (b.reset < now) buckets.delete(k)
}, 60_000).unref()

const fail = (res: express.Response, status: number, error: string, code?: string) =>
  res.status(status).json(code ? { error, code } : { error })

// ---------- 设备鉴权 ----------
function device(req: express.Request) {
  const m = /^Bearer ([A-Za-z0-9_-]{20,100})$/.exec(req.headers.authorization || '')
  return m ? store.deviceByToken(sha256hex(m[1])) : undefined
}

// ---------- 配对 ----------
const pairBody = z.object({
  devicePub: z.string().regex(/^[A-Za-z0-9_-]{43}$/),
  box: z.string().regex(/^[A-Za-z0-9_-]+$/).max(4000),
})

app.post('/v1/pair/:agentId', express.json({ limit: '16kb' }), async (req, res) => {
  if (limited('pair:' + req.ip, 20, 15 * 60_000)) return fail(res, 429, '尝试次数过多，请稍后再试')
  const agentId = String(req.params.agentId)
  if (!/^[0-9a-f]{32}$/.test(agentId)) return fail(res, 400, '配对码无效')
  const p = pairBody.safeParse(req.body)
  if (!p.success) return fail(res, 400, '配对码无效')
  const conn = online.get(agentId)
  if (!conn) return fail(res, 503, 'Mac 未连接，请确认 tether 正在运行', 'agent_offline')
  try {
    const r = await conn.request(KIND.PAIR_REQ, { devicePub: p.data.devicePub }, Buffer.from(JSON.stringify(p.data)), 20_000)
    res.status(r.status).type('application/json').send(r.body)
  } catch (e: any) {
    log.warn({ agent: agentId, err: e.message }, 'pair failed')
    fail(res, e.code === 'timeout' ? 504 : 503, e.code === 'timeout' ? 'Mac 未响应' : 'Mac 未连接', e.code === 'timeout' ? undefined : 'agent_offline')
  }
})

// ---------- RPC ----------
app.post('/v1/rpc', express.raw({ type: () => true, limit: MAX_BODY }), async (req, res) => {
  const d = device(req)
  if (!d) return fail(res, 401, '设备未授权')
  if (limited('rpc:' + d.token_hash, 1200, 60_000)) return fail(res, 429, '请求过于频繁')
  const body = Buffer.isBuffer(req.body) ? req.body : Buffer.alloc(0)
  if (body.length < 29) return fail(res, 400, '请求无效')
  const conn = online.get(d.agent_id)
  if (!conn) return fail(res, 503, 'Mac 不在线', 'agent_offline')
  store.touchDevice(d.agent_id, d.id)
  // 上传 / 下载大文件给足时间；普通请求 60 秒
  const timeout = body.length > 1 << 20 || req.headers['x-tether-long'] === '1' ? 300_000 : 60_000
  try {
    const r = await conn.request(KIND.RPC_REQ, { deviceId: d.id }, body, timeout)
    res.status(200).type('application/octet-stream').send(r.body)
  } catch (e: any) {
    if (e.code === 'timeout') return fail(res, 504, 'Mac 未响应')
    if (e.code === 'too_large') return fail(res, 413, '内容过大')
    fail(res, 503, 'Mac 不在线', 'agent_offline')
  }
})

// ---------- 推送令牌 ----------
app.post('/v1/push-token', express.json({ limit: '4kb' }), (req, res) => {
  const d = device(req)
  if (!d) return fail(res, 401, '设备未授权')
  const p = z.object({ token: z.string().regex(/^[0-9a-fA-F]{64,200}$/), env: z.enum(['production', 'sandbox']) }).safeParse(req.body)
  if (!p.success) return fail(res, 400, '参数错误')
  store.setApns(d.agent_id, d.id, p.data.token.toLowerCase(), p.data.env)
  res.status(204).end()
})

// ---------- 解除绑定（App 端） ----------
app.delete('/v1/device', (req, res) => {
  const d = device(req)
  if (!d) return res.status(204).end()   // 已不存在 = 目标状态已达成
  store.removeDevice(d.agent_id, d.id)
  online.get(d.agent_id)?.send({ t: 'device.removed', deviceId: d.id })
  log.info({ agent: d.agent_id, device: d.id }, 'device removed by app')
  res.status(204).end()
})

// ---------- Mac 在线状态（App 显示「Mac 离线」用） ----------
app.get('/v1/status', (req, res) => {
  const d = device(req)
  if (!d) return fail(res, 401, '设备未授权')
  res.json({ online: online.has(d.agent_id) })
})

// ---------- 版本 ----------
const verRe = /^\d+(\.\d+){0,3}$/
const cmpVer = (a: string, b: string) => {
  const x = a.split('.').map(Number), y = b.split('.').map(Number)
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    const d = (x[i] || 0) - (y[i] || 0)
    if (d) return d
  }
  return 0
}
const readJson = (f: string) => {
  try { return JSON.parse(fs.readFileSync(path.join(DATA_DIR, f), 'utf8')) } catch { return {} }
}

// 判定放服务端：规则改了不用发版。任何异常一律按「无需更新」，绝不能把人挡在 App 外
app.get('/v1/app-version', (req, res) => {
  const p = z.object({ platform: z.literal('ios'), version: z.string().regex(verRe), app: z.enum(['tether', 'screen']).default('tether') }).safeParse(req.query)
  if (!p.success) return res.json({ action: 'none' })
  const c = readJson(p.data.app === 'screen' ? 'screen-app-version.json' : 'app-version.json')
  const latest = verRe.test(c.latestVersion || '') ? c.latestVersion : ''
  const min = verRe.test(c.minVersion || '') ? c.minVersion : ''
  if (latest && min && cmpVer(min, latest) > 0) {
    log.error('app-version: minVersion 高于 latestVersion，已忽略')
    return res.json({ action: 'none' })
  }
  const v = p.data.version
  const action = min && cmpVer(v, min) < 0 ? 'force' : latest && cmpVer(v, latest) < 0 ? 'optional' : 'none'
  res.json({ action, latestVersion: latest || null, url: c.url || null })
})

app.get('/v1/agent-version', (_req, res) => {
  const c = readJson('agent-version.json')
  res.json({ version: c.version || null, screen: c.screen || null, url: c.url || null })
})

// ---------- 远程屏幕的连接地址（STUN / TURN） ----------
// 画面走手机与 Mac 之间的 WebRTC 直连；直连不通时经 Cloudflare TURN 转发（仍是 DTLS-SRTP 端到端加密）。
// TURN 凭据按需签发、24 小时有效，只发给已配对的设备。
const STUN_ONLY = [{ urls: ['stun:stun.cloudflare.com:3478'] }]
app.get('/v1/ice', async (req, res) => {
  const d = device(req)
  if (!d) return fail(res, 401, '设备未授权')
  const keyId = process.env.CF_TURN_KEY_ID, keyToken = process.env.CF_TURN_KEY_TOKEN
  if (!keyId || !keyToken || limited('ice:' + d.id, 60, 60 * 60_000)) return res.json({ iceServers: STUN_ONLY, relay: false })
  try {
    const r = await fetch(`https://rtc.live.cloudflare.com/v1/turn/keys/${keyId}/credentials/generate-ice-servers`, {
      method: 'POST',
      headers: { authorization: `Bearer ${keyToken}`, 'content-type': 'application/json' },
      body: JSON.stringify({ ttl: 86_400 }),
      signal: AbortSignal.timeout(5000),
    })
    if (!r.ok) throw new Error(`HTTP ${r.status}`)
    const j: any = await r.json()
    const list = (Array.isArray(j.iceServers) ? j.iceServers : [j.iceServers]).filter(Boolean)
      .map((s: any) => ({ urls: (Array.isArray(s.urls) ? s.urls : [s.urls]).filter((u: string) => !/:53(\?|$)/.test(u)), username: s.username, credential: s.credential }))
      .filter((s: any) => s.urls.length)
    res.json({ iceServers: list.length ? list : STUN_ONLY, relay: list.some((s: any) => s.credential) })
  } catch (e: any) {
    log.warn({ err: e.message }, 'turn credentials failed')
    res.json({ iceServers: STUN_ONLY, relay: false })
  }
})

// 演示 Mac 的配对链接（审核与试用）：由部署时写入 DATA_DIR/demo-pair.txt，可随时轮换
app.get('/v1/demo', (_req, res) => {
  try {
    const url = fs.readFileSync(path.join(DATA_DIR, 'demo-pair.txt'), 'utf8').trim()
    if (!url.startsWith('tether://pair?')) throw new Error('bad')
    res.json({ url })
  } catch {
    fail(res, 404, '演示暂不可用')
  }
})

app.get('/healthz', (_req, res) => res.json({ ok: true, agents: online.size, apns: apnsConfigured() }))

// ---------- 介绍页 / 隐私政策 / 安装脚本 / 下载 ----------
app.get('/install.sh', (_req, res) => res.type('text/plain').sendFile(path.join(SITE_DIR, 'install.sh')))
app.use('/download', express.static(path.join(DATA_DIR, 'download'), { dotfiles: 'ignore', cacheControl: false, setHeaders: (r) => r.setHeader('Cache-Control', 'no-store') }))
app.use(express.static(SITE_DIR, { extensions: ['html'], dotfiles: 'ignore', maxAge: '10m' }))
app.use((_req, res) => fail(res, 404, '未找到'))
app.use((err: any, _req: express.Request, res: express.Response, _next: express.NextFunction) => {
  if (err?.type === 'entity.too.large') return fail(res, 413, '内容过大')
  log.error({ err: err?.message }, 'unhandled')
  fail(res, 500, '服务器错误')
})

// ---------- Agent WebSocket ----------
const server = http.createServer(app)
const wss = new WebSocketServer({ noServer: true, maxPayload: 2 * 1024 * 1024 })

server.on('upgrade', (req, socket, head) => {
  if (new URL(req.url || '/', 'http://x').pathname !== '/v1/agent') return socket.destroy()
  wss.handleUpgrade(req, socket, head, (ws) => wss.emit('connection', ws, req))
})

wss.on('connection', (ws, req) => {
  const ip = String(req.headers['cf-connecting-ip'] || req.socket.remoteAddress || '')
  if (limited('ws:' + ip, 60, 10 * 60_000)) return ws.close(4029, 'rate limited')
  const nonce = crypto.randomBytes(32)
  let conn: AgentConn | null = null
  const helloTimer = setTimeout(() => ws.close(4001, 'hello timeout'), 10_000)
  ws.send(JSON.stringify({ t: 'challenge', nonce: nonce.toString('base64url') }))

  ws.on('message', (data, isBinary) => {
    try {
      if (!conn) {
        if (isBinary) return ws.close(4002, 'hello required')
        const who = verifyHello(nonce, JSON.parse(String(data)))
        if (!who) return ws.close(4003, 'bad signature')
        clearTimeout(helloTimer)
        const known = store.agent(who.id)
        if (known && known.pub !== who.pub) return ws.close(4003, 'key mismatch')
        store.upsertAgent(who.id, who.pub, who.version)
        const old = online.get(who.id)
        if (old) {
          old.close('replaced')
          old.ws.close(4000, 'replaced')
        }
        conn = new AgentConn(ws, who.id)
        online.set(who.id, conn)
        ws.send(JSON.stringify({ t: 'ready', agentId: who.id }))
        log.info({ agent: who.id, version: who.version }, 'agent online')
        return
      }
      if (isBinary) conn.onBinary(data as Buffer)
      else conn.onControl(JSON.parse(String(data))).catch((e) => log.error({ err: e.message }, 'control failed'))
    } catch (e: any) {
      log.warn({ agent: conn?.id, err: e.message }, 'bad message')
    }
  })

  ws.on('pong', () => { if (conn) conn.alive = true })
  ws.on('close', () => {
    clearTimeout(helloTimer)
    if (conn && online.get(conn.id) === conn) {
      online.delete(conn.id)
      conn.close('offline')
      log.info({ agent: conn.id }, 'agent offline')
    }
  })
  ws.on('error', () => {})
})

// 心跳：Cloudflare 隧道约 100 秒无流量会断开；同时清理半开连接
setInterval(() => {
  for (const c of online.values()) {
    if (!c.alive) {
      c.ws.terminate()
      continue
    }
    c.alive = false
    try { c.ws.ping() } catch { /* 已断 */ }
  }
}, 25_000).unref()

server.listen(PORT, () => log.info({ port: PORT, apns: apnsConfigured() }, 'relay listening'))

for (const sig of ['SIGTERM', 'SIGINT'] as const) {
  process.on(sig, () => {
    log.info('shutting down')
    for (const c of online.values()) c.ws.close(1012, 'restart')
    server.close(() => process.exit(0))
    setTimeout(() => process.exit(0), 3000).unref()
  })
}
