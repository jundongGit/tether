// APNs：团队级 .p8 密钥签 ES256 JWT，HTTP/2 直连 Apple。每个环境保持一条长连接。
import http2 from 'node:http2'
import crypto from 'node:crypto'
import fs from 'node:fs'
import { log } from './log.js'

const cfg = {
  keyId: process.env.APNS_KEY_ID || '',
  teamId: process.env.APNS_TEAM_ID || '',
  topic: process.env.APNS_TOPIC || 'com.example.Tether',
  keyPath: process.env.APNS_KEY_PATH || '',
}

export type ApnsEnv = 'production' | 'sandbox'
export const apnsConfigured = () => Boolean(cfg.keyId && cfg.teamId && cfg.keyPath && fs.existsSync(cfg.keyPath))

// Apple 要求 provider token 20~60 分钟内复用，换得太勤会被限流（TooManyProviderTokenUpdates）
let jwt: { value: string; at: number } | null = null
function providerToken(): string {
  if (jwt && Date.now() - jwt.at < 40 * 60_000) return jwt.value
  const key = fs.readFileSync(cfg.keyPath, 'utf8')
  const b64 = (o: object) => Buffer.from(JSON.stringify(o)).toString('base64url')
  const input = b64({ alg: 'ES256', kid: cfg.keyId }) + '.' + b64({ iss: cfg.teamId, iat: Math.floor(Date.now() / 1000) })
  const sig = crypto.sign('sha256', Buffer.from(input), { key, dsaEncoding: 'ieee-p1363' }).toString('base64url')
  jwt = { value: input + '.' + sig, at: Date.now() }
  return jwt.value
}

const sessions = new Map<ApnsEnv, http2.ClientHttp2Session>()
function session(env: ApnsEnv): http2.ClientHttp2Session {
  const cur = sessions.get(env)
  if (cur && !cur.closed && !cur.destroyed) return cur
  const s = http2.connect(env === 'sandbox' ? 'https://api.sandbox.push.apple.com' : 'https://api.push.apple.com')
  s.on('error', (e) => log.warn({ env, err: e.message }, 'apns session error'))
  s.on('close', () => sessions.delete(env))
  s.setTimeout(10 * 60_000, () => s.close())
  sessions.set(env, s)
  return s
}

export interface SendResult { status: number; reason?: string }

export function sendPush(env: ApnsEnv, token: string, payload: object, headers: Record<string, string> = {}): Promise<SendResult> {
  return new Promise((resolve) => {
    let req: http2.ClientHttp2Stream
    try {
      req = session(env).request({
        ':method': 'POST',
        ':path': `/3/device/${token}`,
        authorization: `bearer ${providerToken()}`,
        'apns-topic': cfg.topic,
        'apns-push-type': 'alert',
        'apns-priority': '10',
        ...headers,
      })
    } catch (e: any) {
      return resolve({ status: 0, reason: e.message })
    }
    let status = 0
    let body = ''
    req.setTimeout(15_000, () => { req.close(); resolve({ status: 0, reason: 'timeout' }) })
    req.on('response', (h) => { status = Number(h[':status']) })
    req.on('data', (c) => { body += c })
    req.on('end', () => {
      let reason: string | undefined
      try { reason = body ? JSON.parse(body).reason : undefined } catch { /* 空响应 */ }
      resolve({ status, reason })
    })
    req.on('error', (e) => resolve({ status: 0, reason: e.message }))
    req.end(JSON.stringify(payload))
  })
}

/** 令牌永久失效：清掉，不再推 */
export const tokenDead = (r: SendResult) => r.status === 410 || r.reason === 'Unregistered'
/** 令牌与环境不符（Xcode 直装的调试包走 sandbox）：换另一个环境重试，仍不行再判失效 */
export const tokenMismatch = (r: SendResult) => r.reason === 'BadDeviceToken'
