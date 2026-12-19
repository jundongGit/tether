// ~/.tether/config.json：可手改，也可用 `tether config` 改
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { execFileSync } from 'node:child_process'
import { CONFIG_FILE, HOME } from './paths.js'

export interface Config {
  relay: string                 // 中转服务器主机名
  includeDefaultTmux: boolean   // 是否纳入自己 tmux 里运行 Claude Code 的会话
  projectRoots: string[]        // 手机上新建项目时可选的目录（及其一级子目录）
  claudeCommand: string         // 新建项目时在会话里执行的命令
  macName: string               // 手机上显示的 Mac 名称
}

function defaultName(): string {
  try {
    return execFileSync('/usr/sbin/scutil', ['--get', 'ComputerName'], { encoding: 'utf8' }).trim() || os.hostname()
  } catch {
    return os.hostname().replace(/\.local$/, '')
  }
}

/** 常见的代码目录里存在的那些；都没有时用家目录 */
function defaultRoots(): string[] {
  const candidates = ['Projects', 'projects', 'Developer', 'Code', 'code', 'dev', 'Dev', 'src', 'repos', 'workspace', 'Claude_Projects', 'GitHub', 'Sites']
  const found = candidates.map((c) => path.join(HOME, c)).filter((p) => {
    try { return fs.statSync(p).isDirectory() } catch { return false }
  })
  return found.length ? found : [HOME]
}

let cached: Config | null = null

export function config(): Config {
  if (cached) return cached
  let saved: Partial<Config> = {}
  try { saved = JSON.parse(fs.readFileSync(CONFIG_FILE, 'utf8')) } catch { /* 首次运行 */ }
  cached = {
    relay: process.env.TETHER_RELAY || saved.relay || 'relay.example.com',
    includeDefaultTmux: saved.includeDefaultTmux ?? true,
    projectRoots: saved.projectRoots?.length ? saved.projectRoots : defaultRoots(),
    claudeCommand: saved.claudeCommand || 'claude',
    macName: saved.macName || defaultName(),
  }
  if (!saved.projectRoots || !saved.macName) saveConfig(cached)
  return cached
}

export function saveConfig(c: Config) {
  fs.mkdirSync(path.dirname(CONFIG_FILE), { recursive: true })
  fs.writeFileSync(CONFIG_FILE, JSON.stringify(c, null, 2) + '\n', { mode: 0o600 })
  cached = c
}
