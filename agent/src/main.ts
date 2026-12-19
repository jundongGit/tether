#!/usr/bin/env bun
// tether 命令行。常驻服务（tether daemon）由 launchd 拉起，其余子命令经 ~/.tether/api.sock 与它通信。
import fs from 'node:fs'
import path from 'node:path'
import os from 'node:os'
import crypto from 'node:crypto'
import { spawnSync } from 'node:child_process'
import QRCode from 'qrcode'
import { API_SOCK, DATA_DIR, LOG_FILE, VERSION, HOME } from './paths.js'
import { config, saveConfig } from './config.js'
import { loadIdentity } from './identity.js'
import { TMUX_BIN, tmuxInstalled, tmux, ensureTmuxConf } from './tmux.js'
import { installService, uninstallService, restartService, serviceInstalled } from './service.js'
import { helper, helperInstalled, helperRunning, helperVersion, installHelperService, uninstallHelperService, helperServiceInstalled, SCREEN_APP } from './screen.js'

const zh = /^zh/i.test(process.env.LC_ALL || process.env.LC_MESSAGES || process.env.LANG || '') || Intl.DateTimeFormat().resolvedOptions().locale.startsWith('zh')
const t = (cn: string, en: string) => (zh ? cn : en)
const bold = (s: string) => (process.stdout.isTTY ? `\x1b[1m${s}\x1b[0m` : s)
const dim = (s: string) => (process.stdout.isTTY ? `\x1b[2m${s}\x1b[0m` : s)
const green = (s: string) => (process.stdout.isTTY ? `\x1b[32m${s}\x1b[0m` : s)
const red = (s: string) => (process.stdout.isTTY ? `\x1b[31m${s}\x1b[0m` : s)
const die = (m: string): never => { console.error(red('✗ ') + m); process.exit(1) }

const BIN_DIR = path.join(DATA_DIR, 'bin')
const BIN = path.join(BIN_DIR, 'tether')

async function api(method: string, p: string, body?: object): Promise<any> {
  const { local } = await import('./relay.js')
  const r = await local(method, p, { 'content-type': 'application/json' }, body ? new TextEncoder().encode(JSON.stringify(body)) : undefined)
  const text = r.body.toString('utf8')
  const data = text ? JSON.parse(text) : null
  if (r.status >= 400) throw new Error(data?.error || `HTTP ${r.status}`)
  return data
}

async function daemonStatus(): Promise<any | null> {
  if (!fs.existsSync(API_SOCK)) return null
  try { return await api('GET', '/_local/status') } catch { return null }
}

async function waitDaemon(ms = 10_000): Promise<any> {
  const end = Date.now() + ms
  while (Date.now() < end) {
    const s = await daemonStatus()
    if (s) return s
    await new Promise((r) => setTimeout(r, 300))
  }
  return null
}

function help() {
  console.log(`${bold('tether')} ${VERSION} — ${t('在 iPhone 上查看和回复 Mac 上的 Claude Code', 'Reply to Claude Code on your Mac from your iPhone')}

${bold(t('开始', 'Getting started'))}
  tether setup              ${t('安装后台服务并配对 iPhone', 'Install the background service and pair your iPhone')}
  tether new [${t('名称', 'name')}] [${t('目录', 'dir')}]   ${t('新建一个 Claude Code 会话并进入（手机上可见）', 'Start a Claude Code session your phone can see')}
  tether claude [${t('参数', 'args')}…]     ${t('在当前目录新建会话，等同 claude [参数]', 'Same as claude [args], in a session your phone can see')}

${bold(t('会话', 'Sessions'))}
  tether ls                 ${t('列出会话', 'List sessions')}
  tether attach [${t('名称', 'name')}]      ${t('进入会话', 'Attach to a session')}

${bold(t('设备', 'Devices'))}
  tether pair               ${t('显示配对二维码', 'Show a pairing QR code')}
  tether devices            ${t('列出已配对设备', 'List paired devices')}
  tether devices remove <id>

${bold(t('远程屏幕', 'Remote screen'))}
  tether screen             ${t('安装 Tether Screen 并授权（手机查看、操控 Mac 屏幕）', 'Install Tether Screen and grant permissions')}
  tether screen status | off

${bold(t('服务', 'Service'))}
  tether status | logs | restart | update | uninstall
  tether config [${t('键', 'key')}] [${t('值', 'value')}]   ${t('查看或修改设置', 'Show or change settings')}
`)
}

