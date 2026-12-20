#!/usr/bin/env bash
#
# reality.sh — 3x-ui + REALITY 一键部署与管理脚本
#
# 目标系统: Ubuntu 22.04 / Debian 12 (amd64 / arm64)
#
# 用法:
#   sudo bash reality.sh            # 交互菜单 (安装 / 删除 / 退出)
#   sudo bash reality.sh install    # 直接执行安装
#   sudo bash reality.sh upgrade    # 升级 3x-ui 到已验收版本
#   sudo bash reality.sh delete     # 卸载本次部署
#   sudo bash reality.sh theme <名称>  # 更换静态站主题 (kitchen|desk|reading)
#
# 可选环境变量:
#   REALITY_DOMAIN  安装域名 (跳过交互询问)
#   REALITY_EMAIL   ACME 联系邮箱
#   REALITY_THEME   静态站主题 kitchen|desk|reading
#   XUI_RELEASE     3x-ui 固定发行标签 (默认 v3.4.1)
#
set -Eeuo pipefail

# ---------------------------------------------------------------------------
# 固定配置
# ---------------------------------------------------------------------------
XUI_RELEASE="${XUI_RELEASE:-v3.4.1}"
XUI_INSTALL_RAW="https://raw.githubusercontent.com/MHSanaei/3x-ui/${XUI_RELEASE}/install.sh"
XUI_RELEASE_BASE="https://github.com/MHSanaei/3x-ui/releases/download/${XUI_RELEASE}"

PORT_HTTP=80
PORT_REALITY=443
PORT_PANEL=7777
BACKEND_PORT_PREF=8443

APP_DIR="/etc/reality-deploy"
STATE_FILE="${APP_DIR}/state.env"
LOCK_FILE="/var/run/reality-deploy.lock"
LOG_FILE="/var/log/reality-deploy.log"
BACKUP_DIR="/var/backups/reality-deploy"
UFW_RESTORE_SCRIPT="/usr/local/sbin/reality-ufw-restore.sh"
UFW_CANCEL_FLAG="${APP_DIR}/ufw-rollback-cancelled"

SITE_DIR="/var/www/reality-site"
WEBROOT="/var/www/reality-acme"

NGINX_CONF="/etc/nginx/sites-available/reality"
NGINX_ENABLED="/etc/nginx/sites-enabled/reality"

XUI_DIR="/usr/local/x-ui"
XUI_BIN="${XUI_DIR}/x-ui"
XUI_CONFIG="/etc/x-ui/config.json"

CERTBOT_LIVE="/etc/letsencrypt/live"
DEPLOY_HOOK="/etc/letsencrypt/renewal-hooks/deploy/reality-deploy.sh"

RESULT_FILE="${APP_DIR}/result.env"

# ---------------------------------------------------------------------------
# 输出与基础工具
# ---------------------------------------------------------------------------
readonly C_RED=$'\033[0;31m'
readonly C_GREEN=$'\033[0;32m'
readonly C_YELLOW=$'\033[0;33m'
readonly C_BLUE=$'\033[0;34m'
readonly C_PLAIN=$'\033[0m'

log() {
    printf '[%s] %s\n' "$(date '+%F %T')" "$*" >>"${LOG_FILE}" 2>/dev/null || true
}

info()  { printf '%b[信息]%b %s\n' "${C_BLUE}" "${C_PLAIN}" "$*"; log "INFO  $*"; }
ok()    { printf '%b[完成]%b %s\n' "${C_GREEN}" "${C_PLAIN}" "$*"; log "OK    $*"; }
warn()  { printf '%b[提示]%b %s\n' "${C_YELLOW}" "${C_PLAIN}" "$*" >&2; log "WARN  $*"; }
err()   { printf '%b[错误]%b %s\n' "${C_RED}" "${C_PLAIN}" "$*" >&2; log "ERROR $*"; }

die() {
    err "$*"
    exit 1
}

require_root() {
    [[ "${EUID}" -eq 0 ]] || die "请使用 root 权限运行 (sudo bash reality.sh)"
}

require_tty() {
    [[ -t 0 && -t 1 && -t 2 ]] || die "需要交互式终端才能显示菜单。请直接运行: sudo bash reality.sh"
}

cmd_ok() {
    command -v "$1" >/dev/null 2>&1
}

wait_apt_lock() {
    local i=0
    local held=0
    while (( i < 240 )); do
        held=0
        if cmd_ok fuser; then
            fuser -s /var/lib/dpkg/lock 2>/dev/null && held=1
            fuser -s /var/lib/dpkg/lock-frontend 2>/dev/null && held=1
            fuser -s /var/lib/apt/lists/lock 2>/dev/null && held=1
            fuser -s /var/cache/apt/archives/lock 2>/dev/null && held=1
        else
            pgrep -x -u root 'apt-get' >/dev/null 2>&1 && held=1
            pgrep -x -u root 'dpkg' >/dev/null 2>&1 && held=1
        fi
        [[ "${held}" -eq 0 ]] && return 0
        (( i++ ))
        sleep 2
    done
    return 1
}

gen_secret() {
    local n="${1:-16}"
    openssl rand -base64 "$((n * 2))" 2>/dev/null | tr -dc 'a-zA-Z0-9' | head -c "$n"
}

gen_uuid() {
    cat /proc/sys/kernel/random/uuid 2>/dev/null || (command -v uuidgen >/dev/null 2>&1 && uuidgen)
}

normalize_domain() {
    local d="${1,,}"
    d="${d#http://}"
    d="${d#https://}"
    d="${d%%/*}"
    d="${d%%:*}"
    printf '%s' "$d"
}

is_valid_domain() {
    [[ "$1" =~ ^([A-Za-z0-9](-*[A-Za-z0-9])*\.)+([A-Za-z]{2,}|xn--[A-Za-z0-9]{2,})$ ]]
}

is_valid_email() {
    [[ "$1" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]
}

is_port_in_use() {
    local port="$1"
    if cmd_ok ss; then
        ss -H -tln 2>/dev/null | grep -qE ":${port}[[:space:]]"
        return $?
    fi
    if cmd_ok netstat; then
        netstat -tln 2>/dev/null | awk '{print $4}' | grep -qE ":${port}$"
        return $?
    fi
    return 1
}

arch() {
    case "$(uname -m)" in
        x86_64 | x64 | amd64) printf 'amd64' ;;
        armv8* | armv8 | arm64 | aarch64) printf 'arm64' ;;
        armv7* | armv7 | arm) printf 'armv7' ;;
        *) printf 'unsupported' ;;
    esac
}

detect_os() {
    if [[ ! -f /etc/os-release ]]; then
        return 1
    fi
    # shellcheck disable=SC1091
    . /etc/os-release
    case "${ID:-}" in
        ubuntu | debian) printf '%s' "${ID}" ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# SSH 端口自动识别
# ---------------------------------------------------------------------------
ss_port_listens() {
    local port="$1"
    ss -H -tln 2>/dev/null | awk -v p="${port}" '{
        split($4, a, ":");
        if (a[length(a)] == p) { found=1 }
    } END { exit(found ? 0 : 1) }'
}

detect_ssh_port() {
    local port=""

    # 1) 当前 SSH 会话的服务端端口
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        port="$(awk '{print $4}' <<<"${SSH_CONNECTION}" | tr -dc '0-9')"
        if [[ -n "${port}" ]] && ss_port_listens "${port}"; then
            printf '%s' "${port}"
            return 0
        fi
    fi

    # 2) sshd 有效配置里的 Port (含 systemd socket 激活的情况)
    local sshd_bin=""
    local c
    for c in /usr/sbin/sshd /usr/bin/sshd; do
        if [[ -x "${c}" ]]; then
            sshd_bin="${c}"
            break
        fi
    done
    local cfg_port=""
    if [[ -n "${sshd_bin}" ]]; then
        cfg_port="$("${sshd_bin}" -T 2>/dev/null | awk '/^port /{print $2; exit}' || true)"
    fi
    if [[ -z "${cfg_port}" && -f /etc/ssh/sshd_config ]]; then
        cfg_port="$(awk '$1=="Port"{print $2; exit}' /etc/ssh/sshd_config)"
    fi
    if [[ -n "${cfg_port}" ]] && ss_port_listens "${cfg_port}"; then
        printf '%s' "${cfg_port}"
        return 0
    fi

    # 3) 任何实际监听中的 sshd 进程端口
    local found=""
    found="$(ss -H -tlnp 2>/dev/null | awk '{
        if ($0 ~ /sshd/) {
            split($4, a, ":");
            print a[length(a)];
            exit;
        }
    }')"
    if [[ -n "${found}" ]]; then
        printf '%s' "${found}"
        return 0
    fi

    return 1
}

