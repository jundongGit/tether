// 演示模式（TETHER_DEMO_SECRET 设置时启用）：给 App Store 审核与想先试用的人一个不需要 Mac 的体验。
// 每台设备一份独立的演示数据（按 x-tether-device 区分，24 小时后清掉），回复由脚本生成，不运行任何真实程序。
import express from 'express'
import { z } from 'zod'
import { sendControl } from './relay.js'
import { notify } from './watch.js'

type Msg = { role: 'user' | 'assistant'; text: string; at: number; images?: string[] }
type PromptOpt = { n: number; label: string; detail?: string }
type Proj = {
  ref: string; title: string; cwd: string; status: string; since: number; createdAt: number
  messages: Msg[]; model: string; read: number; pinnedAt: number; markedUnread: boolean; isNew: boolean
  prompt: null | { kind: 'permission'; context: string[]; question: string; options: PromptOpt[] }
}
type World = { at: number; en: boolean; projects: Proj[]; seq: number }

const worlds = new Map<string, World>()
setInterval(() => {
  const cutoff = Date.now() - 24 * 3600_000
  for (const [k, w] of worlds) if (w.at < cutoff) worlds.delete(k)
}, 3600_000).unref()

const MODELS = ['Opus', 'Sonnet', 'Haiku']
const min = 60_000

function seed(en: boolean): Proj[] {
  const now = Date.now()
  const P = (ref: string, title: string, cwd: string, messages: Msg[], extra: Partial<Proj> = {}): Proj => ({
    ref, title, cwd, status: 'idle', since: now, createdAt: now - 3 * 3600_000, messages, model: 'Opus',
    read: now - 2 * min, pinnedAt: 0, markedUnread: false, isNew: false, prompt: null, ...extra,
  })
  return en ? [
    P('t1', 'website', '~/Projects/website', [
      { role: 'user', text: 'Make the pricing page responsive and add a monthly / yearly toggle.', at: now - 14 * min },
      { role: 'assistant', text: 'Done. Changes:\n\n- `PricingTable` now stacks into a single column below 768 px\n- Added a **Monthly / Yearly** toggle; yearly prices show the 20% saving\n- Updated the snapshot tests (12 passing)\n\nWant me to open a pull request?', at: now - 1 * min },
    ], { read: now - 10 * min }),
    P('t2', 'api-server', '~/Projects/api-server', [
      { role: 'user', text: 'Add rate limiting to the login endpoint, 5 attempts per 15 minutes per IP.', at: now - 6 * min },
      { role: 'assistant', text: 'I added a sliding-window limiter in `src/middleware/rateLimit.ts` and wired it to `POST /auth/login`. Running the test suite now.', at: now - 4 * min },
    ], {
      status: 'waiting', since: now - 3 * min,
      prompt: { kind: 'permission', context: ['Bash command', 'npm test -- auth'], question: 'Do you want to proceed?', options: [{ n: 1, label: 'Yes' }, { n: 2, label: "Yes, and don't ask again for npm test commands" }, { n: 3, label: 'No' }] },
    }),
    P('t3', 'mobile-app', '~/Projects/mobile-app', [
      { role: 'user', text: 'Why does the settings screen crash on iOS 17?', at: now - 50 * min },
      { role: 'assistant', text: 'The crash comes from force-unwrapping `UserDefaults.standard.string(forKey: "theme")`, which is nil on a fresh install. I replaced it with a default value and added a regression test.', at: now - 46 * min },
    ], { read: now, pinnedAt: now - 3600_000 }),
  ] : [
    P('t1', 'website', '~/Projects/website', [
      { role: 'user', text: '把价格页改成响应式，并加一个按月 / 按年切换。', at: now - 14 * min },
      { role: 'assistant', text: '已完成，改动如下：\n\n- `PricingTable` 在 768 px 以下改为单列\n- 新增「按月 / 按年」切换，按年价格显示节省 20%\n- 更新了快照测试（12 项通过）\n\n需要我提交一个 Pull Request 吗？', at: now - 1 * min },
    ], { read: now - 10 * min }),
    P('t2', 'api-server', '~/Projects/api-server', [
      { role: 'user', text: '给登录接口加限流：每个 IP 15 分钟内最多 5 次。', at: now - 6 * min },
      { role: 'assistant', text: '已在 `src/middleware/rateLimit.ts` 加了滑动窗口限流，并挂到 `POST /auth/login`。现在运行测试。', at: now - 4 * min },
    ], {
      status: 'waiting', since: now - 3 * min,
      prompt: { kind: 'permission', context: ['Bash command', 'npm test -- auth'], question: 'Do you want to proceed?', options: [{ n: 1, label: 'Yes' }, { n: 2, label: "Yes, and don't ask again for npm test commands" }, { n: 3, label: 'No' }] },
    }),
    P('t3', 'mobile-app', '~/Projects/mobile-app', [
      { role: 'user', text: '设置页在 iOS 17 上为什么会闪退？', at: now - 50 * min },
      { role: 'assistant', text: '闪退来自强制解包 `UserDefaults.standard.string(forKey: "theme")`，全新安装时它是 nil。已改为提供默认值，并补了回归测试。', at: now - 46 * min },
    ], { read: now, pinnedAt: now - 3600_000 }),
  ]
}

