#!/usr/bin/env python3
"""
Telegram 双向私聊转发机器人（支持 Polling / Webhook 双模式、封禁管理与持久化 ID 映射）
"""

import os
import re
import sys
import sqlite3
import logging
import traceback
import subprocess as sp
from pathlib import Path
from html import escape
from datetime import datetime, timedelta, timezone

from telegram import Update, BotCommand, BotCommandScopeDefault, BotCommandScopeChat
from telegram.error import Forbidden, BadRequest
from telegram.ext import (
    ApplicationBuilder,
    CommandHandler,
    MessageHandler,
    filters,
    ContextTypes,
)

# ================= 日志与配置加载 =================

logging.basicConfig(
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
    level=logging.INFO,
    stream=sys.stderr,
)
logger = logging.getLogger("tg-relay-bot")
# 降低 httpx 日志级别，防止 Bot Token 明文打印到系统日志中
logging.getLogger("httpx").setLevel(logging.WARNING)

BASE_DIR = Path(__file__).resolve().parent


def unescape_env_value(raw: str) -> str:
    """解析 .env 单/双引号值并还原转义字符"""
    value = raw.strip()
    if len(value) >= 2 and value[0] == '"' and value[-1] == '"':
        inner = value[1:-1]
        return inner.replace('\\"', '"').replace("\\\\", "\\")
    if len(value) >= 2 and value[0] == "'" and value[-1] == "'":
        return value[1:-1]
    return value


def load_dotenv(env_path: Path) -> None:
    """轻量级 .env 加载器（无需额外依赖，不覆盖已有环境变量）"""
    if not env_path.is_file():
        return
    for raw_line in env_path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        if not key:
            continue
        os.environ.setdefault(key, unescape_env_value(value))


def env_int(name: str, default: int) -> int:
    """安全读取整型环境变量，空值或非法值自动回退默认值"""
    raw = os.getenv(name, "").strip()
    if not raw:
        return default
    try:
        return int(raw)
    except ValueError:
        logger.warning("环境变量 %s='%s' 不是有效整数，已回退默认值 %d", name, raw, default)
        return default


load_dotenv(BASE_DIR / ".env")

# 基础凭证与服务配置
TOKEN = os.getenv("BOT_TOKEN", "").strip()
ADMIN_ID_STR = os.getenv("ADMIN_ID", "").strip()
SERVICE_NAME = os.getenv("SERVICE_NAME", "chatbot.service").strip() or "chatbot.service"
DB_PATH = Path(os.getenv("DB_PATH", str(BASE_DIR / "data.db"))).expanduser()
TIMEZONE_OFFSET = env_int("TIMEZONE_OFFSET", 8)

# 自定义文案（均支持在 .env 中修改，使用 \n 换行）
START_GREETING = os.getenv(
    "START_GREETING",
    "你好！请直接发送您的问题或信息，我会第一时间转达。",
).replace("\\n", "\n")

ADMIN_GREETING = os.getenv(
    "ADMIN_GREETING",
    "👋 管理员您好！双向回复机器人已启动，准备接收消息。",
).replace("\\n", "\n")

BOT_ABOUT = os.getenv(
    "BOT_ABOUT",
    "🛠 这里是双向私聊机器人。\\n\\n请直接发送消息，管理员看到后会第一时间回复。",
).replace("\\n", "\n")

HELP_TEXT = os.getenv(
    "HELP_TEXT",
    "💡 <b>使用说明</b>\\n\\n"
    "本机器人用于与管理员直接沟通。您无需使用任何特殊格式，直接向我发送：\\n"
    "• 文字消息\\n"
    "• 报错截图 / 照片\\n"
    "• 日志文件\\n\\n"
    "管理员看到后会第一时间回复您。",
).replace("\\n", "\n")

# 封禁与数据保留策略
BAN_SILENT = os.getenv("BAN_SILENT", "true").strip().lower() in ("1", "true", "yes", "on")
MSG_MAP_RETENTION_DAYS = env_int("MSG_MAP_RETENTION_DAYS", 90)

# 运行模式：polling（默认）或 webhook
RUN_MODE = os.getenv("RUN_MODE", "polling").strip().lower() or "polling"
WEBHOOK_URL = os.getenv("WEBHOOK_URL", "").strip()
WEBHOOK_LISTEN = os.getenv("WEBHOOK_LISTEN", "127.0.0.1").strip() or "127.0.0.1"
WEBHOOK_PORT = env_int("WEBHOOK_PORT", 8443)
WEBHOOK_PATH = os.getenv("WEBHOOK_PATH", "webhook").strip().lstrip("/")
WEBHOOK_SECRET_TOKEN = os.getenv("WEBHOOK_SECRET_TOKEN", "").strip()
WEBHOOK_CERT = os.getenv("WEBHOOK_CERT", "").strip()
WEBHOOK_KEY = os.getenv("WEBHOOK_KEY", "").strip()