# ---------------------------------------------------------------------------
# 公网地址与 DNS 校验
# ---------------------------------------------------------------------------
ip_addr_global() {
    local family="$1"
    ip -"${family}" addr show scope global 2>/dev/null | awk '/inet/{sub(/\/.*/,"",$2); print $2}' | grep -vE '^(169\.254\.|fe80:)'
}

get_public_ipv4() {
    local v4=""
    local src
    for src in "https://api.ipify.org" "https://ifconfig.me/ip" "https://icanhazip.com"; do
        v4="$(curl -4 -fsS --max-time 8 "${src}" 2>/dev/null | tr -d '[:space:]' || true)"
        if is_public_ipv4 "${v4}"; then
            break
        fi
        v4=""
    done
    if [[ -z "${v4}" ]]; then
        v4="$(ip_addr_global 4 | grep -vE '^(10\.|127\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|169\.254\.|0\.|100\.(6[4-9]|7[0-9]|8[0-9]|9[0-9]|1[0-1][0-9]|12[0-7])\.)' | head -n1 || true)"
    fi
    printf '%s' "${v4}"
}

is_public_ipv4() {
    local ip="${1:-}"
    [[ "${ip}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS=. a b c d
    read -r a b c d <<<"${ip}"
    if (( a == 10 || a == 127 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) \
          || a == 0 || (a == 100 && b >= 64 && b <= 127) || (a == 169 && b == 254) || a >= 224 )); then
        return 1
    fi
    return 0
}

get_public_ipv6() {
    ip_addr_global 6 | head -n1 || true
}

resolve_domain() {
    local domain="$1" family="$2"
    local out=""
    if cmd_ok dig; then
        out="$(dig +short "${family}" "${domain}" 2>/dev/null | grep -E '[0-9a-fA-F:.]+' || true)"
    else
        case "${family}" in
            A) out="$(getent ahostsv4 "${domain}" 2>/dev/null | awk '{print $1}' | sort -u || true)" ;;
            AAAA) out="$(getent ahostsv6 "${domain}" 2>/dev/null | awk '{print $1}' | sort -u || true)" ;;
        esac
    fi
    printf '%s' "${out}"
    return 0
}

check_dns() {
    local domain="$1"
    local v4 a_records match ip

    v4="$(get_public_ipv4)"
    a_records="$(resolve_domain "${domain}" A)"

    if [[ -z "${a_records}" ]]; then
        err "域名 ${domain} 没有 A 记录，无法继续。"
        return 1
    fi

    match=0
    for ip in ${a_records}; do
        [[ "${ip}" == "${v4}" ]] && match=1
    done

    if [[ "${match}" -ne 1 ]]; then
        err "域名 A 记录 (${a_records}) 没有指向本机 IPv4 (${v4:-未检测到})。"
        err "若域名使用 Cloudflare，请把解析改为「仅 DNS / 灰色云朵」直连 VPS 后再运行。"
        return 1
    fi

    local v6 aaaa_records
    v6="$(get_public_ipv6)"
    aaaa_records="$(resolve_domain "${domain}" AAAA)"
    if [[ -n "${v6}" && -n "${aaaa_records}" ]]; then
        local v6match=0
        for ip in ${aaaa_records}; do
            [[ "${ip}" == "${v6}" ]] && v6match=1
        done
        if [[ "${v6match}" -ne 1 ]]; then
            warn "域名存在 AAAA 记录 (${aaaa_records})，但与本机 IPv6 (${v6}) 不一致。"
        fi
    elif [[ -z "${v6}" && -n "${aaaa_records}" ]]; then
        warn "域名存在 AAAA 记录但本机未检测到公网 IPv6；REALITY 客户端建议优先使用 IPv4。"
    fi

    return 0
}

# ---------------------------------------------------------------------------
# 端口冲突检查
# ---------------------------------------------------------------------------
port_owner() {
    local port="$1"
    if cmd_ok ss; then
        ss -H -tlnp 2>/dev/null | awk -v p="${port}" '{
            split($4, a, ":");
            if (a[length(a)] == p) { sub(/^.*users:\(\(/,""); sub(/\),.*/,""); print; exit }
        }'
    fi
}

check_public_ports() {
    local p owner
    for p in "${PORT_HTTP}" "${PORT_REALITY}" "${PORT_PANEL}"; do
        if is_port_in_use "${p}"; then
            owner="$(port_owner "${p}")"
            err "公网端口 ${p}/tcp 已被占用${owner:+ (占用者: ${owner})}。"
            err "若这是本脚本此前部署并已验证的监听，可复用；否则请先停止占用进程。"
            return 1
        fi
    done
    return 0
}

