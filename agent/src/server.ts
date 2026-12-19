// 本机 API：只监听 ~/.tether/api.sock（权限 600）。手机的请求由 relay.ts 解密后转到这里；
// CLI（tether pair / devices）走同一个 socket 的 /_local/*。接口形状与 mac-remote 保持一致，App 界面可复用。
import express from 'express'
import fs from 'node:fs/promises'
import path from 'node:path'
import { execFile } from 'node:child_process'
import { promisify } from 'node:util'
import { z } from 'zod'
import { DATA_DIR, HOME } from './paths.js'
import { sessions, itemByRef, REF, type Item } from './sessions.js'
import { readChat, briefOf, IMAGE_DIR, IMAGE_NAME, imageReady, FILE_ID, sharedFilePath, USER_UPLOAD_FILE_DIR } from './transcript.js'
import { ATTENTION, SUBMIT_CHOICE, readPrompt, paste, pressKey, typeText, capture, type Prompt } from './prompt.js'
import { getPrefs, savePrefs, renameKey, prune } from './prefs.js'
import { knownModels, rememberModels } from './models.js'
import { tmux } from './tmux.js'
import { config } from './config.js'
import { deviceById, listDevices, saveDevices } from './identity.js'
import { markPhoneReply } from './watch.js'
import { log } from './log.js'
import { helper, HelperError, helperInstalled, helperRunning, helperVersion } from './screen.js'

const run = promisify(execFile)
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms))

export const app = express()
app.disable('x-powered-by')
app.use(express.json({ limit: '256kb' }))

const UPLOAD_DIR = path.join(DATA_DIR, 'uploads')
const UPLOAD_FILE_DIR = USER_UPLOAD_FILE_DIR
const MAX_UPLOAD_FILE_MB = 95
const IMAGE_EXT: Record<string, string> = { 'image/jpeg': 'jpg', 'image/png': 'png', 'image/heic': 'heic', 'image/webp': 'webp', 'image/gif': 'gif' }

// ---------- 列表 ----------

/** 计算一个项目在列表里的样子：最后一条消息、未读条数、是否在等我 */
async function view(it: Item) {
  const p = getPrefs()
  const brief = it.claude ? await briefOf(it.claude.sessionId).catch(() => null) : null
  const last = brief?.last || null
  const status = it.claude?.status || ''
  const lastUserAt = brief?.lastUserAt || 0
  const bornAt = p.created[it.key] || 0
  // 手机上刚建、还没说过话：Claude 停在空提示符，本来就在等我开口
  const isNew = Boolean(bornAt) && !lastUserAt && !last
  if (bornAt && !isNew) {
    delete p.created[it.key]
    savePrefs()
  }
  // 第一次见到的项目视为已读，否则装上那一刻所有老对话都是未读
  if (p.read[it.key] === undefined) {
    p.read[it.key] = last?.at || Date.now()
    savePrefs()
  }
  const readAt = p.read[it.key]
  const unreadAt = last?.role === 'assistant' && last.at > readAt ? last.at : 0
  const waitingSince = ATTENTION.has(status) ? it.claude!.since || Date.now()
    : status === 'busy' ? 0 : isNew ? bornAt : unreadAt
  const unread = (brief?.replyAts || []).filter((t) => t > readAt).length
  const previewText = last ? (last.text || (last.images?.length ? '[图片]' : last.files?.length ? '[文件] ' + last.files.map((f) => f.name).join(' ') : '')) : ''
  return {
    id: it.ref,
    ref: it.ref,
    title: it.name,
    cwd: it.cwd,
    source: it.sock,
    hasClaude: Boolean(it.claude),
    status,
    waitingSince,
    isNew,
    unread,
    pinnedAt: p.pinned[it.key] || 0,
    markedUnread: Boolean(p.unread[it.key]),
    preview: last ? { role: last.role, text: previewText.replace(/\s+/g, ' ').slice(0, 120), at: last.at } : null,
    activeAt: Math.max(lastUserAt, last?.at || 0, it.createdAt),
    lastSubmittedAt: lastUserAt,
  }
}

