# Telegram 双向私聊转发机器人 (TG Relay Bot)

一个轻量、稳定、零外部数据库依赖的 Telegram 双向私聊转发机器人，基于 `python-telegram-bot` 与内建 `SQLite` 构建，支持 **Polling / Webhook 双模式**，提供 Linux 一键安装与 `systemd` 后台托管脚本。

## 核心特性

- **无痕双向转发**：支持文字、图片、视频、文件、语音、贴纸等全类型消息转发；管理员直接回复即可无痕送达对方。
- **Polling / Webhook 双模式自由切换**：默认开箱即用的 Polling 轮询模式；也可一键切换至 Webhook 回调模式（内置 `Secret Token` 请求鉴权，支持 Nginx/Caddy 反代或直连 SSL 证书）。
- **全配置可随时修改**：`BOT_TOKEN`、`ADMIN_ID`、`/start` 打招呼文案、`/about` 简介、`/help` 说明及运行模式全部抽离至 `.env`，随时运行 `tgbot config` 交互式修改并自动热重启。
- **三层用户 ID 识别机制（彻底修复隐私账号识别失败）**：
  1. **SQLite 持久化消息映射**：同时记录「信息卡片」和「媒体消息」与发送者的映射关系，**回复卡片或直接回复媒体文件均可准确送达**，完全不受用户 Telegram 隐私设置限制。
  2. **卡片显式 ID 兜底**：转发卡片自动附带可一键复制的 `ID: 123456789`，即便清空数据库也能通过正则解析。
  3. **实体解析兼容**：保留 `text_mention` / `text_link` 识别，平滑兼容旧版历史消息。
- **完整封禁管理**：支持 `/ban`、`/unban`、`/banlist`，可直接回复用户消息或指定数字 ID 封禁/解封，数据持久化至 SQLite，重启不丢失。
- **内置运维命令**：在 Telegram 内直接查看服务运行模式与资源占用（`/status`）、最近日志（`/log`）、暂停/恢复转发（`/stop`、`/resume`）以及重启服务（`/restart`）。

## 一键安装

> 开源发布前，请将下方命令及 `install.sh` 顶部的 `YOUR_USERNAME/tg-relay-bot` 替换为你自己的 GitHub 仓库地址。

```bash
sudo bash -c "$(curl -fsSL https://raw.githubusercontent.com/vmenzo/chatbot/main/install.sh)"
```

或者克隆仓库后在本地运行：

```bash
git clone https://github.com/YOUR_USERNAME/tg-relay-bot.git
cd tg-relay-bot
sudo bash install.sh install
```

安装完成后，随时在终端输入 `tgbot` 即可打开交互式管理菜单（修改 Token/ID/欢迎语/Webhook、更新代码、查看状态/日志、重启、卸载）。

## Webhook 反向代理示例

若选择 Webhook 模式并使用 Nginx/Caddy 提供 HTTPS，在配置向导中将 `WEBHOOK_LISTEN` 保持为 `127.0.0.1`、证书留空，然后配置反代即可：

### Nginx

```nginx
location /webhook {
    proxy_pass http://127.0.0.1:8443/webhook;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
}
```

### Caddy

```caddyfile
bot.example.com {
    reverse_proxy /webhook 127.0.0.1:8443
}
```

## 命令列表

### 普通用户命令

| 命令 | 说明 |
| :--- | :--- |
| `/start` | 启动对话欢迎语（可在 `.env` 中自定义 `START_GREETING`） |
| `/help` | 查看使用说明（可在 `.env` 中自定义 `HELP_TEXT`） |
| `/about` | 查看机器人简介（可在 `.env` 中自定义 `BOT_ABOUT`） |
| `/ping` | 检查机器人在线状态 |

### 管理员命令

| 命令 | 用法与说明 |
| :--- | :--- |
| **直接回复消息** | 回复任意用户卡片或媒体消息，无痕转发给对应用户 |
| `/ban [用户ID] [原因]` | 封禁用户（支持直接回复用户消息 `/ban 广告`，或指定 ID `/ban 123456 广告`） |
| `/unban [用户ID]` | 解封用户（支持回复用户消息或指定 ID） |
| `/banlist` | 查看当前所有被封禁的用户及原因 |
| `/status` | 查看 `systemd` 运行状态、当前模式（Polling/Webhook）、内存/CPU 占用与封禁人数 |
| `/log` | 查看最近 15 条服务日志 |
| `/stop` / `/resume` | 暂停 / 恢复接收并转发用户消息（重启后保持状态） |
| `/restart` | 重启机器人服务 |

## 安全提示

- 切勿将包含真实 `BOT_TOKEN` 的 `.env` 文件或 `data.db` 提交到公开仓库。
- 如果 Token 不慎泄露，请立即在 Telegram 中联系 `@BotFather` 执行 `/revoke` 重置。

## License

MIT
