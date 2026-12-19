// 列表偏好：已读位置、置顶、手动标为未读、新建时间。按项目 key（tether:名称）存在 ~/.tether/prefs.json。
import fs from 'node:fs'
import path from 'node:path'
import { DATA_DIR } from './paths.js'

const FILE = path.join(DATA_DIR, 'prefs.json')

export interface Prefs {
  read: Record<string, number>       // 最后一次在手机上打开该对话的时间
  pinned: Record<string, number>
  unread: Record<string, true>
  created: Record<string, number>    // 手机上新建、还没说过话的项目（排在最前）
}

let prefs: Prefs | null = null

export function getPrefs(): Prefs {
  if (prefs) return prefs
  try {
    const j = JSON.parse(fs.readFileSync(FILE, 'utf8'))
    prefs = { read: j.read || {}, pinned: j.pinned || {}, unread: j.unread || {}, created: j.created || {} }
  } catch {
    prefs = { read: {}, pinned: {}, unread: {}, created: {} }
  }
  return prefs
}

let timer: NodeJS.Timeout | null = null
/** 合并写盘：列表每次刷新都可能改动，不必每次都落盘 */
export function savePrefs(now = false) {
  const write = () => {
    timer = null
    fs.mkdirSync(DATA_DIR, { recursive: true, mode: 0o700 })
    fs.writeFileSync(FILE + '.tmp', JSON.stringify(getPrefs()))
    fs.renameSync(FILE + '.tmp', FILE)
  }
  if (now) {
    if (timer) clearTimeout(timer)
    return write()
  }
  if (!timer) timer = setTimeout(write, 1000)
}

/** 项目改名：各项记录跟着迁 */
export function renameKey(from: string, to: string) {
  const p = getPrefs()
  for (const m of [p.read, p.pinned, p.unread, p.created] as Record<string, any>[]) {
    if (from in m) {
      m[to] = m[from]
      delete m[from]
    }
  }
  savePrefs(true)
}

/**
 * 去掉已不存在的项目的记录。置顶不清：自己 tmux 里的会话在 Claude 退出时会暂时从列表消失，
 * 重新启动后应保持置顶
 */
export function prune(keys: Set<string>) {
  const p = getPrefs()
  let changed = false
  for (const m of [p.read, p.unread, p.created] as Record<string, any>[]) {
    for (const k of Object.keys(m)) {
      if (!keys.has(k)) {
        delete m[k]
        changed = true
      }
    }
  }
  if (changed) savePrefs()
}
