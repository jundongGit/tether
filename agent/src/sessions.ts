// 「项目」= 一个 tmux 会话。手机上能看到的：
//   · tether 服务器里的全部会话（`tether new`、手机新建的）
//   · 用户默认 tmux 里正在运行 Claude Code 的会话（设置里可关）
//
// 每个会话里找到运行 Claude Code 的那个 pane：pane 的进程树里，
// 有 ~/.claude/sessions/<pid>.json 的进程就是 claude，json 里的 sessionId 指向会话记录。
import { execFile } from 'node:child_process'
import { promisify } from 'node:util'
import fs from 'node:fs/promises'
import path from 'node:path'
import os from 'node:os'
import { tmux, type Sock, type PaneRef } from './tmux.js'
import type { ClaudeRef } from './transcript.js'
import { config } from './config.js'

const run = promisify(execFile)
const CLAUDE_SESSIONS = path.join(os.homedir(), '.claude', 'sessions')

export interface Item {
  ref: string          // t3 / d7：服务器 + tmux 会话 id，手机端用它指代项目
  key: string          // tether:名称，按它存已读、置顶等偏好（会话 id 在 tmux 重启后会变）
  sock: Sock
  name: string         // tmux 会话名 = 手机上显示的项目名
  pane: PaneRef        // 发消息、读屏的目标
  cwd: string
  createdAt: number
  claude: ClaudeRef | null
}

interface PaneRow { sid: string; name: string; pane: string; pid: number; active: boolean; cwd: string; created: number }

async function panes(sock: Sock): Promise<PaneRow[]> {
  try {
    const { stdout } = await tmux(sock, ['list-panes', '-a', '-F',
      '#{session_id}\t#{session_name}\t#{pane_id}\t#{pane_pid}\t#{&&:#{window_active},#{pane_active}}\t#{pane_current_path}\t#{session_created}'], { timeout: 5000 })
    return stdout.split('\n').filter(Boolean).map((l) => {
      const [sid, name, pane, pid, active, cwd, created] = l.split('\t')
      return { sid, name, pane, pid: Number(pid), active: active === '1', cwd, created: Number(created) * 1000 }
    })
  } catch {
    return []   // 该 tmux 服务器没在运行
  }
}

async function processTree(): Promise<Map<number, number[]>> {
  const { stdout } = await run('/bin/ps', ['-A', '-o', 'pid=,ppid='], { timeout: 5000 })
  const children = new Map<number, number[]>()
  for (const l of stdout.split('\n')) {
    const [pid, ppid] = l.trim().split(/\s+/).map(Number)
    if (!pid) continue
    if (!children.has(ppid)) children.set(ppid, [])
    children.get(ppid)!.push(pid)
  }
  return children
}

async function claudeIn(root: number, children: Map<number, number[]>): Promise<any | null> {
  let best: any = null
  const stack = [root]
  while (stack.length) {
    const pid = stack.pop()!
    stack.push(...(children.get(pid) || []))
    try {
      const d = JSON.parse(await fs.readFile(path.join(CLAUDE_SESSIONS, pid + '.json'), 'utf8'))
      if (d.sessionId && (!best || (d.updatedAt || 0) > (best.updatedAt || 0))) best = d
    } catch { /* 不是 claude 进程 */ }
  }
  return best
}

async function build(): Promise<Item[]> {
  const socks: Sock[] = config().includeDefaultTmux ? ['tether', 'default'] : ['tether']
  const [tree, ...lists] = await Promise.all([processTree(), ...socks.map(panes)])
  const items: Item[] = []
  for (let i = 0; i < socks.length; i++) {
    const sock = socks[i]
    const bySession = new Map<string, PaneRow[]>()
    for (const r of lists[i]) {
      if (!bySession.has(r.sid)) bySession.set(r.sid, [])
      bySession.get(r.sid)!.push(r)
    }
    for (const [sid, rows] of bySession) {
      let pick: PaneRow | null = null
      let claude: any = null
      for (const r of rows) {
        const d = await claudeIn(r.pid, tree)
        if (d && (!claude || (d.updatedAt || 0) > (claude.updatedAt || 0))) { claude = d; pick = r }
      }
      // 用户自己的 tmux 只纳入跑着 Claude Code 的会话
      if (sock === 'default' && !claude) continue
      pick ||= rows.find((r) => r.active) || rows[0]
      items.push({
        ref: (sock === 'tether' ? 't' : 'd') + sid.replace(/^\$/, ''),
        key: `${sock}:${pick.name}`,
        sock,
        name: pick.name,
        pane: { sock, pane: pick.pane },
        cwd: pick.cwd,
        createdAt: pick.created,
        claude: claude ? { sessionId: claude.sessionId, status: claude.status || '', since: claude.statusUpdatedAt || claude.updatedAt || 0 } : null,
      })
    }
  }
  return items
}

// 列表、对话页、推送监视都要用：1.5 秒内共用同一份结果，并发请求共用同一次查询
let cache: { at: number; value: Item[] } | null = null
let inflight: Promise<Item[]> | null = null

export function sessions(force = false): Promise<Item[]> {
  if (!force && cache && Date.now() - cache.at < 1500) return Promise.resolve(cache.value)
  if (!inflight) {
    inflight = build()
      .then((value) => { cache = { at: Date.now(), value }; return value })
      .finally(() => { inflight = null })
  }
  return inflight
}

export async function itemByRef(ref: string): Promise<Item | undefined> {
  return (await sessions()).find((x) => x.ref === ref)
}

export const REF = /^[td]\d{1,6}$/
