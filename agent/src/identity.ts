// 本机身份（Ed25519 签名 + X25519 静态密钥）与已配对设备。文件权限 600。
import fs from 'node:fs'
import path from 'node:path'
import { DATA_DIR, IDENTITY_FILE, DEVICES_FILE } from './paths.js'
import { newEd25519, newX25519, b64u, unb64u, idOf, ed25519Pub, x25519Pub } from './crypto.js'

export interface Identity {
  agentId: string
  signPriv: Uint8Array
  signPub: Uint8Array
  boxPriv: Uint8Array
  boxPub: Uint8Array
}

let identity: Identity | null = null

export function loadIdentity(create = true): Identity | null {
  if (identity) return identity
  try {
    const j = JSON.parse(fs.readFileSync(IDENTITY_FILE, 'utf8'))
    const signPriv = unb64u(j.signPriv), boxPriv = unb64u(j.boxPriv)
    const signPub = ed25519Pub(signPriv)
    identity = { agentId: idOf(signPub), signPriv, signPub, boxPriv, boxPub: x25519Pub(boxPriv) }
    return identity
  } catch (e: any) {
    if (e.code !== 'ENOENT' || !create) return null
  }
  const s = newEd25519(), b = newX25519()
  fs.mkdirSync(DATA_DIR, { recursive: true, mode: 0o700 })
  fs.writeFileSync(IDENTITY_FILE, JSON.stringify({ signPriv: b64u(s.priv), boxPriv: b64u(b.priv), createdAt: Date.now() }), { mode: 0o600 })
  identity = { agentId: idOf(s.pub), signPriv: s.priv, signPub: s.pub, boxPriv: b.priv, boxPub: b.pub }
  return identity
}

export interface Device {
  id: string
  pub: string          // X25519 公钥 b64url
  key: string          // 会话密钥 b64url
  name: string         // iPhone 名称
  model: string
  addedAt: number
  seenAt: number
  notify: 'all' | 'phone' | 'off'   // 推送范围：全部任务 / 仅手机发起的任务 / 不推
}

let devices: Device[] | null = null

export function listDevices(): Device[] {
  if (devices) return devices
  try { devices = JSON.parse(fs.readFileSync(DEVICES_FILE, 'utf8')) } catch { devices = [] }
  return devices!
}

export function saveDevices(list: Device[]) {
  fs.mkdirSync(path.dirname(DEVICES_FILE), { recursive: true, mode: 0o700 })
  const tmp = DEVICES_FILE + '.tmp'
  fs.writeFileSync(tmp, JSON.stringify(list, null, 2), { mode: 0o600 })
  fs.renameSync(tmp, DEVICES_FILE)
  devices = list
}

/** 其它进程（CLI）改了文件后让常驻服务重新读 */
export function reloadDevices() { devices = null }

export const deviceById = (id: string) => listDevices().find((d) => d.id === id)
export const deviceKey = (d: Device) => unb64u(d.key)
