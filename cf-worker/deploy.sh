#!/usr/bin/env bash
# ==============================================================================
# Telegram 双向私聊转发机器人 - Cloudflare Workers 一键部署脚本
# 支持：无浏览器 VPS（API Token 模式）、本机桌面（OAuth）、多机器人/多 CF 账号隔离部署
# 开源发布前，请将下方 REPO_RAW_URL 修改为你自己的 GitHub 仓库 Raw 地址
# ==============================================================================

set -euo pipefail

REPO_RAW_URL="${REPO_RAW_URL:-https://raw.githubusercontent.com/vmenzo/chatbot/main/cf-worker}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || pwd)"
WORK_DIR=""

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

ask() {
    local prompt="$1"
    local var_name="$2"
    local input=""
    if [[ -r /dev/tty ]]; then
        read -r -p "${prompt}" input </dev/tty || true
    else
        read -r -p "${prompt}" input || true
    fi
    printf -v "${var_name}" '%s' "${input}"
}

check_deps() {
    if ! command -v node >/dev/null 2>&1 || ! command -v npx >/dev/null 2>&1; then
        err "未检测到 Node.js / npx。请先安装 Node.js 18+ 后重试。"
        echo -e "  Debian/Ubuntu 参考：${CYAN}curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash - && sudo apt-get install -y nodejs${NC}"
        exit 1
    fi
    local node_major
    node_major="$(node -p 'process.versions.node.split(".")[0]')"
    if (( node_major < 18 )); then
        err "当前 Node.js 版本为 v${node_major}，Wrangler 需要 Node.js 18+。"
        exit 1
    fi
    if ! command -v curl >/dev/null 2>&1; then
        err "未检测到 curl，请先安装 curl。"
        exit 1
    fi
    ok "运行环境检查通过 (Node.js $(node -v))。"
}

prepare_workdir() {
    if [[ -f "${SCRIPT_DIR}/worker.js" ]]; then
        WORK_DIR="${SCRIPT_DIR}"
        info "使用本地目录：${WORK_DIR}"
    else
        WORK_DIR="${PWD}/tg-relay-bot-cf"
        mkdir -p "${WORK_DIR}"
        info "正在从仓库拉取 worker.js 到 ${WORK_DIR}..."
        curl -fsSL "${REPO_RAW_URL}/worker.js" -o "${WORK_DIR}/worker.js"
    fi
    cd "${WORK_DIR}"
}

# Wrangler v3/v4 未登录时 whoami 也会返回退出码 0，必须检查输出内容确认是否真的已登录
is_cf_authed() {
    local out="$1"
    if printf '%s' "${out}" | grep -qiE "not authenticated|not logged in|please run.*login|authentication error|invalid.*token"; then
        return 1
    fi
    printf '%s' "${out}" | grep -qiE "you are logged in|account id|[a-f0-9]{32}"
}