// ---------- setup ----------

function ensureBinaryInstalled(): string {
  // 编译后的单文件：process.execPath 就是它本身；开发时（bun run）跳过复制
  const self = process.execPath
  if (!/tether[^/]*$/.test(path.basename(self))) return self
  fs.mkdirSync(BIN_DIR, { recursive: true, mode: 0o700 })
  if (path.resolve(self) !== BIN) {
    fs.copyFileSync(self, BIN + '.new')
    fs.chmodSync(BIN + '.new', 0o755)
    fs.renameSync(BIN + '.new', BIN)
  }
  // ~/.local/bin/tether → ~/.tether/bin/tether
  const link = path.join(HOME, '.local', 'bin', 'tether')
  try {
    fs.mkdirSync(path.dirname(link), { recursive: true })
    try { fs.unlinkSync(link) } catch { /* 没有旧链接 */ }
    fs.symlinkSync(BIN, link)
  } catch { /* 不影响使用 */ }
  return BIN
}

async function setup() {
  console.log(bold(t('Tether 安装', 'Tether setup')) + '\n')
  if (os.platform() !== 'darwin') die(t('目前只支持 macOS', 'Only macOS is supported'))
  if (!tmuxInstalled()) {
    const brew = ['/opt/homebrew/bin/brew', '/usr/local/bin/brew'].find((b) => fs.existsSync(b))
    if (!brew) die(t('需要 tmux。请先安装 Homebrew（https://brew.sh），再执行 brew install tmux', 'tmux is required. Install Homebrew (https://brew.sh), then run: brew install tmux'))
    console.log(t('正在安装 tmux…', 'Installing tmux…'))
    const r = spawnSync(brew!, ['install', 'tmux'], { stdio: 'inherit' })
    if (r.status !== 0) die(t('tmux 安装失败', 'Failed to install tmux'))
  }
  const id = loadIdentity()!
  const cfg = config()
  ensureTmuxConf()
  console.log(`${green('✓')} ${t('本机 ID', 'Mac ID')}  ${id.agentId.slice(0, 8)}  ${dim(cfg.macName)}`)
  const bin = ensureBinaryInstalled()
  installService(bin)
  const st = await waitDaemon(15_000)
  if (!st) die(t(`后台服务未能启动，日志：${LOG_FILE}`, `The background service did not start. Log: ${LOG_FILE}`))
  console.log(`${green('✓')} ${t('后台服务已启动（登录后自动运行）', 'Background service running (starts at login)')}`)
  for (let i = 0; i < 20 && !(await daemonStatus())?.online; i++) await new Promise((r) => setTimeout(r, 500))
  const st2 = await daemonStatus()
  if (!st2?.online) console.log(red('!') + ' ' + t(`暂时连不上中转服务器 ${cfg.relay}，会自动重试`, `Cannot reach ${cfg.relay} yet; retrying in the background`))
  else console.log(`${green('✓')} ${t('已连接中转服务器', 'Connected to relay')}`)
  const onPath = (process.env.PATH || '').split(':').includes(path.join(HOME, '.local', 'bin'))
  if (!onPath) console.log(dim(t('提示：把 ~/.local/bin 加入 PATH 后可直接使用 tether 命令', 'Tip: add ~/.local/bin to your PATH to use the tether command')))
  console.log()
  await pair()
}

// ---------- pair ----------