function world(req: express.Request): World {
  const id = String(req.headers['x-tether-device'] || 'local')
  let w = worlds.get(id)
  if (!w) {
    const en = !/^zh/i.test(String(req.headers['accept-language'] || ''))
    w = { at: Date.now(), en, projects: seed(en), seq: 10 }
    worlds.set(id, w)
  }
  w.at = Date.now()
  return w
}

const L = (w: World, en: string, zh: string) => (w.en ? en : zh)

/** 模拟 Claude 干活：几秒后给出回复，并推送到这台设备 */
function respond(deviceId: string, w: World, p: Proj, text: string) {
  p.status = 'busy'
  p.since = Date.now()
  setTimeout(() => {
    p.messages.push({ role: 'assistant', text, at: Date.now() })
    p.status = 'idle'
    p.since = Date.now()
    if (settings.get(deviceId) === 'off') return
    notify((m) => sendControl({ t: 'push', ...m }), { title: p.title, body: text.replace(/\s+/g, ' ').slice(0, 180), ref: p.ref, key: 'demo:' + p.ref, kind: 'reply', fromPhone: true }, deviceId)
  }, 4000)
}

function cannedReply(w: World, input: string): string {
  return L(w,
    `This is a demo session, so no code was changed. On your own Mac, Claude Code would now work on:\n\n> ${input.slice(0, 200)}\n\nInstall the Mac companion with \`curl -fsSL https://relay.example.com/install.sh | sh\` to connect your real sessions.`,
    `这是演示会话，不会真正修改代码。连接自己的 Mac 后，Claude Code 会开始处理：\n\n> ${input.slice(0, 200)}\n\n在 Mac 上执行 \`curl -fsSL https://relay.example.com/install.sh | sh\` 即可连接真实会话。`)
}

export const demoApp = express()
demoApp.use(express.json({ limit: '256kb' }))

demoApp.get('/api/me', (_req, res) => res.json({ owner: true, username: 'owner', name: 'Demo Mac', ownerName: 'Demo Mac' }))

demoApp.get('/api/state', (req, res) => {
  const w = world(req)
  const items = w.projects.map((p) => {
    const last = p.messages[p.messages.length - 1] || null
    const lastUser = [...p.messages].reverse().find((m) => m.role === 'user')
    const unread = p.messages.filter((m) => m.role === 'assistant' && m.at > p.read).length
    const waitingSince = p.prompt ? p.since : p.status === 'busy' ? 0 : p.isNew ? p.createdAt : last?.role === 'assistant' && last.at > p.read ? last.at : 0
    return {
      id: p.ref, ref: p.ref, title: p.title, cwd: p.cwd, source: 'tether', hasClaude: true, status: p.status, waitingSince, isNew: p.isNew,
      unread, pinnedAt: p.pinnedAt, markedUnread: p.markedUnread,
      preview: last ? { role: last.role, text: last.text.replace(/\s+/g, ' ').slice(0, 120), at: last.at } : null,
      activeAt: Math.max(last?.at || 0, p.createdAt), lastSubmittedAt: lastUser?.at || 0,
    }
  })
  items.sort((a, b) => (Boolean(b.waitingSince) !== Boolean(a.waitingSince) ? (b.waitingSince ? 1 : -1) : (b.waitingSince || b.activeAt) - (a.waitingSince || a.activeAt)))
  res.json({ items, now: Date.now() })
})

const proj = (req: express.Request, res: express.Response, ref: unknown) => {
  const p = world(req).projects.find((x) => x.ref === ref)
  if (!p) res.status(404).json({ error: '项目不存在' })
  return p
}

demoApp.get('/api/chat', (req, res) => {
  const p = proj(req, res, req.query.ref)
  if (!p) return
  const before = Number(req.query.before) || 0
  const msgs = before ? p.messages.filter((m) => m.at < before) : p.messages
  res.json({
    messages: msgs.slice(-50), status: p.status, prompt: p.prompt, hasMore: false, model: p.model, models: MODELS,
    activity: p.status === 'busy' ? 'Bash: npm test' : null,
  })
})

demoApp.get('/api/screen', (req, res) => {
  const p = proj(req, res, req.query.ref)
  if (!p) return
  res.json({ excerpt: `╭──────────────────────────────╮\n│ ✻ Claude Code (demo)          │\n╰──────────────────────────────╯\n\n  cwd: ${p.cwd}\n\n❯ ` })
})

for (const route of ['/api/read', '/api/unread', '/api/pin']) {
  demoApp.post(route, (req, res) => {
    const p = proj(req, res, req.body?.ref)
    if (!p) return
    if (route === '/api/read') { p.read = Date.now(); p.markedUnread = false }
    if (route === '/api/unread') p.markedUnread = true
    if (route === '/api/pin') p.pinnedAt = req.body.pinned ? Date.now() : 0
    res.status(204).end()
  })
}