pick_backend_port() {
    local p="${BACKEND_PORT_PREF}"
    if ! is_port_in_use "${p}"; then
        printf '%s' "${p}"
        return 0
    fi
    for p in $(seq 8443 8999); do
        if ! is_port_in_use "${p}"; then
            printf '%s' "${p}"
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# 状态文件与互斥锁
# ---------------------------------------------------------------------------
state_load() {
    [[ -f "${STATE_FILE}" ]] || return 1
    # shellcheck disable=SC1090
    . "${STATE_FILE}"
    return 0
}

state_save() {
    local prev_umask
    install -d -m 700 "${APP_DIR}"
    prev_umask="$(umask)"
    umask 077
    : > "${STATE_FILE}"
    {
        printf 'DEPLOY_TIME=%q\n' "${DEPLOY_TIME:-$(date '+%F %T')}"
        printf 'DOMAIN=%q\n' "${DOMAIN}"
        printf 'EMAIL=%q\n' "${EMAIL}"
        printf 'SSH_PORT=%q\n' "${SSH_PORT}"
        printf 'BACKEND_PORT=%q\n' "${BACKEND_PORT}"
        printf 'THEME=%q\n' "${THEME}"
        printf 'THEME_VERSION=%q\n' "${THEME_VERSION:-1}"
        printf 'XUI_RELEASE=%q\n' "${XUI_RELEASE}"
        printf 'PANEL_PORT=%q\n' "${PORT_PANEL}"
        printf 'WEB_BASE_PATH=%q\n' "${WEB_BASE_PATH}"
        printf 'PANEL_USER=%q\n' "${PANEL_USER:-}"
        printf 'PANEL_PASS=%q\n' "${PANEL_PASS:-}"
        printf 'XUI_TOKEN=%q\n' "${XUI_TOKEN:-}"
        printf 'INBOUND_ID=%q\n' "${INBOUND_ID:-}"
        printf 'CLIENT_EMAIL=%q\n' "${CLIENT_EMAIL:-}"
        printf 'REALITY_PUB=%q\n' "${REALITY_PUB:-}"
        printf 'REALITY_SID=%q\n' "${REALITY_SID:-}"
        printf 'CLIENT_UUID=%q\n' "${CLIENT_UUID:-}"
        printf 'UFW_ADDED_PORTS=%q\n' "${UFW_ADDED_PORTS:-}"
        printf 'SITE_PRESERVED=%q\n' "${SITE_PRESERVED:-0}"
    } >> "${STATE_FILE}"
    chmod 600 "${STATE_FILE}"
    chown root:root "${STATE_FILE}" 2>/dev/null || true
    umask "${prev_umask}"
}

acquire_lock() {
    install -d "$(dirname "${LOCK_FILE}")"
    exec 9>"${LOCK_FILE}"
    if cmd_ok flock; then
        flock -n 9 || die "已有另一个 reality.sh 实例正在运行 (互斥锁被占用)。"
    else
        warn "未找到 flock，使用目录锁作为后备。"
        if ! mkdir "${LOCK_FILE}.d" 2>/dev/null; then
            die "已有另一个 reality.sh 实例正在运行。"
        fi
    fi
}

release_lock() {
    if cmd_ok flock; then
        flock -u 9 2>/dev/null || true
    else
        rmdir "${LOCK_FILE}.d" 2>/dev/null || true
    fi
    exec 9>&- 2>/dev/null || true
}

# ---------------------------------------------------------------------------
# 防火墙 (UFW)
# ---------------------------------------------------------------------------
ufw_active() {
    cmd_ok ufw && ufw status 2>/dev/null | grep -qiE '^Status: active'
}

ufw_allow() {
    local rule="$1"
    if ufw status 2>/dev/null | grep -qE "^${rule}[[:space:]]+(ALLOW|LIMIT)"; then
        info "UFW 规则已存在: ${rule}"
        return 0
    fi
    ufw allow "${rule}" >/dev/null
    log "UFW allow ${rule}"
}

ufw_allow_tracked() {
    local rule="$1"
    if ufw status 2>/dev/null | grep -qE "^${rule}[[:space:]]+(ALLOW|LIMIT)"; then
        info "UFW 规则已存在: ${rule}"
        return 0
    fi
    ufw allow "${rule}" >/dev/null
    UFW_ADDED_PORTS="${UFW_ADDED_PORTS:+${UFW_ADDED_PORTS} }${rule}"
    log "UFW allow (tracked) ${rule}"
}

ufw_write_restore_script() {
    cat > "${UFW_RESTORE_SCRIPT}" <<'RESTORE_EOF'
#!/usr/bin/env bash
set -u
FLAG="/etc/reality-deploy/ufw-rollback-cancelled"
if [[ -f "${FLAG}" ]]; then
    logger -t reality-deploy "UFW rollback cancelled by flag."
    exit 0
fi
# 本回滚仅在 UFW 原先未启用时安排, 因此恢复 = 关闭防火墙以恢复 SSH 访问
logger -t reality-deploy "UFW rollback timer fired; disabling firewall to restore SSH access."
ufw --force disable >/dev/null 2>&1 || true
RESTORE_EOF
    chmod 700 "${UFW_RESTORE_SCRIPT}"
}

schedule_ufw_rollback() {
    install -d -m 700 "${BACKUP_DIR}"
    install -d -m 700 "${APP_DIR}"
    cp -a /etc/ufw/user.rules "${BACKUP_DIR}/user.rules.before" 2>/dev/null || true
    cp -a /etc/ufw/user6.rules "${BACKUP_DIR}/user6.rules.before" 2>/dev/null || true
    ufw_write_restore_script
    rm -f "${UFW_CANCEL_FLAG}"
    if cmd_ok systemd-run; then
        systemd-run --on-active=10m --unit=reality-ufw-rollback --quiet "${UFW_RESTORE_SCRIPT}" >/dev/null 2>&1 || \
            systemd-run --on-active=10m --quiet "${UFW_RESTORE_SCRIPT}" >/dev/null 2>&1 || true
    else
        (sleep 600 && "${UFW_RESTORE_SCRIPT}") >/dev/null 2>&1 &
    fi
    info "已安排 10 分钟后的防火墙自动回滚，防止 SSH 被误锁。"
}

cancel_ufw_rollback() {
    install -d -m 700 "${APP_DIR}"
    touch "${UFW_CANCEL_FLAG}"
    systemctl stop reality-ufw-rollback.timer 2>/dev/null || true
    systemctl stop reality-ufw-rollback.service 2>/dev/null || true
    ok "已取消防火墙回滚定时器。"
}

firewall_setup() {
    local ssh_port="$1"
    local was_active="no"
    if ufw_active; then
        was_active="yes"
    fi

    if ! cmd_ok ufw; then
        export DEBIAN_FRONTEND=noninteractive
        wait_apt_lock || die "等待 APT 锁释放超时。"
        apt-get -o DPkg::Lock::Timeout=180 update -y >/dev/null
        apt-get -o DPkg::Lock::Timeout=180 install -y -q ufw >/dev/null || die "安装 ufw 失败。"
    fi

    # 已有规则先保存, 避免破坏既有服务
    install -d -m 700 "${BACKUP_DIR}"
    cp -a /etc/ufw/user.rules "${BACKUP_DIR}/user.rules.before" 2>/dev/null || true
    cp -a /etc/ufw/user6.rules "${BACKUP_DIR}/user6.rules.before" 2>/dev/null || true

    if [[ "${was_active}" == "no" ]]; then
        schedule_ufw_rollback
    fi

    # 1) 先放行 SSH, 再应用默认拒绝策略
    ufw allow "${ssh_port}/tcp" >/dev/null
    log "UFW allow ssh ${ssh_port}/tcp"

    # 2) 公网 80 (HTTP-01 验证), 443 与 7777 在对应服务就绪后再开放
    ufw_allow_tracked "${PORT_HTTP}/tcp"

    if [[ "${was_active}" == "no" ]]; then
        ufw --force enable >/dev/null 2>&1 || true
        ufw default deny incoming >/dev/null 2>&1 || true
        ufw default allow outgoing >/dev/null 2>&1 || true
    fi

    if ! ufw status 2>/dev/null | grep -qE "^${ssh_port}/tcp[[:space:]]+ALLOW"; then
        err "无法确认 UFW 已放行 SSH 端口 ${ssh_port}/tcp，保留回滚定时器。"
        return 1
    fi

    cancel_ufw_rollback
    ok "UFW 已启用：SSH(${ssh_port}) 与 80 已放行，其余入站默认拒绝。"
    ok "若当前是唯一 SSH 会话，请先新开一个 SSH 会话验证可登录；也可随时运行:"
    ok "  touch ${UFW_CANCEL_FLAG}"
    return 0
}

# ---------------------------------------------------------------------------
# Nginx 与 Certbot
# ---------------------------------------------------------------------------
install_nginx() {
    export DEBIAN_FRONTEND=noninteractive
    wait_apt_lock || die "等待 APT 锁释放超时。"
    apt-get -o DPkg::Lock::Timeout=180 update -y >/dev/null
    apt-get -o DPkg::Lock::Timeout=180 install -y -q nginx >/dev/null || die "安装 Nginx 失败。"
    rm -f /etc/nginx/sites-enabled/default
    systemctl enable nginx >/dev/null 2>&1 || true
}

install_certbot() {
    export DEBIAN_FRONTEND=noninteractive
    wait_apt_lock || die "等待 APT 锁释放超时。"
    apt-get -o DPkg::Lock::Timeout=180 install -y -q certbot >/dev/null || die "安装 Certbot 失败。"
}

write_nginx_http_conf() {
    local domain="$1" webroot="$2"
    cat > "${NGINX_CONF}" <<NGINX_HTTP
# reality.sh — HTTP-01 验证与跳转
server {
    listen ${PORT_HTTP} default_server;
    listen [::]:${PORT_HTTP} default_server;
    server_name ${domain};
    root ${webroot};

    location /.well-known/acme-challenge/ {
        try_files \$uri =404;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}
NGINX_HTTP
}

write_nginx_https_conf() {
    local domain="$1" backend_port="$2" site_dir="$3"
    local cert="/etc/letsencrypt/live/${domain}/fullchain.pem"
    local key="/etc/letsencrypt/live/${domain}/privkey.pem"
    cat >> "${NGINX_CONF}" <<NGINX_HTTPS

# reality.sh — 本机 HTTPS 后端 (REALITY 回落目标)
server {
    listen 127.0.0.1:${backend_port} ssl;
    server_name ${domain};
    root ${site_dir};
    index index.html;

    ssl_certificate ${cert};
    ssl_certificate_key ${key};
    ssl_protocols TLSv1.2 TLSv1.3;

    location / {
        try_files \$uri \$uri/ =404;
    }
}
NGINX_HTTPS
}

enable_nginx_conf() {
    ln -sf "${NGINX_CONF}" "${NGINX_ENABLED}"
    nginx -t >/dev/null 2>&1 || { nginx -t; die "Nginx 配置校验失败。"; }
    systemctl reload nginx >/dev/null 2>&1 || systemctl restart nginx >/dev/null 2>&1
}

issue_cert() {
    local domain="$1" email="$2" webroot="$3"
    local args=(
        certonly --webroot
        -w "${webroot}"
        -d "${domain}"
        --email "${email}"
        --agree-tos
        --non-interactive
        --keep-until-expiring
        --preferred-challenges http
    )
    certbot "${args[@]}" >/dev/null || {
        err "证书签发失败。请确认 80 端口可被 Let's Encrypt 访问。"
        certbot "${args[@]}"
        return 1
    }
    [[ -f "/etc/letsencrypt/live/${domain}/fullchain.pem" ]] || {
        err "未找到已签发的证书文件。"
        return 1
    }
}

verify_http_challenge() {
    local domain="$1"
    local code
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 15 "http://${domain}/.well-known/acme-challenge/" 2>/dev/null || true)"
    case "${code}" in
        200 | 301 | 403 | 404) return 0 ;;
        *) err "无法通过 HTTP 访问 ${domain}/.well-known/acme-challenge/ (状态码: ${code:-无响应})。"; return 1 ;;
    esac
}

