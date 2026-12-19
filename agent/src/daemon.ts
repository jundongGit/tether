// 常驻服务：本机 API（unix socket）+ Relay 长连接 + 推送监视
import fs from 'node:fs'
import express from 'express'
import { API_SOCK, DATA_DIR, LOG_FILE, VERSION } from './paths.js'
import { loadIdentity, listDevices, saveDevices, reloadDevices } from './identity.js'
import { config } from './config.js'
import { ensureTmuxConf } from './tmux.js'
import { startRelay, relayOnline, sendControl } from './relay.js'
import { startWatcher } from './watch.js'
import { openPairing, pairingState } from './pairing.js'
import { log } from './log.js'

export async function runDaemon() {
  fs.mkdirSync(DATA_DIR, { recursive: true, mode: 0o700 })
  // 日志超过 10 MB 时截断（launchd 只追加，不轮转）
  try { if (fs.statSync(LOG_FILE).size > 10 << 20) fs.truncateSync(LOG_FILE, 0) } catch { /* 没有日志 */ }
  const id = loadIdentity()!
  config()
  ensureTmuxConf()
  const demo = Boolean(process.env.TETHER_DEMO_SECRET)
  const app = demo ? (await import('./demo.js')).demoApp : (await import('./server.js')).app

  const local = express.Router()
  local.use(express.json())
  local.get('/status', (_req, res) => res.json({
    agentId: id.agentId, version: VERSION, relay: config().relay, online: relayOnline(),
    devices: listDevices().length, pairing: pairingState(), macName: config().macName,
  }))
  local.post('/pair', (_req, res) => res.json(openPairing()))
  local.get('/devices', (_req, res) => {
    reloadDevices()
    res.json(listDevices().map(({ id, name, model, addedAt, seenAt, notify }) => ({ id, name, model, addedAt, seenAt, notify })))
  })
  local.delete('/devices/:id', (req, res) => {
    const list = listDevices()
    const keep = list.filter((d) => !d.id.startsWith(req.params.id))
    if (keep.length === list.length) return res.status(404).json({ error: '设备不存在' })
    if (list.length - keep.length > 1) return res.status(400).json({ error: '前缀匹配到多台设备，请写完整 ID' })
    const gone = list.find((d) => !keep.includes(d))!
    saveDevices(keep)
    sendControl({ t: 'device.remove', deviceId: gone.id })
    res.json({ removed: gone.name })
  })
  // 卸载前通知 Relay 删掉本机的全部设备记录
  local.post('/forget', (_req, res) => {
    for (const d of listDevices()) sendControl({ t: 'device.remove', deviceId: d.id })
    saveDevices([])
    res.status(204).end()
  })
  local.post('/reload', (_req, res) => { reloadDevices(); res.status(204).end() })

  const root = express()
  root.use('/_local', local)
  root.use(app)

  try { fs.unlinkSync(API_SOCK) } catch { /* 上次正常退出 */ }
  await new Promise<void>((resolve, reject) => {
    const srv = root.listen(API_SOCK, () => resolve())
    srv.on('error', reject)
  })
  fs.chmodSync(API_SOCK, 0o600)
  log.info(`tether ${VERSION} 启动（agent ${id.agentId}${demo ? '，演示模式' : ''}）`)

  startRelay()
  if (!demo) startWatcher((m) => sendControl({ t: 'push', ...m }))
  if (demo) {
    const { url } = openPairing()
    // 部署时把链接写到中转服务器的数据目录，App 的「体验演示」从 /v1/demo 取
    if (process.env.TETHER_DEMO_PAIR_FILE) fs.writeFileSync(process.env.TETHER_DEMO_PAIR_FILE, url + '\n')
    log.info('[demo] 演示模式已开启')
  }

  for (const sig of ['SIGTERM', 'SIGINT'] as const) {
    process.on(sig, () => {
      try { fs.unlinkSync(API_SOCK) } catch { /* 已删 */ }
      process.exit(0)
    })
  }
}
