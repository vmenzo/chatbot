/**
 * Telegram 双向私聊转发机器人 - Cloudflare Workers 无服务器版
 *
 * 特性：
 * - 零依赖单文件 ES Module，直接运行在 Cloudflare Workers 边缘节点
 * - 基于 Cloudflare KV 持久化消息映射、用户信息、封禁名单与暂停状态（利用 KV metadata，单次请求可列举上千条封禁记录）
 * - 三层用户 ID 识别（KV 映射 + 卡片显式 ID 正则 + 实体兼容），回复卡片或媒体均可送达
 * - 支持 /ban /unban /banlist /stop /resume /status /start /help /about /ping
 * - 支持 X-Telegram-Bot-Api-Secret-Token 鉴权与一键 /registerWebhook 注册
 */

const ID_LINE_REGEX = /(?:^|\s)ID:\s*(\d+)\b/;
const CMD_REGEX = /^\/([a-zA-Z0-9_]+)(?:@[a-zA-Z0-9_]+)?(?:\s+([\s\S]*))?$/;

const DEFAULTS = {
  START_GREETING: "你好！请直接发送您的问题或信息，我会第一时间转达。",
  ADMIN_GREETING: "👋 管理员您好！双向回复机器人（CF Workers 版）已启动，准备接收消息。",
  BOT_ABOUT: "🛠 这里是双向私聊机器人。\n\n请直接发送消息，管理员看到后会第一时间回复。",
  HELP_TEXT:
    "💡 <b>使用说明</b>\n\n" +
    "本机器人用于与管理员直接沟通。您无需使用任何特殊格式，直接向我发送：\n" +
    "• 文字消息\n" +
    "• 报错截图 / 照片\n" +
    "• 日志文件\n\n" +
    "管理员看到后会第一时间回复您。",
  TIMEZONE_OFFSET: 8,
  BAN_SILENT: true,
  MSG_MAP_RETENTION_DAYS: 90,
};

// ================= 配置与通用工具 =================

function getConfig(env) {
  const token = String(env.BOT_TOKEN || "").trim();
  const adminIdRaw = String(env.ADMIN_ID || "").trim();
  const adminId = /^-?\d+$/.test(adminIdRaw) ? Number(adminIdRaw) : 0;
  const botIdPart = token.split(":")[0];
  const botId = /^\d+$/.test(botIdPart) ? Number(botIdPart) : 0;

  const parseNum = (val, fallback) => {
    const s = String(val ?? "").trim();
    if (!s) return fallback;
    const n = Number(s);
    return Number.isFinite(n) ? Math.trunc(n) : fallback;
  };

  const parseText = (val, fallback) => {
    const s = val === undefined || val === null || String(val).trim() === "" ? fallback : String(val);
    return s.replace(/\\n/g, "\n");
  };

  const banSilentRaw = String(env.BAN_SILENT ?? "true").trim().toLowerCase();
  const banSilent = ["1", "true", "yes", "on"].includes(banSilentRaw);

  return {
    token,
    adminId,
    botId,
    webhookSecret: String(env.WEBHOOK_SECRET || "").trim(),
    startGreeting: parseText(env.START_GREETING, DEFAULTS.START_GREETING),
    adminGreeting: parseText(env.ADMIN_GREETING, DEFAULTS.ADMIN_GREETING),
    botAbout: parseText(env.BOT_ABOUT, DEFAULTS.BOT_ABOUT),
    helpText: parseText(env.HELP_TEXT, DEFAULTS.HELP_TEXT),
    tzOffset: parseNum(env.TIMEZONE_OFFSET, DEFAULTS.TIMEZONE_OFFSET),
    banSilent,
    retentionDays: Math.max(1, parseNum(env.MSG_MAP_RETENTION_DAYS, DEFAULTS.MSG_MAP_RETENTION_DAYS)),
  };
}