const byWaiting = (a: any, b: any) => {
  if (Boolean(b.waitingSince) !== Boolean(a.waitingSince)) return b.waitingSince ? 1 : -1
  return (b.waitingSince || b.activeAt) - (a.waitingSince || a.activeAt)
}

app.get('/api/me', (_req, res) => {
  const name = config().macName
  res.json({ owner: true, username: 'owner', name, ownerName: name })
})

app.get('/api/state', async (_req, res) => {
  try {
    const list = await sessions()
    prune(new Set(list.map((x) => x.key)))
    const items = await Promise.all(list.map(view))
    res.json({ items: items.sort(byWaiting), now: Date.now() })
  } catch (e: any) {
    log.error('[state] ' + e.message)
    res.status(500).json({ error: '读取会话失败' })
  }
})

async function found(ref: unknown, res: express.Response): Promise<Item | null> {
  if (typeof ref !== 'string' || !REF.test(ref)) {
    res.status(400).json({ error: '参数错误' })
    return null
  }
  const it = await itemByRef(ref)
  if (!it) res.status(404).json({ error: '项目不存在' })
  return it || null
}

// ---------- 对话 ----------

/** 屏幕最后 N 行（去掉末尾空行） */
function excerpt(screen: string, lines = 14): string {
  const rows = screen.replace(/\s+$/, '').split('\n')
  return rows.slice(-lines).join('\n')
}

app.get('/api/screen', async (req, res) => {
  const it = await found(req.query.ref, res)
  if (!it) return
  try {
    res.json({ excerpt: excerpt(await capture(it.pane)) })
  } catch (e: any) {
    log.error('[screen] ' + e.message)
    res.status(500).json({ error: '读取屏幕失败' })
  }
})

app.get('/api/chat', async (req, res) => {
  const it = await found(req.query.ref, res)
  if (!it) return
  try {
    if (!it.claude) return res.json(null)
    const before = Number(req.query.before) || undefined
    res.json(await readChat(it.claude, it.pane, 50, before))
  } catch (e: any) {
    log.error('[chat] ' + e.message)
    res.status(500).json({ error: '读取对话失败' })
  }
})

app.get('/api/images/:name', async (req, res) => {
  const name = req.params.name
  if (!IMAGE_NAME.test(name)) return res.status(400).json({ error: '参数错误' })
  await imageReady(name)
  res.sendFile(path.join(IMAGE_DIR, name), { dotfiles: 'allow', headers: { 'Cache-Control': 'private, max-age=31536000, immutable' } }, (e) => {
    if (e && !res.headersSent) res.status(404).json({ error: '图片不存在' })
  })
})

app.get('/api/files/:id', async (req, res) => {
  const id = req.params.id
  if (!FILE_ID.test(id)) return res.status(400).json({ error: '参数错误' })
  const file = await sharedFilePath(id)
  if (!file) return res.status(404).json({ error: '文件不存在' })
  res.setHeader('Content-Disposition', `attachment; filename*=UTF-8''${encodeURIComponent(path.basename(file))}`)
  res.sendFile(file, { dotfiles: 'allow', headers: { 'Cache-Control': 'private, max-age=31536000, immutable' } }, (e) => {
    if (e && !res.headersSent) res.status(404).json({ error: '文件不存在' })
  })
})

// ---------- 已读 / 未读 / 置顶 ----------

app.post('/api/read', async (req, res) => {
  const it = await found(req.body?.ref, res)
  if (!it) return
  const p = getPrefs()
  p.read[it.key] = Date.now()
  delete p.unread[it.key]
  savePrefs()
  res.status(204).end()
})

app.post('/api/unread', async (req, res) => {
  const it = await found(req.body?.ref, res)
  if (!it) return
  getPrefs().unread[it.key] = true
  savePrefs()
  res.status(204).end()
})

