// tmux 调用的唯一入口。两个 tmux 服务器：
//   tether  —— 本程序自己的（tmux -L tether），`tether new` 与手机上新建的会话都在这里
//   default —— 用户自己平时用的 tmux（默认 socket），只纳入其中正在运行 Claude Code 的会话
import { execFile, execFileSync } from 'node:child_process'
import { promisify } from 'node:util'
import fs from 'node:fs'
import { TMUX_CONF } from './paths.js'

const run = promisify(execFile)
export type Sock = 'tether' | 'default'
export interface PaneRef { sock: Sock; pane: string }

function resolveTmux(): string {
  for (const p of ['/opt/homebrew/bin/tmux', '/usr/local/bin/tmux', '/usr/bin/tmux']) if (fs.existsSync(p)) return p
  try {
    return execFileSync('/bin/sh', ['-lc', 'command -v tmux'], { encoding: 'utf8' }).trim() || 'tmux'
  } catch {
    return 'tmux'
  }
}
export const TMUX_BIN = resolveTmux()
export const tmuxInstalled = () => TMUX_BIN !== 'tmux' || fs.existsSync(TMUX_BIN)

const sockArgs = (s: Sock) => (s === 'tether' ? ['-L', 'tether', '-f', TMUX_CONF] : [])

/** -u：launchd 环境没有 UTF-8 locale，不加的话中文会话名和 tab 分隔符都会变成 _ */
export function tmux(s: Sock, args: string[], opts: { timeout?: number; maxBuffer?: number } = {}) {
  return run(TMUX_BIN, ['-u', ...sockArgs(s), ...args], { timeout: opts.timeout ?? 8000, maxBuffer: opts.maxBuffer ?? 8 << 20 })
}

export function loadBuffer(s: Sock, name: string, text: string): Promise<void> {
  return new Promise((resolve, reject) => {
    const p = execFile(TMUX_BIN, [...sockArgs(s), 'load-buffer', '-b', name, '-'], (e) => (e ? reject(e) : resolve()))
    p.stdin!.end(text)
  })
}

/** 本程序的 tmux 服务器所用配置：鼠标、历史、焦点事件（Claude Code 需要）。只影响 -L tether */
export const TMUX_CONF_TEXT = `# Tether 专用 tmux 配置（只被 tmux -L tether 加载，不影响你自己的 tmux）
set -g mouse on
set -g history-limit 50000
set -g escape-time 10
set -g focus-events on
set -g default-terminal "xterm-256color"
set -ga terminal-overrides ",xterm-256color:Tc"
set -as terminal-features ',xterm*:hyperlinks'
set -g set-clipboard on
set -g window-size latest
setw -g aggressive-resize on
set -g base-index 1
setw -g pane-base-index 1
set -g status-position bottom
set -g status-style "bg=colour236,fg=colour250"
set -g status-left "#[bg=colour31,fg=colour255,bold] tether #[default] "
set -g status-left-length 20
set -g status-right "#[fg=colour245]#S "
setw -g window-status-format ""
setw -g window-status-current-format ""
`

export function ensureTmuxConf() {
  try {
    if (fs.readFileSync(TMUX_CONF, 'utf8') === TMUX_CONF_TEXT) return
  } catch { /* 还没有 */ }
  fs.writeFileSync(TMUX_CONF, TMUX_CONF_TEXT)
}
