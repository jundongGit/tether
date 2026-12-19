// 推送：每 3 秒看一次各 Claude 会话的状态
//   busy → idle                          = Claude 回完话，推最后一段回复
//   进入 waiting / requires_action / blocked = 停在权限确认或选择题，推「等待确认」
// 第一次见到的会话只记录不推，避免服务重启时把所有项目推一遍。
// 推送正文用每台设备自己的会话密钥加密，Relay 只看到兜底文案。
import { sessions } from './sessions.js'
import { briefOf } from './transcript.js'
import { ATTENTION, readPrompt, type Prompt } from './prompt.js'
import { listDevices, deviceKey } from './identity.js'
import { seal, b64u } from './crypto.js'
import { log } from './log.js'

type Sender = (msg: { deviceId: string; alert: { title: string; body: string }; e: string; collapseId?: string; category?: string }) => void

// 手机上最近一次发出指令的时间（按项目 key）：随后 Claude 开始干活 = 手机派的活
const phoneReplyAt = new Map<string, number>()
export const markPhoneReply = (key: string) => phoneReplyAt.set(key, Date.now())
const PHONE_TURN_WINDOW = 30_000

const lastStatus = new Map<string, string>()
const phoneTurn = new Map<string, boolean>()

const oneLine = (t: string, n: number) => t.replace(/[*`#|]/g, '').replace(/\s+/g, ' ').trim().slice(0, n)
function promptSummary(pr: Prompt): string {
  return pr.kind === 'question'
    ? [pr.question, ...pr.options.map((o) => `${o.n}. ${o.label}`)].join('\n')
    : [pr.context[0], pr.context[pr.context.length - 1]].filter(Boolean).join('：')
}

export function notify(send: Sender, m: { title: string; body: string; ref: string; key: string; kind: 'reply' | 'confirm'; fromPhone: boolean }, only?: string) {
  const enc = new TextEncoder()
  let n = 0
  for (const d of listDevices()) {
    if (only && d.id !== only) continue
    if (d.notify === 'off' || (d.notify === 'phone' && !m.fromPhone)) continue
    const box = seal(deviceKey(d), enc.encode(JSON.stringify({ title: m.title, body: m.body, data: { ref: m.ref, title: m.title, kind: m.kind } })), 'push:' + d.id)
    send({
      deviceId: d.id,
      alert: { title: 'Tether', body: m.kind === 'confirm' ? '需要确认操作' : '有新的回复' },
      e: b64u(box),
      collapseId: m.key,
      category: m.kind === 'confirm' ? 'CONFIRM' : 'REPLY',
    })
    n++
  }
  return n
}

async function tick(send: Sender) {
  const items = await sessions()
  const seen = new Set<string>()
  for (const it of items) {
    if (!it.claude) continue
    seen.add(it.key)
    const status = it.claude.status
    const prev = lastStatus.get(it.key)
    lastStatus.set(it.key, status)
    if (status === 'busy' && prev !== 'busy') phoneTurn.set(it.key, Date.now() - (phoneReplyAt.get(it.key) ?? 0) < PHONE_TURN_WINDOW)
    if (prev === undefined || prev === status) continue
    const fromPhone = phoneTurn.get(it.key) === true
    let kind: 'reply' | 'confirm'
    let body: string
    if (prev === 'busy' && status === 'idle') {
      const b = await briefOf(it.claude.sessionId).catch(() => null)
      // 按 Esc 打断时也会 busy → idle，但最后一条是用户自己的话，不推
      if (!b?.last || b.last.role !== 'assistant') continue
      kind = 'reply'
      body = oneLine(b.last.text, 180) || '任务已完成'
    } else if (ATTENTION.has(status) && !ATTENTION.has(prev)) {
      const pr = await readPrompt(it.pane, status).catch(() => null)
      kind = 'confirm'
      body = '等待确认：' + (pr ? oneLine(promptSummary(pr), 200) : '需要确认操作')
    } else continue
    const n = notify(send, { title: it.name, body, ref: it.ref, key: it.key, kind, fromPhone })
    if (n) log.info(`[push] ${kind} → ${n} 台设备`)
  }
  for (const k of [...lastStatus.keys()]) if (!seen.has(k)) lastStatus.delete(k)
  for (const k of [...phoneTurn.keys()]) if (!seen.has(k)) phoneTurn.delete(k)
}

export function startWatcher(send: Sender) {
  let busy = false
  setInterval(async () => {
    if (busy) return
    busy = true
    try { await tick(send) } catch (e: any) { log.warn('[watch] ' + e.message) } finally { busy = false }
  }, 3000)
}
