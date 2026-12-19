// 读出 Claude Code 停在屏幕上的「确认框」：权限确认（Bash command / Edit file …）或 AskUserQuestion 选择题。
//
// 会话记录里没有这一步（要等选完才落盘），只能读屏。直接 tmux capture-pane，不走 cmux read-screen：
// 前者几十毫秒、拿到的是 pane 本身，没有 cmux 窗口尺寸带来的「·」填充。
//
// 屏幕长这样（v2.1.31x）：
//   ────────────────────────
//    Bash command
//    Create hello.txt …
//   ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
//    touch hello.txt
//   ╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌╌
//    Do you want to proceed?
//    ❯ 1. Yes
//      2. Yes, and don't ask again for …
//         commands in /path …            ← 折行续写
//      3. No
//
//    Esc to cancel · Tab to amend         ← 页脚：有它才算确认框，防止把 Claude 正文里的编号列表当成选项
//
// 按数字键即选中并提交，不需要回车（已实测）。

import { tmux, loadBuffer, type PaneRef } from './tmux.js'

export interface PromptOption {
  n: number
  label: string
  detail?: string
}

export interface Prompt {
  kind: 'permission' | 'question'
  context: string[]     // 要确认的是什么：工具名、命令、文件
  question: string
  options: PromptOption[]
  freeText?: number     // 选择题里「Type something.」的编号：手机上直接打字回答时先按它
  submit?: { cursor: number; last: number }   // 多选题：光标所在编号与最后一个编号，「提交」= 下移到 Submit 行再回车
  full?: FullQuestion   // 选择题的原文（取自会话记录），屏幕上被截断的题目和说明以它为准
  tabs?: number         // 多题时顶部标签栏的标签数（各题 + 末尾的 Submit 页）
  nav?: { index: number; total: number }
  cursor?: number       // 光标所在选项的编号   // 当前在第几个标签（0 = 未知），手机上据此显示上一题 / 下一题
}

/** AskUserQuestion 的原始内容：当前是第几题、题目全文、每个选项的完整说明 */
export interface FullQuestion {
  index: number         // 当前显示的是第几题（从 1 开始）
  total: number
  header: string
  question: string
  multiSelect: boolean
  options: { n: number; label: string; description: string }[]   // n 与屏幕上的选项编号一致
}

/** 多选题末尾的「提交」在手机上显示成的选项编号（真实选项编号从 1 开始，不会冲突） */
export const SUBMIT_CHOICE = 0
const CHECKBOX = /^\[([✔✓x ])\]\s*/
// 单题是 Submit；多题时除最后一题外是 Next（进入下一题）
const SUBMIT_ROW = /^\s{3,}(Submit|Next)$/

const OPTION = /^\s*(?:❯\s*)?(\d)\.\s+(.+)$/
// 2.1.35x 起页脚改成小写的「enter to submit · … · esc to cancel」
const FOOTER = /esc to cancel|enter to select|enter to submit/i
const RULE = /^\s*[─━╌┄]{8,}\s*$/
const FULL_RULE = /^\s*[─━]{8,}\s*$/
// 选择题末尾 Claude Code 自带的两个选项，手机上用输入框代替
// 2.1.35x 起改叫「Type something else」
const FREE_TEXT = /^Type something(?: else)?\.?$/i
const CHAT_ABOUT = /^Chat about this$/i