async function pair() {
  const st = await daemonStatus()
  if (!st) die(t('后台服务未运行，请先执行 tether setup', 'The service is not running. Run: tether setup'))
  const before = st.devices
  const { url, expiresAt } = await api('POST', '/_local/pair')
  console.log(await QRCode.toString(url, { type: 'terminal', small: true, errorCorrectionLevel: 'L' }))
  console.log(t('用 iPhone 上的 Tether App 扫描二维码（App 里点「添加 Mac」）。', 'Scan with the Tether app on your iPhone (tap “Add Mac”).'))
  console.log(dim(t('无法扫码时，可在 App 里选择「粘贴配对码」并粘贴下面这段：', 'Or choose “Paste code” in the app and paste:')))
  console.log(dim(url) + '\n')
  if (!process.stdout.isTTY) return
  process.stdout.write(t('等待手机扫码…（Ctrl+C 退出）', 'Waiting for your phone… (Ctrl+C to quit)'))
  while (Date.now() < expiresAt) {
    await new Promise((r) => setTimeout(r, 1500))
    const s = await daemonStatus()
    if (s && s.devices > before) {
      const list = await api('GET', '/_local/devices')
      console.log('\n' + green('✓ ') + t(`已配对：${list[list.length - 1]?.name || 'iPhone'}`, `Paired: ${list[list.length - 1]?.name || 'iPhone'}`))
      console.log(dim(t('\n在终端里用 tether new 或 tether claude 开始的会话，手机上都能看到和回复。', '\nSessions started with `tether new` or `tether claude` show up on your phone.')))
      return
    }
  }
  console.log('\n' + t('配对码已过期，请重新执行 tether pair', 'The code expired. Run tether pair again.'))
}

// ---------- 会话 ----------

async function list() {
  ensureTmuxConf()
  const { sessions } = await import('./sessions.js')
  const items = await sessions(true)
  if (!items.length) return console.log(t('没有会话。用 tether new 新建一个。', 'No sessions. Start one with: tether new'))
  for (const it of items) {
    const st = it.claude ? it.claude.status || 'idle' : t('无 Claude', 'no claude')
    console.log(`${bold(it.name.padEnd(24))} ${st.padEnd(10)} ${dim(it.cwd.replace(HOME, '~'))}${it.sock === 'default' ? dim(t('  （你的 tmux）', '  (your tmux)')) : ''}`)
  }
}

function attach(name: string) {
  // 已在 tmux 里时嵌套 attach 会被拒绝，清掉 TMUX 变量（另一个 tmux 服务器，不会互相干扰）
  const env = { ...process.env }
  delete env.TMUX
  const r = spawnSync(TMUX_BIN, ['-u', '-L', 'tether', '-f', path.join(DATA_DIR, 'tmux.conf'), 'attach', '-t', '=' + name], { stdio: 'inherit', env })
  process.exit(r.status ?? 0)
}

async function uniqueName(base: string): Promise<string> {
  const clean = base.replace(/[.:\s]+/g, '-').replace(/^-+|-+$/g, '').slice(0, 30) || 'claude'
  const { stdout } = await tmux('tether', ['list-sessions', '-F', '#{session_name}']).catch(() => ({ stdout: '' }))
  const taken = new Set(String(stdout).split('\n'))
  if (!taken.has(clean)) return clean
  for (let i = 2; ; i++) if (!taken.has(`${clean}-${i}`)) return `${clean}-${i}`
}

async function newSession(nameArg?: string, dirArg?: string, command?: string) {
  if (!tmuxInstalled()) die(t('需要 tmux：brew install tmux', 'tmux is required: brew install tmux'))
  ensureTmuxConf()
  const dir = path.resolve(dirArg || process.cwd())
  if (!fs.existsSync(dir)) die(t(`目录不存在：${dir}`, `No such directory: ${dir}`))
  const name = await uniqueName(nameArg || path.basename(dir))
  await tmux('tether', ['new-session', '-d', '-s', name, '-c', dir])
  const cmd = command ?? config().claudeCommand
  if (cmd) {
    await new Promise((r) => setTimeout(r, 400))
    await tmux('tether', ['send-keys', '-t', `=${name}:`, '-l', cmd])
    await tmux('tether', ['send-keys', '-t', `=${name}:`, 'Enter'])
  }
  if (!(await daemonStatus())) console.error(dim(t('提示：后台服务未运行，手机暂时看不到这个会话。执行 tether setup 安装。', 'Note: the service is not running, so your phone cannot see this session yet. Run: tether setup')))
  if (process.stdout.isTTY) attach(name)
  else console.log(name)
}