fix_cert_perms() {
    local domain="$1"
    chmod 600 "/etc/letsencrypt/live/${domain}/privkey.pem" 2>/dev/null || true
    chown root:root "/etc/letsencrypt/live/${domain}/privkey.pem" 2>/dev/null || true
}

write_deploy_hook() {
    local domain="$1"
    install -d -m 700 /etc/letsencrypt/renewal-hooks/deploy
    cat > "${DEPLOY_HOOK}" <<DEPLOY_EOF
#!/usr/bin/env bash
set -Eeuo pipefail
DOMAIN="${domain}"
CERT="/etc/letsencrypt/live/\${DOMAIN}/fullchain.pem"
KEY="/etc/letsencrypt/live/\${DOMAIN}/privkey.pem"

chmod 600 "\${KEY}" 2>/dev/null || true
nginx -t && systemctl reload nginx

if [[ -x "${XUI_BIN}" ]]; then
    "${XUI_BIN}" cert -webCert "\${CERT}" -webCertKey "\${KEY}" >/dev/null 2>&1 || true
    # 面板与 Xray 同进程, 重启会短暂中断已有节点连接 (通常数秒内重连)
    systemctl restart x-ui >/dev/null 2>&1 || true
    logger -t reality-deploy "续期完成: 已重载 Nginx 并重启 3x-ui 加载新证书。"
fi
DEPLOY_EOF
    chmod 700 "${DEPLOY_HOOK}"
}

# ---------------------------------------------------------------------------
# 静态站主题 (离线生成, 移动端适配)
# ---------------------------------------------------------------------------
render_theme_kitchen() {
    local out="$1"
    cat > "${out}" <<'KITCHEN_HTML'
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>厨房换算工具</title>
<style>
:root{--ink:#2f2a25;--muted:#7a6f63;--bg:#faf6ef;--card:#fff;--accent:#c96f2d;--line:#eadfd2}
*{box-sizing:border-box}
body{margin:0;font-family:system-ui,-apple-system,"Segoe UI",Roboto,"PingFang SC","Microsoft YaHei",sans-serif;color:var(--ink);background:var(--bg);line-height:1.7}
header{padding:1rem 1.25rem;border-bottom:1px solid var(--line);background:var(--card)}
nav{max-width:920px;margin:0 auto;display:flex;flex-wrap:wrap;gap:1rem;align-items:center}
.brand{font-weight:700;font-size:1.1rem;color:var(--accent)}
nav a{color:var(--muted);text-decoration:none}
nav a:hover{color:var(--ink)}
main{max-width:920px;margin:0 auto;padding:2rem 1.25rem 4rem}
h1{font-size:2rem;margin:.25rem 0 .5rem}
.lead{color:var(--muted);max-width:60ch}
.card{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:1.5rem;margin:1.5rem 0}
.grid{display:grid;grid-template-columns:1fr;gap:1rem}
@media(min-width:640px){.grid{grid-template-columns:1fr 1fr 1fr}}
label{display:block;font-size:.9rem;color:var(--muted);margin-bottom:.35rem}
input,select{width:100%;padding:.7rem .8rem;border:1px solid var(--line);border-radius:9px;font-size:1rem;background:#fff}
.result{margin-top:1.25rem;padding:1rem;border-radius:10px;background:#fff7ef;font-weight:600}
.hint{color:var(--muted);font-size:.9rem}
footer{max-width:920px;margin:0 auto;padding:1rem 1.25rem 2rem;color:var(--muted);font-size:.85rem}
</style>
</head>
<body>
<header><nav><span class="brand">厨房换算</span><a href="#tool">单位换算</a><a href="#explain">换算说明</a></nav></header>
<main>
<h1>厨房单位换算工具</h1>
<p class="lead">把食谱里的克、千克、毫升、升快速换算成你手边量杯能读的数值。所有换算均使用同量纲转换，不跨密度换算。</p>
<section class="card" id="tool">
<h2>快速换算</h2>
<div class="grid">
<div><label for="v">数值</label><input id="v" type="number" step="any" value="500" inputmode="decimal"></div>
<div><label for="kind">量纲</label><select id="kind"><option value="mass">质量 克 ↔ 千克</option><option value="volume">容积 毫升 ↔ 升</option></select></div>
<div><label for="dir">方向</label><select id="dir"><option value="down">大单位 → 小单位</option><option value="up">小单位 → 大单位</option></select></div>
</div>
<div class="result" id="out">500 克 = 0.5 千克</div>
</section>
<section class="card" id="explain">
<h2>换算说明</h2>
<p>质量换算固定比例：1 千克 = 1000 克。容积换算固定比例：1 升 = 1000 毫升。</p>
<p class="hint">提示：克与毫升不是同一量纲，本工具不做「面粉 1 克 = 多少毫升」这类需要密度的换算。</p>
</section>
</main>
<footer>厨房换算工具 · 数据仅供参考，烘焙请以实际称量器具为准。</footer>
<script>
(function(){
var v=document.getElementById("v"),kind=document.getElementById("kind"),dir=document.getElementById("dir"),out=document.getElementById("out");
function run(){
var n=parseFloat(v.value);if(!isFinite(n)){out.textContent="请输入有效数值";return;}
var k=kind.value,d=dir.value;var a,b,sa,sb;
if(k==="mass"){a="克";b="千克";if(d==="down"){sa=n*1000+" 克";sb=(n/1000)+" 千克";}else{sa=n+" 克";sb=(n/1000)+" 千克";}}
else{a="毫升";b="升";if(d==="down"){sa=n*1000+" 毫升";sb=(n/1000)+" 升";}else{sa=n+" 毫升";sb=(n/1000)+" 升";}}
out.textContent=n+" "+(k==="mass"?"克":"毫升")+" = "+sb+" "+(k==="mass"?"千克":"升")+" = "+sa;
}
[v,kind,dir].forEach(function(el){el.addEventListener("input",run)});
run();
})();
</script>
</body>
</html>
KITCHEN_HTML
}

render_theme_desk() {
    local out="$1"
    cat > "${out}" <<'DESK_HTML'
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>桌面整理手册</title>
<style>
:root{--ink:#23303b;--muted:#5b6b78;--bg:#f2f6f8;--card:#fff;--accent:#2f6f8f;--line:#d8e3e9}
*{box-sizing:border-box}
body{margin:0;font-family:system-ui,-apple-system,"Segoe UI",Roboto,"PingFang SC","Microsoft YaHei",sans-serif;color:var(--ink);background:var(--bg);line-height:1.75}
header{padding:1rem 1.25rem;border-bottom:1px solid var(--line);background:var(--card)}
nav{max-width:920px;margin:0 auto;display:flex;flex-wrap:wrap;gap:1rem;align-items:center}
.brand{font-weight:700;font-size:1.1rem;color:var(--accent)}
nav a{color:var(--muted);text-decoration:none}
nav a:hover{color:var(--ink)}
main{max-width:920px;margin:0 auto;padding:2rem 1.25rem 4rem}
h1{font-size:2rem;margin:.25rem 0 .5rem}
.lead{color:var(--muted);max-width:62ch}
article{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:1.5rem;margin:1.5rem 0}
h2{margin-top:0;color:var(--accent)}
ul{padding-left:1.25rem}
li{margin:.4rem 0}
footer{max-width:920px;margin:0 auto;padding:1rem 1.25rem 2rem;color:var(--muted);font-size:.85rem}
</style>
</head>
<body>
<header><nav><span class="brand">桌面整理手册</span><a href="#cable">理线</a><a href="#file">归档</a><a href="#storage">收纳清单</a></nav></header>
<main>
<h1>桌面整理手册</h1>
<p class="lead">用三步把工作桌面从杂乱恢复清爽：先处理线材，再建立文件归档，最后用收纳清单固定日常秩序。</p>
<article id="cable">
<h2>一、理线</h2>
<p>先断电，再按「来源—走向—终点」给每条线贴标签，避免拔错。常用线固定在桌边，备用线单独收纳。</p>
<ul><li>只保留每天会用的线，其余收进收纳盒。</li><li>用理线带或魔术贴把同方向线缆束成一束。</li><li>电源线与数据线分开走，避免信号干扰。</li></ul>
</article>
<article id="file">
<h2>二、文件归档</h2>
<p>文件只分「进行中」和「已完成」两类，桌面不堆放已完成文件。每周五花十分钟清理一次。</p>
<ul><li>进行中的项目用独立文件夹，标明截止日期。</li><li>已完成文件按年—月归档到柜子或网盘。</li><li>纸质文件扫描后及时碎掉不必要的副本。</li></ul>
</article>
<article id="storage">
<h2>三、收纳清单</h2>
<p>桌面只留当天需要的物品，其余回到固定位置。以下清单可作为每周自查。</p>
<ul><li>台面：显示器、键盘、鼠标、一杯水。</li><li>抽屉一：常用文具与便签。</li><li>抽屉二：线材、充电器与转接头。</li><li>柜子：归档文件、备用耗材。</li></ul>
</article>
</main>
<footer>桌面整理手册 · 保持简单，物归原位。</footer>
</body>
</html>
DESK_HTML
}

render_theme_reading() {
    local out="$1"
    cat > "${out}" <<'READING_HTML'
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>读书笔记站</title>
<style>
:root{--ink:#2b2530;--muted:#6f6676;--bg:#f7f4f8;--card:#fff;--accent:#7a4d8a;--line:#e5ddea}
*{box-sizing:border-box}
body{margin:0;font-family:system-ui,-apple-system,"Segoe UI",Roboto,"PingFang SC","Microsoft YaHei",sans-serif;color:var(--ink);background:var(--bg);line-height:1.75}
header{padding:1rem 1.25rem;border-bottom:1px solid var(--line);background:var(--card)}
nav{max-width:920px;margin:0 auto;display:flex;flex-wrap:wrap;gap:1rem;align-items:center}
.brand{font-weight:700;font-size:1.1rem;color:var(--accent)}
nav a{color:var(--muted);text-decoration:none}
nav a:hover{color:var(--ink)}
main{max-width:920px;margin:0 auto;padding:2rem 1.25rem 4rem}
h1{font-size:2rem;margin:.25rem 0 .5rem}
.lead{color:var(--muted);max-width:62ch}
article{background:var(--card);border:1px solid var(--line);border-radius:14px;padding:1.5rem;margin:1.5rem 0}
h2{margin-top:0;color:var(--accent)}
table{width:100%;border-collapse:collapse;margin-top:1rem}
th,td{border:1px solid var(--line);padding:.6rem .75rem;text-align:left;font-size:.95rem}
th{background:#f1eaf4}
footer{max-width:920px;margin:0 auto;padding:1rem 1.25rem 2rem;color:var(--muted);font-size:.85rem}
</style>
</head>
<body>
<header><nav><span class="brand">读书笔记站</span><a href="#record">阅读记录</a><a href="#excerpt">摘录方法</a><a href="#review">复盘提纲</a></nav></header>
<main>
<h1>读书笔记站</h1>
<p class="lead">把读过的书记下来：一份记录表、一套摘录方法、一个复盘提纲，让每本书都留下可复用的内容。</p>
<article id="record">
<h2>阅读记录表</h2>
<table>
<thead><tr><th>书名</th><th>作者</th><th>读完日期</th><th>一句话评价</th></tr></thead>
<tbody><tr><td>示例：如何阅读一本书</td><td>—</td><td>—</td><td>—</td></tr></tbody>
</table>
</article>
<article id="excerpt">
<h2>摘录方法</h2>
<p>摘录不是抄写，而是把原文压缩成「观点 + 例子 + 反例」。每段摘录都标注页码，方便日后回溯。</p>
<ul><li>用自己的话转述核心观点。</li><li>保留一个能证明观点的原文例子。</li><li>写一句「这和我的什么经验有关」。</li></ul>
</article>
<article id="review">
<h2>复盘提纲</h2>
<p>读完一本书后，用四个问题做复盘：</p>
<ul><li>这本书要解决什么问题？</li><li>作者最重要的三个观点是什么？</li><li>我不同意或存疑的地方？</li><li>下一步我要改变的一个行动？</li></ul>
</article>
</main>
<footer>读书笔记站 · 记录，是为了更好地使用一本书。</footer>
</body>
</html>
READING_HTML
}

pick_theme() {
    local domain="$1"
    local requested="${REALITY_THEME:-}"
    if [[ -n "${requested}" ]]; then
        case "${requested}" in
            kitchen | desk | reading) printf '%s' "${requested}"; return 0 ;;
            *) err "未知主题: ${requested} (可选 kitchen|desk|reading)"; return 1 ;;
        esac
    fi
    local h
    h="$(printf '%s' "${domain}" | cksum | awk '{print $1}')"
    case $(( h % 3 )) in
        0) printf 'kitchen' ;;
        1) printf 'desk' ;;
        2) printf 'reading' ;;
    esac
}

render_theme() {
    local theme="$1" out="$2"
    case "${theme}" in
        kitchen) render_theme_kitchen "${out}" ;;
        desk) render_theme_desk "${out}" ;;
        reading) render_theme_reading "${out}" ;;
        *) return 1 ;;
    esac
}

