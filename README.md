# Telegram 双向聊天机器人

一个 Telegram Bot，让用户和管理员直接对话：用户给 Bot 发消息，Bot 转给管理员；管理员直接回复，就能回给用户。不用加好友，不用建群。

## 它能做什么

- **双向转发**：用户发来的文字、图片、文件，原样转给管理员；管理员回复那条消息，就原样转回给用户。
- **封禁管理**：`/ban` 封禁骚扰用户，`/unban` 解封，`/banlist` 查看封禁列表，`/who` 识别消息来自哪个用户。
- **暂停与恢复**：`/stop` 暂停转发，`/resume` 恢复。
- **运行状态**：`/status` 查看运行状态，`/log` 查看最近日志，`/restart` 重启服务。

## 收发是什么样的

用户发消息后，管理员会收到一张卡片：

- 第一行是用户的名字（可以点进对方资料）和 @用户名
- 第二行是北京时间
- 下面是消息内容；图片、文件会原样跟在下面

管理员直接**回复这张卡片**就能回给用户，不用记用户 ID，也不用输任何命令。

## 两种部署方式怎么选

| 方式 | 适合谁 | 需要什么 |
| --- | --- | --- |
| Python long polling（默认） | 有一台 VPS，想省事 | Debian / Ubuntu 服务器、root 权限 |
| Python webhook | 有公网 HTTPS 入口的服务器 | 域名、HTTPS |

两种方式跑的是同一个机器人，功能基本一致。**同一个 Bot 同一时间只能用一种方式**：polling 和 webhook 会冲突，换方式之前要先停掉正在跑的那一边。

开始之前，请先准备好下面两样东西：

1. **Telegram Bot Token**：在 Telegram 里找 `@BotFather`，发送 `/newbot` 按提示创建一个机器人，创建成功后会得到一串 Token，形如 `123456789:AAE...`。
2. **管理员 Telegram 数字 ID**：在 Telegram 里找 `@userinfobot`，随便发一条消息，它会回复你的数字 ID。注意：要的是纯数字 ID，不是 `@用户名`。

---

## 方式一：Python 一行安装（VPS，推荐）

### 要求

- Debian 11+ / Ubuntu 22.04+（需要 Python 3.9+）
- 带 systemd 的系统
- root 权限

### 安装

直接复制下面命令安装（先下载到临时文件，下载成功才执行；直接用 `bash -c "$(curl ...)"` 的写法下载失败时会静默退出、退出码还是 0，看起来像装完了，实际什么都没装）：

```bash
curl -fsSL https://raw.githubusercontent.com/vmenzo/chatbot/main/install.sh -o /tmp/chatbot-install.sh && sudo bash /tmp/chatbot-install.sh
```

安装脚本分 8 步走完，全程有中文提示：

1. 检查运行环境（root 权限、systemd）
2. 收集配置（下面这几项）
3. 安装前确认（先给你看一张汇总表，确认了才动手）
4. 安装系统依赖（Python 3、curl 等）
5. 下载程序文件
6. 创建 Python 虚拟环境并安装依赖
7. 写入配置文件
8. 注册 systemd 服务并启动，启动后会检查服务是不是真的起来了

安装时会问你：

- Telegram Bot Token（输入时不回显；格式不对会提醒你重贴）
- 管理员 Telegram 数字 ID（只接受纯数字，输错了可以重输）
- 管理员显示名（可选，留空则自动识别你的 Telegram 名字）
- 部署模式：`1` long polling（默认，不用域名最省事）或 `2` webhook（需要公网 HTTPS）

选 webhook 时还会问：本机监听地址（默认 `0.0.0.0`）、监听端口（默认 `8080`）、Webhook 路径（默认 `telegram`）、公网域名或完整 URL、Webhook Secret（可选）。

只填域名也可以，脚本会自动补成完整地址，例如：

```text
Webhook 路径 [默认 telegram]: （直接回车）
请输入公网域名或完整 URL: example.com
```

自动补成：

```text
https://example.com/telegram
```

按部署模式的不同，安装脚本会下载不同的文件：

- long polling：只下载 `chatbot.py` 和 `requirements.txt`
- webhook：下载 `chatbot.py`、`requirements.txt` 和 `requirements-webhook.txt`

### 装完之后

```bash
# 查看运行状态
systemctl status chatbot.service

# 实时查看日志
journalctl -u chatbot.service -f

# 重启机器人
systemctl restart chatbot.service

# 停止机器人
systemctl stop chatbot.service
```

### 改配置、卸载

- 改 Token 或管理员 ID：编辑 `/etc/chatbot.env`，再运行 `systemctl restart chatbot.service` 即可生效。
- 卸载：先停掉服务，再删掉相关文件：

```bash
systemctl disable --now chatbot.service
rm -rf /opt/chatbot /etc/chatbot.env /etc/systemd/system/chatbot.service
systemctl daemon-reload
```

