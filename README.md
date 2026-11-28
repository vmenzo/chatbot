# Telegram 双向私聊转发机器人 (TG Relay Bot)

一个轻量、稳定、支持 **VPS 托管版** 与 **Cloudflare Workers 无服务器免费版** 的 Telegram 双向私聊转发机器人，内置**菜单一键多开 / 多账号隔离部署**。

## 核心特性

- **双部署方案任选**：
  - **VPS 版（Python + SQLite）**：支持 **Polling / Webhook 双模式**、`systemd` 守护进程、`tgbot` 一键交互管理，菜单内直接支持多机器人独立部署。
  - **Cloudflare Workers 版（零服务器免费运行）**：纯 JS 单文件 + Cloudflare KV 存储，支持无浏览器 VPS（API Token）和桌面 OAuth 一键部署，支持多机器人与多 CF 账号切换。
- **无痕双向转发**：支持文字、图片、视频、文件、语音、贴纸等全类型消息转发；管理员直接回复即可无痕送达对方。
- **三层用户 ID 识别机制（彻底修复隐私账号识别失败）**：
  1. **持久化消息映射（SQLite / CF KV）**：同时记录「信息卡片」和「媒体消息」与发送者的映射关系，**回复卡片或直接回复媒体文件均可准确送达**，完全不受用户 Telegram 隐私设置限制。
  2. **卡片显式 ID 兜底**：转发卡片自动附带可一键复制的 `ID: 123456789`，即便清空存储也能通过正则解析。
  3. **实体解析兼容**：保留 `text_mention` / `text_link` 识别，平滑兼容旧版历史消息。
- **完整封禁管理**：支持 `/ban`、`/unban`、`/banlist`，可直接回复用户消息或指定数字 ID 封禁/解封，数据持久化不丢失。
- **全配置可随时修改**：`BOT_TOKEN`、`ADMIN_ID`、`/start` 打招呼文案、`/about` 简介、`/help` 说明均可自定义。

---

## 方案一：VPS 一键部署（Python + systemd）

> 开源发布前，请将下方命令及 `install.sh`、`cf-worker/deploy.sh` 顶部的 `YOUR_USERNAME/tg-relay-bot` 替换为你自己的 GitHub 仓库地址。

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/vmenzo/chatbot/main/install.sh)"
```

或克隆仓库本地运行：

```bash
git clone https://github.com/YOUR_USERNAME/tg-relay-bot.git
cd tg-relay-bot
sudo bash install.sh install
```

安装完成后，随时在终端输入 `tgbot` 打开管理菜单：
- 选 **2** 修改 Token / Admin ID / 欢迎语 / 切换 Webhook 模式
- 选 **8** 一键新增第 2、3 个独立机器人实例（自动生成专属目录、服务和快捷命令 `tgbot-<实例名>`）
- 选 **9** 查看本机所有已部署实例状态

### VPS Webhook 反向代理示例

若选择 Webhook 模式并使用 Nginx/Caddy 提供 HTTPS，在配置向导中将 `WEBHOOK_LISTEN` 保持为 `127.0.0.1`、证书留空，然后配置反代：

```nginx
location /webhook {
    proxy_pass http://127.0.0.1:8443/webhook;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
}
```

---

## 方案二：Cloudflare Workers 一键部署（无需 VPS）

前置要求：任意终端装有 **Node.js 18+** 和 Cloudflare 免费账号（无浏览器 VPS 默认支持直接粘贴 CF API Token 完成认证）。

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/YOUR_USERNAME/tg-relay-bot/main/cf-worker/deploy.sh)
```

或进入克隆后的 `cf-worker/` 目录运行：

```bash
cd tg-relay-bot/cf-worker
bash deploy.sh
```

脚本会自动完成：**CF 认证（支持 API Token 与多账号切换）→ 自动复用/创建专属 KV → 生成独立配置文件 → 部署 Worker → 加密上传密钥 → 自动绑定 Telegram Webhook 与命令菜单**。再次运行并输入不同 Worker 名称即可部署多个互不干扰的机器人。

---

## 命令列表

### 普通用户命令

| 命令 | 说明 |
| :--- | :--- |
| `/start` | 启动对话欢迎语（可自定义 `START_GREETING`） |
| `/help` | 查看使用说明（可自定义 `HELP_TEXT`） |
| `/about` | 查看机器人简介（可自定义 `BOT_ABOUT`） |
| `/ping` | 检查机器人在线状态 |

### 管理员命令

| 命令 | 用法与说明 | 支持版本 |
| :--- | :--- | :--- |
| **直接回复消息** | 回复任意用户卡片或媒体消息，无痕转发给对应用户 | VPS / CF |
| `/ban [用户ID] [原因]` | 封禁用户（支持直接回复用户消息或指定 ID） | VPS / CF |
| `/unban [用户ID]` | 解封用户（支持回复用户消息或指定 ID） | VPS / CF |
| `/banlist` | 查看当前所有被封禁的用户及原因 | VPS / CF |
| `/status` | 查看运行模式、转发状态、封禁人数（VPS 版含内存/CPU） | VPS / CF |
| `/stop` / `/resume` | 暂停 / 恢复接收并转发用户消息 | VPS / CF |
| `/log` | 查看最近 15 条服务日志 | 仅 VPS |
| `/restart` | 重启机器人服务 | 仅 VPS |

## 安全提示

- 切勿将包含真实 `BOT_TOKEN` 的 `.env` 文件或 `data.db` 提交到公开仓库。
- 如果 Token 不慎泄露，请立即在 Telegram 中联系 `@BotFather` 执行 `/revoke` 重置。

## License

MIT