export function escapeHtml(str) {
  return String(str ?? "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

export function formatTime(unixSec, tzOffsetHours) {
  const ms = (unixSec ? unixSec * 1000 : Date.now()) + tzOffsetHours * 3600 * 1000;
  const d = new Date(ms);
  const pad = (n) => String(n).padStart(2, "0");
  return (
    `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())} ` +
    `${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}:${pad(d.getUTCSeconds())}`
  );
}

function getDisplayName(user) {
  if (!user) return "未知用户";
  const full = [user.first_name, user.last_name].filter(Boolean).join(" ").trim();
  return full || user.first_name || "未知用户";
}

function formatUserLabel(userId, firstName = "", username = "") {
  const namePart = firstName ? escapeHtml(firstName) : `用户 ${userId}`;
  const unamePart = username ? ` (@${escapeHtml(username)})` : "";
  return `<b>${namePart}</b>${unamePart} [<code>${userId}</code>]`;
}

export function formatBanlistHtml(banned, maxLen = 3850) {
  const header = `🚫 <b>封禁列表（共 ${banned.length} 人）</b>\n`;
  const lines = [header];
  let totalLen = header.length;
  let shown = 0;

  for (let i = 0; i < banned.length; i++) {
    const item = banned[i];
    const label = formatUserLabel(item.user_id, item.first_name, item.username);
    const reasonText = item.reason ? ` | 原因：${escapeHtml(item.reason)}` : "";
    const entry = `${i + 1}. ${label}${reasonText}\n   <code>${escapeHtml(item.banned_at || "")}</code>`;
    if (totalLen + entry.length + 1 > maxLen) {
      lines.push(`\n…（列表过长，仅展示前 ${shown} 条）`);
      break;
    }
    lines.push(entry);
    totalLen += entry.length + 1;
    shown++;
  }
  return lines.join("\n");
}

function jsonResponse(data, status = 200) {
  return new Response(JSON.stringify(data, null, 2), {
    status,
    headers: { "content-type": "application/json; charset=utf-8" },
  });
}

// ================= Telegram API 封装 =================

async function tgApi(token, method, payload = {}) {
  const resp = await fetch(`https://api.telegram.org/bot${token}/${method}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify(payload),
  });
  return resp.json().catch(() => ({ ok: false, description: `HTTP ${resp.status}` }));
}

async function sendText(token, chatId, text, extra = {}) {
  return tgApi(token, "sendMessage", {
    chat_id: chatId,
    text,
    ...extra,
  });
}

// ================= KV 存储封装 =================

async function saveMsgMapping(kv, adminMsgId, userId, retentionDays) {
  if (!kv || !adminMsgId || !userId) return;
  const ttl = Math.max(60, retentionDays * 86400);
  await kv.put(`msg:${adminMsgId}`, String(userId), { expirationTtl: ttl });
}

async function getMsgMapping(kv, adminMsgId) {
  if (!kv || !adminMsgId) return null;
  const val = await kv.get(`msg:${adminMsgId}`);
  return val && /^-?\d+$/.test(val) ? Number(val) : null;
}

async function upsertUser(kv, user, nowStr) {
  if (!kv || !user?.id) return;
  const record = {
    user_id: user.id,
    username: user.username || "",
    first_name: getDisplayName(user),
    updated_at: nowStr,
  };
  await kv.put(`user:${user.id}`, JSON.stringify(record));
}

async function getUser(kv, userId) {
  if (!kv) return null;
  const raw = await kv.get(`user:${userId}`);
  if (!raw) return null;
  try {
    return JSON.parse(raw);
  } catch {
    return null;
  }
}

async function isBanned(kv, userId) {
  if (!kv) return false;
  const val = await kv.get(`ban:${userId}`);
  return val !== null;
}

async function banUser(kv, userId, reason, nowStr) {
  const cached = (await getUser(kv, userId)) || {};
  const record = {
    user_id: userId,
    username: String(cached.username || "").slice(0, 64),
    first_name: String(cached.first_name || "").slice(0, 64),
    reason: String(reason || "").trim().slice(0, 120),
    banned_at: nowStr,
  };
  // 同步写入 KV metadata（单条 <1KB），使 /banlist 仅需 1 次 list 调用即可读取全部记录
  await kv.put(`ban:${userId}`, JSON.stringify(record), { metadata: record });
  return record;
}

async function unbanUser(kv, userId) {
  const existed = (await kv.get(`ban:${userId}`)) !== null;
  if (!existed) return false;
  await kv.delete(`ban:${userId}`);
  return true;
}

async function listBannedUsers(kv) {
  if (!kv) return [];
  const keys = [];
  let cursor = undefined;
  do {
    const res = await kv.list({ prefix: "ban:", cursor });
    keys.push(...res.keys);
    cursor = res.list_complete ? undefined : res.cursor;
  } while (cursor && keys.length < 1000);

  const records = [];
  let fallbackGets = 0;
  for (const k of keys) {
    if (k.metadata && k.metadata.user_id !== undefined) {
      records.push(k.metadata);
    } else if (fallbackGets < 30) {
      fallbackGets++;
      const raw = await kv.get(k.name);
      if (raw) {
        try {
          records.push(JSON.parse(raw));
        } catch {
          // 忽略损坏记录
        }
      }
    }
  }
  return records.sort((a, b) => String(b.banned_at || "").localeCompare(String(a.banned_at || "")));
}

async function getPaused(kv) {
  if (!kv) return false;
  return (await kv.get("state:paused")) === "1";
}

async function setPaused(kv, paused) {
  await kv.put("state:paused", paused ? "1" : "0");
}

// ================= 三层用户 ID 识别 =================

export async function resolveTargetUserId(replyTo, kv) {
  if (!replyTo) return null;

  // 第 1 层：KV 精确映射（支持卡片和媒体消息，完全不受用户隐私设置影响）
  if (replyTo.message_id) {
    const mapped = await getMsgMapping(kv, replyTo.message_id);
    if (mapped !== null) return mapped;
  }

  // 第 2 层：卡片显式 ID 正则兜底
  const textContent = replyTo.text || replyTo.caption || "";
  const match = textContent.match(ID_LINE_REGEX);
  if (match) return Number(match[1]);

  // 第 3 层：Telegram 实体解析（兼容旧消息）
  const entities = replyTo.entities || replyTo.caption_entities || [];
  for (const entity of entities) {
    if (entity.type === "text_mention" && entity.user?.id) {
      return Number(entity.user.id);
    }
    if (entity.type === "text_link" && entity.url && entity.url.includes("tg://user?id=")) {
      const uidPart = entity.url.split("tg://user?id=")[1].split("&")[0];
      if (/^\d+$/.test(uidPart)) return Number(uidPart);
    }
  }

  return null;
}

// ================= 业务逻辑处理 =================

function isStatusMessage(msg) {
  const contentKeys = [
    "text", "caption", "photo", "video", "document", "audio", "voice",
    "sticker", "animation", "video_note", "contact", "location", "venue",
    "poll", "dice", "story",
  ];
  return !contentKeys.some((k) => msg[k] !== undefined);
}

async function requireKv(kv, cfg, chatId) {
  if (kv) return true;
  await sendText(
    cfg.token,
    chatId,
    "❌ 当前 Worker 未绑定 KV 命名空间（<code>BOT_KV</code>），无法保存此状态。请先在 Cloudflare 后台绑定后再试。",
    { parse_mode: "HTML" }
  );
  return false;
}

async function handleCommand(msg, cmd, argStr, cfg, kv) {
  const uid = msg.from.id;
  const isAdmin = uid === cfg.adminId;
  const args = argStr ? argStr.trim().split(/\s+/).filter(Boolean) : [];
  const nowStr = formatTime(msg.date, cfg.tzOffset);

  // 非管理员封禁拦截
  if (!isAdmin && (await isBanned(kv, uid))) {
    if (!cfg.banSilent) {
      await sendText(cfg.token, uid, "🚫 您已被管理员限制使用本机器人。");
    }
    return;
  }

  // ── 通用 / 用户命令 ──
  if (cmd === "start") {
    if (isAdmin) {
      await registerAdminCommands(cfg);
      await sendText(cfg.token, uid, cfg.adminGreeting);
    } else {
      await upsertUser(kv, msg.from, nowStr);
      await sendText(cfg.token, uid, cfg.startGreeting);
    }
    return;
  }

  if (cmd === "help") {
    if (isAdmin) {
      await sendText(
        cfg.token,
        uid,
        "🛠 <b>管理员指令速查（CF Workers 版）</b>\n\n" +
          "• 直接<b>回复</b>用户卡片或媒体消息 → 无痕回复用户\n" +
          "• <code>/ban [用户ID] [原因]</code> → 封禁用户（可直接回复用户消息）\n" +
          "• <code>/unban [用户ID]</code> → 解封用户（可直接回复用户消息）\n" +
          "• <code>/banlist</code> → 查看封禁列表\n" +
          "• <code>/status</code> → 查看运行状态\n" +
          "• <code>/stop</code> / <code>/resume</code> → 暂停 / 恢复消息转发",
        { parse_mode: "HTML" }
      );
    } else {
      const res = await sendText(cfg.token, uid, cfg.helpText, { parse_mode: "HTML" });
      if (!res.ok) {
        await sendText(cfg.token, uid, cfg.helpText);
      }
    }
    return;
  }

  if (cmd === "about") {
    if (!isAdmin) {
      await sendText(cfg.token, uid, cfg.botAbout);
    }
    return;
  }

  if (cmd === "ping") {
    if (isAdmin) {
      await sendText(cfg.token, uid, "🏓 Pong! 管理员模式在线（CF Workers Webhook）。");
    } else {
      await sendText(cfg.token, uid, "🏓 Pong! 机器人云端服务运行正常。");
    }
    return;
  }

  // 以下仅管理员可用
  if (!isAdmin) return;

  if (cmd === "ban") {
    if (!(await requireKv(kv, cfg, uid))) return;
    let targetId = null;
    let reason = "";

    if (msg.reply_to_message) {
      targetId = await resolveTargetUserId(msg.reply_to_message, kv);
      reason = argStr ? argStr.trim() : "";
      if (targetId === null) {
        await sendText(
          cfg.token,
          uid,
          "❌ 无法从所回复的消息中识别用户 ID，请使用 <code>/ban 用户ID [原因]</code>。",
          { parse_mode: "HTML" }
        );
        return;
      }
    } else if (args.length > 0) {
      if (!/^-?\d+$/.test(args[0])) {
        await sendText(
          cfg.token,
          uid,
          "❌ 用户 ID 必须是纯数字。\n用法：<code>/ban 用户ID [原因]</code>，或回复用户消息发送 <code>/ban [原因]</code>。",
          { parse_mode: "HTML" }
        );
        return;
      }
      targetId = Number(args[0]);
      reason = args.slice(1).join(" ").trim();
    } else {
      await sendText(
        cfg.token,
        uid,
        "💡 <b>封禁用法</b>\n• 回复用户消息（卡片或媒体均可）发送：<code>/ban [原因]</code>\n• 或直接指定 ID：<code>/ban 123456789 [原因]</code>",
        { parse_mode: "HTML" }
      );
      return;
    }

    if (targetId === cfg.adminId) {
      await sendText(cfg.token, uid, "⚠️ 不能封禁管理员自己。");
      return;
    }

    const info = await banUser(kv, targetId, reason, nowStr);
    const label = formatUserLabel(info.user_id, info.first_name, info.username);
    const reasonLine = info.reason ? `\n📝 原因：${escapeHtml(info.reason)}` : "";
    await sendText(
      cfg.token,
      uid,
      `🚫 <b>已封禁用户</b>\n👤 ${label}${reasonLine}\n🕐 时间：<code>${escapeHtml(info.banned_at)}</code>`,
      { parse_mode: "HTML" }
    );
    return;
  }

  if (cmd === "unban") {
    if (!(await requireKv(kv, cfg, uid))) return;
    let targetId = null;
    if (msg.reply_to_message) {
      targetId = await resolveTargetUserId(msg.reply_to_message, kv);
      if (targetId === null) {
        await sendText(
          cfg.token,
          uid,
          "❌ 无法从所回复的消息中识别用户 ID，请使用 <code>/unban 用户ID</code>。",
          { parse_mode: "HTML" }
        );
        return;
      }
    } else if (args.length > 0 && /^-?\d+$/.test(args[0])) {
      targetId = Number(args[0]);
    } else {
      await sendText(
        cfg.token,
        uid,
        "💡 <b>解封用法</b>\n• 回复用户消息发送：<code>/unban</code>\n• 或直接指定 ID：<code>/unban 123456789</code>",
        { parse_mode: "HTML" }
      );
      return;
    }

    const removed = await unbanUser(kv, targetId);
    if (removed) {
      const cached = (await getUser(kv, targetId)) || {};
      const label = formatUserLabel(targetId, cached.first_name, cached.username);
      await sendText(cfg.token, uid, `✅ 已解除封禁：${label}`, { parse_mode: "HTML" });
    } else {
      await sendText(cfg.token, uid, `ℹ️ 用户 <code>${targetId}</code> 当前不在封禁列表中。`, {
        parse_mode: "HTML",
      });
    }
    return;
  }

  if (cmd === "banlist") {
    if (!(await requireKv(kv, cfg, uid))) return;
    const banned = await listBannedUsers(kv);
    if (banned.length === 0) {
      await sendText(cfg.token, uid, "✅ 当前封禁列表为空。");
      return;
    }
    await sendText(cfg.token, uid, formatBanlistHtml(banned), { parse_mode: "HTML" });
    return;
  }

  if (cmd === "stop") {
    if (!(await requireKv(kv, cfg, uid))) return;
    await setPaused(kv, true);
    await sendText(cfg.token, uid, "⏸️ 已暂停，不再转发用户消息。发送 /resume 恢复。");
    return;
  }

  if (cmd === "resume") {
    if (!(await requireKv(kv, cfg, uid))) return;
    await setPaused(kv, false);
    await sendText(cfg.token, uid, "▶️ 已恢复，继续转发用户消息。");
    return;
  }

  if (cmd === "status") {
    const paused = await getPaused(kv);
    const banned = await listBannedUsers(kv);
    const kvState = kv ? "🟢 已绑定 (BOT_KV)" : "🔴 未绑定 KV";
    const forwardState = paused ? "⏸️ 已暂停" : "▶️ 正常转发";
    await sendText(
      cfg.token,
      uid,
      `<b>🤖 机器人状态</b>\n` +
        `☁️ 平台：<code>Cloudflare Workers</code>\n` +
        `🌐 模式：<code>Webhook</code>\n` +
        `💾 存储：${kvState}\n` +
        `📡 转发：${forwardState}\n` +
        `🚫 已封禁：${banned.length} 人`,
      { parse_mode: "HTML" }
    );
  }
}

async function handleAdminReply(msg, cfg, kv) {
  const replyTo = msg.reply_to_message;
  if (!replyTo || !replyTo.from) return;

  // 仅回复机器人自己发出的消息时触发转发
  if (cfg.botId && replyTo.from.id !== cfg.botId) return;
  if (!cfg.botId && !replyTo.from.is_bot) return;

  const targetId = await resolveTargetUserId(replyTo, kv);
  if (!targetId) return;

  if (await isBanned(kv, targetId)) {
    await sendText(
      cfg.token,
      cfg.adminId,
      `⚠️ 用户 <code>${targetId}</code> 当前处于封禁状态。如需回复，请先发送 <code>/unban ${targetId}</code>。`,
      { parse_mode: "HTML" }
    );
    return;
  }

  const res = await tgApi(cfg.token, "copyMessage", {
    chat_id: targetId,
    from_chat_id: cfg.adminId,
    message_id: msg.message_id,
  });

  if (!res.ok) {
    const desc = String(res.description || "未知错误");
    if (res.error_code === 403 || desc.toLowerCase().includes("blocked")) {
      await sendText(cfg.token, cfg.adminId, "❌ 发送失败：对方已停用或拉黑了本机器人。");
    } else {
      await sendText(cfg.token, cfg.adminId, `❌ 发送失败: ${desc}`);
    }
  }
}

async function handleUserMessage(msg, cfg, kv) {
  const user = msg.from;
  if (!user) return;

  // 管理员自己发的非回复消息忽略
  if (user.id === cfg.adminId) return;

  // 封禁拦截
  if (await isBanned(kv, user.id)) {
    if (!cfg.banSilent) {
      await sendText(cfg.token, user.id, "🚫 您已被管理员限制使用本机器人。");
    }
    return;
  }

  // 暂停模式
  if (await getPaused(kv)) return;

  // 忽略系统状态消息
  if (isStatusMessage(msg)) return;

  const nowStr = formatTime(msg.date, cfg.tzOffset);
  await upsertUser(kv, user, nowStr);

  const displayName = escapeHtml(getDisplayName(user));
  const usernameText = user.username ? ` (@${escapeHtml(user.username)})` : "";
  const header =
    `<b><a href="tg://user?id=${user.id}">${displayName}</a></b>${usernameText}\n` +
    `ID: <code>${user.id}</code> | <code>${nowStr}</code>`;

  let adminText = header;
  const rawContent = msg.text || msg.caption || "";
  if (rawContent) {
    const trimmed = rawContent.length > 3200 ? `${rawContent.slice(0, 3200)}\n…（内容过长已截断）` : rawContent;
    adminText = `${header}\n\n${escapeHtml(trimmed)}`;
  }

  const cardRes = await sendText(cfg.token, cfg.adminId, adminText, { parse_mode: "HTML" });
  if (cardRes.ok && cardRes.result?.message_id) {
    await saveMsgMapping(kv, cardRes.result.message_id, user.id, cfg.retentionDays);
  }

  // 媒体消息：卡片下方转发原文件并记录映射
  if (!msg.text) {
    const copyRes = await tgApi(cfg.token, "copyMessage", {
      chat_id: cfg.adminId,
      from_chat_id: user.id,
      message_id: msg.message_id,
    });
    if (copyRes.ok && copyRes.result?.message_id) {
      await saveMsgMapping(kv, copyRes.result.message_id, user.id, cfg.retentionDays);
    }
  }
}

async function handleUpdate(update, env) {
  const cfg = getConfig(env);
  if (!cfg.token || !cfg.adminId) {
    console.error("Missing BOT_TOKEN or ADMIN_ID in Worker env");
    return;
  }

  const msg = update?.message;
  if (!msg || !msg.from) return;

  // 仅私聊生效，防止拉群刷屏
  if (msg.chat?.type !== "private") return;

  const kv = env.BOT_KV || null;

  // 1. 优先识别命令（含回复消息时发送 /ban、/unban）
  if (typeof msg.text === "string" && msg.text.startsWith("/")) {
    const match = msg.text.match(CMD_REGEX);
    if (match) {
      await handleCommand(msg, match[1].toLowerCase(), match[2] || "", cfg, kv);
      return;
    }
  }

  // 2. 管理员回复 → 无痕回传原用户
  if (msg.from.id === cfg.adminId && msg.reply_to_message) {
    await handleAdminReply(msg, cfg, kv);
    return;
  }

  // 3. 普通用户消息 → 转发给管理员
  await handleUserMessage(msg, cfg, kv);
}

// ================= Webhook 注册接口 =================

const USER_COMMANDS = [
  { command: "start", description: "开始使用" },
  { command: "help", description: "使用说明" },
  { command: "about", description: "关于" },
  { command: "ping", description: "检查在线" },
];
const ADMIN_COMMANDS = [
  ...USER_COMMANDS,
  { command: "ban", description: "封禁用户" },
  { command: "unban", description: "解封用户" },
  { command: "banlist", description: "封禁列表" },
  { command: "status", description: "运行状态" },
  { command: "stop", description: "暂停转发" },
  { command: "resume", description: "恢复转发" },
];

async function registerAdminCommands(cfg) {
  return tgApi(cfg.token, "setMyCommands", {
    commands: ADMIN_COMMANDS,
    scope: { type: "chat", chat_id: cfg.adminId },
  });
}

async function registerWebhookAndCommands(url, cfg) {
  const webhookUrl = `${url.origin}/webhook`;
  const payload = {
    url: webhookUrl,
    allowed_updates: ["message"],
  };
  if (cfg.webhookSecret) {
    payload.secret_token = cfg.webhookSecret;
  }

  const setWh = await tgApi(cfg.token, "setWebhook", payload);
  const setUserCmds = await tgApi(cfg.token, "setMyCommands", {
    commands: USER_COMMANDS,
    scope: { type: "default" },
  });
  const setAdminCmds = await registerAdminCommands(cfg);

  return {
    ok: Boolean(setWh.ok),
    webhook_url: webhookUrl,
    setWebhook: setWh,
    setUserCommands: setUserCmds,
    setAdminCommands: setAdminCmds,
  };
}

// ================= Worker 入口 =================

export default {
  async fetch(request, env, ctx) {
    const url = new URL(request.url);
    const cfg = getConfig(env);

    // 健康检查
    if (request.method === "GET" && url.pathname === "/") {
      return new Response("TG Relay Bot (Cloudflare Workers) is running.", {
        status: 200,
        headers: { "content-type": "text/plain; charset=utf-8" },
      });
    }

    // 注册 Webhook 与菜单命令
    if (url.pathname === "/registerWebhook") {
      if (!cfg.token || !cfg.adminId) {
        return jsonResponse({ ok: false, error: "BOT_TOKEN 或 ADMIN_ID 未配置" }, 500);
      }
      if (cfg.webhookSecret && url.searchParams.get("secret") !== cfg.webhookSecret) {
        return jsonResponse({ ok: false, error: "Forbidden: invalid secret" }, 403);
      }
      const result = await registerWebhookAndCommands(url, cfg);
      return jsonResponse(result, result.ok ? 200 : 500);
    }

    // 注销 Webhook
    if (url.pathname === "/unregisterWebhook") {
      if (!cfg.token) {
        return jsonResponse({ ok: false, error: "BOT_TOKEN 未配置" }, 500);
      }
      if (cfg.webhookSecret && url.searchParams.get("secret") !== cfg.webhookSecret) {
        return jsonResponse({ ok: false, error: "Forbidden: invalid secret" }, 403);
      }
      const res = await tgApi(cfg.token, "deleteWebhook", { drop_pending_updates: false });
      return jsonResponse(res, res.ok ? 200 : 500);
    }

    // Telegram Webhook 回调入口
    if (request.method === "POST" && url.pathname === "/webhook") {
      if (cfg.webhookSecret) {
        const headerSecret = request.headers.get("X-Telegram-Bot-Api-Secret-Token") || "";
        if (headerSecret !== cfg.webhookSecret) {
          return new Response("Unauthorized", { status: 403 });
        }
      }

      let update;
      try {
        update = await request.json();
      } catch {
        return new Response("Bad Request", { status: 400 });
      }

      const work = handleUpdate(update, env).catch((err) => {
        console.error("handleUpdate error:", err);
      });

      if (ctx && typeof ctx.waitUntil === "function") {
        ctx.waitUntil(work);
      } else {
        await work;
      }
      return new Response("OK", { status: 200 });
    }

    return new Response("Not Found", { status: 404 });
  },
};