ensure_cf_login() {
    info "检查 Cloudflare 认证状态..."
    local whoami_out=""
    whoami_out="$(npx --yes wrangler whoami 2>&1 || true)"
    if is_cf_authed "${whoami_out}"; then
        ok "当前已认证 Cloudflare 账号。"
        local switch_ans=""
        ask "直接回车继续使用当前账号，或输入 switch 切换其他 CF 账号/Token: " switch_ans
        if [[ "${switch_ans,,}" != "switch" ]]; then
            select_account_if_multiple "${whoami_out}"
            return
        fi
        unset CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID 2>/dev/null || true
    fi

    echo ""
    echo -e "${BOLD}请选择 Cloudflare 认证方式：${NC}"
    echo "  1. 输入 Cloudflare API Token（推荐：VPS / SSH 无浏览器环境 & 多 CF 账号切换必选）"
    echo "  2. 浏览器 OAuth 登录（仅限有桌面的本机电脑，VPS 无法回调 localhost）"
    local auth_mode=""
    ask "请选择 [1-2，默认 1]: " auth_mode
    auth_mode="${auth_mode:-1}"

    if [[ "${auth_mode}" == "2" ]]; then
        npx --yes wrangler login
        whoami_out="$(npx --yes wrangler whoami 2>&1 || true)"
        if ! is_cf_authed "${whoami_out}"; then
            err "浏览器登录未成功，请重新运行并改用方式 1（API Token）。"
            exit 1
        fi
        ok "Cloudflare OAuth 登录成功。"
        select_account_if_multiple "${whoami_out}"
        return
    fi

    echo ""
    echo -e "${YELLOW}📌 获取 API Token 步骤：${NC}"
    echo "  1) 打开 Cloudflare 控制台 → 右上角头像 → My Profile → API Tokens → Create Token"
    echo "  2) 选择模板「Edit Cloudflare Workers」（编辑 Cloudflare Workers）"
    echo "  3) 在 Account Resources 选择要部署的目标账号，创建并复制 Token"
    echo ""

    while true; do
        local cf_token=""
        ask "请粘贴 Cloudflare API Token: " cf_token
        if [[ -z "${cf_token}" ]]; then
            warn "API Token 不能为空。"
            continue
        fi
        export CLOUDFLARE_API_TOKEN="${cf_token}"
        whoami_out="$(npx --yes wrangler whoami 2>&1 || true)"
        if is_cf_authed "${whoami_out}"; then
            ok "Cloudflare API Token 验证成功！"
            select_account_if_multiple "${whoami_out}"
            break
        else
            unset CLOUDFLARE_API_TOKEN
            warn "Token 验证失败，Wrangler 返回："
            echo "${whoami_out}"
            warn "请检查 Token 是否完整且包含 Workers / KV 权限，然后重试。"
        fi
    done
}

select_account_if_multiple() {
    local whoami_out="$1"
    local acc_count
    acc_count="$(printf '%s' "${whoami_out}" | grep -Eo '[a-f0-9]{32}' | sort -u | wc -l || echo 0)"
    if (( acc_count > 1 )); then
        echo "${whoami_out}"
        local acc_id=""
        ask "检测到多个 Cloudflare 账号，请输入目标 32 位 Account ID（回车使用默认）: " acc_id
        if [[ -n "${acc_id}" ]]; then
            export CLOUDFLARE_ACCOUNT_ID="${acc_id}"
        fi
    fi
}

gen_secret() {
    node -e 'console.log(require("crypto").randomBytes(24).toString("hex"))'
}

create_or_get_kv() {
    local worker_name="$1"
    local toml_file="$2"
    local kv_title="${worker_name}_BOT_KV"
    local existing_id=""

    # 1. 优先检查该实例对应配置文件中已有的 KV ID
    if [[ -f "${WORK_DIR}/${toml_file}" ]]; then
        existing_id="$(node - "${toml_file}" << 'JSEOF' 2>/dev/null || true
const fs = require("fs");
const txt = fs.readFileSync(process.argv[2], "utf8");
const m = txt.match(/id\s*=\s*"([a-f0-9]{32})"/i);
if (m) console.log(m[1]);
JSEOF
)"
    fi

    if [[ -n "${existing_id}" ]]; then
        info "检测到 ${toml_file} 已有 KV ID：${existing_id}"
        local keep_kv=""
        ask "是否继续复用该 KV 命名空间？(Y/n): " keep_kv
        if [[ ! "${keep_kv}" =~ ^[Nn]$ ]]; then
            KV_ID="${existing_id}"
            return
        fi
    fi

    # 2. 按独立命名检查远端是否已存在该机器人专属 KV（多开时互不干扰）
    info "检查远端是否已有专属 KV 命名空间 (${kv_title})..."
    local list_out=""
    list_out="$(npx --yes wrangler kv namespace list 2>/dev/null || true)"
    local remote_id=""
    remote_id="$(printf '%s' "${list_out}" | node - "${worker_name}" "${kv_title}" << 'JSEOF' || true