app.post('/api/pin', async (req, res) => {
  const it = await found(req.body?.ref, res)
  if (!it) return
  if (typeof req.body.pinned !== 'boolean') return res.status(400).json({ error: '参数错误' })
  const p = getPrefs()
  if (req.body.pinned) p.pinned[it.key] = Date.now()
  else delete p.pinned[it.key]
  savePrefs()
  res.status(204).end()
})

// ---------- 上传 ----------

app.post('/api/uploads', express.raw({ type: Object.keys(IMAGE_EXT), limit: '15mb' }), async (req, res) => {
  const ext = IMAGE_EXT[String(req.headers['content-type'] || '').split(';')[0].trim()]
  if (!ext || !Buffer.isBuffer(req.body) || !req.body.length) return res.status(400).json({ error: '仅支持 JPEG / PNG / HEIC / WebP / GIF 图片' })
  try {
    const dir = path.join(UPLOAD_DIR, new Date().toISOString().slice(0, 10))
    await fs.mkdir(dir, { recursive: true, mode: 0o700 })
    const file = path.join(dir, `${Date.now()}-${Math.random().toString(36).slice(2, 8)}.${ext}`)
    await fs.writeFile(file, req.body, { mode: 0o600 })
    res.status(201).json({ path: file })
  } catch (e: any) {
    log.error('[upload] ' + e.message)
    res.status(500).json({ error: '保存图片失败' })
  }
})