deploy_theme() {
    local theme="$1" domain="$2"
    install -d -m 755 "${SITE_DIR}"
    render_theme "${theme}" "${SITE_DIR}/index.html" || die "生成主题 ${theme} 失败。"
    ok "已生成静态站主题: ${theme} (域名 ${domain})"
}

# ---------------------------------------------------------------------------
# JSON 辅助 (使用系统 python3)
# ---------------------------------------------------------------------------
ensure_python3() {
    cmd_ok python3 || {
        export DEBIAN_FRONTEND=noninteractive
        wait_apt_lock || die "等待 APT 锁释放超时。"
        apt-get -o DPkg::Lock::Timeout=180 install -y -q python3 >/dev/null || die "安装 python3 失败。"
    }
}

json_get() {
    # 用法: json_get '<json>' 'obj.0.id'  (点号路径, 数组用下标)
    local json="$1" path="$2"
    python3 - "$json" "$path" <<'PY'
import sys, json
d = json.loads(sys.argv[1])
p = sys.argv[2]
for part in p.split('.'):
    if isinstance(d, list):
        if not part.isdigit():
            print('')
            sys.exit(0)
        i = int(part)
        if i >= len(d):
            print('')
            sys.exit(0)
        d = d[i]
    else:
        if not isinstance(d, dict) or part not in d:
            print('')
            sys.exit(0)
        d = d[part]
if isinstance(d, bool):
    print('true' if d else 'false')
elif d is None:
    print('')
elif isinstance(d, str):
    print(d)
else:
    print(json.dumps(d, ensure_ascii=False))
PY
}

# ---------------------------------------------------------------------------
# 3x-ui 安装与面板配置
# ---------------------------------------------------------------------------
install_xui() {
    local tmp script
    tmp="$(mktemp -d)"
    script="${tmp}/install.sh"
    info "下载 3x-ui ${XUI_RELEASE} 官方安装脚本..."
    curl -fSL --retry 5 --retry-delay 3 --connect-timeout 15 --max-time 180 \
        -o "${script}" "${XUI_INSTALL_RAW}" || {
        rm -rf "${tmp}"
        die "下载 3x-ui 安装脚本失败 (${XUI_INSTALL_RAW})。"
    }
    chmod +x "${script}"

    info "安装 3x-ui (固定版本 ${XUI_RELEASE})..."
    wait_apt_lock || die "等待 APT 锁释放超时。"
    XUI_NONINTERACTIVE=1 \
    XUI_PANEL_PORT="${PORT_PANEL}" \
    XUI_USERNAME="${PANEL_USER}" \
    XUI_PASSWORD="${PANEL_PASS}" \
    XUI_WEB_BASE_PATH="${WEB_BASE_PATH#/}" \
    XUI_SSL_MODE="none" \
    XUI_ENABLE_FAIL2BAN="false" \
    bash "${script}" "${XUI_RELEASE}" </dev/null || {
        rm -rf "${tmp}"
        err "3x-ui 安装失败，请查看上方输出。"
        return 1
    }
    rm -rf "${tmp}"
    systemctl enable x-ui >/dev/null 2>&1 || true
    ok "3x-ui 已安装。"
}