---

## 方式二：Python 手动运行（不用安装脚本）

如果你不想用安装脚本，也可以自己准备环境变量后直接运行。先装依赖（建议先建虚拟环境，`python3 -m venv venv` 再 `source venv/bin/activate`）：

```bash
pip install -r requirements.txt
```

webhook 模式还要多装一个：

```bash
pip install -r requirements-webhook.txt
```

不装依赖直接跑会报 `ModuleNotFoundError: No module named 'telegram'`。

需要的环境变量（也可以参考仓库里的 `.env.example`）：

| 环境变量 | 说明 | 默认值 |
| --- | --- | --- |
| `TELEGRAM_BOT_TOKEN` | Bot Token（必填） | — |
| `TELEGRAM_ADMIN_ID` | 管理员数字 ID（必填） | — |
| `ADMIN_DISPLAY_NAME` | 管理员显示名（可选） | 自动识别 |
| `CHATBOT_SERVICE_NAME` | systemd 服务名（可选） | `chatbot.service` |
| `CHATBOT_DATA_DIR` | 数据存放目录（可选） | 程序所在目录 |
| `CHATBOT_MODE` | `polling` 或 `webhook`（可选） | `polling` |
| `CHATBOT_WEBHOOK_LISTEN` | webhook 本机监听地址 | `0.0.0.0` |
| `CHATBOT_WEBHOOK_PORT` | webhook 本机监听端口 | `8080` |
| `CHATBOT_WEBHOOK_PATH` | webhook 路径 | `telegram` |
| `CHATBOT_WEBHOOK_URL` | 公网 webhook 地址（webhook 模式必填） | — |
| `CHATBOT_WEBHOOK_SECRET` | webhook 校验密钥（可选） | — |

默认 long polling，直接运行：

```bash
CHATBOT_MODE=polling python chatbot.py
```

用 Python webhook，需要提供公网 HTTPS 地址：

```bash
CHATBOT_MODE=webhook \
CHATBOT_WEBHOOK_LISTEN=0.0.0.0 \
CHATBOT_WEBHOOK_PORT=8080 \
CHATBOT_WEBHOOK_PATH=telegram \
CHATBOT_WEBHOOK_URL=https://你的域名/telegram \
CHATBOT_WEBHOOK_SECRET=自定义密钥 \
python chatbot.py
```

封禁列表和消息映射保存在数据目录的 `banned_users.json` 和 `admin_message_map.json` 里。

---

## 命令菜单

### 用户命令

| 命令 | 作用 |
| --- | --- |
| `/start` | 开始使用 |
| `/help` | 使用说明 |
| `/about` | 关于 |
| `/ping` | 检查机器人是否在线 |

### 管理员命令

| 命令 | 作用 |
| --- | --- |
| `/status` | 运行状态 |
| `/log` | 最近日志 |
| `/stop` | 暂停转发 |
| `/resume` | 恢复转发 |
| `/ban` | 封禁用户（回复用户卡片发送，或 `/ban 用户ID`） |
| `/unban` | 解除封禁 |
| `/banlist` | 封禁列表 |
| `/who` | 识别被回复消息来自哪个用户 |
| `/restart` | 重启服务 |

---

## 常见问题

**收不到用户消息了怎么办？**

先看服务在不在跑：`systemctl status chatbot.service`，再看日志：`journalctl -u chatbot.service -f`。webhook 模式还可以检查 webhook 是否还在：

```bash
curl "https://api.telegram.org/bot<你的Token>/getWebhookInfo"
```

**换了部署方式，机器人没反应？**

同一个 Bot 同一时间只能用一种方式。如果之前是 polling，改成 webhook 后要停掉原来跑着的 Python 服务；如果之前是 webhook，改回 polling 之前要先删掉 webhook（之前设的 webhook 会一直留着，polling 收不到消息）。

**换 Token 或管理员 ID 怎么办？**

改 `/etc/chatbot.env`，再 `systemctl restart chatbot.service`。

**换 Webhook Secret 怎么办？**

Secret 既放在 webhook 地址的路径末尾，也作为 `secret_token` 传给 Telegram，轮换时两处要一起换。改 `/etc/chatbot.env` 里的 `CHATBOT_WEBHOOK_SECRET`，再 `systemctl restart chatbot.service`，启动时会重新设置 webhook。

**管理员回复没有转给用户？**

请回复机器人转发的那张卡片（或媒体消息），不要直接发新消息。直接发的新消息机器人不知道要转给谁，会忽略。

---

## 目录结构

```text
chatbot.py                Python 版主程序
install.sh                Python 版一键安装脚本
requirements.txt          Python 版依赖
requirements-webhook.txt  Python webhook 版额外依赖
.env.example              Python 版配置模板
```