export function parsePrompt(screen: string): Prompt | null {
  const rows = screen.split('\n').map((l) => l.replace(/\s+$/, ''))
  // 从底部往上找页脚，页脚上方最近的「1.」就是选项起点
  // 选择题较长时页脚会被挤出 pane 底部（多题的「Review your answers」一屏就是），
  // 这时以最后一行非空文字为界；只在会话自报「等待确认」时才解析，不会误判 Claude 正文里的编号列表
  let end = rows.length - 1
  while (end >= 0 && !rows[end].trim()) end--
  let foot = -1
  for (let i = end; i >= 0 && i >= end - 12; i--) {
    if (FOOTER.test(rows[i])) { foot = i; break }
  }
  const footless = foot < 0
  if (footless) foot = end + 1
  let first = -1
  for (let i = foot - 1; i >= 0; i--) {
    const m = OPTION.exec(rows[i])
    if (m && m[1] === '1') { first = i; break }
  }
  if (first < 0) return null

  const all: PromptOption[] = []
  let submitRow = false, nextRow = false, cursor = 0
  for (let i = first; i < foot; i++) {
    const l = rows[i]
    if (!l.trim() || RULE.test(l)) continue
    // 多选题：最后一个选项下方单独一行 Submit（无编号），不是上一项的说明
    const sr = SUBMIT_ROW.exec(l)
    if (sr) { submitRow = true; nextRow = sr[1] === 'Next'; continue }
    const m = OPTION.exec(l)
    if (m) {
      if (/^\s*❯/.test(l)) cursor = Number(m[1])
      all.push({ n: Number(m[1]), label: m[2].trim() })
    } else if (all.length) {
      const cur = all[all.length - 1]
      cur.detail = cur.detail ? cur.detail + ' ' + l.trim() : l.trim()
    }
  }
  // 编号必须是 1..n 连续的，否则不是确认框
  if (all.length < 2 || all.some((o, i) => o.n !== i + 1)) return null
  if (footless && !OPTION.test(rows[end]) && !/^\s{3,}\S/.test(rows[end])) return null

  // 问题 = 选项上方第一行非空文字；上下文 = 再往上到最近一条整线
  let q = first - 1
  while (q >= 0 && !rows[q].trim()) q--
  // 2.1.35x 起题目每行带「│ 」前缀
  const bar = (l: string) => l.trim().replace(/^│\s*/, '')
  let question = q >= 0 && !RULE.test(rows[q]) ? bar(rows[q]) : ''
  // 带「│」的题目是一整块，折成多行时往上拼回整句
  if (q >= 0 && /^\s*│/.test(rows[q])) {
    while (q - 1 >= 0 && /^\s*│/.test(rows[q - 1])) { q--; question = bar(rows[q]) + question }
  }
  let top = q - 1
  while (top >= 0 && !FULL_RULE.test(rows[top])) top--
  // 多题的标签栏：「←  ☐ 方案  ✔ 时间  ✔ Submit  →」，左右方向键切换标签
  const head = rows.slice(Math.max(0, top), first)
  const tabBar = head.find((l) => /^\s*←.*→\s*$/.test(l))
  // 2.1.35x 起标签栏没有箭头和勾选框：「Ask  产品名   Mac 端形式   Submit」，各标签之间至少两个空格
  const newBar = tabBar ? undefined : head.find((l) => /^\s*Ask\s{2,}.*\s{2,}Submit\s*$/.test(l))
  const tabs = tabBar
    ? (tabBar.match(/[☐☒✔]/g) || []).length
    : newBar ? newBar.trim().split(/\s{2,}/).length - 1 : 0
  const context: string[] = []
  for (let i = top + 1; i < q; i++) {
    const t = bar(rows[i])
    if (!t || RULE.test(rows[i]) || rows[i] === newBar) continue
    if (/^Tip:/.test(t)) {
      // 提示语会折行，续行是小写开头的短句
      while (i + 1 < q && /^[a-z]/.test(rows[i + 1].trim()) && rows[i + 1].trim().length < 40) i++
      continue
    }
    if (/^This command requires approval$/.test(t) || t.startsWith('←')) continue   // ← 是多题的标签栏
    context.push(t.replace(/^[☐☒✔]\s*/, ''))
  }

  const multi = submitRow && all.some((o) => CHECKBOX.test(o.label))
  // 多选题的选项带复选框：「[✔] 小程序」→「☑ 小程序」，「Type something」去掉框才认得出
  for (const o of all) {
    const c = CHECKBOX.exec(o.label)
    if (!c) continue
    const rest = o.label.slice(c[0].length)
    o.label = FREE_TEXT.test(rest) ? rest : `${c[1] === ' ' ? '☐' : '☑'} ${rest}`
  }
  // 2.1.35x：自填栏里已有文字时页脚变成「enter to submit」，那一项显示的是填进去的文字，不再是「Type something」
  const typed = /enter to submit/i.test(rows[foot] || '') && !all.some((o) => FREE_TEXT.test(o.label))
  if (typed) all[all.length - 1].label = 'Type something else'
  const kind = all.some((o) => FREE_TEXT.test(o.label)) || /enter to select/i.test(rows[foot] || '') || footless ? 'question' : 'permission'
  const freeText = all.find((o) => FREE_TEXT.test(o.label))?.n
  const options = all
    .filter((o) => !FREE_TEXT.test(o.label) && !CHAT_ABOUT.test(o.label))
    .map((o) => ({ ...o, label: o.label.split(' · ')[0] }))
    // 选择题的说明和标题经常一模一样（「红色 / 红色」），重复的不显示
    .map((o) => (o.detail && o.detail === o.label ? { n: o.n, label: o.label } : o))
  let submit: Prompt['submit']
  if (multi) {
    // Submit 行紧跟在 Chat about this 之前的最后一个编号之后
    const last = Math.max(...all.filter((o) => !CHAT_ABOUT.test(o.label)).map((o) => o.n))
    submit = { cursor: cursor || 1, last }
    options.push({ n: SUBMIT_CHOICE, label: nextRow ? '下一题' : '提交' })
  }
  return { kind, context: context.slice(0, 10), question, options, freeText, submit, ...(cursor ? { cursor } : {}), ...(tabs >= 2 ? { tabs } : {}) }
}

/**
 * 多行文字用「括号粘贴」送进去：逐字发的话，换行就是回车，第一行就被提交了。
 * 粘贴后不回车，由调用方再发 Enter。
 */
export async function paste(t: PaneRef, text: string): Promise<void> {
  await loadBuffer(t.sock, 'tether', text)
  await tmux(t.sock, ['paste-buffer', '-p', '-d', '-b', 'tether', '-t', t.pane])
}

/** 往 pane 发一个按键（tmux 键名：Enter / Escape / Up / C-u …） */
export async function pressKey(t: PaneRef, key: string): Promise<void> {
  await tmux(t.sock, ['send-keys', '-t', t.pane, key])
}

/** 发一段字面文字（不解释为键名） */
export async function typeText(t: PaneRef, text: string): Promise<void> {
  await tmux(t.sock, ['send-keys', '-l', '-t', t.pane, text])
}

/** 抓 pane 当前屏幕 */
export async function capture(t: PaneRef): Promise<string> {
  const { stdout } = await tmux(t.sock, ['capture-pane', '-p', '-t', t.pane], { maxBuffer: 4 << 20 })
  return stdout
}

export const ATTENTION = new Set(['waiting', 'requires_action', 'blocked'])

/** 会话停在确认框时返回它，否则 null（抓屏失败也按没有处理） */
export async function readPrompt(t: PaneRef, status: string): Promise<Prompt | null> {
  if (!ATTENTION.has(status)) return null
  try {
    return parsePrompt(await capture(t))
  } catch (e: any) {
    console.error('[prompt] 抓屏失败:', e.message)
    return null
  }
}
