// 常驻服务的日志写到 stdout，launchd 重定向到 ~/.tether/agent.log。不记录任何对话内容与密钥
const ts = () => new Date().toISOString()
export const log = {
  info: (m: string) => console.log(`${ts()} INFO  ${m}`),
  warn: (m: string) => console.log(`${ts()} WARN  ${m}`),
  error: (m: string) => console.error(`${ts()} ERROR ${m}`),
}