TZ = timezone(timedelta(hours=TIMEZONE_OFFSET))


def parse_admin_id(raw_value: str) -> int:
    if not raw_value or not raw_value.lstrip("-").isdigit():
        raise ValueError("环境变量 ADMIN_ID 未配置或不是有效的数字 ID")
    return int(raw_value)


def build_webhook_url(base_url: str, path: str) -> str:
    """规范化拼接 Webhook 公网回调地址"""
    clean_base = base_url.strip().rstrip("/")
    clean_path = path.strip().strip("/")
    if not clean_base:
        raise ValueError("Webhook 模式必须配置 WEBHOOK_URL（例如 https://bot.example.com）")
    if not clean_base.startswith("https://"):
        raise ValueError("Telegram Webhook 要求 WEBHOOK_URL 必须以 https:// 开头")
    if not clean_path:
        return clean_base
    if clean_base.endswith(f"/{clean_path}"):
        return clean_base
    return f"{clean_base}/{clean_path}"


ADMIN_ID = int(ADMIN_ID_STR) if ADMIN_ID_STR.lstrip("-").isdigit() else 0


# ================= SQLite 持久化层 =================

class BotStorage:
    """管理消息映射、用户信息缓存、封禁列表与运行状态"""

    def __init__(self, db_path: Path):
        self.db_path = db_path
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._init_db()

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(str(self.db_path), timeout=10)
        conn.row_factory = sqlite3.Row
        return conn

    def _init_db(self) -> None:
        with self._connect() as conn:
            conn.executescript(
                """
                PRAGMA journal_mode=WAL;

                CREATE TABLE IF NOT EXISTS msg_map (
                    admin_msg_id INTEGER PRIMARY KEY,
                    user_id      INTEGER NOT NULL,
                    user_msg_id  INTEGER,
                    created_at   TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS idx_msg_map_created_at ON msg_map(created_at);

                CREATE TABLE IF NOT EXISTS users (
                    user_id    INTEGER PRIMARY KEY,
                    username   TEXT DEFAULT '',
                    first_name TEXT DEFAULT '',
                    updated_at TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS banned_users (
                    user_id    INTEGER PRIMARY KEY,
                    username   TEXT DEFAULT '',
                    first_name TEXT DEFAULT '',
                    reason     TEXT DEFAULT '',
                    banned_at  TEXT NOT NULL
                );

                CREATE TABLE IF NOT EXISTS bot_state (
                    key   TEXT PRIMARY KEY,
                    value TEXT NOT NULL
                );
                """
            )
        self.prune_old_mappings(MSG_MAP_RETENTION_DAYS)

    # ── 消息映射（彻底解决用户 ID 识别不到的问题） ──

    def save_msg_mapping(self, admin_msg_id: int, user_id: int, user_msg_id: int | None = None) -> None:
        now = datetime.now(TZ).strftime("%Y-%m-%d %H:%M:%S")
        with self._connect() as conn:
            conn.execute(
                """
                INSERT OR REPLACE INTO msg_map (admin_msg_id, user_id, user_msg_id, created_at)
                VALUES (?, ?, ?, ?)
                """,
                (admin_msg_id, user_id, user_msg_id, now),
            )

    def get_user_id_by_admin_msg(self, admin_msg_id: int) -> int | None:
        with self._connect() as conn:
            row = conn.execute(
                "SELECT user_id FROM msg_map WHERE admin_msg_id = ?",
                (admin_msg_id,),
            ).fetchone()
            return int(row["user_id"]) if row else None

    def prune_old_mappings(self, days: int) -> None:
        if days <= 0:
            return
        cutoff = (datetime.now(TZ) - timedelta(days=days)).strftime("%Y-%m-%d %H:%M:%S")
        with self._connect() as conn:
            conn.execute("DELETE FROM msg_map WHERE created_at < ?", (cutoff,))

    # ── 用户信息缓存 ──

    def upsert_user(self, user_id: int, username: str | None, display_name: str | None) -> None:
        now = datetime.now(TZ).strftime("%Y-%m-%d %H:%M:%S")
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO users (user_id, username, first_name, updated_at)
                VALUES (?, ?, ?, ?)
                ON CONFLICT(user_id) DO UPDATE SET
                    username   = excluded.username,
                    first_name = excluded.first_name,
                    updated_at = excluded.updated_at
                """,
                (user_id, username or "", display_name or "", now),
            )

    def get_user(self, user_id: int) -> dict | None:
        with self._connect() as conn:
            row = conn.execute(
                "SELECT user_id, username, first_name FROM users WHERE user_id = ?",
                (user_id,),
            ).fetchone()
            return dict(row) if row else None

    # ── 封禁管理 ──

    def is_banned(self, user_id: int) -> bool:
        with self._connect() as conn:
            row = conn.execute(
                "SELECT 1 FROM banned_users WHERE user_id = ?",
                (user_id,),
            ).fetchone()
            return row is not None

    def ban_user(self, user_id: int, reason: str = "") -> dict:
        cached = self.get_user(user_id) or {}
        username = cached.get("username", "")
        first_name = cached.get("first_name", "")
        now = datetime.now(TZ).strftime("%Y-%m-%d %H:%M:%S")
        with self._connect() as conn:
            conn.execute(
                """
                INSERT INTO banned_users (user_id, username, first_name, reason, banned_at)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(user_id) DO UPDATE SET
                    username   = CASE WHEN excluded.username != '' THEN excluded.username ELSE banned_users.username END,
                    first_name = CASE WHEN excluded.first_name != '' THEN excluded.first_name ELSE banned_users.first_name END,
                    reason     = excluded.reason,
                    banned_at  = excluded.banned_at
                """,
                (user_id, username, first_name, reason.strip(), now),
            )
        return {
            "user_id": user_id,
            "username": username,
            "first_name": first_name,
            "reason": reason.strip(),
            "banned_at": now,
        }

    def unban_user(self, user_id: int) -> bool:
        with self._connect() as conn:
            cur = conn.execute("DELETE FROM banned_users WHERE user_id = ?", (user_id,))
            return cur.rowcount > 0

    def list_banned_users(self) -> list[dict]:
        with self._connect() as conn:
            rows = conn.execute(
                """
                SELECT user_id, username, first_name, reason, banned_at
                FROM banned_users
                ORDER BY banned_at DESC
                """
            ).fetchall()
            return [dict(r) for r in rows]

    # ── 持久化状态（如暂停开关） ──

    def get_state(self, key: str, default: str = "") -> str:
        with self._connect() as conn:
            row = conn.execute("SELECT value FROM bot_state WHERE key = ?", (key,)).fetchone()
            return row["value"] if row else default

    def set_state(self, key: str, value: str) -> None:
        with self._connect() as conn:
            conn.execute(
                "INSERT OR REPLACE INTO bot_state (key, value) VALUES (?, ?)",
                (key, value),
            )


storage: BotStorage | None = None


def get_storage() -> BotStorage:
    global storage
    if storage is None:
        storage = BotStorage(DB_PATH)
    return storage


# ================= 核心工具函数 =================

ID_LINE_PATTERN = re.compile(r"(?:^|\s)ID:\s*(\d+)\b")


def resolve_target_user_id(reply_to, store: BotStorage) -> int | None:
    """
    三层兜底识别目标用户 ID：
    1. SQLite msg_map 映射表（支持卡片消息 & 媒体消息，完全不受用户隐私设置影响）
    2. 卡片文本/说明中的显式 `ID: 123456` 正则匹配
    3. Telegram 实体中的 text_mention / text_link（兼容旧版历史消息）
    """
    if reply_to is None:
        return None

    # 第 1 层：数据库精确映射（最可靠）
    msg_id = getattr(reply_to, "message_id", None)
    if msg_id is not None:
        mapped_id = store.get_user_id_by_admin_msg(msg_id)
        if mapped_id is not None:
            return mapped_id

    # 第 2 层：显式 ID 文本正则兜底
    text_content = getattr(reply_to, "text", None) or getattr(reply_to, "caption", None) or ""
    match = ID_LINE_PATTERN.search(text_content)
    if match:
        return int(match.group(1))

    # 第 3 层：Telegram 实体解析（兼容升级前的旧消息卡片）
    entities = getattr(reply_to, "entities", None) or getattr(reply_to, "caption_entities", None) or []
    for entity in entities:
        if getattr(entity, "type", None) == "text_mention" and getattr(entity, "user", None):
            return int(entity.user.id)
        url = getattr(entity, "url", None) or ""
        if getattr(entity, "type", None) == "text_link" and "tg://user?id=" in url:
            uid_part = url.split("tg://user?id=", 1)[-1].split("&", 1)[0]
            if uid_part.isdigit():
                return int(uid_part)

    return None


def safe_int(value: str | None, default: int = 0) -> int:
    """安全解析 systemd 输出的数值（兼容 [not set] / infinity 等非数字值）"""
    if value is None:
        return default
    text = str(value).strip()
    if text.isdigit():
        return int(text)
    return default


def format_user_label(user_id: int, first_name: str = "", username: str = "") -> str:
    name_part = escape(first_name) if first_name else f"用户 {user_id}"
    uname_part = f" (@{escape(username)})" if username else ""
    return f"<b>{name_part}</b>{uname_part} [<code>{user_id}</code>]"


def format_banlist_html(banned: list[dict], max_len: int = 3850) -> str:
    """按整行安全拼接封禁列表 HTML，避免截断破坏标签"""
    header = f"🚫 <b>封禁列表（共 {len(banned)} 人）</b>\n"
    lines = [header]
    total_len = len(header)
    shown = 0

    for idx, item in enumerate(banned, start=1):
        label = format_user_label(item["user_id"], item["first_name"], item["username"])
        reason_text = f" | 原因：{escape(item['reason'])}" if item["reason"] else ""
        entry = f"{idx}. {label}{reason_text}\n   <code>{item['banned_at']}</code>"
        if total_len + len(entry) + 1 > max_len:
            lines.append(f"\n…（列表过长，仅展示前 {shown} 条）")
            break
        lines.append(entry)
        total_len += len(entry) + 1
        shown += 1

    return "\n".join(lines)


async def check_banned_user(update: Update) -> bool:
    """检查非管理员用户是否已被封禁；若已封禁返回 True"""
    msg = update.message
    if not msg or not msg.from_user:
        return True
    uid = msg.from_user.id
    if uid == ADMIN_ID:
        return False
    if get_storage().is_banned(uid):
        if not BAN_SILENT:
            await msg.reply_text("🚫 您已被管理员限制使用本机器人。")
        return True
    return False


# ================= 用户命令 =================

async def start(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not update.message or not update.message.from_user:
        return
    if update.message.from_user.id == ADMIN_ID:
        await register_admin_commands(context.bot)
        await update.message.reply_text(ADMIN_GREETING)
        return
    if await check_banned_user(update):
        return
    user = update.message.from_user
    get_storage().upsert_user(user.id, user.username, user.full_name or user.first_name)
    await update.message.reply_text(START_GREETING)


async def help_command(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not update.message or not update.message.from_user:
        return
    if update.message.from_user.id == ADMIN_ID:
        await update.message.reply_text(
            "🛠 <b>管理员指令速查</b>\n\n"
            "• 直接<b>回复</b>用户卡片或媒体消息 → 无痕回复用户\n"
            "• <code>/ban [用户ID] [原因]</code> → 封禁用户（可直接回复用户消息）\n"
            "• <code>/unban [用户ID]</code> → 解封用户（可直接回复用户消息）\n"
            "• <code>/banlist</code> → 查看封禁列表\n"
            "• <code>/status</code> → 查看服务运行状态\n"
            "• <code>/log</code> → 查看最近运行日志\n"
            "• <code>/stop</code> / <code>/resume</code> → 暂停 / 恢复消息转发\n"
            "• <code>/restart</code> → 重启机器人服务",
            parse_mode="HTML",
        )
        return
    if await check_banned_user(update):
        return
    try:
        await update.message.reply_text(HELP_TEXT, parse_mode="HTML")
    except BadRequest:
        await update.message.reply_text(HELP_TEXT)


async def about_command(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not update.message or not update.message.from_user:
        return
    if update.message.from_user.id == ADMIN_ID:
        return
    if await check_banned_user(update):
        return
    await update.message.reply_text(BOT_ABOUT)


async def ping_command(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not update.message or not update.message.from_user:
        return
    if update.message.from_user.id == ADMIN_ID:
        await update.message.reply_text(f"🏓 Pong! 管理员模式在线（{RUN_MODE.upper()} 模式）。")
        return
    if await check_banned_user(update):
        return
    await update.message.reply_text("🏓 Pong! 机器人后台服务运行正常。")


# ================= 管理员封禁命令 =================

async def admin_ban(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not update.message or not update.message.from_user:
        return
    if update.message.from_user.id != ADMIN_ID:
        return

    store = get_storage()
    reply_to = update.message.reply_to_message
    args = context.args or []

    target_id: int | None = None
    reason = ""

    if reply_to:
        target_id = resolve_target_user_id(reply_to, store)
        reason = " ".join(args).strip()
        if target_id is None:
            await update.message.reply_text(
                "❌ 无法从所回复的消息中识别用户 ID，请使用 <code>/ban 用户ID [原因]</code>。",
                parse_mode="HTML",
            )
            return
    elif args:
        if not args[0].lstrip("-").isdigit():
            await update.message.reply_text(
                "❌ 用户 ID 必须是纯数字。\n用法：<code>/ban 用户ID [原因]</code>，或回复用户消息发送 <code>/ban [原因]</code>。",
                parse_mode="HTML",
            )
            return
        target_id = int(args[0])
        reason = " ".join(args[1:]).strip()
    else:
        await update.message.reply_text(
            "💡 <b>封禁用法</b>\n"
            "• 回复用户消息（卡片或媒体均可）发送：<code>/ban [原因]</code>\n"
            "• 或直接指定 ID：<code>/ban 123456789 [原因]</code>",
            parse_mode="HTML",
        )
        return

    if target_id == ADMIN_ID:
        await update.message.reply_text("⚠️ 不能封禁管理员自己。")
        return

    info = store.ban_user(target_id, reason=reason)
    label = format_user_label(info["user_id"], info["first_name"], info["username"])
    reason_line = f"\n📝 原因：{escape(info['reason'])}" if info["reason"] else ""
    await update.message.reply_text(
        f"🚫 <b>已封禁用户</b>\n👤 {label}{reason_line}\n🕐 时间：<code>{info['banned_at']}</code>",
        parse_mode="HTML",
    )


async def admin_unban(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not update.message or not update.message.from_user:
        return
    if update.message.from_user.id != ADMIN_ID:
        return

    store = get_storage()
    reply_to = update.message.reply_to_message
    args = context.args or []

    target_id: int | None = None

    if reply_to:
        target_id = resolve_target_user_id(reply_to, store)
        if target_id is None:
            await update.message.reply_text(
                "❌ 无法从所回复的消息中识别用户 ID，请使用 <code>/unban 用户ID</code>。",
                parse_mode="HTML",
            )
            return
    elif args and args[0].lstrip("-").isdigit():
        target_id = int(args[0])
    else:
        await update.message.reply_text(
            "💡 <b>解封用法</b>\n"
            "• 回复用户消息发送：<code>/unban</code>\n"
            "• 或直接指定 ID：<code>/unban 123456789</code>",
            parse_mode="HTML",
        )
        return

    removed = store.unban_user(target_id)
    if removed:
        cached = store.get_user(target_id) or {}
        label = format_user_label(target_id, cached.get("first_name", ""), cached.get("username", ""))
        await update.message.reply_text(f"✅ 已解除封禁：{label}", parse_mode="HTML")
    else:
        await update.message.reply_text(
            f"ℹ️ 用户 <code>{target_id}</code> 当前不在封禁列表中。",
            parse_mode="HTML",
        )


async def admin_banlist(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not update.message or not update.message.from_user:
        return
    if update.message.from_user.id != ADMIN_ID:
        return

    banned = get_storage().list_banned_users()
    if not banned:
        await update.message.reply_text("✅ 当前封禁列表为空。")
        return

    await update.message.reply_text(format_banlist_html(banned), parse_mode="HTML")


# ================= 管理员运维命令 =================

async def admin_status(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not update.message or not update.message.from_user:
        return
    if update.message.from_user.id != ADMIN_ID:
        return
    try:
        r = sp.run(
            [
                "systemctl", "show", SERVICE_NAME,
                "-p", "MainPID", "-p", "ActiveState", "-p", "ActiveEnterTimestamp",
                "-p", "MemoryCurrent", "-p", "MemoryPeak", "-p", "CPUUsageNSec",
                "-p", "TasksCurrent", "-p", "LoadState", "-p", "UnitFileState",
            ],
            capture_output=True, text=True, timeout=5,
        )
        raw = {}
        for line in r.stdout.strip().splitlines():
            if "=" in line:
                k, v = line.split("=", 1)
                raw[k] = v

        pid = raw.get("MainPID", "?")
        mem_cur_bytes = safe_int(raw.get("MemoryCurrent"), -1)
        mem_peak_bytes = safe_int(raw.get("MemoryPeak"), -1)
        cpu_ns = safe_int(raw.get("CPUUsageNSec"), -1)

        mem_cur = f"{mem_cur_bytes // 1048576} MB" if mem_cur_bytes >= 0 else "未统计"
        mem_peak = f"{mem_peak_bytes // 1048576} MB" if mem_peak_bytes >= 0 else "未统计"
        cpu_s = f"{round(cpu_ns / 1e9, 3)} 秒" if cpu_ns >= 0 else "未统计"

        tasks = raw.get("TasksCurrent", "?")
        loaded = "已加载" if raw.get("LoadState") == "loaded" else raw.get("LoadState", "?")
        enabled = "开机自启" if raw.get("UnitFileState") == "enabled" else raw.get("UnitFileState", "?")

        state_map = {
            "active": "🟢 运行中",
            "activating": "🟡 启动中",
            "inactive": "⚪ 已停止",
            "failed": "🔴 异常",
        }
        active_state = state_map.get(raw.get("ActiveState", ""), raw.get("ActiveState", "未知"))

        uptime = "未知"
        if pid.isdigit() and int(pid) > 0:
            try:
                r2 = sp.run(["ps", "-p", pid, "-o", "etime="], capture_output=True, text=True, timeout=3)
                if r2.stdout.strip():
                    uptime = r2.stdout.strip()
            except Exception:
                pass

        start_ts = raw.get("ActiveEnterTimestamp", "") or "未知"
        paused = get_storage().get_state("paused", "0") == "1"
        forward_state = "⏸️ 已暂停" if paused else "▶️ 正常转发"
        banned_count = len(get_storage().list_banned_users())
        mode_desc = f"Webhook ({WEBHOOK_LISTEN}:{WEBHOOK_PORT})" if RUN_MODE == "webhook" else "Polling"

        await update.message.reply_text(
            f"<b>🤖 机器人状态</b>\n"
            f"📦 服务名：<code>{escape(SERVICE_NAME)}</code>\n"
            f"🌐 模式：<code>{escape(mode_desc)}</code>\n"
            f"📋 加载：{escape(loaded)}\n"
            f"🔌 自启：{escape(enabled)}\n"
            f"📡 状态：{active_state}（{forward_state}）\n"
            f"🚫 已封禁：{banned_count} 人\n"
            f"⏱ 运行时长：{escape(uptime)}\n"
            f"🕐 启动时间：{escape(start_ts)}\n"
            f"🆔 主进程ID：{escape(pid)}\n"
            f"🧵 任务数：{escape(tasks)}\n"
            f"💾 内存：{mem_cur}（峰值 {mem_peak}）\n"
            f"⚡ CPU：{cpu_s}",
            parse_mode="HTML",
        )
    except Exception as e:
        await update.message.reply_text(f"❌ 获取状态失败: {e}")


async def admin_restart(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not update.message or not update.message.from_user:
        return
    if update.message.from_user.id != ADMIN_ID:
        return
    await update.message.reply_text("🔄 正在重启服务...")
    sp.Popen(["systemctl", "restart", SERVICE_NAME])


async def admin_log(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not update.message or not update.message.from_user:
        return
    if update.message.from_user.id != ADMIN_ID:
        return
    try:
        r = sp.run(
            ["journalctl", "-u", SERVICE_NAME, "--no-pager", "-n", "15", "-o", "cat"],
            capture_output=True, text=True, timeout=5,
        )
        logs = r.stdout.strip() or "暂无日志"
        translations = [
            (r"^Started (.*?)\.$", r"已启动 \1"),
            (r"^Starting (.*?)\.\.\.$", r"正在启动 \1"),
            (r"^Stopped (.*?)\.$", r"已停止 \1"),
            (r"^Stopping (.*?)\.\.\.$", r"正在停止 \1"),
            (r": Deactivated successfully\.$", r": 已成功停用"),
            (r": Failed with result ", r": 启动失败，结果: "),
        ]
        for pat, rep in translations:
            logs = re.sub(pat, rep, logs, flags=re.MULTILINE)
        safe_logs = escape(logs[-3500:])
        await update.message.reply_text(
            f"<b>📋 最近日志</b>\n<pre>{safe_logs}</pre>",
            parse_mode="HTML",
        )
    except Exception as e:
        await update.message.reply_text(f"❌ 获取日志失败: {e}")


async def admin_stop(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not update.message or not update.message.from_user:
        return
    if update.message.from_user.id != ADMIN_ID:
        return
    get_storage().set_state("paused", "1")
    await update.message.reply_text("⏸️ 已暂停，不再转发用户消息。发送 /resume 恢复。")


async def admin_resume(update: Update, context: ContextTypes.DEFAULT_TYPE):
    if not update.message or not update.message.from_user:
        return
    if update.message.from_user.id != ADMIN_ID:
        return
    get_storage().set_state("paused", "0")
    await update.message.reply_text("▶️ 已恢复，继续转发用户消息。")


# ================= 消息转发处理 =================

async def handle_user_message(update: Update, context: ContextTypes.DEFAULT_TYPE):
    """转发私聊用户消息给管理员，并持久化记录消息 ID 与用户 ID 的映射"""
    msg = update.message
    if not msg or not msg.from_user:
        return

    user = msg.from_user

    # 管理员自己发的非回复消息忽略
    if user.id == ADMIN_ID and not msg.reply_to_message:
        return

    # 封禁拦截
    if await check_banned_user(update):
        return

    store = get_storage()

    # 暂停模式
    if store.get_state("paused", "0") == "1":
        return

    display_name = user.full_name or user.first_name or "未知用户"

    # 缓存最新用户信息（便于 /banlist 展示）
    store.upsert_user(user.id, user.username, display_name)

    safe_name = escape(display_name)
    username_text = f" (@{escape(user.username)})" if user.username else ""
    local_time = msg.date.astimezone(TZ).strftime("%Y-%m-%d %H:%M:%S")

    # 卡片中显式包含可复制的 ID，同时作为第 2 层正则兜底
    header = (
        f"<b><a href='tg://user?id={user.id}'>{safe_name}</a></b>{username_text}\n"
        f"ID: <code>{user.id}</code> | <code>{local_time}</code>"
    )
    admin_text = header
    if msg.text or msg.caption:
        raw_content = msg.text or msg.caption
        # 先截断原文再做 HTML 转义，防止截断破坏 &lt; / &quot; 等实体
        if len(raw_content) > 3200:
            raw_content = raw_content[:3200] + "\n…（内容过长已截断）"
        admin_text = f"{header}\n\n{escape(raw_content)}"

    card_msg = await context.bot.send_message(
        chat_id=ADMIN_ID,
        text=admin_text,
        parse_mode="HTML",
    )
    store.save_msg_mapping(card_msg.message_id, user.id, msg.message_id)

    # 媒体消息（图片/文件/语音/视频/贴纸等）：卡片下发原文件并同样记录映射
    if not msg.text:
        try:
            copied = await context.bot.copy_message(
                chat_id=ADMIN_ID,
                from_chat_id=user.id,
                message_id=msg.message_id,
            )
            store.save_msg_mapping(copied.message_id, user.id, msg.message_id)
        except BadRequest as e:
            logger.warning("copy_message 失败 (user_id=%s, msg_id=%s): %s", user.id, msg.message_id, e)


async def handle_admin_reply(update: Update, context: ContextTypes.DEFAULT_TYPE):
    """管理员回复 → 无痕转发给原用户（回复卡片或媒体消息均可）"""
    msg = update.message
    if not msg or not msg.from_user or msg.from_user.id != ADMIN_ID:
        return

    reply_to = msg.reply_to_message
    if not reply_to or not reply_to.from_user:
        return

    # 仅处理回复机器人发出消息的情况
    if reply_to.from_user.id != context.bot.id:
        return

    store = get_storage()
    target_id = resolve_target_user_id(reply_to, store)
    if not target_id:
        return

    if store.is_banned(target_id):
        await msg.reply_text(
            f"⚠️ 用户 <code>{target_id}</code> 当前处于封禁状态。如需回复，请先发送 <code>/unban {target_id}</code>。",
            parse_mode="HTML",
        )
        return

    try:
        await context.bot.copy_message(
            chat_id=target_id,
            from_chat_id=ADMIN_ID,
            message_id=msg.message_id,
        )
    except Forbidden:
        await msg.reply_text("❌ 发送失败：对方已停用或拉黑了本机器人。")
    except BadRequest as e:
        await msg.reply_text(f"❌ 发送失败（请求无效）: {e}")
    except Exception as e:
        await msg.reply_text(f"❌ 发送失败: {e}")


# ================= 全局错误处理 =================

async def error_handler(update: object, context: ContextTypes.DEFAULT_TYPE):
    """捕获未处理的异常并安全通知管理员"""
    tb = "".join(traceback.format_exception(context.error))
    logger.error("Unhandled exception:\n%s", tb)
    if ADMIN_ID and update and hasattr(update, "effective_chat"):
        try:
            await context.bot.send_message(
                chat_id=ADMIN_ID,
                text=f"⚠️ <b>Bot 异常</b>\n<pre>{escape(tb[-1500:])}</pre>",
                parse_mode="HTML",
            )
        except Exception:
            logger.exception("Failed to send error report to admin")


# ================= 启动入口 =================

USER_COMMANDS = [
    BotCommand("start", "开始使用"),
    BotCommand("help", "使用说明"),
    BotCommand("about", "关于"),
    BotCommand("ping", "检查在线"),
]
ADMIN_COMMANDS = USER_COMMANDS + [
    BotCommand("ban", "封禁用户"),
    BotCommand("unban", "解封用户"),
    BotCommand("banlist", "封禁列表"),
    BotCommand("status", "运行状态"),
    BotCommand("log", "最近日志"),
    BotCommand("stop", "暂停转发"),
    BotCommand("resume", "恢复转发"),
    BotCommand("restart", "重启服务"),
]


async def register_admin_commands(bot) -> None:
    """安全注册管理员专属菜单（若管理员尚未向机器人发过 /start，跳过而不崩溃）"""
    try:
        await bot.set_my_commands(ADMIN_COMMANDS, scope=BotCommandScopeChat(chat_id=ADMIN_ID))
    except BadRequest as e:
        logger.warning("暂无法为管理员 %s 注册专属菜单（请先向机器人发送 /start）: %s", ADMIN_ID, e)


async def post_init(app):
    # 若从 Webhook 切回 Polling，主动清理旧 Webhook 避免 Conflict 报错
    if RUN_MODE == "polling":
        await app.bot.delete_webhook(drop_pending_updates=False)

    try:
        await app.bot.set_my_commands(USER_COMMANDS, scope=BotCommandScopeDefault())
    except BadRequest as e:
        logger.warning("注册默认用户菜单失败: %s", e)

    await register_admin_commands(app.bot)


def main() -> None:
    global ADMIN_ID
    if not TOKEN:
        logger.error("环境变量 BOT_TOKEN 未设置，请先配置 .env 文件。")
        sys.exit(1)
    try:
        ADMIN_ID = parse_admin_id(ADMIN_ID_STR)
    except ValueError as e:
        logger.error("%s", e)
        sys.exit(1)

    # 初始化数据库
    get_storage()

    app = ApplicationBuilder().token(TOKEN).post_init(post_init).build()
    app.add_error_handler(error_handler)

    private = filters.ChatType.PRIVATE

    # 用户命令（仅私聊生效，防止被拉进群聊刷屏）
    app.add_handler(CommandHandler("start", start, filters=private))
    app.add_handler(CommandHandler("help", help_command, filters=private))
    app.add_handler(CommandHandler("about", about_command, filters=private))
    app.add_handler(CommandHandler("ping", ping_command, filters=private))

    # 管理员命令
    app.add_handler(CommandHandler("ban", admin_ban, filters=private))
    app.add_handler(CommandHandler("unban", admin_unban, filters=private))
    app.add_handler(CommandHandler("banlist", admin_banlist, filters=private))
    app.add_handler(CommandHandler("status", admin_status, filters=private))
    app.add_handler(CommandHandler("restart", admin_restart, filters=private))
    app.add_handler(CommandHandler("log", admin_log, filters=private))
    app.add_handler(CommandHandler("stop", admin_stop, filters=private))
    app.add_handler(CommandHandler("resume", admin_resume, filters=private))

    # 消息处理（顺序重要：管理员回复优先匹配，排除命令与系统状态消息）
    app.add_handler(
        MessageHandler(
            private & filters.REPLY & filters.User(ADMIN_ID) & ~filters.COMMAND,
            handle_admin_reply,
        )
    )
    app.add_handler(
        MessageHandler(
            private & filters.ALL & ~filters.COMMAND & ~filters.StatusUpdate.ALL,
            handle_user_message,
        )
    )

    if RUN_MODE == "webhook":
        try:
            full_webhook_url = build_webhook_url(WEBHOOK_URL, WEBHOOK_PATH)
        except ValueError as e:
            logger.error("%s", e)
            sys.exit(1)

        webhook_kwargs = {
            "listen": WEBHOOK_LISTEN,
            "port": WEBHOOK_PORT,
            "url_path": WEBHOOK_PATH,
            "webhook_url": full_webhook_url,
            "allowed_updates": Update.ALL_TYPES,
        }
        if WEBHOOK_SECRET_TOKEN:
            webhook_kwargs["secret_token"] = WEBHOOK_SECRET_TOKEN
        if WEBHOOK_CERT and WEBHOOK_KEY:
            webhook_kwargs["cert"] = WEBHOOK_CERT
            webhook_kwargs["key"] = WEBHOOK_KEY

        logger.info(
            "机器人已启动 [Webhook 模式] (Listen=%s:%s, URL=%s, Service=%s)",
            WEBHOOK_LISTEN, WEBHOOK_PORT, full_webhook_url, SERVICE_NAME,
        )
        app.run_webhook(**webhook_kwargs)
    elif RUN_MODE == "polling":
        logger.info("机器人已启动 [Polling 模式] (Service=%s, DB=%s)...", SERVICE_NAME, DB_PATH)
        app.run_polling(allowed_updates=Update.ALL_TYPES)
    else:
        logger.error("无效的 RUN_MODE='%s'，仅支持 'polling' 或 'webhook'。", RUN_MODE)
        sys.exit(1)


if __name__ == "__main__":
    main()