xui_set_admin() {
    "${XUI_BIN}" setting \
        -username "${PANEL_USER}" \
        -password "${PANEL_PASS}" \
        -port "${PORT_PANEL}" \
        -webBasePath "${WEB_BASE_PATH#/}" >/dev/null 2>&1 || {
        err "配置 3x-ui 管理员凭据失败。"
        return 1
    }
}

xui_set_cert() {
    local cert="/etc/letsencrypt/live/${DOMAIN}/fullchain.pem"
    local key="/etc/letsencrypt/live/${DOMAIN}/privkey.pem"
    "${XUI_BIN}" cert -webCert "${cert}" -webCertKey "${key}" >/dev/null 2>&1 || {
        err "配置 3x-ui 面板 HTTPS 证书失败。"
        return 1
    }
}

xui_get_token() {
    "${XUI_BIN}" setting -getApiToken true 2>/dev/null | awk '/apiToken:/{print $2}' | tr -d '[:space:]' || true
}

panel_base_url() {
    local base="${WEB_BASE_PATH%/}"
    printf 'https://127.0.0.1:%s%s' "${PORT_PANEL}" "${base}"
}

wait_xui_ready() {
    local i code
    for i in $(seq 1 90); do
        code="$(curl -sS -k -o /dev/null -w '%{http_code}' --max-time 3 "$(panel_base_url)/" 2>/dev/null || true)"
        if [[ "${code}" =~ ^[0-9]{3}$ && "${code}" != "000" ]]; then
            return 0
        fi
        sleep 1
    done
    return 1
}

xui_api() {
    local method="$1" path="$2" data="${3:-}"
    local url="$(panel_base_url)/panel/api/${path}"
    local args=(-sS --max-time 30 -k -X "${method}" -H "Content-Type: application/json")
    if [[ -n "${data}" ]]; then
        args+=(-d "${data}")
    fi
    if [[ -n "${XUI_TOKEN:-}" ]]; then
        args+=(-H "Authorization: Bearer ${XUI_TOKEN}")
    else
        args+=(-b "${XUI_COOKIE_JAR}" -H "X-CSRF-Token: ${XUI_CSRF:-}")
    fi
    curl "${args[@]}" "${url}" 2>/dev/null
}

