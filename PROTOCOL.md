# Tether 协议 v1

三方：**App**（iPhone）、**Relay**（`relay.example.com`，自行部署）、**Agent**（用户 Mac 上的 `tether` 后台服务）。

Relay 只做三件事：转发密文、按设备发 APNs 推送、托管安装脚本与说明页。
**Relay 看不到任何对话内容、项目名、文件或指令**：App 与 Agent 之间的请求、响应、推送正文全部端到端加密。

## 1. 身份与密钥

| 持有方 | 密钥 | 用途 |
|---|---|---|
| Agent | Ed25519 签名密钥 `agentSign` | 向 Relay 证明身份。`agentId = hex(sha256(agentSign.pub))[0:32]` |
| Agent | X25519 静态密钥 `agentBox` | 与每台设备协商会话密钥 |
| App（每次配对一对） | X25519 密钥 `deviceBox` | 同上。`deviceId = hex(sha256(deviceBox.pub))[0:32]` |
| App | `relayToken`（32 字节随机，由 Agent 生成） | 调用 Relay 的凭据；Relay 只存 `sha256(relayToken)` |

**会话密钥**：`key = HKDF-SHA256(ikm = X25519(priv, peerPub), salt = "tether-v1", info = agentId ‖ ":" ‖ deviceId, len = 32)`

**加密**：ChaCha20-Poly1305，12 字节随机 nonce。密文格式 `nonce(12) ‖ ciphertext ‖ tag(16)`。
AAD 区分方向，防止把一方的报文重放给另一方：

| 报文 | AAD |
|---|---|
| App → Agent 请求 | `"req:" ‖ deviceId` |
| Agent → App 响应 | `"res:" ‖ requestId` |
| Agent → App 推送正文 | `"push:" ‖ deviceId` |
| 配对请求 / 响应 | `"pair-req:" ‖ deviceId` / `"pair-res:" ‖ deviceId` |

## 2. 配对

1. Mac 上执行 `tether pair`：Agent 开启 10 分钟配对窗口，生成一次性 `pairSecret`（16 字节），终端显示二维码。
2. 二维码内容（也可作为文本粘贴）：
   ```
   tether://pair?v=1&r=<relay 主机>&a=<agentId>&k=<agentBox.pub b64url>&s=<pairSecret b64url>&n=<Mac 名称 b64url>
   ```
3. App 生成 `deviceBox`，算出 `key`，发 `POST https://<relay>/v1/pair/<agentId>`：
   ```json
   { "devicePub": "<b64url>", "box": "<b64url(seal(key, {secret, name, model}))>" }
   ```
4. Relay 把请求转给 Agent。Agent 解密，校验 `secret` 与窗口有效期（用过即作废），生成 `relayToken`，
   先经 WebSocket 通知 Relay 登记 `{deviceId, tokenHash}`，再返回 `{ "box": seal(key, {relayToken, macName, agentVersion}) }`。
5. App 把 `{relay, agentId, agentPub, deviceBox.priv, relayToken, macName}` 存进钥匙串（与推送扩展共享）。

## 3. 请求

`POST https://<relay>/v1/rpc`，头 `Authorization: Bearer <relayToken>`，`Content-Type: application/octet-stream`。
请求体是加密后的**帧**（见下），明文帧内容：

```
u32be(headerLen) ‖ headerJSON ‖ body
headerJSON = { "id": "<uuid>", "ts": <毫秒>, "m": "GET", "p": "/api/chat?ref=…", "h": { "content-type": "…", "if-none-match": "…" } }
```

Agent 拒绝 `ts` 偏差超过 10 分钟或 `id` 10 分钟内出现过的请求（防重放），只接受 `/api/` 开头的路径。

响应体同样是加密帧，`headerJSON = { "s": <HTTP 状态码>, "h": { "content-type": "…", "etag": "…" } }`。

Relay 的错误不加密，直接以 HTTP 状态码 + `{ "error": "…" }` 返回：

| 状态码 | 含义 |
|---|---|
| 401 | `relayToken` 无效（设备已在 Mac 上被移除） |
| 503 + `{"code":"agent_offline"}` | Mac 不在线 |
| 504 | Mac 未在时限内响应 |
| 413 | 超过 95 MB |
| 429 | 频率超限 |

## 4. Relay ↔ Agent（WebSocket `wss://<relay>/v1/agent`）

控制消息是 JSON 文本帧；业务数据走二进制帧：`u8 kind ‖ u16be(headerLen) ‖ headerJSON ‖ payload`。

握手：
- Relay → `{"t":"challenge","nonce":"<b64url>"}`
- Agent → `{"t":"hello","pub":"<agentSign.pub b64url>","sig":"<sign(nonce)>","version":"1.0.0"}`
- Relay → `{"t":"ready","agentId":"…"}`；同一 agentId 的旧连接被踢下线。

控制消息（JSON）：

| 方向 | t | 字段 |
|---|---|---|
| Agent → Relay | `device.add` | `deviceId, tokenHash, rid` → Relay 回 `{t:"ack", rid}` |
| Agent → Relay | `device.remove` | `deviceId` |
| Agent → Relay | `devices.sync` | `devices: [deviceId]`，Relay 删掉不在列表里的设备 |
| Agent → Relay | `push` | `deviceId, alert:{title,body}, e:"<b64url 密文>", collapseId?, category?` |
| Relay → Agent | `device.removed` | `deviceId`（App 端主动解除绑定） |

二进制帧 `kind`：

| kind | 方向 | header | payload |
|---|---|---|---|
| 1 | Relay → Agent | `{rid, deviceId, devicePub?, chunk, last}` RPC 请求分片 | 密文分片 |
| 2 | Agent → Relay | `{rid, chunk, last}` RPC 响应分片 | 密文分片 |
| 3 | Relay → Agent | `{rid, devicePub}` 配对请求 | JSON 文本 |
| 4 | Agent → Relay | `{rid, status}` 配对响应 | JSON 文本 |

分片大小 512 KB，避免单条 WebSocket 消息过大。

## 5. 推送

App 登记：`POST /v1/push-token`（Bearer），`{ "token": "<hex>", "env": "production"|"sandbox" }`。

Agent 发 `push`，Relay 组装：

```json
{ "aps": { "alert": { "title": "Tether", "body": "有新的回复" }, "mutable-content": 1, "sound": "default", "thread-id": "<collapseId>" },
  "e": "<b64url(seal(key, {title, body, data}))>" }
```

`alert` 是兜底文案（不含内容）；iPhone 上的通知服务扩展用钥匙串里的 `key` 解开 `e`，换成真实标题与正文。

## 6. 解除绑定

- App「移除这台 Mac」：`DELETE /v1/device`（Bearer）→ Relay 删除设备记录与推送令牌，通知 Agent `device.removed`。
- Mac 上 `tether devices remove <id>`：Agent 删除本地记录并发 `device.remove`。
- Relay 保存的数据只有：agentId、Agent 公钥、设备 ID、令牌哈希、APNs 令牌、时间戳。

## 7. 其它 Relay 接口

| 接口 | 说明 |
|---|---|
| `GET /v1/app-version?platform=ios&version=x.y.z` | `{action: none\|optional\|force, latestVersion, url}` |
| `GET /v1/agent-version` | Agent 最新版本号与下载地址，`tether update` 用 |
| `GET /install.sh` | 安装脚本 |
| `GET /download/<file>` | Agent 二进制 |
| `GET /privacy`、`/support`、`/` | 隐私政策、技术支持、介绍页 |
| `GET /healthz` | 存活检查 |
