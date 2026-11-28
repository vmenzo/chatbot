#!/usr/bin/env bash
# ==============================================================================
# Telegram 双向私聊转发机器人 - 一键安装与管理脚本
# 支持 Polling / Webhook 双模式、菜单一键多开/多账号隔离部署
# 支持 Debian / Ubuntu / CentOS / Rocky / AlmaLinux (systemd)
# 开源发布前，请将下方 REPO_RAW_URL 修改为你自己的 GitHub 仓库 Raw 地址
# ==============================================================================

set -euo pipefail

# 开源仓库地址（发布到 GitHub 后替换为你的用户名和仓库名）
REPO_RAW_URL="${REPO_RAW_URL:-https://raw.githubusercontent.com/YOUR_USERNAME/tg-relay-bot/main}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || pwd)"

# 若通过某实例目录内的快捷命令启动，自动识别该实例的目录与服务名（支持多开隔离）
if [[ -z "${INSTALL_DIR:-}" && -f "${SCRIPT_DIR}/.env" && -f "${SCRIPT_DIR}/bot.py" ]]; then
    INSTALL_DIR="${SCRIPT_DIR}"
fi
INSTALL_DIR="${INSTALL_DIR:-/opt/tg-relay-bot}"

if [[ -z "${SERVICE_NAME:-}" && -f "${INSTALL_DIR}/.env" ]]; then
    _env_svc="$(grep -E '^SERVICE_NAME=' "${INSTALL_DIR}/.env" | tail -n 1 | cut -d= -f2- | tr -d "\"'" || true)"
    SERVICE_NAME="${_env_svc:-chatbot.service}"
fi
SERVICE_NAME="${SERVICE_NAME:-chatbot.service}"
[[ "${SERVICE_NAME}" == *.service ]] || SERVICE_NAME="${SERVICE_NAME}.service"

# 默认实例快捷命令为 tgbot；多开实例自动生成独立快捷命令 tgbot-<实例名>
if [[ -z "${SHORTCUT_BIN:-}" ]]; then
    if [[ "${SERVICE_NAME}" == "chatbot.service" ]]; then
        SHORTCUT_BIN="/usr/local/bin/tgbot"
    else
        _short_id="${SERVICE_NAME%.service}"
        _short_id="${_short_id#chatbot-}"
        SHORTCUT_BIN="/usr/local/bin/tgbot-${_short_id}"
    fi
fi
SHORTCUT_NAME="$(basename "${SHORTCUT_BIN}")"

# 颜色定义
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

# 兼容 curl | bash 与 bash <(curl ...) 两种运行方式的交互读取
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

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        err "请使用 root 权限运行此脚本（例如：sudo bash install.sh）"
        exit 1
    fi
}

require_systemd() {
    if ! command -v systemctl >/dev/null 2>&1; then
        err "当前系统未检测到 systemd，暂不支持一键托管安装。"
        exit 1
    fi
}

gen_secret_token() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 24
    else
        python3 -c 'import secrets; print(secrets.token_hex(24))'
    fi
}

get_env_val() {
    local env_file="$1"
    local key="$2"
    local default_val="${3:-}"
    if [[ ! -f "${env_file}" ]]; then
        printf '%s' "${default_val}"
        return
    fi
    python3 - "${env_file}" "${key}" "${default_val}" << 'PYEOF'
import sys
from pathlib import Path

env_file, key, default_val = Path(sys.argv[1]), sys.argv[2], sys.argv[3]
val = default_val
for raw_line in env_file.read_text(encoding="utf-8").splitlines():
    line = raw_line.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    k, v = line.split("=", 1)
    if k.strip() == key:
        v = v.strip()
        if len(v) >= 2 and v[0] == '"' and v[-1] == '"':
            v = v[1:-1].replace('\\"', '"').replace("\\\\", "\\")
        elif len(v) >= 2 and v[0] == "'" and v[-1] == "'":
            v = v[1:-1]
        val = v
print(val, end="")
PYEOF
}

