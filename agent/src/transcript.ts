// 从 Claude Code 自己的会话记录（~/.claude/projects/*/<sessionId>.jsonl）还原「对话」，代替抓屏幕文字。
// 哪个 tmux pane 对应哪个 sessionId 由 sessions.ts 负责。

import { execFile } from 'node:child_process'
import { promisify } from 'node:util'
import fs from 'node:fs/promises'
import { existsSync, statSync } from 'node:fs'
import path from 'node:path'
import os from 'node:os'
import crypto from 'node:crypto'
import { readPrompt, type Prompt, type FullQuestion } from './prompt.js'
import type { PaneRef } from './tmux.js'
import { DATA_DIR } from './paths.js'
import { knownModels } from './models.js'

const run = promisify(execFile)
const CLAUDE_DIR = path.join(os.homedir(), '.claude')

export interface ChatMessage {
  role: 'user' | 'assistant'
  text: string
  at: number
  images?: string[]   // 消息里的图片，文件名；取图走 GET /api/images/:name
  files?: SharedFile[] // Claude 发来的其它文件（文档、表格、压缩包等）；取文件走 GET /api/files/:id
}

export interface SharedFile {
  id: string
  name: string
  size: number
}

export interface Chat {
  messages: ChatMessage[]
  status: string   // claude 自报的 idle / busy / waiting …
  prompt: Prompt | null   // 停在确认框时的内容（权限确认、选择题）
  activity: string | null // 干活时正在执行的最后一个工具，如「Bash: npm test」
  hasMore: boolean        // 更早的消息还有没有（分页用）
  model: string | null    // 当前模型的显示名，如「Opus 5.5」；读不到时为 null
  models: string[]        // 可切换的模型
}

/** 一个 pane 里运行的 Claude Code 会话 */
export interface ClaudeRef { sessionId: string; status: string; since: number }