xui_ensure_auth() {
    XUI_TOKEN="$(xui_get_token)"
    if [[ -n "${XUI_TOKEN}" ]]; then
        if xui_api GET "inbounds/list" | grep -q '"success":true'; then
            return 0
        fi
    fi

    warn "API Token 校验未通过，回退到登录会话方式。"
    XUI_TOKEN=""
    XUI_COOKIE_JAR="$(mktemp)"
    XUI_CSRF=""

    local base="$(panel_base_url)"
    curl -sS -k -c "${XUI_COOKIE_JAR}" "${base}/" -o /dev/null
    local csrf_resp login_resp
    csrf_resp="$(curl -sS -k -b "${XUI_COOKIE_JAR}" -c "${XUI_COOKIE_JAR}" \
        -H "X-Requested-With: XMLHttpRequest" "${base}/csrf-token" 2>/dev/null || true)"
    XUI_CSRF="$(json_get "${csrf_resp}" obj 2>/dev/null || true)"

    login_resp="$(curl -sS -k -b "${XUI_COOKIE_JAR}" -c "${XUI_COOKIE_JAR}" \
        -X POST -H "Content-Type: application/json" -H "X-CSRF-Token: ${XUI_CSRF}" \
        -d "{\"username\":\"${PANEL_USER}\",\"password\":\"${PANEL_PASS}\"}" \
        "${base}/login" 2>/dev/null)"
    if ! grep -q '"success":true' <<<"${login_resp}"; then
        err "3x-ui 登录失败: ${login_resp}"
        return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# REALITY 入站创建
# ---------------------------------------------------------------------------
xui_new_x25519() {
    local resp
    resp="$(xui_api GET "server/getNewX25519Cert")"
    REALITY_PRIV="$(json_get "${resp}" obj.privateKey)"
    REALITY_PUB="$(json_get "${resp}" obj.publicKey)"
    if [[ -z "${REALITY_PRIV}" || -z "${REALITY_PUB}" ]]; then
        err "生成 REALITY 密钥失败: ${resp}"
        return 1
    fi
}

build_reality_payload() {
    local out="$1" domain="$2" backend="$3" priv="$4" pub="$5" sid="$6" uuid="$7" email="$8"
    python3 - "$out" "$domain" "$backend" "$priv" "$pub" "$sid" "$uuid" "$email" <<'PY'
import sys, json
out, domain, backend, priv, pub, sid, uuid, email = sys.argv[1:]
payload = {
    "enable": True,
    "remark": "reality-%s-443" % domain,
    "listen": "",
    "port": 443,
    "protocol": "vless",
    "expiryTime": 0,
    "total": 0,
    "settings": {
        "clients": [
            {
                "id": uuid,
                "email": email,
                "flow": "xtls-rprx-vision",
                "limitIp": 0,
                "totalGB": 0,
                "expiryTime": 0,
                "enable": True,
            }
        ],
        "decryption": "none",
        "fallbacks": [],
    },
    "streamSettings": {
        "network": "tcp",
        "tcpSettings": {"acceptProxyProtocol": False, "header": {"type": "none"}},
        "security": "reality",
        "realitySettings": {
            "show": False,
            "xver": 0,
            "target": "127.0.0.1:%s" % backend,
            "serverNames": [domain],
            "privateKey": priv,
            "shortIds": [sid],
            "minClientVer": "",
            "maxClientVer": "",
            "maxTimeDiff": 0,
            "mldsa65Seed": "",
            "settings": {
                "publicKey": pub,
                "fingerprint": "chrome",
                "serverName": "",
                "spiderX": "/",
                "mldsa65Verify": "",
            },
        },
    },
    "sniffing": {
        "enabled": True,
        "destOverride": ["http", "tls"],
        "metadataOnly": False,
        "routeOnly": False,
    },
}
open(out, "w").write(json.dumps(payload))
PY
}

inbound_find_id() {
    local remark="$1"
    xui_api GET "inbounds/list" | python3 -c '
import sys, json
remark = sys.argv[1]
d = json.load(sys.stdin)
for ib in (d.get("obj") or []):
    if ib.get("remark") == remark and ib.get("port") == 443:
        print(ib.get("id") or "")
        break
' "${remark}"
}

inbound_client_uuid() {
    local id="$1"
    xui_api GET "inbounds/get/${id}" | python3 -c '
import sys, json
d = json.load(sys.stdin)
obj = d.get("obj") or {}
clients = (obj.get("settings") or {}).get("clients") or []
if clients:
    print(clients[0].get("id") or "")
'
}

create_reality_inbound() {
    local remark="reality-${DOMAIN}-443"
    local payload_file
    payload_file="$(mktemp)"
    build_reality_payload "${payload_file}" "${DOMAIN}" "${BACKEND_PORT}" \
        "${REALITY_PRIV}" "${REALITY_PUB}" "${REALITY_SID}" "${CLIENT_UUID}" "${CLIENT_EMAIL}"

    local resp
    resp="$(xui_api POST "inbounds/add" "$(cat "${payload_file}")")"
    rm -f "${payload_file}"

    if ! grep -q '"success":true' <<<"${resp}"; then
        err "创建 REALITY 入站失败: ${resp}"
        return 1
    fi

    INBOUND_ID="$(inbound_find_id "${remark}")"
    if [[ -z "${INBOUND_ID}" ]]; then
        err "入站已创建但未能在列表中定位 (remark=${remark})。"
        return 1
    fi

    # 面板可能重新生成 UUID, 以读回值为准
    local real_uuid
    real_uuid="$(inbound_client_uuid "${INBOUND_ID}")"
    if [[ -n "${real_uuid}" ]]; then
        CLIENT_UUID="${real_uuid}"
    fi
    ok "已创建 VLESS + TCP + REALITY 入站 (id=${INBOUND_ID})。"
}

# ---------------------------------------------------------------------------
# 安装主流程
# ---------------------------------------------------------------------------
install_base() {
    export DEBIAN_FRONTEND=noninteractive
    wait_apt_lock || die "等待 APT 锁释放超时。"
    apt-get -o DPkg::Lock::Timeout=180 update -y >/dev/null
    apt-get -o DPkg::Lock::Timeout=180 install -y -q curl ca-certificates openssl python3 dnsutils psmisc ufw >/dev/null || \
        die "基础依赖安装失败。"
}

read_inputs() {
    if state_load; then
        DOMAIN="${DOMAIN:-}"
        EMAIL="${EMAIL:-}"
    fi

    if [[ -n "${REALITY_DOMAIN:-}" ]]; then
        DOMAIN="$(normalize_domain "${REALITY_DOMAIN}")"
    else
        if [[ -z "${DOMAIN:-}" ]]; then
            printf '请输入网站域名 (例如 api.example.com): '
            IFS= read -r DOMAIN || die "无法读取输入，请设置环境变量 REALITY_DOMAIN。"
        fi
        DOMAIN="$(normalize_domain "${DOMAIN}")"
    fi
    is_valid_domain "${DOMAIN}" || die "域名格式无效: ${DOMAIN}"

    if [[ -n "${REALITY_EMAIL:-}" ]]; then
        EMAIL="${REALITY_EMAIL}"
    else
        if [[ -z "${EMAIL:-}" ]]; then
            printf '请输入 ACME 联系邮箱: '
            IFS= read -r EMAIL || die "无法读取输入，请设置环境变量 REALITY_EMAIL。"
        fi
    fi
    is_valid_email "${EMAIL}" || die "邮箱格式无效: ${EMAIL}"
}

build_vless_link() {
    NODE_LINK="vless://${CLIENT_UUID}@${DOMAIN}:${PORT_REALITY}?type=tcp&security=reality&encryption=none&flow=xtls-rprx-vision&sni=${DOMAIN}&fp=chrome&pbk=${REALITY_PUB}&sid=${REALITY_SID}&spx=%2F#${CLIENT_EMAIL}"
}

save_result() {
    install -d -m 700 "${APP_DIR}"
    local prev_umask
    prev_umask="$(umask)"
    umask 077
    {
        printf '部署时间=%s\n' "$(date '+%F %T')"
        printf '域名=%s\n' "${DOMAIN}"
        printf '网站地址=https://%s\n' "${DOMAIN}"
        printf '面板地址=https://%s:%s%s\n' "${DOMAIN}" "${PORT_PANEL}" "${WEB_BASE_PATH}"
        printf '面板用户名=%s\n' "${PANEL_USER}"
        printf '面板密码=%s\n' "${PANEL_PASS}"
        printf 'API_TOKEN=%s\n' "${XUI_TOKEN:-}"
        printf '节点链接=%s\n' "${NODE_LINK}"
        printf 'REALITY_PUB=%s\n' "${REALITY_PUB}"
        printf 'REALITY_SID=%s\n' "${REALITY_SID}"
        printf '客户端UUID=%s\n' "${CLIENT_UUID}"
        printf '入站ID=%s\n' "${INBOUND_ID}"
    } > "${RESULT_FILE}"
    chmod 600 "${RESULT_FILE}"
    chown root:root "${RESULT_FILE}" 2>/dev/null || true
    umask "${prev_umask}"
}

print_summary() {
    echo ""
    echo "=============================================="
    echo "  安装完成"
    echo "=============================================="
    echo "  网站地址:  https://${DOMAIN}"
    echo "  面板地址:  https://${DOMAIN}:${PORT_PANEL}${WEB_BASE_PATH}"
    echo "  面板用户:  ${PANEL_USER}"
    echo "  节点链接:  ${NODE_LINK}"
    echo ""
    echo "  凭据文件 (仅 root 可读): ${RESULT_FILE}"
    echo "=============================================="
    warn "请保存面板密码与节点链接；VPS 云安全组需放行 80/443/7777。"
}

do_install() {
    require_root
    acquire_lock
    trap release_lock EXIT

    if state_load; then
        info "检测到已完成部署 (域名: ${DOMAIN:-未知})。"
        if [[ -f "${SITE_DIR}/index.html" ]]; then
            ok "证书、网站内容、节点凭据均保留，未重复安装。"
        else
            ok "部署记录已存在；如需重新生成网站请运行: reality.sh theme <主题>"
        fi
        build_vless_link
        print_summary
        return 0
    fi

    local os arch_
    os="$(detect_os)" || die "仅支持 Ubuntu 22.04 / Debian 12。"
    arch_="$(arch)"
    [[ "${arch_}" != "unsupported" ]] || die "不支持的 CPU 架构。"
    info "检测到系统: ${os} (${arch_})"

    read_inputs
    check_dns "${DOMAIN}" || die "DNS 校验失败，请修正解析后重试。"

    SSH_PORT="$(detect_ssh_port)" || die "无法可靠识别 SSH 端口，拒绝在未确认前修改防火墙。"
    info "已识别 SSH 端口: ${SSH_PORT}"

    check_public_ports || die "公网端口冲突。"

    install_base
    ensure_python3

    BACKEND_PORT="$(pick_backend_port)" || die "无法选择空闲的本机 HTTPS 后端端口。"
    PANEL_USER="$(gen_secret 10)"
    PANEL_PASS="$(gen_secret 24)"
    WEB_BASE_PATH="/$(gen_secret 14)"
    UFW_ADDED_PORTS=""

    install_nginx
    install -d -m 755 "${WEBROOT}/.well-known/acme-challenge"
    write_nginx_http_conf "${DOMAIN}" "${WEBROOT}"
    enable_nginx_conf
    info "Nginx 80 端口 HTTP-01 站点已就绪。"

    firewall_setup "${SSH_PORT}" || die "防火墙配置未通过校验，安装中止。"

    install_certbot
    issue_cert "${DOMAIN}" "${EMAIL}" "${WEBROOT}" || die "证书签发失败。"
    fix_cert_perms "${DOMAIN}"
    verify_http_challenge "${DOMAIN}" || warn "HTTP 挑战路径校验未通过 (证书已签发，请检查 80 端口连通性)。"
    write_deploy_hook "${DOMAIN}"
    ok "证书已签发并配置自动续期。"

    THEME="$(pick_theme "${DOMAIN}")" || die "主题选择失败。"
    deploy_theme "${THEME}" "${DOMAIN}"

    write_nginx_https_conf "${DOMAIN}" "${BACKEND_PORT}" "${SITE_DIR}"
    enable_nginx_conf
    ok "Nginx HTTPS 后端已就绪: 127.0.0.1:${BACKEND_PORT}"

    install_xui || die "3x-ui 安装失败。"
    xui_set_admin || die "面板凭据配置失败。"
    xui_set_cert || die "面板 HTTPS 配置失败。"
    systemctl restart x-ui >/dev/null 2>&1 || systemctl start x-ui >/dev/null 2>&1 || true
    wait_xui_ready || die "3x-ui 面板未能在预期时间内就绪。"
    xui_ensure_auth || die "3x-ui API 认证失败。"

    ufw_allow_tracked "${PORT_PANEL}/tcp"

    xui_new_x25519 || die "REALITY 密钥生成失败。"
    REALITY_SID="$(openssl rand -hex 8)"
    CLIENT_UUID="$(gen_uuid)"
    CLIENT_EMAIL="reality-$(gen_secret 8)"

    create_reality_inbound || die "REALITY 入站创建失败。"

    ufw_allow_tracked "${PORT_REALITY}/tcp"

    build_vless_link
    save_result
    SITE_PRESERVED=1
    DEPLOY_TIME="$(date '+%F %T')"
    state_save

    print_summary
}

# ---------------------------------------------------------------------------
# 卸载
# ---------------------------------------------------------------------------
do_delete() {
    require_root
    acquire_lock
    trap release_lock EXIT

    if ! state_load; then
        info "未找到部署记录，无需卸载。"
        return 0
    fi

    echo ""
    warn "即将卸载本次部署 (域名: ${DOMAIN})，影响范围："
    echo "  - REALITY 入站 (443) 与面板 (7777) 的访问"
    echo "  - Nginx 站点配置与网站文件"
    echo "  - Certbot 续期任务"
    echo "  - 本脚本新增的防火墙规则"
    echo "  - 3x-ui 面板 (本脚本独立安装)"
    echo "保留：SSH 访问、其它既有服务与防火墙规则。"
    printf '输入 DELETE 确认卸载，其它输入取消: '
    local confirm
    IFS= read -r confirm || confirm=""
    [[ "${confirm}" == "DELETE" ]] || { info "已取消卸载。"; return 0; }

    local ts
    ts="$(date +%Y%m%d%H%M%S)"
    install -d -m 700 "${BACKUP_DIR}"

    if [[ -d "${SITE_DIR}" ]]; then
        tar czf "${BACKUP_DIR}/site-${ts}.tar.gz" -C "${SITE_DIR}" . 2>/dev/null || true
    fi
    [[ -f "${XUI_CONFIG}" ]] && cp -a "${XUI_CONFIG}" "${BACKUP_DIR}/x-ui-config-${ts}.json" 2>/dev/null || true
    [[ -f /etc/x-ui/x-ui.db ]] && cp -a /etc/x-ui/x-ui.db "${BACKUP_DIR}/x-ui-${ts}.db" 2>/dev/null || true
    ok "已备份网站与面板数据到 ${BACKUP_DIR}"

    if [[ -n "${INBOUND_ID:-}" ]]; then
        if xui_ensure_auth 2>/dev/null; then
            xui_api POST "inbounds/del/${INBOUND_ID}" >/dev/null 2>&1 || true
            ok "已移除 REALITY 入站 (id=${INBOUND_ID})。"
        else
            warn "无法连接面板删除入站，已跳过 (可稍后手动处理)。"
        fi
    fi

    rm -f "${NGINX_ENABLED}" "${NGINX_CONF}"
    systemctl reload nginx >/dev/null 2>&1 || true

    rm -f "${DEPLOY_HOOK}"
    certbot delete --cert-name "${DOMAIN}" --non-interactive >/dev/null 2>&1 || true

    local rule
    for rule in ${UFW_ADDED_PORTS:-}; do
        ufw delete allow "${rule}" >/dev/null 2>&1 || true
    done

    systemctl disable x-ui >/dev/null 2>&1 || true
    systemctl stop x-ui >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/x-ui.service
    rm -rf /etc/systemd/system/x-ui.service.d
    rm -f /usr/bin/x-ui
    rm -rf "${XUI_DIR}" /etc/x-ui /var/log/x-ui
    systemctl daemon-reload >/dev/null 2>&1 || true

    rm -rf "${SITE_DIR}" "${WEBROOT}"
    rm -f "${UFW_RESTORE_SCRIPT}" "${UFW_CANCEL_FLAG}" "${STATE_FILE}" "${RESULT_FILE}"

    ok "卸载完成。SSH 访问与其它服务已保留；可重新运行 reality.sh 再次安装。"
}

# ---------------------------------------------------------------------------
# 升级
# ---------------------------------------------------------------------------
do_upgrade() {
    require_root
    acquire_lock
    trap release_lock EXIT

    state_load || die "未找到部署记录，无法升级。"

    local target="${1:-${XUI_RELEASE}}"
    info "准备升级 3x-ui 到 ${target}..."

    local ts
    ts="$(date +%Y%m%d%H%M%S)"
    install -d -m 700 "${BACKUP_DIR}"
    [[ -f "${XUI_CONFIG}" ]] && cp -a "${XUI_CONFIG}" "${BACKUP_DIR}/x-ui-config-${ts}.json" 2>/dev/null || true
    [[ -f /etc/x-ui/x-ui.db ]] && cp -a /etc/x-ui/x-ui.db "${BACKUP_DIR}/x-ui-${ts}.db" 2>/dev/null || true

    local old_release="${XUI_RELEASE}"

    rollback() {
        err "升级验证失败，回滚到 ${old_release}..."
        XUI_RELEASE="${old_release}"
        XUI_INSTALL_RAW="https://raw.githubusercontent.com/MHSanaei/3x-ui/${old_release}/install.sh"
        XUI_RELEASE_BASE="https://github.com/MHSanaei/3x-ui/releases/download/${old_release}"
        install_xui "${old_release}" || true
        systemctl restart x-ui >/dev/null 2>&1 || true
    }

    XUI_RELEASE="${target}"
    XUI_INSTALL_RAW="https://raw.githubusercontent.com/MHSanaei/3x-ui/${target}/install.sh"
    XUI_RELEASE_BASE="https://github.com/MHSanaei/3x-ui/releases/download/${target}"

    if ! install_xui "${target}"; then
        rollback
        die "升级失败，已回滚到 ${old_release}。"
    fi

    systemctl restart x-ui >/dev/null 2>&1 || systemctl start x-ui >/dev/null 2>&1 || true
    wait_xui_ready || { rollback; die "升级后面板未就绪，已回滚。"; }
    xui_ensure_auth || { rollback; die "升级后无法登录面板，已回滚。"; }

    if [[ -z "$(inbound_find_id "reality-${DOMAIN}-443")" ]]; then
        rollback
        die "升级后未找到原有 REALITY 入站，已回滚。"
    fi

    state_save
    ok "升级完成并验证通过: ${target}"
}

# ---------------------------------------------------------------------------
# 更换主题
# ---------------------------------------------------------------------------
do_change_theme() {
    require_root
    acquire_lock
    trap release_lock EXIT

    state_load || die "未找到部署记录。"
    local theme="${1:-}"
    [[ -n "${theme}" ]] || die "用法: reality.sh theme <kitchen|desk|reading>"
    case "${theme}" in
        kitchen | desk | reading) ;;
        *) die "未知主题: ${theme} (可选 kitchen|desk|reading)" ;;
    esac

    local ts
    ts="$(date +%Y%m%d%H%M%S)"
    install -d -m 700 "${BACKUP_DIR}"
    if [[ -d "${SITE_DIR}" ]]; then
        tar czf "${BACKUP_DIR}/site-${ts}.tar.gz" -C "${SITE_DIR}" . 2>/dev/null || true
    fi
    render_theme "${theme}" "${SITE_DIR}/index.html" || die "生成主题失败。"
    THEME="${theme}"
    state_save
    ok "已更换主题为 ${theme}；原站点备份于 ${BACKUP_DIR}/site-${ts}.tar.gz"
}