demoApp.post('/api/uploads', express.raw({ type: () => true, limit: '15mb' }), (_req, res) => res.status(201).json({ path: `/demo/uploads/${Date.now()}.jpg` }))
demoApp.post('/api/uploads/file', express.raw({ type: () => true, limit: '20mb' }), (req, res) => res.status(201).json({ path: `/demo/uploads/files/${String(req.query.name || 'file').replace(/[^\w.-]/g, '_')}` }))

demoApp.post('/api/reply', (req, res) => {
  const w = world(req)
  const b = z.object({ ref: z.string(), text: z.string().max(20000).optional(), images: z.array(z.string()).optional(), files: z.array(z.string()).optional(), choice: z.number().optional(), reject: z.boolean().optional(), key: z.string().optional() }).safeParse(req.body)
  if (!b.success) return res.status(400).json({ error: '参数错误' })
  const p = proj(req, res, b.data.ref)
  if (!p) return
  const device = String(req.headers['x-tether-device'] || '')
  if (b.data.reject || b.data.choice !== undefined) {
    if (!p.prompt) return res.status(409).json({ error: L(w, 'This confirmation has expired', '该确认已失效') })
    const ok = b.data.choice === 1 || b.data.choice === 2
    p.prompt = null
    respond(device, w, p, ok
      ? L(w, 'All 18 auth tests pass. The login endpoint now returns **429 Too Many Requests** after 5 attempts in 15 minutes.', '18 项认证测试全部通过。登录接口在 15 分钟内超过 5 次会返回 **429 Too Many Requests**。')
      : L(w, 'Okay, I did not run the tests. Let me know when you want me to continue.', '好的，测试没有运行。需要继续时告诉我。'))
    return res.status(204).end()
  }
  if (b.data.key) return res.status(204).end()
  const text = (b.data.text || '').trim()
  const files = (b.data.files || []).map((f) => f.split('/').pop())
  if (!text && !b.data.images?.length && !files.length) return res.status(400).json({ error: '参数错误' })
  p.prompt = null
  p.isNew = false
  p.messages.push({ role: 'user', text: [...files, text].filter(Boolean).join('\n') || L(w, '[image]', '[图片]'), at: Date.now() })
  respond(device, w, p, cannedReply(w, text || L(w, 'the attached file', '附件')))
  res.status(204).end()
})

demoApp.post('/api/model', (req, res) => {
  const p = proj(req, res, req.body?.ref)
  if (!p) return
  if (!MODELS.includes(req.body.model)) return res.status(400).json({ error: '参数错误' })
  p.model = req.body.model
  res.status(204).end()
})
demoApp.get('/api/models', (_req, res) => res.json({ models: MODELS }))

demoApp.post('/api/rename', (req, res) => {
  const p = proj(req, res, req.body?.ref)
  if (!p) return
  const title = String(req.body.title || '').trim()
  if (!title || title.length > 40) return res.status(400).json({ error: '名称无效' })
  p.title = title
  res.status(204).end()
})

demoApp.post('/api/close', (req, res) => {
  const w = world(req)
  w.projects = w.projects.filter((x) => x.ref !== req.body?.ref)
  res.status(204).end()
})

demoApp.get('/api/dirs', (_req, res) => res.json({
  dirs: [{ label: 'Projects', path: '~/Projects' }, { label: 'website', path: '~/Projects/website' }, { label: 'api-server', path: '~/Projects/api-server' }, { label: 'mobile-app', path: '~/Projects/mobile-app' }],
  recent: 30, defaultDir: '~/Projects',
}))

demoApp.post('/api/projects', (req, res) => {
  const w = world(req)
  const name = String(req.body?.name || '').trim().slice(0, 40)
  if (!name) return res.status(400).json({ error: '项目名不能为空' })
  if (w.projects.length >= 12) return res.status(409).json({ error: L(w, 'The demo allows up to 12 projects', '演示最多 12 个项目') })
  const now = Date.now()
  const ref = 't' + ++w.seq
  w.projects.push({
    ref, title: name, cwd: (req.body.dir || '~/Projects') + (req.body.folder ? '/' + req.body.folder : ''), status: 'idle', since: now,
    createdAt: now, messages: [], model: 'Opus', read: now, pinnedAt: 0, markedUnread: false, isNew: true, prompt: null,
  })
  res.status(201).json({ ref })
})

const settings = new Map<string, string>()
demoApp.get('/api/settings', (req, res) => res.json({ notify: settings.get(String(req.headers['x-tether-device'])) || 'all', macName: 'Demo Mac', includeDefaultTmux: false }))
demoApp.patch('/api/settings', (req, res) => {
  if (['all', 'phone', 'off'].includes(req.body?.notify)) settings.set(String(req.headers['x-tether-device']), req.body.notify)
  res.status(204).end()
})

demoApp.use('/api', (_req, res) => res.status(404).json({ error: '演示模式不支持此操作' }))