install_system_deps() {
    info "检查并安装系统依赖 (Python3 / venv / curl)..."
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -y -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq python3 python3-venv python3-pip curl sqlite3
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q python3 python3-pip curl sqlite
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q python3 python3-pip curl sqlite
    else
        err "未识别的包管理器，请手动安装 python3、python3-venv、curl 后重试。"
        exit 1
    fi

    if ! python3 -c 'import sys; assert sys.version_info >= (3, 10)' 2>/dev/null; then
        warn "检测到 Python 版本低于 3.10，python-telegram-bot v21+ 建议使用 Python 3.10+。"
    fi
    ok "系统依赖就绪。"
}

download_atomic() {
    local url="$1"
    local dst="$2"
    local tmp="${dst}.tmp.$$"
    if ! curl -fsSL "${url}" -o "${tmp}"; then
        rm -f "${tmp}"
        return 1
    fi
    mv -f "${tmp}" "${dst}"
}

fetch_project_files() {
    local force_remote="${1:-false}"
    mkdir -p "${INSTALL_DIR}"

    local use_local="false"
    if [[ "${force_remote}" != "true" && "${SCRIPT_DIR}" != "${INSTALL_DIR}" && -f "${SCRIPT_DIR}/bot.py" && -f "${SCRIPT_DIR}/requirements.txt" ]]; then
        use_local="true"
    fi

    for filename in bot.py requirements.txt; do
        if [[ "${use_local}" == "true" ]]; then
            cp -f "${SCRIPT_DIR}/${filename}" "${INSTALL_DIR}/${filename}"
            info "已从本地复制 ${filename}"
        else
            info "正在从仓库下载 ${filename}..."
            if ! download_atomic "${REPO_RAW_URL}/${filename}" "${INSTALL_DIR}/${filename}"; then
                err "下载 ${filename} 失败！请检查 REPO_RAW_URL (${REPO_RAW_URL}) 是否已替换为正确的 GitHub 地址。"
                exit 1
            fi
        fi
    done

    if [[ "${use_local}" == "true" && -f "${SCRIPT_DIR}/install.sh" ]]; then
        cp -f "${SCRIPT_DIR}/install.sh" "${INSTALL_DIR}/install.sh"
    else
        download_atomic "${REPO_RAW_URL}/install.sh" "${INSTALL_DIR}/install.sh" || true
    fi

    chmod +x "${INSTALL_DIR}/bot.py" "${INSTALL_DIR}/install.sh" 2>/dev/null || true
    ln -sf "${INSTALL_DIR}/install.sh" "${SHORTCUT_BIN}"
}

setup_venv() {
    info "创建 Python 虚拟环境并安装依赖..."
    python3 -m venv "${INSTALL_DIR}/venv"
    "${INSTALL_DIR}/venv/bin/pip" install --upgrade pip -q
    "${INSTALL_DIR}/venv/bin/pip" install -r "${INSTALL_DIR}/requirements.txt" -q
    ok "Python 依赖安装完成。"
}

