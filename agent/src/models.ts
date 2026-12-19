// 手机上可切换的模型。名称以 Claude Code /model 菜单里显示的为准：
// 每次打开菜单都把看到的选项记下来，下次手机上显示的就是这份；还没打开过时用默认列表。
import fs from 'node:fs/promises'
import path from 'node:path'
import { DATA_DIR } from './paths.js'

const FILE = path.join(DATA_DIR, 'models.json')
const DEFAULT = ['Opus', 'Sonnet', 'Haiku']
let cache: string[] | null = null

export async function knownModels(): Promise<string[]> {
  if (cache) return cache
  try {
    const list = JSON.parse(await fs.readFile(FILE, 'utf8'))
    if (Array.isArray(list) && list.length && list.every((x) => typeof x === 'string')) return (cache = list)
  } catch { /* 用默认 */ }
  return DEFAULT
}

/** 菜单里的「Default (recommended)」这类条目不是具体模型，不记 */
export async function rememberModels(labels: string[]) {
  const list = labels.filter((l) => l && !/^default\b/i.test(l)).slice(0, 12)
  if (!list.length || JSON.stringify(list) === JSON.stringify(cache)) return
  cache = list
  await fs.writeFile(FILE, JSON.stringify(list)).catch(() => {})
}