# ---------------------------------------------------------------------------
# 菜单与入口
# ---------------------------------------------------------------------------
usage() {
    cat <<EOF
用法: sudo bash reality.sh [命令]

  无参数         交互菜单
  install       安装
  delete        卸载
  upgrade [版本] 升级 3x-ui (默认 ${XUI_RELEASE})
  theme <名称>  更换静态站主题 (kitchen|desk|reading)

可选环境变量:
  REALITY_DOMAIN  安装域名
  REALITY_EMAIL   ACME 联系邮箱
  REALITY_THEME   静态站主题
  XUI_RELEASE     3x-ui 固定发行标签
EOF
}

show_menu() {
    require_tty
    while true; do
        echo ""
        echo "=============================================="
        echo "  3x-ui + REALITY 一键部署"
        echo "=============================================="
        echo "  1. 安装"
        echo "  2. 删除"
        echo "  0. 退出"
        echo "=============================================="
        local choice
        printf '请选择 [0-2]: '
        IFS= read -r choice || { echo; continue; }
        case "${choice}" in
            1) do_install ;;
            2) do_delete ;;
            0) info "退出。"; exit 0 ;;
            *) warn "无效选项，请输入 0、1 或 2。" ;;
        esac
    done
}

main() {
    case "${1:-}" in
        install) do_install ;;
        delete | uninstall) do_delete ;;
        upgrade) do_upgrade "${2:-}" ;;
        theme) do_change_theme "${2:-}" ;;
        "" ) show_menu ;;
        -h | --help | help) usage ;;
        *) usage; exit 2 ;;
    esac
}

main "$@"