/** claude-opus-5-5 → Opus 5.5；claude-haiku-4-5-20251001 → Haiku 4.5 */
export function modelName(id: string): string | null {
  const m = /^claude-([a-z]+)-(\d+)(?:-(\d{1,2}))?(?:-\d{8})?(?:\[1m\])?$/.exec(id)
  if (!m) return null
  return m[1][0].toUpperCase() + m[1].slice(1) + ' ' + m[2] + (m[3] ? '.' + m[3] : '')
}
const SET_MODEL = /<local-command-stdout>Set model to `?([^`<]+?)`?(?: and saved| for this session|<)/

const transcriptCache = new Map<string, string>()

async function findTranscript(sessionId: string): Promise<string | null> {
  const hit = transcriptCache.get(sessionId)
  if (hit) return hit
  const dirs = await fs.readdir(path.join(CLAUDE_DIR, 'projects'))
  for (const d of dirs) {
    const f = path.join(CLAUDE_DIR, 'projects', d, sessionId + '.jsonl')
    try {
      await fs.access(f)
      transcriptCache.set(sessionId, f)
      return f
    } catch { /* 不在这个目录 */ }
  }
  return null
}

// 系统注入的「用户消息」：斜杠命令回显、命令输出、提醒、后台任务通知等，不是人说的话
const NOT_HUMAN = /^\s*<(command-|local-command|system-reminder|task-notification|bash-|user-memory|ide_)/
const MAX_LINE = 400_000   // api-request-blob 这类整包请求动辄几 MB，直接跳过不解析
const MAX_IMAGE_LINE = 40 << 20

// Claude Code 把粘贴进输入框的文本包在 <pasted_content id="…">…</pasted_content id="…"> 里（App 发长文本走的就是粘贴），
// 标签本身不是用户写的内容
const PASTED_TAG = /<\/?pasted_content(?:\s+id="[^"]*")?\s*>\n?/g

function userText(content: any): string {
  let text: string
  if (typeof content === 'string') text = content
  else if (!Array.isArray(content)) return ''
  else if (content.some((c) => c.type === 'tool_result')) return ''
  else text = content.filter((c) => c.type === 'text').map((c) => c.text).join('\n')
  return text.includes('pasted_content') ? text.replace(PASTED_TAG, '').trim() : text
}

// 会话记录里图片是 base64 内嵌的。解析时落盘成文件（按内容取名，同一张只写一次），
// 消息里只带文件名，App 按需取图，不随每次轮询重传几 MB。
export const IMAGE_DIR = path.join(DATA_DIR, 'images')
const IMAGE_TYPES: Record<string, string> = { 'image/png': 'png', 'image/jpeg': 'jpg', 'image/gif': 'gif', 'image/webp': 'webp' }
export const IMAGE_NAME = /^[0-9a-f]{24}\.(png|jpg|gif|webp)$/
// 每次轮询都会重新解析同一批行：按「长度 + 首尾片段」记住算过的文件名，不必每次对几 MB 求哈希
const nameMemo = new Map<string, string>()
const writes = new Map<string, Promise<void>>()

function imageName(mediaType: string, data: string): string | null {
  const ext = IMAGE_TYPES[mediaType]
  if (!ext || !data) return null
  const memo = `${data.length}:${data.slice(0, 64)}:${data.slice(-64)}`
  let name = nameMemo.get(memo)
  if (!name) {
    name = crypto.createHash('sha256').update(data).digest('hex').slice(0, 24) + '.' + ext
    if (nameMemo.size > 2000) nameMemo.clear()
    nameMemo.set(memo, name)
  }
  if (!writes.has(name)) {
    const file = path.join(IMAGE_DIR, name)
    writes.set(name, fs.access(file).catch(async () => {
      await fs.mkdir(IMAGE_DIR, { recursive: true })
      await fs.writeFile(file + '.tmp', Buffer.from(data, 'base64'))
      await fs.rename(file + '.tmp', file)
    }).catch((e) => {
      writes.delete(name!)
      console.error('[images] 写入失败:', e.message)
    }))
  }
  return name
}

/** 等某张图落盘完成（刚解析出来、还没写完时就来取的情况） */
export async function imageReady(name: string): Promise<void> {
  await writes.get(name)
}

function userImages(content: any): string[] {
  if (!Array.isArray(content)) return []
  return content
    .filter((c) => c.type === 'image' && c.source?.type === 'base64')
    .map((c) => imageName(c.source.media_type, c.source.data))
    .filter((n): n is string => Boolean(n))
}

// Claude 发给用户的图片是本机文件路径（SendUserFile 或回复里的 ![](路径)），多在会话临时目录里，
// 过后会被清掉。第一次解析到时复制进 IMAGE_DIR；文件名取「路径 + 消息时间」，
// 同一路径重新生成后再发一次，算另一张图。
const FILE_IMAGE_EXT: Record<string, string> = { '.png': 'png', '.jpg': 'jpg', '.jpeg': 'jpg', '.gif': 'gif', '.webp': 'webp' }
const MAX_FILE_IMAGE = 20 << 20
const MD_IMAGE = /!\[[^\]]*\]\((\/[^)\n]+?\.(?:png|jpe?g|gif|webp))\)/gi

function fileImage(file: string, at: number): string | null {
  const ext = FILE_IMAGE_EXT[path.extname(file).toLowerCase()]
  if (!ext || !path.isAbsolute(file)) return null
  const name = crypto.createHash('sha256').update(`${file}:${at}`).digest('hex').slice(0, 24) + '.' + ext
  const dest = path.join(IMAGE_DIR, name)
  if (writes.has(name)) return name
  if (existsSync(dest)) {
    writes.set(name, Promise.resolve())
    return name
  }
  try {
    const st = statSync(file)
    if (!st.isFile() || st.size > MAX_FILE_IMAGE) return null
  } catch {
    return null   // 原文件已不在，也没复制过
  }
  writes.set(name, (async () => {
    await fs.mkdir(IMAGE_DIR, { recursive: true })
    await fs.copyFile(file, dest + '.tmp')
    await fs.rename(dest + '.tmp', dest)
  })().catch((e) => {
    writes.delete(name)
    console.error('[images] 复制失败:', e.message)
  }))
  return name
}

// 图片以外的文件（docx / pdf / xlsx / zip…）同样复制出来：FILE_DIR/<id>/<原文件名>，
// 保留原名，手机上预览、转发邮件时看到的就是原来的文件名
export const FILE_DIR = path.join(DATA_DIR, 'files')
// 手机上传的文件（非图片）存这里；用户消息里出现这个目录下的路径时，从正文拿掉、改为文件卡片
export const USER_UPLOAD_FILE_DIR = path.join(DATA_DIR, 'uploads', 'files')
const USER_FILE_RE = new RegExp(USER_UPLOAD_FILE_DIR.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + '/\\S+', 'g')

/** 用户消息里的上传文件路径 → 文件卡片；返回去掉路径后的正文 */
function userFiles(text: string, at: number): { text: string; files: SharedFile[] } {
  const files: SharedFile[] = []
  const rest = text.replace(USER_FILE_RE, (f) => {
    const sf = sharedFile(f, at)
    if (!sf) return f
    files.push(sf)
    return ''
  })
  return { text: files.length ? rest.trim() : text, files }
}
export const FILE_ID = /^[0-9a-f]{24}$/
const MAX_SHARED_FILE = 100 << 20
const fileWrites = new Map<string, Promise<void>>()
const COPY_TIMEOUT = 30_000
const fileSources = new Map<string, { file: string; dest: string }>()   // 复制失败后下载时按原路径重试

function copyShared(id: string, file: string, dest: string): Promise<void> {
  const p = existsSync(dest) ? Promise.resolve() : (async () => {
    await fs.mkdir(path.dirname(dest), { recursive: true })
    // 用独立的 cp 进程复制并限时：系统偶尔把打开源文件挂住且永不返回，
    // 在本进程里复制会占死文件线程，下载请求也跟着一直不返回（App 一直转圈）
    await run('/bin/cp', [file, dest + '.tmp'], { timeout: COPY_TIMEOUT, killSignal: 'SIGKILL' })
    await fs.rename(dest + '.tmp', dest)
  })().catch((e) => {
    fileWrites.delete(id)
    console.error('[files] 复制失败:', e.message)
  })
  fileWrites.set(id, p)
  return p
}

function sharedFile(file: string, at: number): SharedFile | null {
  if (!path.isAbsolute(file)) return null
  const id = crypto.createHash('sha256').update(`${file}:${at}`).digest('hex').slice(0, 24)
  const name = path.basename(file)
  const dest = path.join(FILE_DIR, id, name)
  let size: number
  try {
    size = statSync(existsSync(dest) ? dest : file).size
    if (!existsSync(dest) && (!statSync(file).isFile() || size > MAX_SHARED_FILE)) return null
  } catch {
    return null   // 原文件已不在，也没复制过
  }
  fileSources.set(id, { file, dest })
  if (!fileWrites.has(id)) copyShared(id, file, dest)
  return { id, name, size }
}

/** 某个文件的本机路径；还在复制时等它写完。找不到返回 null */
export async function sharedFilePath(id: string): Promise<string | null> {
  const src = fileSources.get(id)
  const w = fileWrites.get(id) ?? (src && !existsSync(src.dest) ? copyShared(id, src.file, src.dest) : undefined)
  if (w) await Promise.race([w, new Promise((r) => setTimeout(r, COPY_TIMEOUT + 5_000))])
  const names = await fs.readdir(path.join(FILE_DIR, id)).catch(() => [] as string[])
  const name = names.find((n) => !n.endsWith('.tmp'))
  return name ? path.join(FILE_DIR, id, name) : null
}

/** 问题与选项；answers 为作答结果（问题原文 → 所选 label，多选以「, 」连接），已选项加粗并标「已选」 */
function askText(input: any, answers?: Record<string, string>, notes?: Record<string, { notes?: string }>): string {
  const qs = Array.isArray(input?.questions) ? input.questions : []
  return qs
    .map((q: any) => {
      const ans = answers?.[q.question]
      const labels: string[] = (q.options || []).map((o: any) => String(o.label))
      const picked = ans == null ? [] : labels.filter((l) => ans === l || ans.split(', ').includes(l))
      const opts = labels.map((l, i) => (picked.includes(l) ? `${i + 1}. **${l}**（已选）` : `${i + 1}. ${l}`)).join('\n')
      let text = `${q.question}\n${opts}`
      // 选了「其他」自行输入时，答案不在选项里
      if (ans && !picked.length) text += `\n\n**已选：**${ans}`
      const note = notes?.[q.question]?.notes
      if (note) text += `\n\n**备注：**${note}`
      return text
    })
    .join('\n\n')
}

const short = (s: unknown, n = 80) => String(s ?? '').replace(/\s+/g, ' ').trim().slice(0, n)
const base = (p: unknown) => path.basename(String(p ?? ''))

/** 工具调用 → 一行说明，显示在「正在处理」下面 */
function describeTool(name: string, input: any): string {
  switch (name) {
    case 'Bash': return 'Bash: ' + short(input?.description || input?.command)
    case 'Read': return '读取 ' + base(input?.file_path)
    case 'Edit': case 'MultiEdit': return '修改 ' + base(input?.file_path)
    case 'Write': return '写入 ' + base(input?.file_path)
    case 'Grep': return '搜索 ' + short(input?.pattern, 60)
    case 'Glob': return '查找文件 ' + short(input?.pattern, 60)
    case 'WebFetch': return '读取网页 ' + short(input?.url, 60)
    case 'WebSearch': return '搜索网页 ' + short(input?.query, 60)
    case 'Task': case 'Agent': return '子任务: ' + short(input?.description)
    case 'TodoWrite': return '更新任务清单'
    default: return name.replace(/^mcp__[^_]+__/, '')
  }
}

/**
 * 把一段 jsonl 行还原成对话：用户原话 + Claude 的每一段文字回复（与官方 App 一致，不只留每轮最后一段）。
 * Claude 干活期间用户插话不会写成 user 行，而是 attachment（queued_command），要单独认出来。
 */
function toMessages(lines: string[]): { messages: ChatMessage[]; activity: string | null; model: string | null } {
  const out: ChatMessage[] = []
  let model: string | null = null      // 最后一次回复用的模型，或之后 /model 切换到的模型
  let activity: string | null = null   // 本轮最后一次工具调用；之后又出了正文就清空
  const asks = new Map<string, { msg: ChatMessage; input: any }>()   // AskUserQuestion 调用 id → 对应消息
  let pending: ChatMessage | null = null   // 本轮 Claude 最新的一段话，轮次结束时才落定
  let shared = new Map<string, string>()   // 本轮 Claude 发出的图片：路径 → 文件名，挂到本轮最后一段话上
  let sharedFiles = new Map<string, SharedFile>()   // 本轮发出的其它文件
  let sharedAt = 0
  const queued = new Set<string>()   // 已按插话显示过的原文
  const share = (file: unknown, at: number) => {
    const f = String(file ?? '')
    if (shared.has(f)) return true
    const name = fileImage(f, at)
    if (!name) return false
    shared.set(f, name)
    sharedAt = at
    return true
  }
  const sendFile = (file: unknown, at: number) => {
    const f = String(file ?? '')
    if (share(f, at) || sharedFiles.has(f)) return
    const sf = sharedFile(f, at)
    if (!sf) return
    sharedFiles.set(f, sf)
    sharedAt = at
  }
  const flush = () => {
    if (shared.size || sharedFiles.size) {
      pending ??= { role: 'assistant', text: '', at: sharedAt }
      if (shared.size) pending.images = [...shared.values()]
      if (sharedFiles.size) pending.files = [...sharedFiles.values()]
    }
    if (pending) out.push(pending)
    pending = null
    shared = new Map()
    sharedFiles = new Map()
  }
  for (const l of lines) {
    // 超长行只放过带图片的消息（图片以 base64 内嵌，一张就几 MB），其余照旧跳过
    if (!l || (l.length > MAX_LINE && !(l.length < MAX_IMAGE_LINE && l.includes('"type":"image"')))) continue
    let d: any
    try {
      d = JSON.parse(l)
    } catch {
      continue
    }
    if (d.type === 'attachment' && d.attachment?.type === 'queued_command' && d.attachment.origin?.kind === 'human') {
      const p = d.attachment.prompt
      const text = userText(p).trim()
      if (!text || NOT_HUMAN.test(text)) continue
      const images = userImages(p)
      const atQ = Math.max(Date.parse(d.timestamp || 0) || 0, out.length ? out[out.length - 1].at : 0)
      const uf = userFiles(text.replace(/\[Image #\d+\]\s*/g, images.length ? '' : '[图片] ').trim(), atQ)
      const shown = uf.text
      flush()
      // 插话行写进记录时，Claude 可能已经写出了下一段（时间戳更晚）。按记录顺序显示，时间不早于上一条
      const at = Math.max(Date.parse(d.timestamp || 0) || 0, out.length ? out[out.length - 1].at : 0)
      out.push({ role: 'user', text: shown, at, ...(images.length ? { images } : {}), ...(uf.files.length ? { files: uf.files } : {}) })
      queued.add(text)
      continue
    }
    if (d.type !== 'user' && d.type !== 'assistant') continue
    if (d.type === 'assistant' && !d.isSidechain && typeof d.message?.model === 'string') {
      model = modelName(d.message.model) ?? model
    } else if (d.type === 'user' && typeof d.message?.content === 'string') {
      const sm = SET_MODEL.exec(d.message.content)
      if (sm) model = sm[1].replace(/\s*\(.*\)$/, '').trim()
    }
    if (d.isMeta || d.isCompactSummary || d.isSidechain) continue
    const at = d.timestamp ? Date.parse(d.timestamp) : 0
    const content = d.message?.content
    if (d.type === 'user') {
      // 问题作答后，把所选结果标到对应的提问消息上
      const ans = d.toolUseResult?.answers
      if (ans && Array.isArray(content)) {
        for (const c of content) {
          const ask = c?.type === 'tool_result' ? asks.get(c.tool_use_id) : undefined
          if (ask) ask.msg.text = askText(ask.input, ans, d.toolUseResult.annotations)
        }
      }
      const text = userText(content).trim()
      if (!text || NOT_HUMAN.test(text)) continue
      // 插话若之后又作为正常一轮送达，不重复显示
      if (queued.delete(text)) continue
      flush()
      activity = null
      const images = userImages(content)
      // 图片拿得到时去掉 [Image #1] 占位符；拿不到（整行超长被跳过等）时仍显示「[图片]」
      const uf = userFiles(text.replace(/\[Image #\d+\]\s*/g, images.length ? '' : '[图片] ').trim(), at)
      out.push({ role: 'user', text: uf.text, at, ...(images.length ? { images } : {}), ...(uf.files.length ? { files: uf.files } : {}) })
    } else if (Array.isArray(content)) {
      for (const c of content) {
        if (c.type === 'text' && c.text?.trim()) {
          // 图片能取到的 ![](路径) 从正文里拿掉，改为显示图片
          const text = c.text.replace(MD_IMAGE, (m: string, f: string) => (share(f, at) ? '' : m)).trim()
          if (text) {
            if (pending) out.push(pending)
            pending = { role: 'assistant', text, at }
          }
          activity = null
        } else if (c.type === 'tool_use' && c.name === 'SendUserFile') {
          for (const f of Array.isArray(c.input?.files) ? c.input.files : []) sendFile(f, at)
        } else if (c.type === 'tool_use' && c.name === 'AskUserQuestion') {
          if (pending) out.push(pending)
          pending = { role: 'assistant', text: askText(c.input), at }
          if (c.id) asks.set(c.id, { msg: pending, input: c.input })
        } else if (c.type === 'tool_use' && c.name) {
          activity = describeTool(c.name, c.input)
        }
      }
    }
  }
  flush()
  return { messages: out, activity, model }
}

/** 从文件尾部往前读，直到 enough 满足或读到文件头；atStart = 已读到文件头 */
async function readTail(
  file: string,
  enough: (m: ChatMessage[]) => boolean,
): Promise<{ messages: ChatMessage[]; activity: string | null; model: string | null; atStart: boolean }> {
  const fh = await fs.open(file, 'r')
  try {
    const { size } = await fh.stat()
    let bytes = 2 << 20
    for (;;) {
      const start = Math.max(0, size - bytes)
      const buf = Buffer.alloc(size - start)
      await fh.read(buf, 0, buf.length, start)
      const lines = buf.toString('utf8').split('\n')
      if (start > 0) lines.shift()   // 第一行多半被截断
      const r = toMessages(lines)
      if (enough(r.messages) || start === 0 || bytes >= 64 << 20) return { ...r, atStart: start === 0 }
      bytes *= 4
    }
  } finally {
    await fh.close()
  }
}

/**
 * 最近 want 条消息；带 before（毫秒时间戳）时取比它更早的 want 条，用于往上翻历史。
 * 多读一条用来判断 hasMore。
 */
export async function readChat(s: ClaudeRef, pane: PaneRef, want = 30, before?: number): Promise<Chat | null> {
  const file = await findTranscript(s.sessionId)
  if (!file) return null
  const older = (m: ChatMessage[]) => (before ? m.filter((x) => x.at < before) : m)
  const [tail, prompt] = await Promise.all([
    readTail(file, (m) => older(m).length > want),
    before ? Promise.resolve(null) : readPrompt(pane, s.status),
  ])
  if (prompt?.kind === 'question') prompt.full = (await fullQuestion(file, prompt).catch(() => null)) || undefined
  if (prompt?.tabs) {
    // 题目页按原文定位；末尾的确认页（Submit answers）是最后一个标签；都认不出时为 0，两个方向都放行
    const review = prompt.options.some((o) => /^Submit answers$/i.test(o.label))
    prompt.nav = { index: prompt.full?.index ?? (review ? prompt.tabs : 0), total: prompt.tabs }
  }
  const pool = older(tail.messages)
  return {
    messages: pool.slice(-want),
    status: s.status,
    prompt,
    activity: s.status === 'busy' ? tail.activity : null,
    hasMore: pool.length > want,
    model: tail.model,
    models: await knownModels(),
  }
}

/** 正在执行的工具（实时活动用），按文件 mtime+size 缓存 */
const activityCache = new Map<string, { key: string; value: string | null }>()
export async function activityOf(sessionId: string): Promise<string | null> {
  const file = await findTranscript(sessionId)
  if (!file) return null
  const st = await fs.stat(file)
  const key = st.mtimeMs + ':' + st.size
  const hit = activityCache.get(file)
  if (hit && hit.key === key) return hit.value
  const { activity } = await readTail(file, (m) => m.some((x) => x.role === 'user'))
  activityCache.set(file, { key, value: activity })
  return activity
}

// 列表页要的两样：最后一条消息（预览）+ 我最后一次说话的时间（判断球在谁那边）。
// 按文件 mtime+size 缓存，没变的会话不重读（30 秒轮询一次，24 个项目）
export interface Brief {
  last: ChatMessage | null
  lastUserAt: number
  replyAts: number[]   // 最后一条用户消息之后 Claude 每条回复的时间，算未读条数用
}
const briefCache = new Map<string, { key: string; brief: Brief }>()

export async function briefOf(sessionId: string): Promise<Brief | null> {
  const file = await findTranscript(sessionId)
  if (!file) return null
  const st = await fs.stat(file)
  const key = st.mtimeMs + ':' + st.size
  const hit = briefCache.get(file)
  if (hit && hit.key === key) return hit.brief
  // 往前读到出现一条用户消息为止（上限见 readTail）
  const { messages: msgs } = await readTail(file, (m) => m.some((x) => x.role === 'user'))
  const users = msgs.filter((x) => x.role === 'user')
  const lastUserAt = users.length ? users[users.length - 1].at : 0
  const replyAts = msgs.filter((x) => x.role === 'assistant' && x.at > lastUserAt).map((x) => x.at)
  const brief = { last: msgs[msgs.length - 1] || null, lastUserAt, replyAts }
  briefCache.set(file, { key, brief })
  return brief
}




/**
 * 选择题的原文。读屏只能拿到终端渲染后的文字：窄屏下说明被截成一行加「…」，题目带边框字符。
 * AskUserQuestion 的工具调用在用户作答前就已写进会话记录，取最后一个还没有结果的那次调用，
 * 再按屏幕上的选项标题判断当前显示的是第几题（多题时终端一次只显示一题）。
 */
const TAIL_BYTES = 512 * 1024
export async function fullQuestion(file: string, pr: Prompt): Promise<FullQuestion | null> {
  const fh = await fs.open(file, 'r')
  let text: string
  try {
    const { size } = await fh.stat()
    const len = Math.min(size, TAIL_BYTES)
    const buf = Buffer.alloc(len)
    await fh.read(buf, 0, len, size - len)
    text = buf.toString('utf8')
  } finally {
    await fh.close()
  }
  type Q = { question: string; header?: string; multiSelect?: boolean; options: { label: string; description?: string }[] }
  let pending: { id: string; questions: Q[] } | null = null
  for (const line of text.split('\n')) {
    if (!line.includes('AskUserQuestion') && !(pending && line.includes(pending.id))) continue
    let d: any
    try { d = JSON.parse(line) } catch { continue }   // 首行可能被截断
    const content = d?.message?.content
    if (!Array.isArray(content)) continue
    for (const b of content) {
      if (b?.type === 'tool_use' && b.name === 'AskUserQuestion' && Array.isArray(b.input?.questions)) {
        pending = { id: b.id, questions: b.input.questions }
      } else if (b?.type === 'tool_result' && pending && b.tool_use_id === pending.id) {
        pending = null
      }
    }
  }
  if (!pending) return null

  // 屏幕上的标题可能被截断（带「…」）或带复选框前缀，按前缀比对
  const norm = (t: string) => t.replace(/^[☐☑]\s*/, '').replace(/…$/, '').trim()
  const shown = pr.options.filter((o) => o.n > 0).map((o) => norm(o.label))
  let best = -1, bestScore = 0
  pending.questions.forEach((q, i) => {
    const score = shown.filter((s) => s && q.options.some((o) => o.label === s || o.label.startsWith(s))).length
    if (score > bestScore) { best = i; bestScore = score }
  })
  if (best < 0 || bestScore < Math.min(2, shown.length)) return null
  const q = pending.questions[best]
  return {
    index: best + 1,
    total: pending.questions.length,
    header: q.header || '',
    question: q.question,
    multiSelect: Boolean(q.multiSelect),
    options: q.options.map((o, i) => ({ n: i + 1, label: o.label, description: o.description || '' })),
  }
}
