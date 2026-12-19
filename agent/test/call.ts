// 用已配对的凭据发一个加密请求：bun test/call.ts <creds.json> <base> <METHOD> <path> [jsonBody]
import { seal, open, packFrame, unpackFrame, unb64u } from '../src/crypto.ts'
import fs from 'node:fs'
const [credsFile, base, m, p, body] = process.argv.slice(2)
const c = JSON.parse(fs.readFileSync(credsFile, 'utf8'))
const key = unb64u(c.key), enc = new TextEncoder()
const id = crypto.randomUUID()
const b = body ? enc.encode(body) : new Uint8Array(0)
const frame = packFrame({ id, ts: Date.now(), m, p, h: body ? { 'content-type': 'application/json' } : {} }, b)
const res = await fetch(`${base}/v1/rpc`, { method: 'POST', headers: { authorization: 'Bearer ' + c.token }, body: seal(key, frame, 'req:' + c.deviceId) })
if (res.status !== 200) { console.log('relay', res.status, await res.text()); process.exit(1) }
const { header, body: rb } = unpackFrame(open(key, new Uint8Array(await res.arrayBuffer()), 'res:' + id))
console.log(header.s, new TextDecoder().decode(rb))
