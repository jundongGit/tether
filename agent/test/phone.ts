// 模拟 iPhone：解析配对链接 → 配对 → 加密 RPC。用法：bun test/phone.ts '<tether://pair?...>' [base]
import { x25519 } from '@noble/curves/ed25519.js'
import { deriveKey, seal, open, packFrame, unpackFrame, idOf, b64u, unb64u } from '../src/crypto.ts'

const url = new URL(process.argv[2])
const q = url.searchParams
const base = process.argv[3] || 'https://' + q.get('r')
const agentId = q.get('a')!, agentPub = unb64u(q.get('k')!), secret = q.get('s')!
const priv = x25519.utils.randomSecretKey(), pub = x25519.getPublicKey(priv)
const deviceId = idOf(pub)
const key = deriveKey(priv, agentPub, agentId, deviceId)
const enc = new TextEncoder(), dec = new TextDecoder()

const box = seal(key, enc.encode(JSON.stringify({ secret, name: 'Test iPhone', model: 'iPhone17,1' })), 'pair-req:' + deviceId)
let r = await fetch(`${base}/v1/pair/${agentId}`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ devicePub: b64u(pub), box: b64u(box) }) })
const pj: any = await r.json()
if (r.status !== 200) { console.log('pair failed', r.status, pj); process.exit(1) }
const info = JSON.parse(dec.decode(open(key, unb64u(pj.box), 'pair-res:' + deviceId)))
console.log('paired:', info.macName, info.agentVersion)
const token = info.relayToken

async function rpc(m: string, p: string, body?: any, h: Record<string, string> = {}) {
  const id = crypto.randomUUID()
  const b = body ? enc.encode(JSON.stringify(body)) : new Uint8Array(0)
  const frame = packFrame({ id, ts: Date.now(), m, p, h: body ? { 'content-type': 'application/json', ...h } : h }, b)
  const res = await fetch(`${base}/v1/rpc`, { method: 'POST', headers: { authorization: 'Bearer ' + token }, body: seal(key, frame, 'req:' + deviceId) })
  if (res.status !== 200) return { relayStatus: res.status, body: await res.text() }
  const raw = new Uint8Array(await res.arrayBuffer())
  if (!raw.length) return { relayStatus: 200, body: '(empty = unauthorized)' }
  const { header, body: rb } = unpackFrame(open(key, raw, 'res:' + id))
  return { s: header.s, h: header.h, body: dec.decode(rb).slice(0, 400) }
}

console.log('me', await rpc('GET', '/api/me'))
const st = await rpc('GET', '/api/state')
console.log('state', st.s, st.body)
console.log('settings', await rpc('GET', '/api/settings'))
console.log('local route blocked', await rpc('GET', '/_local/status'))
console.log('dirs', (await rpc('GET', '/api/dirs')).s)
const etag = (st as any).h?.etag
if (etag) console.log('etag 304', (await rpc('GET', '/api/state', undefined, { 'if-none-match': etag })).s)
console.log('push-token', (await fetch(`${base}/v1/push-token`, { method: 'POST', headers: { authorization: 'Bearer ' + token, 'content-type': 'application/json' }, body: JSON.stringify({ token: 'ab'.repeat(32), env: 'sandbox' }) })).status)
// 重放：同一个密文再发一次应被拒
const id = crypto.randomUUID()
const frame = seal(key, packFrame({ id, ts: Date.now(), m: 'GET', p: '/api/me', h: {} }), 'req:' + deviceId)
await fetch(`${base}/v1/rpc`, { method: 'POST', headers: { authorization: 'Bearer ' + token }, body: frame })
const rep = await fetch(`${base}/v1/rpc`, { method: 'POST', headers: { authorization: 'Bearer ' + token }, body: frame })
const rr = unpackFrame(open(key, new Uint8Array(await rep.arrayBuffer()), 'res:' + id))
console.log('replay', rr.header.s)
console.log('bad token', (await fetch(`${base}/v1/rpc`, { method: 'POST', headers: { authorization: 'Bearer ' + 'x'.repeat(43) }, body: frame })).status)
if (process.env.UNPAIR) console.log('unpair', (await fetch(`${base}/v1/device`, { method: 'DELETE', headers: { authorization: 'Bearer ' + token } })).status)
console.log(JSON.stringify({ token, key: b64u(key), deviceId }))