const s = require("fs").readFileSync(0, "utf8");
const [wName, kvTitle] = process.argv.slice(2);
try {
  const arr = JSON.parse(s);
  if (Array.isArray(arr)) {
    const hit = arr.find((x) =>
      x && typeof x.title === "string" && (x.title === kvTitle || x.title === `${wName}-${kvTitle}` || x.title === `${wName}-BOT_KV`)
    );
    if (hit && hit.id) console.log(hit.id);
  }
} catch {}
JSEOF
)"

    if [[ -n "${remote_id}" ]]; then
        info "检测到远端已存在该机器人专属 KV，ID：${remote_id}"
        local reuse_remote=""
        ask "是否直接复用该 KV？(Y/n): " reuse_remote
        if [[ ! "${reuse_remote}" =~ ^[Nn]$ ]]; then
            KV_ID="${remote_id}"
            return
        fi
    fi

    # 3. 为该机器人创建独立 KV 命名空间
    info "正在创建专属 Cloudflare KV 命名空间 (${kv_title})..."
    local out=""
    out="$(npx --yes wrangler kv namespace create "${kv_title}" 2>&1 || true)"
    KV_ID="$(printf '%s' "${out}" | node -e '
        const s = require("fs").readFileSync(0, "utf8");
        const m = s.match(/id\s*=\s*"([a-f0-9]{32})"/i) || s.match(/"id"\s*:\s*"([a-f0-9]{32})"/i);
        if (m) console.log(m[1]);
    ' || true)"

    if [[ -z "${KV_ID}" ]]; then
        warn "自动创建或解析 KV ID 失败，Wrangler 输出如下："
        echo "${out}"
        while true; do
            ask "请手动粘贴 32 位 KV 命名空间 ID: " KV_ID
            if [[ "${KV_ID}" =~ ^[a-fA-F0-9]{32}$ ]]; then
                break
            fi
            warn "KV ID 应为 32 位十六进制字符串，请重新输入。"
        done
    else
        ok "专属 KV 命名空间创建成功，ID：${KV_ID}"
    fi
}