configure_env() {
    local env_file="${INSTALL_DIR}/.env"
    local cur_token cur_admin cur_start cur_admin_greet cur_about cur_help cur_tz cur_silent cur_ret
    local cur_mode cur_wh_url cur_wh_listen cur_wh_port cur_wh_path cur_wh_secret cur_wh_cert cur_wh_key

    cur_token="$(get_env_val "${env_file}" "BOT_TOKEN" "")"
    cur_admin="$(get_env_val "${env_file}" "ADMIN_ID" "")"
    cur_start="$(get_env_val "${env_file}" "START_GREETING" '你好！请直接发送您的问题或信息，我会第一时间转达。')"
    cur_admin_greet="$(get_env_val "${env_file}" "ADMIN_GREETING" '👋 管理员您好！双向回复机器人已启动，准备接收消息。')"
    cur_about="$(get_env_val "${env_file}" "BOT_ABOUT" '🛠 这里是双向私聊机器人。\n\n请直接发送消息，管理员看到后会第一时间回复。')"
    cur_help="$(get_env_val "${env_file}" "HELP_TEXT" '💡 <b>使用说明</b>\n\n本机器人用于与管理员直接沟通。您无需使用任何特殊格式，直接向我发送：\n• 文字消息\n• 报错截图 / 照片\n• 日志文件\n\n管理员看到后会第一时间回复您。')"
    cur_tz="$(get_env_val "${env_file}" "TIMEZONE_OFFSET" "8")"
    cur_silent="$(get_env_val "${env_file}" "BAN_SILENT" "true")"
    cur_ret="$(get_env_val "${env_file}" "MSG_MAP_RETENTION_DAYS" "90")"

    cur_mode="$(get_env_val "${env_file}" "RUN_MODE" "polling")"
    cur_wh_url="$(get_env_val "${env_file}" "WEBHOOK_URL" "")"
    cur_wh_listen="$(get_env_val "${env_file}" "WEBHOOK_LISTEN" "127.0.0.1")"
    cur_wh_port="$(get_env_val "${env_file}" "WEBHOOK_PORT" "8443")"
    cur_wh_path="$(get_env_val "${env_file}" "WEBHOOK_PATH" "webhook")"
    cur_wh_secret="$(get_env_val "${env_file}" "WEBHOOK_SECRET_TOKEN" "")"
    cur_wh_cert="$(get_env_val "${env_file}" "WEBHOOK_CERT" "")"
    cur_wh_key="$(get_env_val "${env_file}" "WEBHOOK_KEY" "")"

    echo ""
    echo -e "${BOLD}========== 机器人配置向导（实例: ${SERVICE_NAME}，回车保留当前值） ==========${NC}"

    # 1. BOT_TOKEN
    local bot_token=""
    while true; do
        if [[ -n "${cur_token}" ]]; then
            ask "1) Bot Token [回车保留当前]: " bot_token
            bot_token="${bot_token:-$cur_token}"
        else
            ask "1) Bot Token (从 @BotFather 获取): " bot_token
        fi
        if [[ "${bot_token}" =~ ^[0-9]+:[A-Za-z0-9_-]{20,}$ ]]; then
            break
        fi
        warn "Token 格式看起来不正确（应为 123456:ABC...），请重新输入。"
    done

    # 2. ADMIN_ID
    local admin_id=""
    while true; do
        if [[ -n "${cur_admin}" ]]; then
            ask "2) 管理员 Telegram 数字 ID [当前: ${cur_admin}]: " admin_id
            admin_id="${admin_id:-$cur_admin}"
        else
            ask "2) 管理员 Telegram 数字 ID (可向 @userinfobot 查询): " admin_id
        fi
        if [[ "${admin_id}" =~ ^-?[0-9]+$ ]]; then
            break
        fi
        warn "管理员 ID 必须是纯数字，请重新输入。"
    done

    # 3. START_GREETING (/start 打招呼文案)
    echo -e "   当前 /start 打招呼文案：${CYAN}${cur_start}${NC}"
    local start_greeting=""
    ask "3) 自定义 /start 打招呼文案 (支持 \\n 换行，回车保留): " start_greeting
    start_greeting="${start_greeting:-$cur_start}"

    # 4. BOT_ABOUT (/about 简介文案)
    echo -e "   当前 /about 简介文案：${CYAN}${cur_about}${NC}"
    local bot_about=""
    ask "4) 自定义 /about 简介文案 (支持 \\n 换行，回车保留): " bot_about
    bot_about="${bot_about:-$cur_about}"

    # 5. 运行模式选择（Polling / Webhook）
    echo ""
    echo "5) 选择运行模式 [当前: ${cur_mode}]:"
    echo "   1. Polling 轮询模式（默认，无需域名和 HTTPS，开箱即用）"
    echo "   2. Webhook 回调模式（低延迟，需 HTTPS 域名或 Nginx/Caddy 反代）"
    local mode_choice=""
    ask "   请输入 [1-2，回车保持 ${cur_mode}]: " mode_choice
    local run_mode="${cur_mode}"
    case "${mode_choice}" in
        1) run_mode="polling" ;;
        2) run_mode="webhook" ;;
        "") run_mode="${cur_mode}" ;;
        *) warn "无效输入，保持当前模式 ${cur_mode}。" ;;
    esac

    local wh_url="${cur_wh_url}"
    local wh_listen="${cur_wh_listen}"
    local wh_port="${cur_wh_port}"
    local wh_path="${cur_wh_path}"
    local wh_secret="${cur_wh_secret}"
    local wh_cert="${cur_wh_cert}"
    local wh_key="${cur_wh_key}"

    if [[ "${run_mode}" == "webhook" ]]; then
        echo ""
        echo -e "${BOLD}--- Webhook 模式配置 ---${NC}"
        while true; do
            ask "   公网 HTTPS 域名或完整地址 (例: https://bot.example.com) [当前: ${cur_wh_url:-无}]: " wh_url
            wh_url="${wh_url:-$cur_wh_url}"
            if [[ "${wh_url}" =~ ^https://.+ ]]; then
                break
            fi
            warn "Webhook 地址必须以 https:// 开头，请重新输入。"
        done

        ask "   本地监听地址 (Nginx/Caddy 反代填 127.0.0.1，直连填 0.0.0.0) [默认: ${cur_wh_listen}]: " wh_listen
        wh_listen="${wh_listen:-$cur_wh_listen}"

        while true; do
            ask "   本地监听端口（多开时请使用不同端口）[默认: ${cur_wh_port}]: " wh_port
            wh_port="${wh_port:-$cur_wh_port}"
            if [[ "${wh_port}" =~ ^[0-9]+$ ]] && (( wh_port >= 1 && wh_port <= 65535 )); then
                break
            fi
            warn "端口必须是 1-65535 之间的数字。"
        done

        ask "   回调路径 (不含前导斜杠，多开可设为 webhook2) [默认: ${cur_wh_path}]: " wh_path
        wh_path="${wh_path:-$cur_wh_path}"
        wh_path="${wh_path#/}"

        if [[ -z "${cur_wh_secret}" ]]; then
            wh_secret="$(gen_secret_token)"
            info "已自动生成 Webhook Secret Token 用于请求鉴权。"
        else
            local input_secret=""
            ask "   Webhook Secret Token [回车保留当前，输入 new 重新生成]: " input_secret
            if [[ "${input_secret}" == "new" ]]; then
                wh_secret="$(gen_secret_token)"
                info "已重新生成 Webhook Secret Token。"
            elif [[ -n "${input_secret}" ]]; then
                wh_secret="${input_secret}"
            else
                wh_secret="${cur_wh_secret}"
            fi
        fi

        ask "   SSL 证书路径（若使用 Nginx/Caddy 反代请直接回车留空）[当前: ${cur_wh_cert:-无}]: " wh_cert
        wh_cert="${wh_cert:-$cur_wh_cert}"
        if [[ -n "${wh_cert}" ]]; then
            ask "   SSL 私钥路径 [当前: ${cur_wh_key:-无}]: " wh_key
            wh_key="${wh_key:-$cur_wh_key}"
        else
            wh_key=""
        fi
    fi

    # 6. 时区偏移校验
    echo ""
    local tz_offset=""
    while true; do
        ask "6) 时区偏移（北京时间填 8，范围 -12~14）[默认: ${cur_tz}]: " tz_offset
        tz_offset="${tz_offset:-$cur_tz}"
        if [[ "${tz_offset}" =~ ^-?[0-9]+$ ]] && (( tz_offset >= -12 && tz_offset <= 14 )); then
            break
        fi
        warn "请输入 -12 到 14 之间的整数。"
    done

    # 7. 封禁静默策略校验
    local ban_silent=""
    while true; do
        ask "7) 封禁后是否静默丢弃消息？(true=静默 / false=回复受限提示) [默认: ${cur_silent}]: " ban_silent
        ban_silent="${ban_silent:-$cur_silent}"
        ban_silent="${ban_silent,,}"
        if [[ "${ban_silent}" == "true" || "${ban_silent}" == "false" ]]; then
            break
        fi
        warn "请输入 true 或 false。"
    done

    # 使用双引号 + 标准转义写入 .env（与 bot.py 的 load_dotenv 完全一致，并保留自定义文案）
    python3 - "${env_file}" \
        "${bot_token}" "${admin_id}" "${SERVICE_NAME}" "${INSTALL_DIR}/data.db" \
        "${tz_offset}" "${start_greeting}" "${cur_admin_greet}" "${bot_about}" "${cur_help}" \
        "${ban_silent}" "${cur_ret}" \
        "${run_mode}" "${wh_url}" "${wh_listen}" "${wh_port}" "${wh_path}" \
        "${wh_secret}" "${wh_cert}" "${wh_key}" << 'PYEOF'
import sys
from pathlib import Path

env_file = Path(sys.argv[1])
keys = [
    "BOT_TOKEN", "ADMIN_ID", "SERVICE_NAME", "DB_PATH",
    "TIMEZONE_OFFSET", "START_GREETING", "ADMIN_GREETING", "BOT_ABOUT", "HELP_TEXT",
    "BAN_SILENT", "MSG_MAP_RETENTION_DAYS",
    "RUN_MODE", "WEBHOOK_URL", "WEBHOOK_LISTEN", "WEBHOOK_PORT", "WEBHOOK_PATH",
    "WEBHOOK_SECRET_TOKEN", "WEBHOOK_CERT", "WEBHOOK_KEY",
]
vals = sys.argv[2:]
lines = []
for k, v in zip(keys, vals):
    escaped = v.replace("\\", "\\\\").replace('"', '\\"')
    lines.append(f'{k}="{escaped}"')
env_file.write_text("\n".join(lines) + "\n", encoding="utf-8")
PYEOF

    chmod 600 "${env_file}"
    ok "配置已安全写入 ${env_file}（权限 600）。"

    if [[ "${run_mode}" == "webhook" && -z "${wh_cert}" ]]; then
        echo ""
        echo -e "${YELLOW}📌 Nginx 反代参考配置（请放入对应站点的 server 块中）：${NC}"
        echo -e "    location /${wh_path} {"
        echo -e "        proxy_pass http://${wh_listen}:${wh_port}/${wh_path};"
        echo -e "        proxy_set_header Host \$host;"
        echo -e "        proxy_set_header X-Real-IP \$remote_addr;"
        echo -e "        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;"
        echo -e "    }"
    fi
}

setup_systemd_service() {
    local unit_file="/etc/systemd/system/${SERVICE_NAME}"
    info "写入 systemd 服务文件 ${unit_file}..."

    cat > "${unit_file}" <<EOF
[Unit]
Description=Telegram Two-Way Relay Bot (${SERVICE_NAME})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=${INSTALL_DIR}
ExecStart=${INSTALL_DIR}/venv/bin/python ${INSTALL_DIR}/bot.py
Restart=always
RestartSec=5
MemoryAccounting=yes
CPUAccounting=yes
TasksAccounting=yes

[Install]
WantedBy=multi-user.target
EOF

    systemctl daemon-reload
    systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1
    systemctl restart "${SERVICE_NAME}"
    sleep 2

    if systemctl is-active --quiet "${SERVICE_NAME}"; then
        ok "服务 ${SERVICE_NAME} 启动成功！"
    else
        err "服务启动失败，请查看日志：journalctl -u ${SERVICE_NAME} -n 30 --no-pager"
        exit 1
    fi
}

do_install() {
    require_root
    require_systemd
    install_system_deps
    fetch_project_files "false"
    setup_venv
    configure_env
    setup_systemd_service

    echo ""
    ok "安装全部完成！"
    echo -e "  • 安装目录：${CYAN}${INSTALL_DIR}${NC}"
    echo -e "  • 服务名称：${CYAN}${SERVICE_NAME}${NC}"
    echo -e "  • 快捷管理：随时输入 ${GREEN}${SHORTCUT_NAME}${NC} 打开管理菜单（可随时修改 Token / ID / 欢迎语 / 切换 Webhook）"
    echo -e "  • 在 Telegram 给机器人发送 ${GREEN}/start${NC} 或 ${GREEN}/help${NC} 开始使用"
}

do_add_instance() {
    require_root
    require_systemd
    echo ""
    echo -e "${BOLD}========== 新增机器人实例（多开 / 多账号） ==========${NC}"
    local inst_name=""
    while true; do
        ask "请输入新实例名称（仅小写字母/数字/连字符，例如 bot2、kefu）: " inst_name
        if [[ "${inst_name}" =~ ^[a-z0-9][a-z0-9-]{0,31}$ ]]; then
            break
        fi
        warn "实例名称只能包含小写字母、数字和连字符(-)，且以字母或数字开头。"
    done

    local new_dir="/opt/tg-relay-bot-${inst_name}"
    local new_svc="chatbot-${inst_name}.service"
    local new_bin="/usr/local/bin/tgbot-${inst_name}"

    if [[ -d "${new_dir}" ]]; then
        warn "目录 ${new_dir} 已存在，继续将覆盖/更新该实例。"
        local cont=""
        ask "是否继续？(y/N): " cont
        if [[ ! "${cont}" =~ ^[Yy]$ ]]; then
            info "已取消新增实例。"
            return
        fi
    fi

    info "即将部署独立实例：目录=${new_dir}，服务=${new_svc}，快捷命令=tgbot-${inst_name}"
    local self_script="${INSTALL_DIR}/install.sh"
    [[ -f "${self_script}" ]] || self_script="${BASH_SOURCE[0]}"

    INSTALL_DIR="${new_dir}" SERVICE_NAME="${new_svc}" SHORTCUT_BIN="${new_bin}" \
        bash "${self_script}" install
}

do_list_instances() {
    echo ""
    echo -e "${BOLD}${CYAN}========== 本机已部署的机器人实例 ==========${NC}"
    local found=0
    shopt -s nullglob
    for unit in /etc/systemd/system/chatbot*.service; do
        found=1
        local svc_name
        svc_name="$(basename "${unit}")"
        local active_st
        active_st="$(systemctl is-active "${svc_name}" 2>/dev/null || true)"
        local wdir
        wdir="$(grep -E '^WorkingDirectory=' "${unit}" | cut -d= -f2- || echo "未知")"
        local cmd_name="tgbot"
        if [[ "${svc_name}" != "chatbot.service" ]]; then
            local sid="${svc_name%.service}"
            sid="${sid#chatbot-}"
            cmd_name="tgbot-${sid}"
        fi
        if [[ "${active_st}" == "active" ]]; then
            echo -e "  🟢 ${BOLD}${svc_name}${NC} | 状态: ${GREEN}运行中${NC} | 目录: ${CYAN}${wdir}${NC} | 管理命令: ${GREEN}${cmd_name}${NC}"
        else
            echo -e "  ⚪ ${BOLD}${svc_name}${NC} | 状态: ${YELLOW}${active_st:-未知}${NC} | 目录: ${CYAN}${wdir}${NC} | 管理命令: ${GREEN}${cmd_name}${NC}"
        fi
    done
    shopt -u nullglob
    if (( found == 0 )); then
        info "当前未检测到已安装的机器人服务。"
    fi
}

do_update() {
    require_root
    require_systemd
    if [[ ! -d "${INSTALL_DIR}" ]]; then
        err "未检测到已安装目录 ${INSTALL_DIR}，请先执行安装。"
        exit 1
    fi
    fetch_project_files "true"
    "${INSTALL_DIR}/venv/bin/pip" install -r "${INSTALL_DIR}/requirements.txt" -q
    systemctl restart "${SERVICE_NAME}"
    ok "机器人代码与依赖已更新并重启。"
}

do_reconfig() {
    require_root
    require_systemd
    if [[ ! -d "${INSTALL_DIR}" ]]; then
        err "未检测到已安装目录 ${INSTALL_DIR}，请先执行安装。"
        exit 1
    fi
    configure_env
    systemctl restart "${SERVICE_NAME}"
    ok "配置已更新并重启服务。"
}

do_status() {
    systemctl status "${SERVICE_NAME}" --no-pager || true
}

do_logs() {
    info "按 Ctrl+C 退出实时日志..."
    journalctl -u "${SERVICE_NAME}" -f -n 30
}

do_restart() {
    require_root
    systemctl restart "${SERVICE_NAME}"
    ok "服务 ${SERVICE_NAME} 已重启。"
}

do_uninstall() {
    require_root
    require_systemd
    local confirm=""
    ask "确定要卸载 ${SERVICE_NAME} 吗？(y/N): " confirm
    if [[ ! "${confirm}" =~ ^[Yy]$ ]]; then
        info "已取消卸载。"
        return
    fi

    systemctl stop "${SERVICE_NAME}" 2>/dev/null || true
    systemctl disable "${SERVICE_NAME}" 2>/dev/null || true
    rm -f "/etc/systemd/system/${SERVICE_NAME}"
    systemctl daemon-reload
    rm -f "${SHORTCUT_BIN}"

    local del_data=""
    ask "是否同时删除安装目录及数据库（包含封禁名单）${INSTALL_DIR}？(y/N): " del_data
    if [[ "${del_data}" =~ ^[Yy]$ ]]; then
        rm -rf "${INSTALL_DIR}"
        ok "已彻底删除所有程序与数据。"
    else
        ok "服务已卸载，数据保留在 ${INSTALL_DIR}。"
    fi
}

show_menu() {
    echo ""
    echo -e "${BOLD}${CYAN}============================================${NC}"
    echo -e "${BOLD}${CYAN}  Telegram 双向转发机器人 管理面板          ${NC}"
    echo -e "${CYAN}  当前实例：${SERVICE_NAME} (${INSTALL_DIR})${NC}"
    echo -e "${BOLD}${CYAN}============================================${NC}"
    echo "  1. 安装 / 重装当前实例"
    echo "  2. 修改配置（Token / ID / 欢迎语 / Webhook）"
    echo "  3. 更新脚本与依赖"
    echo "  4. 查看运行状态"
    echo "  5. 查看实时日志"
    echo "  6. 重启服务"
    echo "  7. 卸载当前实例"
    echo "  8. 新增部署一个机器人（多开 / 多账号）"
    echo "  9. 查看本机所有已部署实例"
    echo "  0. 退出"
    echo -e "${CYAN}--------------------------------------------${NC}"
    local choice=""
    ask "请选择操作 [0-9]: " choice
    case "${choice}" in
        1) do_install ;;
        2) do_reconfig ;;
        3) do_update ;;
        4) do_status ;;
        5) do_logs ;;
        6) do_restart ;;
        7) do_uninstall ;;
        8) do_add_instance ;;
        9) do_list_instances ;;
        0) exit 0 ;;
        *) warn "无效选项，请输入 0-9。" ;;
    esac
}

# 支持命令行子命令或交互式菜单
case "${1:-menu}" in
    install)   do_install ;;
    add)       do_add_instance ;;
    list)      do_list_instances ;;
    update)    do_update ;;
    config)    do_reconfig ;;
    status)    do_status ;;
    logs)      do_logs ;;
    restart)   do_restart ;;
    uninstall) do_uninstall ;;
    menu)      show_menu ;;
    *)
        echo "用法: $0 [install|add|list|update|config|status|logs|restart|uninstall|menu]"
        exit 1
        ;;
esac