const shellQuote = (s: string) => (/^[\w@%+=:,./-]+$/.test(s) ? s : `'${s.replace(/'/g, `'\\''`)}'`)

// ---------- 设备 ----------

async function devices(args: string[]) {
  if (!(await daemonStatus())) die(t('后台服务未运行', 'The service is not running'))
  if (args[0] === 'remove' || args[0] === 'rm') {
    if (!args[1]) die('tether devices remove <id>')
    const r = await api('DELETE', '/_local/devices/' + encodeURIComponent(args[1]))
    return console.log(green('✓ ') + t(`已移除 ${r.removed}`, `Removed ${r.removed}`))
  }
  const list: any[] = await api('GET', '/_local/devices')
  if (!list.length) return console.log(t('还没有配对设备。执行 tether pair 配对。', 'No paired devices. Run: tether pair'))
  const fmt = (ms: number) => new Date(ms).toLocaleString()
  for (const d of list) console.log(`${d.id.slice(0, 8)}  ${bold(d.name.padEnd(20))} ${dim(d.model || '')}  ${dim(t('配对于 ', 'paired ') + fmt(d.addedAt))}`)
}

// ---------- 服务 ----------

async function status() {
  const st = await daemonStatus()
  const id = loadIdentity(false)
  console.log(`tether ${VERSION}`)
  console.log(`${t('本机 ID', 'Mac ID')}     ${id ? id.agentId.slice(0, 8) : '-'}`)
  console.log(`${t('后台服务', 'Service')}   ${st ? green(t('运行中', 'running')) : serviceInstalled() ? red(t('未运行', 'not running')) : t('未安装', 'not installed')}`)
  if (st) {
    console.log(`${t('中转服务器', 'Relay')}   ${st.online ? green(t('已连接', 'connected')) : red(t('未连接', 'disconnected'))}  ${dim(st.relay)}`)
    console.log(`${t('配对设备', 'Devices')}   ${st.devices}`)
  }
  console.log(`tmux       ${tmuxInstalled() ? TMUX_BIN : red(t('未安装', 'missing'))}`)
}

async function update() {
  const arch = os.arch() === 'arm64' ? 'arm64' : 'x64'
  const r = await fetch(`https://${config().relay}/v1/agent-version`).then((x) => x.json()).catch(() => null) as any
  if (!r?.version) die(t('无法获取最新版本', 'Could not check for updates'))
  if (r.version === VERSION) {
    console.log(t(`已是最新版本 ${VERSION}`, `Already up to date (${VERSION})`))
    if (helperInstalled() && r.screen && r.screen !== helperVersion()) {
      if (await fetchScreenApp()) installHelperService()
      console.log(green('✓ ') + `Tether Screen ${helperVersion()}`)
    }
    return
  }
  console.log(t(`下载 ${r.version}…`, `Downloading ${r.version}…`))
  const bin = await fetch(`https://${config().relay}/download/tether-darwin-${arch}`).then((x) => (x.ok ? x.arrayBuffer() : null))
  if (!bin) die(t('下载失败', 'Download failed'))
  const sums = await fetch(`https://${config().relay}/download/SHA256SUMS`).then((x) => (x.ok ? x.text() : ''))
  const want = sums.split('\n').find((l) => l.endsWith(`tether-darwin-${arch}`))?.split(/\s+/)[0]
  const got = crypto.createHash('sha256').update(Buffer.from(bin!)).digest('hex')
  if (!want || want !== got) die(t('校验失败，未安装', 'Checksum mismatch; not installed'))
  fs.mkdirSync(BIN_DIR, { recursive: true })
  fs.writeFileSync(BIN + '.new', Buffer.from(bin!), { mode: 0o755 })
  fs.renameSync(BIN + '.new', BIN)
  if (serviceInstalled()) restartService()
  console.log(green('✓ ') + t(`已更新到 ${r.version}`, `Updated to ${r.version}`))
  if (helperInstalled() && r.screen && r.screen !== helperVersion()) {
    if (await fetchScreenApp()) installHelperService()
    console.log(green('✓ ') + `Tether Screen ${helperVersion()}`)
  }
}

// ---------- 远程屏幕 ----------

