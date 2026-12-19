// 远程屏幕：Mac 上的 Tether Screen 助手负责采集画面与注入操作，这里只做两件事：
// ① 把手机经加密通道发来的 offer/answer 转给助手（只信本机 127.0.0.1 + screen.json 里的令牌）；
// ② 安装、启停助手（独立的登录项，屏幕录制与辅助功能权限归它所有）。
import fs from 'node:fs'
import path from 'node:path'
import http from 'node:http'
import { execFileSync } from 'node:child_process'
import { DATA_DIR, HOME } from './paths.js'
import { reloadAgent } from './service.js'

export const SCREEN_LABEL = 'com.example.tether.screen'
export const SCREEN_APP = path.join(HOME, 'Applications', 'Tether Screen.app')
export const SCREEN_BIN = path.join(SCREEN_APP, 'Contents', 'MacOS', 'TetherScreen')
export const SCREEN_PLIST = path.join(HOME, 'Library', 'LaunchAgents', `${SCREEN_LABEL}.plist`)
const INFO = path.join(DATA_DIR, 'screen.json')

const uid = () => process.getuid?.() ?? Number(execFileSync('/usr/bin/id', ['-u'], { encoding: 'utf8' }).trim())

export class HelperError extends Error {
  constructor(public status: number, message: string, public code?: string) { super(message) }
}

function info(): { port: number; token: string; pid: number; version: string } | null {
  try {
    const j = JSON.parse(fs.readFileSync(INFO, 'utf8'))
    if (typeof j.port !== 'number' || typeof j.token !== 'string') return null
    try { process.kill(j.pid, 0) } catch { return null }   // 助手已退出，文件是旧的
    return j
  } catch {
    return null
  }
}

export function helper(method: string, p: string, body?: object, timeoutMs = 20_000): Promise<any> {
  const i = info()
  if (!i) {
    const installed = fs.existsSync(SCREEN_BIN)
    return Promise.reject(new HelperError(503, installed ? 'Tether Screen 未运行' : 'Mac 未安装 Tether Screen', installed ? 'helper-stopped' : 'helper-missing'))
  }
  const data = body ? Buffer.from(JSON.stringify(body)) : Buffer.alloc(0)
  return new Promise((resolve, reject) => {
    const req = http.request({
      host: '127.0.0.1', port: i.port, method, path: p,
      headers: { 'x-tether-token': i.token, 'content-type': 'application/json', 'content-length': data.length },
    }, (res) => {
      const chunks: Buffer[] = []
      res.on('data', (c) => chunks.push(c))
      res.on('end', () => {
        let j: any = null
        try { j = JSON.parse(Buffer.concat(chunks).toString('utf8') || 'null') } catch { /* 非 JSON */ }
        if ((res.statusCode || 500) >= 400) return reject(new HelperError(res.statusCode || 500, j?.error || `HTTP ${res.statusCode}`, j?.code))
        resolve(j)
      })
    })
    req.setTimeout(timeoutMs, () => req.destroy(new HelperError(504, 'Tether Screen 未响应')))
    req.on('error', (e) => reject(e instanceof HelperError ? e : new HelperError(503, 'Tether Screen 未运行', 'helper-stopped')))
    req.end(data)
  })
}

export const helperRunning = () => info() !== null
export const helperInstalled = () => fs.existsSync(SCREEN_BIN)
export const helperVersion = (): string | null => {
  try {
    const plist = fs.readFileSync(path.join(SCREEN_APP, 'Contents', 'Info.plist'), 'utf8')
    return /<key>CFBundleShortVersionString<\/key>\s*<string>([^<]+)<\/string>/.exec(plist)?.[1] || null
  } catch {
    return null
  }
}

const esc = (s: string) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')

/** 登录项：图形会话内运行，退出后自动拉起（授权屏幕录制后需要重启一次） */
export function installHelperService() {
  const plist = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${SCREEN_LABEL}</string>
  <key>ProgramArguments</key><array><string>${esc(SCREEN_BIN)}</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>5</integer>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
  <key>EnvironmentVariables</key>
  <dict>
    <key>TETHER_SCREEN_AGENT</key><string>1</string>
    <key>TETHER_HOME</key><string>${esc(DATA_DIR)}</string>
  </dict>
</dict>
</plist>
`
  fs.mkdirSync(path.dirname(SCREEN_PLIST), { recursive: true })
  fs.writeFileSync(SCREEN_PLIST, plist)
  reloadAgent(SCREEN_LABEL, SCREEN_PLIST)
}

export function uninstallHelperService() {
  try { execFileSync('/bin/launchctl', ['bootout', `gui/${uid()}/${SCREEN_LABEL}`], { stdio: 'ignore' }) } catch { /* 没在运行 */ }
  try { fs.unlinkSync(SCREEN_PLIST) } catch { /* 没有 */ }
}

export function restartHelper() {
  execFileSync('/bin/launchctl', ['kickstart', '-k', `gui/${uid()}/${SCREEN_LABEL}`])
}

export const helperServiceInstalled = () => fs.existsSync(SCREEN_PLIST)
