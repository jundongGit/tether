# Tether

用 iPhone 远程使用自己 Mac 上的 Claude Code，并远程查看、操控 Mac 屏幕。手机与 Mac 之间的内容全部端到端加密，中转服务器只转发密文。

Tether is a self-hosted bridge between an iPhone and your own Mac: chat with Claude Code running on the Mac, and view or control the Mac screen over WebRTC. All traffic between phone and Mac is end-to-end encrypted; the relay only forwards ciphertext.

> Tether is an independent project and is not affiliated with Anthropic. Claude Code is a product of Anthropic PBC.

## 组成

| 目录 | 内容 | 技术 |
|---|---|---|
| `relay/` | 中转服务器：转发密文、APNs 推送、WebRTC 信令与 ICE 下发、托管安装脚本和下载文件 | Node 22 + Express + TypeScript |
| `agent/` | Mac 端命令行与后台服务 `tether`：配对、调用本机 Claude Code、管理屏幕助手 | Bun（编译成单文件） |
| `screen-mac/` | Mac 屏幕助手 Tether Screen：屏幕采集、编码、输入注入 | Swift + ScreenCaptureKit + WebRTC |
| `ios/` | 两个 iPhone App：Tether（Claude Code 对话）、Tether Screen（远程屏幕） | SwiftUI + WebRTC，XcodeGen 生成工程 |
| `site/` | 首页、隐私政策、技术支持页、`install.sh` 安装脚本 | 静态页面，由 relay 托管 |
| `PROTOCOL.md` | 配对、密钥、加密与接口协议 | |

## 需要替换的占位符

源码里的账号标识均为占位符，部署前全局替换为自己的值：

| 占位符 | 含义 |
|---|---|
| `relay.example.com` | 中转服务器域名（App、agent、安装脚本、页面里都会用到） |
| `com.example` | Bundle ID 前缀（iOS / macOS App、LaunchAgent 标签、钥匙串访问组） |
| `YOUR_TEAM_ID` | Apple 开发者团队 ID |
| `YOUR_NAME` | Developer ID 证书上的名称 |
| `YOUR_ASC_KEY_ID` / `YOUR_ASC_ISSUER_ID` | App Store Connect API 密钥 ID 与 Issuer ID（发版脚本使用，私钥放在 `~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8`） |
| `YOUR_APNS_KEY_ID` | APNs 推送密钥 ID |
| `YOUR COMPANY` / `support@example.com` | 页面上的运营方名称与联系邮箱 |

```bash
grep -rnE "relay\.example\.com|com\.example|YOUR_" .
```

## 部署中转服务器

```bash
cp relay.env.example relay.env        # 按需填写
mkdir -p secrets data/download
cp AuthKey_XXXX.p8 secrets/apns.p8    # APNs 推送密钥
docker compose up -d relay
```

- 不需要推送时，删掉 `docker-compose.yml` 里 relay 的 `APNS_*` 变量和 `secrets/apns.p8` 挂载。
- 对外以 HTTPS 暴露 relay 容器的 8080 端口（反向代理或 Cloudflare Tunnel 均可）。`docker-compose.yml` 默认接入外部网络 `npm_network`，按自己的反向代理调整。
- 远程屏幕跨网络连接需要 TURN 中转：在 `relay.env` 填 Cloudflare Realtime TURN 的 `CF_TURN_KEY_ID` 与 `CF_TURN_KEY_TOKEN`，relay 会为每次连接签发临时凭据；不填时只下发 STUN，手机与 Mac 不在同一网络时可能无法连通。
- `data/download/` 存放 Mac 端安装文件：`tether-darwin-arm64`、`tether-darwin-x64`、`TetherScreen.zip`、`SHA256SUMS`；`data/agent-version.json` 形如 `{"version":"1.1.2","screen":"1.0.6"}`，`tether update` 据此判断是否需要更新。
- `demo` 服务是给 App 审核使用的演示 Mac，可不部署。

## 编译 Mac 端

```bash
# agent（需要 Bun）
cd agent && bun install && ./release.sh          # 产物在 agent/dist/

# 屏幕助手（需要 Xcode、XcodeGen）
cd screen-mac && ./release.sh                     # 产物 screen-mac/dist/TetherScreen.zip
```

两个 release 脚本都会用 Developer ID 签名并公证。把产物复制到 relay 的 `data/download/` 并更新 `SHA256SUMS` 与 `agent-version.json` 后，用户在 Mac 上执行：

```bash
curl -fsSL https://relay.example.com/install.sh | sh
```

屏幕助手首次运行需要在「系统设置 → 隐私与安全性」授予「屏幕录制」与「辅助功能」权限。

## 编译 iPhone App

```bash
cd ios
xcodegen generate
open Tether.xcodeproj
```

- `ios/project.yml` 里的 `DEVELOPMENT_TEAM` 与 Bundle ID 改成自己的。
- 上传 TestFlight：`./testflight-screen.sh <版本号>`。首次需运行 `python3 setup-signing-screen.py` 创建 App ID 与描述文件；如需自动分配测试组，在 `ios/.asc-app-id-screen` 写入 App Store Connect 里的 App ID。

## 安全

- 不要把 `relay.env`、`secrets/`、`*.p8` 提交到仓库（已在 `.gitignore` 中排除）。
- 协议细节见 `PROTOCOL.md`。

## License

MIT