main() {
    echo ""
    echo -e "${BOLD}${CYAN}================================================${NC}"
    echo -e "${BOLD}${CYAN}  Telegram 双向转发机器人 - CF Workers 一键部署 ${NC}"
    echo -e "${BOLD}${CYAN}================================================${NC}"

    check_deps
    prepare_workdir
    ensure_cf_login

    # 1. Worker 名称（多机器人部署时填不同名称即可自动隔离配置与 KV）
    local worker_name=""
    while true; do
        ask "1) 请输入 Worker 服务名称（多开填不同名，如 tg-bot-2）[默认: tg-relay-bot]: " worker_name
        worker_name="${worker_name:-tg-relay-bot}"
        if [[ "${worker_name}" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; then
            break
        fi
        warn "Worker 名称只能包含小写字母、数字和连字符(-)，且以字母或数字开头。"
    done

    local toml_file="wrangler.toml"
    if [[ "${worker_name}" != "tg-relay-bot" ]]; then
        toml_file="wrangler.${worker_name}.toml"
    fi

    # 2. BOT_TOKEN
    local bot_token=""
    while true; do
        ask "2) 请输入 Bot Token (从 @BotFather 获取): " bot_token
        if [[ "${bot_token}" =~ ^[0-9]+:[A-Za-z0-9_-]{20,}$ ]]; then
            break
        fi
        warn "Token 格式不正确（应为 123456:ABC...），请重新输入。"
    done

    # 3. ADMIN_ID
    local admin_id=""
    while true; do
        ask "3) 请输入管理员 Telegram 数字 ID (可向 @userinfobot 查询): " admin_id
        if [[ "${admin_id}" =~ ^-?[0-9]+$ ]]; then
            break
        fi
        warn "管理员 ID 必须是纯数字，请重新输入。"
    done

    # 4. 自定义打招呼文案
    local default_start='你好！请直接发送您的问题或信息，我会第一时间转达。'
    local start_greeting=""
    ask "4) 自定义 /start 打招呼文案（支持 \\n 换行，回车默认）: " start_greeting
    start_greeting="${start_greeting:-$default_start}"

    # 5. 自定义 /about 文案
    local default_about='🛠 这里是双向私聊机器人。\n\n请直接发送消息，管理员看到后会第一时间回复。'
    local bot_about=""
    ask "5) 自定义 /about 简介文案（支持 \\n 换行，回车默认）: " bot_about
    bot_about="${bot_about:-$default_about}"

    # 6. 时区 & 封禁策略
    local tz_offset=""
    while true; do
        ask "6) 时区偏移（北京时间填 8）[默认: 8]: " tz_offset
        tz_offset="${tz_offset:-8}"
        if [[ "${tz_offset}" =~ ^-?[0-9]+$ ]] && (( tz_offset >= -12 && tz_offset <= 14 )); then
            break
        fi
        warn "请输入 -12 到 14 之间的整数。"
    done

    local ban_silent=""
    while true; do
        ask "7) 封禁后是否静默丢弃消息？(true=静默 / false=回复提示) [默认: true]: " ban_silent
        ban_silent="${ban_silent:-true}"
        ban_silent="${ban_silent,,}"
        if [[ "${ban_silent}" == "true" || "${ban_silent}" == "false" ]]; then
            break
        fi
        warn "请输入 true 或 false。"
    done

    # 7. 创建或复用该机器人专属 KV
    KV_ID=""
    create_or_get_kv "${worker_name}" "${toml_file}"

    # 8. 生成独立配置文件（使用 JSON.stringify 安全转义 TOML 双引号字符串）
    info "正在生成配置文件 ${toml_file}..."
    node - "${toml_file}" "${worker_name}" "${KV_ID}" "${start_greeting}" "${bot_about}" "${tz_offset}" "${ban_silent}" "${CLOUDFLARE_ACCOUNT_ID:-}" << 'JSEOF'
const fs = require("fs");
const [tomlFile, name, kvId, startGreeting, botAbout, tzOffset, banSilent, accId] = process.argv.slice(2);
const q = (s) => JSON.stringify(s);
const adminGreeting = "👋 管理员您好！双向回复机器人（CF Workers 版）已启动，准备接收消息。";
const helpText =
  "💡 <b>使用说明</b>\\n\\n" +
  "本机器人用于与管理员直接沟通。您无需使用任何特殊格式，直接向我发送：\\n" +
  "• 文字消息\\n• 报错截图 / 照片\\n• 日志文件\\n\\n管理员看到后会第一时间回复您。";

const lines = [
  `name = ${q(name)}`,
  `main = "worker.js"`,
  `compatibility_date = "2024-11-01"`,
];
if (accId) {
  lines.push(`account_id = ${q(accId)}`);
}
lines.push(
  ``,
  `[[kv_namespaces]]`,
  `binding = "BOT_KV"`,
  `id = ${q(kvId)}`,
  ``,
  `[vars]`,
  `START_GREETING = ${q(startGreeting)}`,
  `ADMIN_GREETING = ${q(adminGreeting)}`,
  `BOT_ABOUT = ${q(botAbout)}`,
  `HELP_TEXT = ${q(helpText)}`,
  `TIMEZONE_OFFSET = ${q(tzOffset)}`,
  `BAN_SILENT = ${q(banSilent)}`,
  `MSG_MAP_RETENTION_DAYS = "90"`,
  ``
);

fs.writeFileSync(tomlFile, lines.join("\n"), "utf8");
JSEOF
    ok "${toml_file} 生成完成。"

    # 9. 部署 Worker（若失败则完整打印错误日志）
    info "正在部署 Worker (${worker_name}) 到 Cloudflare..."
    local deploy_out=""
    if ! deploy_out="$(npx --yes wrangler deploy --config "${toml_file}" 2>&1)"; then
        echo "${deploy_out}"
        err "Worker 部署失败，请根据上方报错检查账号权限或网络后重试。"
        exit 1
    fi
    echo "${deploy_out}"

    local worker_url=""
    worker_url="$(printf '%s' "${deploy_out}" | node -e '
        const s = require("fs").readFileSync(0, "utf8");
        const m = s.match(/https:\/\/[a-zA-Z0-9.-]+\.workers\.dev/);
        if (m) console.log(m[0]);
    ' || true)"

    if [[ -z "${worker_url}" ]]; then
        warn "未能自动提取 workers.dev 域名。"
        while true; do
            ask "请输入你的 Worker 公网 HTTPS 地址（例: https://${worker_name}.xxx.workers.dev 或自定义域名）: " worker_url
            worker_url="${worker_url%/}"
            if [[ "${worker_url}" =~ ^https://.+ ]]; then
                break
            fi
            warn "地址必须以 https:// 开头。"
        done
    fi

    # 10. 上传加密环境变量（Secrets）
    local webhook_secret
    webhook_secret="$(gen_secret)"
    info "正在加密上传 BOT_TOKEN / ADMIN_ID / WEBHOOK_SECRET..."
    printf '%s' "${bot_token}" | npx --yes wrangler secret put BOT_TOKEN --config "${toml_file}" >/dev/null
    printf '%s' "${admin_id}" | npx --yes wrangler secret put ADMIN_ID --config "${toml_file}" >/dev/null
    printf '%s' "${webhook_secret}" | npx --yes wrangler secret put WEBHOOK_SECRET --config "${toml_file}" >/dev/null
    ok "加密密钥上传完成。"

    # 11. 绑定 Telegram Webhook 与命令菜单（含重试 + 直连 Telegram API 兜底）
    info "正在自动绑定 Telegram Webhook 与命令菜单..."
    local reg_resp=""
    local reg_ok="false"
    for attempt in 1 2 3; do
        sleep 3
        reg_resp="$(curl -fsSL --max-time 15 "${worker_url}/registerWebhook?secret=${webhook_secret}" 2>&1 || true)"
        if printf '%s' "${reg_resp}" | grep -q '"ok": true'; then
            reg_ok="true"
            break
        fi
        warn "第 ${attempt}/3 次通过 Worker 注册尚未生效，等待重试..."
    done

    if [[ "${reg_ok}" != "true" ]]; then
        warn "无法从当前终端直连 ${worker_url}，尝试直接调用 Telegram API 注册 Webhook..."
        local tg_resp=""
        tg_resp="$(curl -fsSL --max-time 15 -X POST "https://api.telegram.org/bot${bot_token}/setWebhook" \
            -H "Content-Type: application/json" \
            -d "{\"url\":\"${worker_url}/webhook\",\"secret_token\":\"${webhook_secret}\",\"allowed_updates\":[\"message\"]}" 2>&1 || true)"
        if printf '%s' "${tg_resp}" | grep -q '"ok":true'; then
            reg_ok="true"
            ok "已通过 Telegram API 直接完成 Webhook 绑定！"
        fi
    fi

    echo ""
    if [[ "${reg_ok}" == "true" ]]; then
        ok "全部部署并绑定成功！"
    else
        warn "Worker 已部署成功，但当前网络未能自动完成 Webhook 绑定。"
        warn "请用可访问外网的浏览器打开一次下方链接即可激活："
        echo -e "  ${CYAN}${worker_url}/registerWebhook?secret=${webhook_secret}${NC}"
    fi
    echo -e "  • 配置文件：${CYAN}${toml_file}${NC}"
    echo -e "  • Worker 地址：${CYAN}${worker_url}${NC}"
    echo -e "  • Webhook 地址：${CYAN}${worker_url}/webhook${NC}"
    echo -e "  • Webhook Secret：${YELLOW}${webhook_secret}${NC}"
    echo -e "  • 现在可以直接在 Telegram 给机器人发送 ${GREEN}/start${NC} 测试了！"
}

main "$@"
