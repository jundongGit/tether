// launchd 常驻服务：登录后自动运行、崩溃自动拉起
import fs from 'node:fs'
import path from 'node:path'
import { execFileSync } from 'node:child_process'
import { HOME, LOG_FILE, DATA_DIR } from './paths.js'

export const LABEL = 'com.example.tether'
export const PLIST = path.join(HOME, 'Library', 'LaunchAgents', `${LABEL}.plist`)
const uid = () => process.getuid?.() ?? Number(execFileSync('/usr/bin/id', ['-u'], { encoding: 'utf8' }).trim())
const domain = () => `gui/${uid()}`

/** 用户登录 shell 里的 PATH：launchd 环境只有系统目录，tmux 里起的 shell 再补全，但 tmux 本身要先找得到 */
function userPath(): string {
  const base = ['/opt/homebrew/bin', '/usr/local/bin', '/usr/bin', '/bin', '/usr/sbin', '/sbin', path.join(HOME, '.local', 'bin')]
  try {
    const shell = process.env.SHELL || '/bin/zsh'
    const p = execFileSync(shell, ['-lic', 'printf %s "$PATH"'], { encoding: 'utf8', timeout: 5000, stdio: ['ignore', 'pipe', 'ignore'] }).trim()
    if (p) return [...new Set([...p.split(':'), ...base])].join(':')
  } catch { /* 用默认 */ }
  return base.join(':')
}

/** 服务当前是否已加载到 launchd */
function loaded(target: string): boolean {
  try { execFileSync('/bin/launchctl', ['print', target], { stdio: 'ignore' }); return true } catch { return false }
}

const sleep = (ms: number) => Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms)

/**
 * 重新加载 LaunchAgent。bootout 在服务真正卸载完之前就返回，紧接着 bootstrap 会撞上
 * 尚未卸干净的旧实例并报 "5: Input/output error"（服务已在运行时重装必现）。
 * 所以卸载后等服务从 launchd 消失再加载，加载失败再重试几次
 */
export function reloadAgent(label: string, plist: string) {
  const target = `${domain()}/${label}`
  try { execFileSync('/bin/launchctl', ['bootout', target], { stdio: 'ignore' }) } catch { /* 原本没装 */ }
  for (let i = 0; i < 50 && loaded(target); i++) sleep(100)
  let last: unknown
  for (let i = 0; i < 5; i++) {
    try { execFileSync('/bin/launchctl', ['bootstrap', domain(), plist], { stdio: 'pipe' }); return } catch (e) { last = e }
    if (loaded(target)) return
    sleep(500)
  }
  throw last
}

const esc = (s: string) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')

export function installService(bin: string, extraEnv: Record<string, string> = {}) {
  const env: Record<string, string> = { PATH: userPath(), LANG: 'en_US.UTF-8', HOME, ...extraEnv }
  const plist = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${LABEL}</string>
  <key>ProgramArguments</key><array><string>${esc(bin)}</string><string>daemon</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ProcessType</key><string>Interactive</string>
  <key>WorkingDirectory</key><string>${esc(DATA_DIR)}</string>
  <key>StandardOutPath</key><string>${esc(LOG_FILE)}</string>
  <key>StandardErrorPath</key><string>${esc(LOG_FILE)}</string>
  <key>EnvironmentVariables</key>
  <dict>
${Object.entries(env).map(([k, v]) => `    <key>${esc(k)}</key><string>${esc(v)}</string>`).join('\n')}
  </dict>
</dict>
</plist>
`
  fs.mkdirSync(path.dirname(PLIST), { recursive: true })
  fs.mkdirSync(DATA_DIR, { recursive: true, mode: 0o700 })
  fs.writeFileSync(PLIST, plist)
  reloadAgent(LABEL, PLIST)
}

export function uninstallService() {
  try { execFileSync('/bin/launchctl', ['bootout', `${domain()}/${LABEL}`], { stdio: 'ignore' }) } catch { /* 没在运行 */ }
  try { fs.unlinkSync(PLIST) } catch { /* 没有 */ }
}

export function restartService() {
  execFileSync('/bin/launchctl', ['kickstart', '-k', `${domain()}/${LABEL}`])
}

export const serviceInstalled = () => fs.existsSync(PLIST)