function safeFileName(raw: string): string {
  const base = raw.split(/[\\/]/).pop() || ''
  return base.replace(/[\u0000-\u001f\u007f"'`$]/g, '').replace(/\s+/g, '_').replace(/^\.+/, '').slice(0, 120)
}

app.post('/api/uploads/file', express.raw({ type: () => true, limit: `${MAX_UPLOAD_FILE_MB}mb` }), async (req, res) => {
  const name = safeFileName(String(req.query.name || ''))
  if (!name || !Buffer.isBuffer(req.body) || !req.body.length) return res.status(400).json({ error: '文件为空或文件名无效' })
  try {
    const dir = path.join(UPLOAD_FILE_DIR, new Date().toISOString().slice(0, 10), `${Date.now()}-${Math.random().toString(36).slice(2, 8)}`)
    await fs.mkdir(dir, { recursive: true, mode: 0o700 })
    const file = path.join(dir, name)
    await fs.writeFile(file, req.body, { mode: 0o600 })
    res.status(201).json({ path: file })
  } catch (e: any) {
    log.error('[upload-file] ' + e.message)
    res.status(500).json({ error: '保存文件失败' })
  }
})

// 只接受本服务存下的文件 / 图片，防止借这个口子让 Claude 读任意文件
const uploadFilePath = z.string().max(400).refine((p) => {
  const r = path.resolve(p)
  return r === p && r.startsWith(UPLOAD_FILE_DIR + path.sep) && !/\s/.test(p)
}, '文件路径无效')
const uploadPath = z.string().refine((p) => path.resolve(p).startsWith(UPLOAD_DIR + path.sep) && /^[\w./-]+$/.test(p), '图片路径无效')

// ---------- 回复 ----------

const replyBody = z.object({
  ref: z.string().regex(REF),
  text: z.string().max(20000, '消息过长（上限 20000 字）').optional(),
  images: z.array(uploadPath).max(6).optional(),
  files: z.array(uploadFilePath).max(6).optional(),
  key: z.enum(['Enter', 'Escape', 'Up', 'Down', 'Left', 'Right']).optional(),
  choice: z.number().int().min(0).max(9).optional(),
  reject: z.literal(true).optional(),
  requestId: z.string().uuid().optional(),
})

// requestId → 发送结果。回执丢失后 App 用同一 ID 重试，命中这里直接回成功，不会把消息敲两遍
const replyResults = new Map<string, { at: number; done: Promise<void> }>()
function pruneReplies() {
  const cutoff = Date.now() - 10 * 60_000
  for (const [k, v] of replyResults) if (v.at < cutoff) replyResults.delete(k)
}

/** 输入框当前的内容；找不到输入行时为 null */
async function inputText(it: Item): Promise<string | null> {
  const rows = (await capture(it.pane)).split('\n')
  const seps = rows.flatMap((l, i) => (/^─{20,}/.test(l) ? [i] : []))
  if (seps.length >= 2) {
    const box = rows.slice(seps[seps.length - 2] + 1, seps[seps.length - 1])
    if (box.length && /^[❯!](\s|$)/.test(box[0])) return box.join('\n').replace(/^[❯!]\s*/, '').trim()
  }
  const line = [...rows].reverse().find((l) => /^[❯!](\s|$)/.test(l))
  return line === undefined ? null : line.replace(/^[❯!]\s*/, '').trim()
}

/** 刚粘贴的内容还停在输入框里没提交 */
async function pendingInput(it: Item, text: string): Promise<boolean> {
  await sleep(500)
  const rows = (await capture(it.pane)).split('\n')
  const line = [...rows].reverse().find((l) => /^❯\s/.test(l))
  if (!line) return false
  const rest = line.replace(/^❯\s*/, '')
  const head = text.split('\n')[0].slice(0, 10)
  return /^\[Image #\d+\]/.test(rest) || Boolean(head && rest.startsWith(head))
}

/** 选择题光标所在的那一项已填了文字 */
async function freeTextFilled(it: Item): Promise<boolean> {
  const rows = (await capture(it.pane)).split('\n')
  const line = [...rows].reverse().find((l) => /^\s*❯\s*\d\.\s+\S/.test(l))
  if (!line) return false
  return !/^Type something(?: else)?\.?$/i.test(line.replace(/^\s*❯\s*\d\.\s+/, '').trim())
}

async function promptOf(ref: string): Promise<Prompt | null> {
  const it = (await sessions(true)).find((x) => x.ref === ref)
  return it?.claude ? readPrompt(it.pane, it.claude.status) : null
}

class HttpError extends Error {
  constructor(public status: number, message: string) { super(message) }
}

/**
 * 回复：发文字+回车、只发一个按键，或选确认框的某一项。
 * 停在确认框时打字：选择题先选「Type something」再输入；权限确认先 Esc 拒绝，再把话当新指令发过去。
 */
app.post('/api/reply', async (req, res) => {
  const p = replyBody.safeParse(req.body)
  if (!p.success) return res.status(400).json({ error: p.error.issues[0]?.message || '参数错误' })
  const { ref, text, key, choice, reject, requestId } = p.data
  const images = p.data.images || []
  const files = p.data.files || []
  const it = await itemByRef(ref)
  if (!it) return res.status(404).json({ error: '项目不存在' })
  if (requestId) {
    pruneReplies()
    const prev = replyResults.get(requestId)
    if (prev && (await prev.done.then(() => true, () => false))) return res.status(204).end()
  }
  let settle: (ok: boolean) => void = () => {}
  if (requestId) {
    const done = new Promise<void>((resolve, rej) => { settle = (ok) => (ok ? resolve() : rej(new Error('failed'))) })
    done.catch(() => {})
    replyResults.set(requestId, { at: Date.now(), done })
  }
  let sent = false
  try {
    const t = it.pane
    if (reject) {
      if (!(await promptOf(ref))) throw new HttpError(409, '该确认已失效')
      await pressKey(t, 'Escape')
    } else if (choice !== undefined) {
      // 通知上的按钮可能是很久以前的：确认框已经不在了就别按，否则数字会被敲进输入框
      const pr = await promptOf(ref)
      if (!pr || !pr.options.some((o) => o.n === choice)) throw new HttpError(409, '该确认已失效')
      if (choice === SUBMIT_CHOICE && pr.submit) {
        for (let i = pr.submit.cursor; i <= pr.submit.last; i++) { await pressKey(t, 'Down'); await sleep(60) }
        await pressKey(t, 'Enter')
      } else {
        // 光标停在自填栏时，数字会被当成文字敲进去：先清空、上移离开这一栏再按数字
        if (pr.freeText && pr.cursor === pr.freeText) {
          await pressKey(t, 'C-u'); await sleep(150)
          await pressKey(t, 'Up'); await sleep(250)
        }
        await typeText(t, String(choice))
      }
    } else if (key && !text && !images.length && !files.length) {
      await pressKey(t, key)
    } else {
      const body0 = (text || '').trim()
      for (const f of images) await fs.access(f).catch(() => { throw new HttpError(400, '图片不存在') })
      for (const f of files) await fs.access(f).catch(() => { throw new HttpError(400, '文件不存在') })
      const pr = body0 || images.length || files.length ? await promptOf(ref) : null
      if (pr?.freeText) {
        await typeText(t, String(pr.freeText))
        await sleep(400)
      } else if (pr) {
        // 确认框里按回车 = 选中高亮项：必须确认 Esc 已生效、框已关掉，才能发「文字 + 回车」
        await pressKey(t, 'Escape')
        let closed = false
        for (let i = 0; i < 8 && !closed; i++) {
          await sleep(300)
          closed = !(await promptOf(ref))
        }
        if (!closed) throw new HttpError(409, '确认框未能关闭，未发送')
      }
      // 图片路径粘贴进去会被 Claude Code 换成 [Image #N]
      for (const f of images) {
        await paste(t, f + ' ')
        await sleep(300)
      }
      const body = [...files, body0].filter(Boolean).join('\n')
      if (body) {
        // 粘贴可能被吞掉（界面正在重绘）：确认文字进了输入框再回车，否则重粘一次
        await paste(t, body)
        let landed = false
        if (pr?.freeText) {
          await sleep(400)
          landed = await freeTextFilled(it)
          if (!landed) throw new HttpError(502, '回答未进入选择题的输入栏，未发送，请重发')
        }
        for (let i = 0; i < 2 && !landed; i++) {
          await sleep(400)
          const cur = await inputText(it)
          landed = Boolean(cur)
          if (cur === '' && i === 0) {
            await sleep(600)
            await paste(t, body)
          }
        }
        if (!landed) throw new HttpError(502, '消息未进入终端输入框，未发送，请重发')
      }
      // 图片要先读文件、长文字会被当成粘贴，紧跟着的回车可能被吞：回车后看输入行是否已清空
      await sleep(images.length ? 800 : 300)
      await pressKey(t, 'Enter')
      for (let i = 0; i < 3 && (await pendingInput(it, body)); i++) {
        await sleep(700)
        await pressKey(t, 'Enter')
      }
    }
    if (!key && !reject) markPhoneReply(it.key)
    sent = true
    res.status(204).end()
  } catch (e: any) {
    if (e instanceof HttpError) return res.status(e.status).json({ error: e.message })
    log.error('[reply] ' + e.message)
    res.status(500).json({ error: '发送失败' })
  } finally {
    settle(sent)
    if (requestId && !sent) replyResults.delete(requestId)
  }
})

// ---------- 改名 / 切换模型 / 关闭 ----------

app.post('/api/rename', async (req, res) => {
  const p = z.object({
    ref: z.string().regex(REF),
    title: z.string().trim().min(1, '名称不能为空').max(40, '名称不能超过 40 个字符').regex(/^[^\n\r\t.:]+$/, '名称不能包含换行、点或冒号'),
  }).safeParse(req.body)
  if (!p.success) return res.status(400).json({ error: p.error.issues[0]?.message || '参数错误' })
  const it = await itemByRef(p.data.ref)
  if (!it) return res.status(404).json({ error: '项目不存在' })
  const title = p.data.title
  if (title === it.name) return res.status(204).end()
  if ((await sessions()).some((x) => x.sock === it.sock && x.name === title)) return res.status(409).json({ error: '已有同名项目' })
  try {
    await tmux(it.sock, ['rename-session', '-t', it.pane.pane, title])
    renameKey(it.key, `${it.sock}:${title}`)
    await sessions(true)
    res.status(204).end()
  } catch (e: any) {
    log.error('[rename] ' + e.message)
    res.status(500).json({ error: '重命名失败' })
  }
})

/**
 * 切换模型（只对该会话生效）：打开 /model 菜单 → 移到目标模型 → 按 s（use this session only）。
 * 带参数的 /model <名称> 会存成全局默认，所以不用。
 */
const MENU_ROW = /^\s*(❯)?\s*(\d+)\.\s+(.+?)(?:\s{2,}|$)/

app.post('/api/model', async (req, res) => {
  const p = z.object({ ref: z.string().regex(REF), model: z.string().min(1).max(60) }).safeParse(req.body)
  if (!p.success) return res.status(400).json({ error: '参数错误' })
  const { ref, model } = p.data
  const it = await itemByRef(ref)
  if (!it?.claude) return res.status(404).json({ error: '找不到该项目的 Claude 会话' })
  const t = it.pane
  try {
    if (it.claude.status === 'busy') return res.status(409).json({ error: 'Claude 正在处理，处理完后再切换' })
    if (await readPrompt(t, it.claude.status)) return res.status(409).json({ error: '当前停在确认框，处理后再切换' })

    // 输入框里有 Mac 上没发出的文字时，/model 会接在它后面：先核对再按回车
    const said = 'Set model to'
    const before = (await capture(t)).split(said).length
    await paste(t, '/model')
    await sleep(400)
    const line = [...(await capture(t)).split('\n')].reverse().find((l) => /^❯\s/.test(l))
    if (line?.replace(/^❯\s*/, '').trim() !== '/model') {
      for (let i = 0; i < 6; i++) await pressKey(t, 'BSpace')
      return res.status(409).json({ error: '终端输入框里有未发送的文字，未切换' })
    }
    await pressKey(t, 'Enter')

    let rows: { cursor: boolean; label: string }[] = []
    for (let i = 0; i < 10 && !rows.length; i++) {
      await sleep(300)
      const screen = await capture(t)
      if (!/Select model/i.test(screen)) continue
      rows = screen.split('\n').map((l) => MENU_ROW.exec(l)).filter((m): m is RegExpExecArray => !!m)
        .map((m) => ({ cursor: !!m[1], label: m[3].replace(/\s*✔\s*$/, '').trim() }))
    }
    if (rows.length) rememberModels(rows.map((r) => r.label))
    const from = rows.findIndex((r) => r.cursor)
    const norm = (s: string) => s.toLowerCase().replace(/\s+/g, ' ')
    let to = rows.findIndex((r) => norm(r.label) === norm(model))
    if (to < 0) to = rows.findIndex((r) => norm(r.label).startsWith(norm(model)))
    if (from < 0 || to < 0) {
      if (rows.length) await pressKey(t, 'Escape')
      return res.status(500).json({ error: rows.length ? `菜单里没有 ${model}` : '模型菜单未打开' })
    }
    for (let i = 0; i < Math.abs(to - from); i++) {
      await pressKey(t, to > from ? 'Down' : 'Up')
      await sleep(80)
    }
    await pressKey(t, 's')

    // 已有对话时新版 Claude Code 会再问一次「Switch model?」（缓存要重读），选第一项确认
    let ok = false, confirmed = false
    for (let i = 0; i < 14 && !ok; i++) {
      await sleep(300)
      const screen = await capture(t)
      if (!confirmed && /Switch model\?/i.test(screen)) {
        confirmed = true
        await pressKey(t, 'Enter')
        continue
      }
      ok = screen.split(said).length > before
    }
    if (!ok) return res.status(500).json({ error: '切换结果未确认，请在终端画面查看' })
    for (let i = 0; i < 10; i++) {
      const screen = await capture(t)
      if (!/Select model/i.test(screen) && (await inputText(it)) === '') break
      await sleep(200)
    }
    await sleep(300)
    res.status(204).end()
  } catch (e: any) {
    log.error('[model] ' + e.message)
    res.status(500).json({ error: '切换失败' })
  }
})

app.get('/api/models', async (_req, res) => res.json({ models: await knownModels() }))

app.post('/api/close', async (req, res) => {
  const it = await found(req.body?.ref, res)
  if (!it) return
  // 用户自己 tmux 里的会话不由本程序管理，不替他关
  if (it.sock !== 'tether') return res.status(403).json({ error: '该会话不是由 Tether 创建的，请在 Mac 上关闭' })
  try {
    await tmux('tether', ['kill-session', '-t', it.pane.pane])
    await sessions(true)
    res.status(204).end()
  } catch (e: any) {
    log.error('[close] ' + e.message)
    res.status(500).json({ error: '关闭失败' })
  }
})

// ---------- 新建项目 ----------

/** 可选工作目录：各根目录及其一级子目录，子目录按最近修改倒序 */
async function listDirs() {
  const roots = config().projectRoots
  const subs: { label: string; path: string; mtime: number }[] = []
  for (const base of roots) {
    // 在子进程里读、带超时：~/Documents 等受系统隐私保护，授权弹窗没人点时 opendir 会一直挂着，
    // 放在本进程里读会占死线程池，整个服务跟着卡住
    try {
      const { stdout } = await run('/bin/sh', ['-c', 'cd "$1" && for d in */; do [ -d "$d" ] && stat -f "%m%t%N" "${d%/}"; done; true', 'ls', base], { timeout: 3000, killSignal: 'SIGKILL' })
      for (const line of stdout.split('\n')) {
        const [m, name] = line.split('\t')
        if (!name || name.startsWith('.')) continue
        subs.push({ label: name, path: path.join(base, name), mtime: Number(m) * 1000 })
      }
    } catch (e: any) {
      log.warn(`[dirs] 跳过 ${base}: ${e.killed ? '超时（可能在等系统授权）' : e.message}`)
    }
  }
  subs.sort((a, b) => b.mtime - a.mtime)
  return [...roots.map((r) => ({ label: path.basename(r) || r, path: r })), ...subs.map(({ label, path }) => ({ label, path }))]
}

app.get('/api/dirs', async (_req, res) => {
  try {
    res.json({ dirs: await listDirs(), recent: 30, defaultDir: config().projectRoots[0] || HOME })
  } catch (e: any) {
    log.error('[dirs] ' + e.message)
    res.status(500).json({ error: '读取目录失败' })
  }
})

const createBody = z.object({
  name: z.string().trim().min(1).max(40).regex(/^[^\n\r\t.:]+$/),
  dir: z.string().trim().max(300).optional(),
  folder: z.string().trim().max(80).regex(/^[\p{L}\p{N}][\p{L}\p{N} ._-]*$/u).optional().or(z.literal('')),
})

/** 在 tether tmux 里新建会话并启动 Claude Code；CLI 的 `tether new` 也用它 */
export async function createSession(name: string, dir: string): Promise<Item | undefined> {
  // 登录 shell 会读用户的 .zprofile / .zshrc，PATH 里才有 claude
  await tmux('tether', ['new-session', '-d', '-s', name, '-c', dir, '-x', '200', '-y', '50'])
  const cmd = config().claudeCommand
  if (cmd) {
    await sleep(600)   // 等 shell 读完配置再敲命令
    await tmux('tether', ['send-keys', '-t', `=${name}:`, '-l', cmd])
    await tmux('tether', ['send-keys', '-t', `=${name}:`, 'Enter'])
  }
  const list = await sessions(true)
  return list.find((x) => x.sock === 'tether' && x.name === name)
}

app.post('/api/projects', async (req, res) => {
  const p = createBody.safeParse(req.body)
  if (!p.success) {
    const bad = p.error.issues.some((i) => i.path[0] === 'folder')
    return res.status(400).json({ error: bad ? '文件夹名只能包含文字、数字、空格、点、横线和下划线' : '项目名不能为空、不超过 40 字，且不能包含点或冒号' })
  }
  const roots = config().projectRoots
  const base = path.resolve(p.data.dir || roots[0] || HOME)
  const resolved = p.data.folder ? path.join(base, p.data.folder) : base
  if (!roots.some((r) => resolved === r || resolved.startsWith(r + path.sep))) return res.status(400).json({ error: '目录不在允许范围内' })
  if ((await sessions()).some((x) => x.sock === 'tether' && x.name === p.data.name)) return res.status(409).json({ error: '已有同名项目' })
  if (p.data.folder) {
    try {
      await fs.mkdir(resolved)
    } catch (e: any) {
      if (e.code === 'EEXIST') return res.status(409).json({ error: '该文件夹已存在：' + p.data.folder })
      return res.status(500).json({ error: '新建文件夹失败' })
    }
  } else {
    try {
      if (!(await fs.stat(resolved)).isDirectory()) throw new Error()
    } catch {
      return res.status(400).json({ error: '目录不存在' })
    }
  }
  try {
    const it = await createSession(p.data.name, resolved)
    if (it) {
      getPrefs().created[it.key] = Date.now()
      savePrefs()
    }
    res.status(201).json({ ref: it?.ref || null })
  } catch (e: any) {
    log.error('[create] ' + e.message)
    res.status(500).json({ error: '新建项目失败' })
  }
})

// ---------- 本设备设置 ----------

app.get('/api/settings', (req, res) => {
  const d = deviceById(String(req.headers['x-tether-device'] || ''))
  if (!d) return res.status(404).json({ error: '设备不存在' })
  res.json({ notify: d.notify, macName: config().macName, includeDefaultTmux: config().includeDefaultTmux })
})

app.patch('/api/settings', (req, res) => {
  const p = z.object({ notify: z.enum(['all', 'phone', 'off']).optional() }).safeParse(req.body)
  if (!p.success) return res.status(400).json({ error: '参数错误' })
  const id = String(req.headers['x-tether-device'] || '')
  const list = listDevices()
  const d = list.find((x) => x.id === id)
  if (!d) return res.status(404).json({ error: '设备不存在' })
  if (p.data.notify) d.notify = p.data.notify
  saveDevices(list)
  res.status(204).end()
})

// ---------- 远程屏幕（转给 Tether Screen 助手） ----------

const desktopError = (res: express.Response, e: any) => {
  const status = e instanceof HelperError ? e.status : 500
  if (!(e instanceof HelperError)) log.error('[desktop] ' + (e?.message || e))
  res.status(status).json({ error: e?.message || '远程屏幕不可用', code: e?.code })
}

app.get('/api/desktop/status', async (_req, res) => {
  if (!helperRunning()) return helperInstalled() ? res.json({ installed: true, running: false, version: helperVersion() }) : res.json({ installed: false, running: false })
  try {
    const st = await helper('GET', '/status', undefined, 5000)
    res.json({ installed: true, running: true, ...st, sessions: undefined, active: (st.sessions || []).length })
  } catch (e) {
    desktopError(res, e)
  }
})

const iceServer = z.object({
  urls: z.union([z.string().max(300), z.array(z.string().max(300)).max(8)]),
  username: z.string().max(300).optional(),
  credential: z.string().max(300).optional(),
})

app.post('/api/desktop/offer', async (req, res) => {
  const p = z.object({
    sdp: z.string().min(10).max(60_000),
    iceServers: z.array(iceServer).max(6).default([]),
    display: z.number().int().optional(),
    maxSize: z.number().int().min(640).max(3840).optional(),
    fps: z.number().int().min(5).max(60).optional(),
  }).safeParse(req.body)
  if (!p.success) return res.status(400).json({ error: '参数错误' })
  const owner = String(req.headers['x-tether-device'] || 'local')
  try {
    const r = await helper('POST', '/offer', { ...p.data, owner }, 25_000)
    const d = deviceById(owner)
    log.info(`[desktop] ${d?.name || owner.slice(0, 8)} 开始远程屏幕`)
    res.json(r)
  } catch (e) {
    desktopError(res, e)
  }
})

app.post('/api/desktop/close', async (req, res) => {
  const owner = String(req.headers['x-tether-device'] || 'local')
  try {
    await helper('POST', '/close', { owner }, 5000)
    res.status(204).end()
  } catch (e) {
    desktopError(res, e)
  }
})

app.use('/api', (_req, res) => res.status(404).json({ error: '接口不存在' }))