/** 下载并替换 App；返回替换前是否装有后台服务（替换时会先停掉，调用方据此重新装回） */
async function fetchScreenApp(): Promise<boolean> {
  const relay = config().relay
  const local = process.env.TETHER_SCREEN_ZIP
  let zip: Buffer
  if (local) {
    zip = fs.readFileSync(local)
  } else {
    console.log(t('下载 Tether Screen…', 'Downloading Tether Screen…'))
    const buf = await fetch(`https://${relay}/download/TetherScreen.zip`).then((x) => (x.ok ? x.arrayBuffer() : null)).catch(() => null)
    if (!buf) die(t('下载失败', 'Download failed'))
    zip = Buffer.from(buf!)
    const sums = await fetch(`https://${relay}/download/SHA256SUMS`).then((x) => (x.ok ? x.text() : '')).catch(() => '')
    const want = sums.split('\n').find((l) => l.endsWith('TetherScreen.zip'))?.split(/\s+/)[0]
    const got = crypto.createHash('sha256').update(zip).digest('hex')
    if (!want || want !== got) die(t('校验失败，未安装', 'Checksum mismatch; not installed'))
  }
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'tether-screen-'))
  try {
    fs.writeFileSync(path.join(tmp, 'a.zip'), zip)
    const r = spawnSync('/usr/bin/ditto', ['-x', '-k', path.join(tmp, 'a.zip'), tmp], { stdio: 'ignore' })
    const app = path.join(tmp, 'Tether Screen.app')
    if (r.status !== 0 || !fs.existsSync(app)) die(t('解压失败', 'Could not unpack'))
    const v = spawnSync('/usr/bin/codesign', ['--verify', '--deep', '--strict', app], { stdio: 'ignore' })
    if (v.status !== 0) die(t('签名校验失败，未安装', 'Signature check failed; not installed'))
    fs.mkdirSync(path.dirname(SCREEN_APP), { recursive: true })
    const hadService = helperServiceInstalled()
    if (hadService) uninstallHelperService()
    fs.rmSync(SCREEN_APP, { recursive: true, force: true })
    fs.renameSync(app, SCREEN_APP)
    return hadService
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true })
  }
}

async function screenState(): Promise<any | null> {
  try { return await helper('GET', '/status', undefined, 4000) } catch { return null }
}

async function screen(args: string[]) {
  const sub = args[0] || 'setup'
  if (sub === 'off') {
    uninstallHelperService()
    return console.log(green('✓ ') + t('已停用远程屏幕（Tether Screen 不再随登录启动）', 'Remote screen disabled'))
  }
  if (sub === 'status') {
    const st = helperRunning() ? await screenState() : null
    console.log(`Tether Screen  ${helperInstalled() ? helperVersion() || '' : t('未安装', 'not installed')}  ${st ? green(t('运行中', 'running')) : helperInstalled() ? red(t('未运行', 'not running')) : ''}`)
    if (st) {
      console.log(`${t('屏幕录制', 'Screen Recording')}  ${st.screenRecording ? green(t('已授权', 'granted')) : red(t('未授权', 'not granted'))}`)
      console.log(`${t('辅助功能', 'Accessibility')}    ${st.accessibility ? green(t('已授权', 'granted')) : red(t('未授权', 'not granted'))}`)
      console.log(`${t('当前连接', 'Sessions')}    ${(st.sessions || []).length}`)
    }
    return
  }
  if (os.platform() !== 'darwin') die(t('目前只支持 macOS', 'Only macOS is supported'))
  console.log(bold(t('远程屏幕', 'Remote screen')) + '\n')
  const latest = process.env.TETHER_SCREEN_ZIP ? null
    : ((await fetch(`https://${config().relay}/v1/agent-version`).then((x) => x.json()).catch(() => null)) as any)?.screen
  if (!helperInstalled() || process.env.TETHER_SCREEN_ZIP || (latest && latest !== helperVersion())) await fetchScreenApp()
  console.log(`${green('✓')} Tether Screen ${helperVersion() || ''}  ${dim(SCREEN_APP)}`)
  installHelperService()
  let st: any = null
  for (let i = 0; i < 40 && !(st = await screenState()); i++) await new Promise((r) => setTimeout(r, 250))
  if (!st) die(t('Tether Screen 未能启动', 'Tether Screen did not start'))
  console.log(`${green('✓')} ${t('已设为登录后自动运行', 'Runs at login')}`)
  if (st.screenRecording && st.accessibility) return console.log(`${green('✓')} ${t('权限已就绪，可在 iPhone 上打开 Tether Screen', 'Permissions ready. Open Tether Screen on your iPhone')}`)

  await helper('POST', '/setup').catch(() => {})
  console.log(t('请在弹出的窗口中授予「屏幕录制」与「辅助功能」权限', 'Grant Screen Recording and Accessibility in the window that opened'))
  let shown = { s: false, a: false }
  const end = Date.now() + 5 * 60_000
  while (Date.now() < end) {
    st = await screenState()
    if (st?.accessibility && !shown.a) { shown.a = true; console.log(`${green('✓')} ${t('辅助功能', 'Accessibility')}`) }
    if (st?.screenRecording && !shown.s) { shown.s = true; console.log(`${green('✓')} ${t('屏幕录制', 'Screen Recording')}`) }
    if (shown.s && shown.a) return console.log(`${green('✓')} ${t('权限已就绪，可在 iPhone 上打开 Tether Screen', 'Permissions ready. Open Tether Screen on your iPhone')}`)
    await new Promise((r) => setTimeout(r, 1000))
  }
  console.log(dim(t('稍后可执行 tether screen 重新打开授权窗口', 'Run tether screen again to reopen the permission window')))
}

async function uninstall(args: string[]) {
  const keep = args.includes('--keep-data')
  if (!keep && (await daemonStatus())) {
    await api('POST', '/_local/forget').catch(() => {})
    await new Promise((r) => setTimeout(r, 800))   // 等通知发出去
  }
  uninstallService()
  uninstallHelperService()
  fs.rmSync(SCREEN_APP, { recursive: true, force: true })
  const link = path.join(HOME, '.local', 'bin', 'tether')
  try { if (fs.readlinkSync(link) === BIN) fs.unlinkSync(link) } catch { /* 没有 */ }
  if (keep) return console.log(green('✓ ') + t('已卸载服务，数据保留在 ~/.tether', 'Service removed; data kept in ~/.tether'))
  fs.rmSync(DATA_DIR, { recursive: true, force: true })
  console.log(green('✓ ') + t('已卸载，并删除了 ~/.tether（密钥、配对记录、上传的文件）', 'Uninstalled and removed ~/.tether (keys, pairings, uploads)'))
  console.log(dim(t('Tether 创建的 tmux 会话仍在运行，可用 tmux -L tether kill-server 关闭', 'Sessions started by Tether keep running; stop them with: tmux -L tether kill-server')))
}

function configCmd(args: string[]) {
  const c = config() as any
  if (!args.length) return console.log(JSON.stringify(c, null, 2))
  const [k, ...rest] = args
  if (!(k in c)) die(t(`没有这个设置：${k}`, `Unknown setting: ${k}`))
  if (!rest.length) return console.log(JSON.stringify(c[k]))
  const v = rest.join(' ')
  if (typeof c[k] === 'boolean') c[k] = /^(1|true|yes|on)$/i.test(v)
  else if (Array.isArray(c[k])) c[k] = rest.map((x) => path.resolve(x.replace(/^~(?=$|\/)/, HOME)))
  else c[k] = v
  saveConfig(c)
  if (serviceInstalled()) restartService()
  console.log(green('✓ ') + `${k} = ${JSON.stringify(c[k])}`)
}

// ---------- 入口 ----------

const [cmd, ...args] = process.argv.slice(2)
try {
  switch (cmd) {
    case undefined: case 'help': case '-h': case '--help': help(); break
    case '-v': case '--version': case 'version': console.log(VERSION); break
    case 'daemon': await (await import('./daemon.js')).runDaemon(); break
    case 'setup': case 'install': await setup(); break
    case 'pair': await pair(); break
    case 'new': await newSession(args[0], args[1]); break
    case 'claude': await newSession(undefined, undefined, [config().claudeCommand, ...args.map(shellQuote)].join(' ')); break
    case 'ls': case 'list': await list(); break
    case 'attach': case 'a': {
      if (args[0]) attach(args[0])
      const { sessions } = await import('./sessions.js')
      const mine = (await sessions(true)).filter((x) => x.sock === 'tether')
      if (!mine.length) die(t('没有会话', 'No sessions'))
      attach(mine.sort((a, b) => b.createdAt - a.createdAt)[0].name)
      break
    }
    case 'devices': await devices(args); break
    case 'status': await status(); break
    case 'logs': spawnSync('/usr/bin/tail', ['-n', '100', '-f', LOG_FILE], { stdio: 'inherit' }); break
    case 'restart': restartService(); console.log(green('✓')); break
    case 'update': await update(); break
    case 'uninstall': await uninstall(args); break
    case 'config': configCmd(args); break
    case 'screen': await screen(args); break
    default: help(); process.exit(1)
  }
} catch (e: any) {
  die(e.message)
}
