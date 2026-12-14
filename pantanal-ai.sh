#!/bin/bash
# Pantanal AI 服务安装与管理。
#
# 在 pantanal.sh 使用的同一数据目录上安装 Gateway 与 Node Agent。
# Gateway 监听 127.0.0.1:8787，Node Agent 监听 127.0.0.1:8788。
# 源码树存在时从 pantanalchain 编译。源码树不存在时使用 Release。
# 已有 Nginx 时不另写系统 nginx。没有这份 Nginx 时，80 与 443 转发 /v1/ 与 /healthz。
# 上游 Key、主密钥、nodeSecret、keystore 口令和私钥只写在仅所有者可读的文件中。
# 启动参数只包含这些文件的路径。
# 发现更新的 Release 时覆盖已安装的程序，并重启 AI 服务。
# 8787 与 8788 不对外开放。
# 配置了域名且已有 TLS 证书时，443 做同样的转发。
# 进程健康后必须 registerProvider 与 registerOffering。链上读回该提供商后启动才算完成。

set -euo pipefail

RELEASE_BASE="https://github.com/pantanalchain/someScripts/releases/latest/download"
RELEASE_API="https://api.github.com/repos/pantanalchain/someScripts/releases/latest"
SCRIPT_RAW="https://raw.githubusercontent.com/pantanalchain/someScripts/main"
SCRIPT_PAGES="https://pantanalchain.github.io/someScripts"
CHECK_DIR=""
GATEWAY_PORT=8787
AGENT_PORT=8788
RPC_URL="http://127.0.0.1:8545"
CHAIN_ROOT="${PANTANAL_CHAIN_ROOT:-/pantanal/pantanalchain}"
AI_BIN_DIR=""
AI_NAMES=(pantanal-gateway pantanal-node-agent pantanal-settlement-proposer pantanal-consensus-agent pantanal-aivc-agent)

PROVIDER=""
UPSTREAM=""
MODELS=""
TIER=""
PROFILE_ID=""
LABEL=""
PUBLIC_IP=""
PUBLIC_HOST=""
AI_UPDATED=0

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

as_root() {
    if [[ "${OS_FAMILY:-}" == windows ]]; then
        "$@"
        return
    fi
    if [[ "$(id -u)" -eq 0 ]]; then
        "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo "$@"
    else
        "$@"
    fi
}

detect_platform() {
    local uname_s uname_m id like
    uname_s=$(uname -s)
    uname_m=$(uname -m)
    case "$uname_m" in
        x86_64|amd64) ARCH=amd64 ;;
        aarch64|arm64) ARCH=arm64 ;;
        *)
            log "不支持的架构: $uname_m"
            return 1
            ;;
    esac
    case "$uname_s" in
        Darwin)
            OS_FAMILY=macos
            OS_ID=macos
            ;;
        MINGW*|MSYS*|CYGWIN*)
            OS_FAMILY=windows
            OS_ID=windows
            ;;
        Linux)
            OS_FAMILY=linux
            id=linux
            like=""
            if [[ -r /etc/os-release ]]; then
                id=$(awk -F= '$1=="ID"{gsub(/"/,"",$2); print $2; exit}' /etc/os-release)
                like=$(awk -F= '$1=="ID_LIKE"{gsub(/"/,"",$2); print $2; exit}' /etc/os-release)
            fi
            case "$id" in
                ubuntu) OS_ID=ubuntu ;;
                debian|linuxmint|pop|elementary|kali|raspbian) OS_ID=debian ;;
                fedora) OS_ID=fedora ;;
                rhel|centos|rocky|almalinux|ol|amzn) OS_ID=rhel ;;
                opensuse*|sles|sled) OS_ID=opensuse ;;
                arch|manjaro|endeavouros) OS_ID=arch ;;
                *)
                    case " $like " in
                        *" ubuntu "*|*" debian "*) OS_ID=debian ;;
                        *" fedora "*|*" rhel "*) OS_ID=rhel ;;
                        *" suse "*|*" opensuse "*) OS_ID=opensuse ;;
                        *" arch "*) OS_ID=arch ;;
                        *) OS_ID=linux ;;
                    esac
                    ;;
            esac
            ;;
        *)
            log "不支持的系统: $uname_s"
            return 1
            ;;
    esac
    case "$OS_FAMILY" in
        linux)
            DATADIR="/data/pantanal"
            BIN_DIR="/usr/local/bin"
            ;;
        macos)
            DATADIR="${HOME}/pantanal/data"
            if [[ -d /opt/homebrew/bin ]]; then
                BIN_DIR="/opt/homebrew/bin"
            else
                BIN_DIR="/usr/local/bin"
            fi
            ;;
        windows)
            DATADIR="${HOME}/pantanal/data"
            BIN_DIR="${HOME}/pantanal/bin"
            ;;
    esac
    AI_DIR="${DATADIR}/ai"
    AI_CONF="${DATADIR}/ai.conf"
    SEALER_KEY_FILE="${DATADIR}/sealer.key"
    GATEWAY_SECRET_FILE="${AI_DIR}/gateway.secret"
    NODE_SECRET_FILE="${AI_DIR}/node.secret"
    PASS_FILE="${AI_DIR}/keystore.pass"
    UPSTREAM_FILE="${AI_DIR}/upstream.key"
    GATEWAY_PID="${AI_DIR}/gateway.pid"
    AGENT_PID="${AI_DIR}/agent.pid"
    GATEWAY_LOG="${AI_DIR}/gateway.log"
    AGENT_LOG="${AI_DIR}/agent.log"
    STAMP_FILE="${AI_DIR}/release.stamp"
    RUN_STAMP="${AI_DIR}/running.stamp"
    log "系统: ${OS_ID} ${ARCH}"
}

have_tty() {
    [[ -r /dev/tty && -w /dev/tty ]]
}

prompt_choice() {
    local title="$1"
    shift
    local i=1 opt reply count=$#
    printf '%s\n' "$title" >/dev/tty
    for opt in "$@"; do
        printf '  %d) %s\n' "$i" "$opt" >/dev/tty
        i=$((i + 1))
    done
    while true; do
        printf '请选择 [1-%d]: ' "$count" >/dev/tty
        IFS= read -r reply </dev/tty || return 1
        if [[ "$reply" =~ ^[0-9]+$ ]] && ((reply >= 1 && reply <= count)); then
            printf '%s\n' "$reply"
            return 0
        fi
        printf '请输入 1 到 %d 之间的数字\n' "$count" >/dev/tty
    done
}

prompt_secret() {
    local first second min="$2"
    while true; do
        printf '%s' "$1" >/dev/tty
        IFS= read -rs first </dev/tty || return 1
        printf '\n请再次输入: ' >/dev/tty
        IFS= read -rs second </dev/tty || return 1
        printf '\n' >/dev/tty
        if [[ ${#first} -ge $min && "$first" == "$second" ]]; then
            printf '%s' "$first"
            return 0
        fi
        printf '两次输入不一致，或少于 %d 个字符\n' "$min" >/dev/tty
    done
}

prompt_default() {
    local reply
    printf '%s [%s]: ' "$1" "$2" >/dev/tty
    IFS= read -r reply </dev/tty || return 1
    if [[ -n "$reply" ]]; then
        printf '%s' "$reply"
    else
        printf '%s' "$2"
    fi
}

file_mode() {
    if [[ "$OS_FAMILY" == macos ]]; then
        stat -f '%OLp' "$1" 2>/dev/null || true
    else
        stat -c '%a' "$1" 2>/dev/null || true
    fi
}

file_sha() {
    [[ -f "$1" ]] || return 0
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

ensure_datadir() {
    if [[ "$DATADIR" == /data/* ]]; then
        as_root mkdir -p "$DATADIR" "$AI_DIR"
        as_root chown "$(id -u):$(id -g)" "$DATADIR" "$AI_DIR"
    else
        mkdir -p "$DATADIR" "$AI_DIR"
    fi
}

clear_secret_env() {
    unset PANTANAL_UPSTREAM_KEY PANTANAL_KEYSTORE_PASS PANTANAL_GATEWAY_SECRET \
        PANTANAL_WORKER_KEY PANTANAL_PROPOSER_KEY \
        PANTANAL_SETTLEMENT_KEY || true
}

load_ai_conf() {
    PROVIDER=""
    UPSTREAM=""
    MODELS=""
    TIER=""
    PROFILE_ID=""
    LABEL=""
    PUBLIC_IP=""
    PUBLIC_HOST=""
    [[ -f "$AI_CONF" ]] || return 0
    local key value
    while IFS='=' read -r key value; do
        case "$key" in
            PROVIDER) PROVIDER=$value ;;
            UPSTREAM) UPSTREAM=$value ;;
            MODELS) MODELS=$value ;;
            TIER) TIER=$value ;;
            PROFILE_ID) PROFILE_ID=$value ;;
            LABEL) LABEL=$value ;;
            PUBLIC_IP) PUBLIC_IP=$value ;;
            PUBLIC_HOST) PUBLIC_HOST=$value ;;
        esac
    done < "$AI_CONF"
}

save_ai_conf() {
    ensure_datadir
    umask 077
    cat > "$AI_CONF" <<EOF
PROVIDER=${PROVIDER}
UPSTREAM=${UPSTREAM}
MODELS=${MODELS}
TIER=${TIER}
PROFILE_ID=${PROFILE_ID}
LABEL=${LABEL}
PUBLIC_IP=${PUBLIC_IP}
PUBLIC_HOST=${PUBLIC_HOST}
EOF
    chmod 600 "$AI_CONF"
}

apply_provider_defaults() {
    if [[ -n "${PANTANAL_AI_PROVIDER:-}" ]]; then
        PROVIDER=$PANTANAL_AI_PROVIDER
    fi
    if [[ -n "${PANTANAL_AI_MODELS:-}" ]]; then
        MODELS=$PANTANAL_AI_MODELS
    fi
    if [[ -n "${PANTANAL_AI_TIER:-}" ]]; then
        TIER=$PANTANAL_AI_TIER
    fi
    if [[ -n "${PANTANAL_AI_PROFILE:-}" ]]; then
        PROFILE_ID=$PANTANAL_AI_PROFILE
    fi
    if [[ -n "${PANTANAL_AI_LABEL:-}" ]]; then
        LABEL=$PANTANAL_AI_LABEL
    fi
    [[ -n "$PROVIDER" ]] || PROVIDER=openai
    if [[ -z "$MODELS" ]]; then
        if [[ "$PROVIDER" == deepseek ]]; then
            MODELS=deepseek-chat
        else
            MODELS=gpt-4o-mini
        fi
    fi
    [[ -n "$TIER" ]] || TIER=default
    apply_upstream
}

# deepseek 用 https://api.deepseek.com，其余提供商用 https://api.guanma.top。
apply_upstream() {
    local want given
    if [[ "$PROVIDER" == deepseek ]]; then
        want=https://api.deepseek.com
    else
        want=https://api.guanma.top
    fi
    if [[ -n "${PANTANAL_AI_UPSTREAM:-}" ]]; then
        given=$(printf '%s' "$PANTANAL_AI_UPSTREAM" | tr -d '[:space:]')
        given=${given%/}
        if [[ "$given" != "$want" ]]; then
            log "上游地址必须是 ${want}"
            return 1
        fi
        UPSTREAM=$given
        return 0
    fi
    UPSTREAM=$want
}

fill_empty_defaults() {
    [[ -n "$PROVIDER" ]] || PROVIDER=openai
    if [[ -z "$MODELS" ]]; then
        if [[ "$PROVIDER" == deepseek ]]; then
            MODELS=deepseek-chat
        else
            MODELS=gpt-4o-mini
        fi
    fi
    [[ -n "$TIER" ]] || TIER=default
    apply_upstream
}

choose_provider() {
    local choice
    choice=$(prompt_choice "上游提供商" \
        "OpenAI 兼容，上游 https://api.guanma.top，默认模型 gpt-4o-mini" \
        "DeepSeek，上游 https://api.deepseek.com，默认模型 deepseek-chat" \
        "自行填写提供商和模型，上游 https://api.guanma.top")
    case "$choice" in
        2)
            PROVIDER=deepseek
            MODELS=$(prompt_default "模型，多个用逗号分隔" "deepseek-chat")
            ;;
        3)
            PROVIDER=$(prompt_default "提供商名称" "openai")
            MODELS=$(prompt_default "模型，多个用逗号分隔" "gpt-4o-mini")
            ;;
        *)
            PROVIDER=openai
            MODELS=$(prompt_default "模型，多个用逗号分隔" "gpt-4o-mini")
            ;;
    esac
    TIER=$(prompt_default "档位" "default")
    printf 'profile 编号（留空则按提供商或档位生成）: ' >/dev/tty
    IFS= read -r PROFILE_ID </dev/tty || return 1
    printf '显示名称（可留空）: ' >/dev/tty
    IFS= read -r LABEL </dev/tty || return 1
    [[ -n "$PROVIDER" && -n "$MODELS" ]]
}

write_secret_file() {
    local dest="$1" value="$2"
    ensure_datadir
    (
        umask 077
        printf '%s\n' "$value" > "$dest"
    )
    chmod 600 "$dest"
}

secret_ok() {
    local file="$1" min="$2" mode secret
    [[ -f "$file" ]] || return 1
    mode=$(file_mode "$file")
    if [[ "$mode" != "600" ]]; then
        chmod 600 "$file" 2>/dev/null || return 1
    fi
    IFS= read -r secret < "$file" || return 1
    [[ ${#secret} -ge $min ]]
}

ensure_secret_file() {
    local file="$1" min="$2" title="$3" env_value="$4" interactive="$5" generated="${6:-}"
    if secret_ok "$file" "$min"; then
        if [[ "$interactive" == interactive ]]; then
            local choice
            choice=$(prompt_choice "$title" "继续使用" "更换")
            if [[ "$choice" != 2 ]]; then
                return 0
            fi
        else
            return 0
        fi
    elif [[ "$interactive" != interactive && -n "$env_value" ]]; then
        write_secret_file "$file" "$env_value"
        return 0
    fi
    if [[ "$interactive" == interactive ]]; then
        local secret
        secret=$(prompt_secret "${title}（至少 ${min} 个字符，输入不回显）: " "$min") || return 1
        write_secret_file "$file" "$secret"
        unset secret
        return 0
    fi
    if [[ -n "$generated" ]]; then
        local secret
        secret=$(generate_secret) || return 1
        write_secret_file "$file" "$secret"
        unset secret
        log "已生成本机 Gateway 主密钥"
        return 0
    fi
    if [[ -n "$env_value" ]]; then
        write_secret_file "$file" "$env_value"
        return 0
    fi
    log "${title}还没有配置。在终端中输入，或事先写入 ${file}，或提供对应的环境变量。"
    return 1
}

generate_secret() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -hex 32
        return
    fi
    command -v python3 >/dev/null 2>&1 || {
        log "需要 openssl 或 python3 来生成主密钥"
        return 1
    }
    python3 - <<'PY'
import secrets
print(secrets.token_hex(32))
PY
}

normalize_sealer_hex() {
    local raw="$1"
    raw=$(printf '%s' "$raw" | tr -d '[:space:]')
    raw=${raw#0x}
    raw=${raw#0X}
    [[ "$raw" =~ ^[0-9a-fA-F]{64}$ ]] || return 1
    [[ "$raw" == "0000000000000000000000000000000000000000000000000000000000000000" ]] && return 1
    printf '%s' "$raw"
}

sealer_key_ok() {
    local mode raw
    [[ -f "$SEALER_KEY_FILE" ]] || return 1
    mode=$(file_mode "$SEALER_KEY_FILE")
    [[ "$mode" == "600" ]] || return 1
    raw=$(head -c 256 < "$SEALER_KEY_FILE" | tr -d '[:space:]') || return 1
    normalize_sealer_hex "$raw" >/dev/null
}

first_model() {
    printf '%s' "$MODELS" | awk -F, '{gsub(/^[ \t]+|[ \t]+$/, "", $1); print $1}'
}

docker_front_present() {
    [[ -f /pantanal/blockscout/blockscout/docker-compose/nginx/nginx.conf ]]
}

ensure_sealer() {
    if sealer_key_ok; then
        return 0
    fi
    log "AI 服务使用本机密封密钥 ${SEALER_KEY_FILE} 作为 Worker 私钥和结算提议者私钥。"
    log "先用 pantanal.sh 以出块模式写入该文件。文件必须仅所有者可读，内容为 64 位十六进制私钥。"
    return 1
}

valid_public_ip() {
    local ip="$1" a b c d
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    a=${BASH_REMATCH[1]}
    b=${BASH_REMATCH[2]}
    c=${BASH_REMATCH[3]}
    d=${BASH_REMATCH[4]}
    [[ $((10#$a)) -le 255 && $((10#$b)) -le 255 && $((10#$c)) -le 255 && $((10#$d)) -le 255 ]] || return 1
    case "$ip" in
        10.*|127.*|0.*|169.254.*|192.168.*|172.1[6-9].*|172.2[0-9].*|172.3[0-1].*) return 1 ;;
    esac
}

normalize_host() {
    local host="$1"
    host=${host#https://}
    host=${host#http://}
    host=${host%%/*}
    host=${host%:*}
    printf '%s' "$host"
}

valid_host() {
    local host="$1"
    [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || return 1
    [[ "$host" == *.* ]] || return 1
    valid_public_ip "$host" && return 1
    return 0
}

detect_public_ip() {
    local ip url
    for url in https://api.ipify.org https://ifconfig.me/ip; do
        ip=$(curl -4 -fsS -m 5 "$url" 2>/dev/null || true)
        ip=$(printf '%s' "$ip" | tr -d '[:space:]')
        if valid_public_ip "$ip"; then
            printf '%s\n' "$ip"
            return 0
        fi
    done
    return 1
}

choose_public() {
    local detected=""
    detected=$(detect_public_ip || true)
    if [[ -z "$PUBLIC_IP" ]]; then
        PUBLIC_IP=$detected
    fi
    if [[ -n "$PUBLIC_IP" ]]; then
        PUBLIC_IP=$(prompt_default "公网 IP" "$PUBLIC_IP")
    else
        printf '公网 IP: ' >/dev/tty
        IFS= read -r PUBLIC_IP </dev/tty || return 1
    fi
    PUBLIC_IP=$(printf '%s' "$PUBLIC_IP" | tr -d '[:space:]')
    valid_public_ip "$PUBLIC_IP" || {
        log "不是可用的公网 IPv4: ${PUBLIC_IP}"
        return 1
    }
    printf '域名（留空则只使用公网 IP 的 80 端口）: ' >/dev/tty
    IFS= read -r PUBLIC_HOST </dev/tty || return 1
    PUBLIC_HOST=$(normalize_host "$PUBLIC_HOST")
    if [[ -n "$PUBLIC_HOST" ]] && ! valid_host "$PUBLIC_HOST"; then
        log "域名无效: ${PUBLIC_HOST}"
        return 1
    fi
}

apply_public_env() {
    if [[ -n "${PANTANAL_PUBLIC_IP:-}" ]]; then
        PUBLIC_IP=$(printf '%s' "$PANTANAL_PUBLIC_IP" | tr -d '[:space:]')
    fi
    if [[ -n "${PANTANAL_PUBLIC_HOST:-}" ]]; then
        PUBLIC_HOST=$(normalize_host "$PANTANAL_PUBLIC_HOST")
    fi
}

configure_ai() {
    local interactive="${1:-}"
    load_ai_conf
    if [[ "$interactive" == interactive ]]; then
        choose_provider || return 1
    else
        apply_provider_defaults || return 1
    fi
    apply_upstream || return 1
    ensure_secret_file "$UPSTREAM_FILE" 8 "上游 Key" "${PANTANAL_UPSTREAM_KEY:-}" "$interactive" || return 1
    ensure_secret_file "$PASS_FILE" 8 "keystore 口令" "${PANTANAL_KEYSTORE_PASS:-}" "$interactive" || return 1
    if [[ "$interactive" == interactive ]] && ! secret_ok "$GATEWAY_SECRET_FILE" 16; then
        local choice secret
        choice=$(prompt_choice "Gateway 主密钥" "生成本机主密钥" "输入已有主密钥")
        if [[ "$choice" == 2 ]]; then
            secret=$(prompt_secret "Gateway 主密钥（至少 16 个字符，输入不回显）: " 16) || return 1
            write_secret_file "$GATEWAY_SECRET_FILE" "$secret"
            unset secret
        else
            secret=$(generate_secret) || return 1
            write_secret_file "$GATEWAY_SECRET_FILE" "$secret"
            unset secret
            log "已生成本机 Gateway 主密钥"
        fi
    else
        ensure_secret_file "$GATEWAY_SECRET_FILE" 16 "Gateway 主密钥" "${PANTANAL_GATEWAY_SECRET:-}" "$interactive" generate || return 1
    fi
    ensure_sealer || return 1
    if [[ "$interactive" == interactive ]]; then
        choose_public || return 1
    else
        apply_public_env
    fi
    save_ai_conf
    clear_secret_env
    log "上游提供商: ${PROVIDER}"
    log "上游: ${UPSTREAM}"
    log "模型: ${MODELS}"
}

require_python() {
    command -v python3 >/dev/null 2>&1 || {
        log "需要 python3 来派生节点密钥"
        return 1
    }
}

platform_asset() {
    local os ext
    case "$OS_FAMILY" in
        linux) os=linux; ext=tar.gz ;;
        macos) os=darwin; ext=tar.gz ;;
        windows) os=windows; ext=zip ;;
        *)
            log "不支持的系统: ${OS_FAMILY}"
            return 1
            ;;
    esac
    printf 'pantanal-ai-%s-%s.%s\n' "$os" "$ARCH" "$ext"
}

ai_bin() {
    local name="$1" dir
    for dir in ${AI_BIN_DIR:-} "$BIN_DIR"; do
        [[ -n "$dir" ]] || continue
        if [[ -x "${dir}/${name}" ]]; then
            printf '%s\n' "${dir}/${name}"
            return 0
        elif [[ -x "${dir}/${name}.exe" ]]; then
            printf '%s\n' "${dir}/${name}.exe"
            return 0
        fi
    done
    return 1
}

ai_installed() {
    local name
    for name in "${AI_NAMES[@]}"; do
        ai_bin "$name" >/dev/null || return 1
    done
}

remote_asset_meta() {
    local asset="$1"
    curl -fsSL --retry 3 --retry-delay 2 --max-time 30 "$RELEASE_API" | awk -v asset="$asset" '
        index($0, "\"name\": \"" asset "\"") { hit = 1 }
        hit && /"size":/ {
            size = $2
            gsub(/[^0-9]/, "", size)
        }
        hit && /"updated_at":/ {
            updated = $2
            gsub(/[",]/, "", updated)
            print size, updated
            exit
        }
    '
}

replace_bin() {
    local src="$1" dest="$2" tmp
    tmp="${dest}.new"
    if [[ -w "$(dirname "$dest")" || ! -e "$(dirname "$dest")" && -w "$(dirname "$(dirname "$dest")")" ]]; then
        mkdir -p "$(dirname "$dest")"
        cp "$src" "$tmp"
        chmod 755 "$tmp"
        mv -f "$tmp" "$dest"
    else
        as_root mkdir -p "$(dirname "$dest")"
        as_root cp "$src" "$tmp"
        as_root chmod 755 "$tmp"
        as_root mv -f "$tmp" "$dest"
    fi
}

place_bin() {
    local bin="$1" name dest
    name=$(basename "$bin")
    dest="${BIN_DIR}/${name}"
    replace_bin "$bin" "$dest"
    log "已安装 ${dest}"
}

unpack_ai_archive() {
    local archive="$1" dir="$2" nested
    case "$archive" in
        *.tar.gz) tar -xzf "$archive" -C "$dir" ;;
        *.zip)
            if command -v unzip >/dev/null 2>&1; then
                unzip -qo "$archive" -d "$dir"
            else
                require_python
                python3 -m zipfile -e "$archive" "$dir"
            fi
            ;;
        *) return 1 ;;
    esac
    nested=$(find "$dir" -type f -name program.tar.gz | head -n 1 || true)
    if [[ -n "$nested" ]]; then
        tar -xzf "$nested" -C "$dir"
    fi
}

dir_node_agent() {
    find "$1" -type f \( -name pantanal-node-agent -o -name pantanal-node-agent.exe \) | head -n 1 || true
}

dir_agent_ready() {
    local found help
    found=$(dir_node_agent "$1")
    [[ -n "$found" ]] || return 1
    help=$("$found" -h 2>&1 || true)
    [[ "$help" == *"worker-key-file"* && "$help" == *"seat"* ]]
}

fetch_repo_ai_archive() {
    local dir="$1" asset archive
    [[ "$OS_FAMILY" == linux && "$ARCH" == amd64 ]] || return 1
    asset="pantanal-ai-linux-amd64.tar.gz"
    archive="${dir}/${asset}"
    log "改下仓库中的 AI 程序: ${SCRIPT_RAW}/${asset}"
    curl -fL --retry 3 --retry-delay 2 -o "$archive" "${SCRIPT_RAW}/${asset}?t=$(date +%s)" || return 1
    unpack_ai_archive "$archive" "$dir"
}

download_release() {
    local asset="$1" archive
    command -v curl >/dev/null 2>&1 || {
        log "需要 curl"
        return 1
    }
    DL_DIR=$(mktemp -d)
    archive="${DL_DIR}/${asset}"
    log "下载最新 AI 程序: ${RELEASE_BASE}/${asset}"
    if ! curl -fL --retry 3 --retry-delay 2 -o "$archive" "${RELEASE_BASE}/${asset}"; then
        rm -rf "$DL_DIR"
        DL_DIR=""
        if [[ "$OS_FAMILY" == linux && "$ARCH" == amd64 ]]; then
            DL_DIR=$(mktemp -d)
            if ! fetch_repo_ai_archive "$DL_DIR"; then
                rm -rf "$DL_DIR"
                DL_DIR=""
                log "下载 AI 发布包失败: ${RELEASE_BASE}/${asset}"
                return 1
            fi
        else
            log "下载 AI 发布包失败: ${RELEASE_BASE}/${asset}"
            return 1
        fi
    else
        unpack_ai_archive "$archive" "$DL_DIR" || {
            rm -rf "$DL_DIR"
            DL_DIR=""
            log "解开 AI 发布包失败"
            return 1
        }
        if ! dir_agent_ready "$DL_DIR"; then
            rm -rf "$DL_DIR"
            DL_DIR=""
            if [[ "$OS_FAMILY" == linux && "$ARCH" == amd64 ]]; then
                DL_DIR=$(mktemp -d)
                if ! fetch_repo_ai_archive "$DL_DIR"; then
                    rm -rf "$DL_DIR"
                    DL_DIR=""
                    log "当前 pantanal-node-agent 不能用密钥文件执行 register-node 和 seat"
                    return 1
                fi
            else
                log "当前 pantanal-node-agent 不能用密钥文件执行 register-node 和 seat"
                return 1
            fi
        fi
    fi
    if ! dir_agent_ready "$DL_DIR"; then
        rm -rf "$DL_DIR"
        DL_DIR=""
        log "发布包中没有能用密钥文件执行 register-node 和 seat 的 pantanal-node-agent"
        return 1
    fi
}

build_ai_from_source() {
    local root="$CHAIN_ROOT" dest="${PANTANAL_AI_BIN:-$CHAIN_ROOT/build/ai}" name stamp="" new
    [[ -d "$root/cmd/pantanal-gateway" ]] || return 1
    command -v go >/dev/null 2>&1 || {
        log "源码树在 ${root}，本机没有 go，不能编译 AI 程序"
        return 1
    }
    mkdir -p "$dest"
    for name in "${AI_NAMES[@]}"; do
        if ! (cd "$root" && go build -o "$dest/$name" "./cmd/$name"); then
            log "从源码编译 ${name} 失败"
            return 1
        fi
    done
    AI_BIN_DIR="$dest"
    for name in "${AI_NAMES[@]}"; do
        new=$(file_sha "$dest/$name")
        stamp="${stamp}${new}"
    done
    ensure_datadir
    if [[ -f "$STAMP_FILE" && "$(tr -d '[:space:]' < "$STAMP_FILE")" == "source${stamp}" ]]; then
        AI_UPDATED=0
        log "AI 程序与当前源码一致: ${dest}"
        return 0
    fi
    printf 'source%s\n' "$stamp" > "$STAMP_FILE"
    AI_UPDATED=1
    log "已从源码编译 AI 程序: ${dest}"
}

sync_ai() {
    local asset meta name found agent
    AI_UPDATED=0
    if [[ -d "$CHAIN_ROOT/cmd/pantanal-gateway" ]]; then
        build_ai_from_source
        return $?
    fi
    asset=$(platform_asset)
    meta=$(remote_asset_meta "$asset" || true)
    if ai_installed && [[ -n "$meta" && -f "$STAMP_FILE" ]]; then
        if [[ "$(awk '{print $1, $2}' "$STAMP_FILE")" == "$meta" ]]; then
            agent=$(ai_bin pantanal-node-agent || true)
            if [[ -n "$agent" ]] && node_agent_ready "$agent"; then
                log "AI 程序已是最新版本"
                return 0
            fi
        fi
    fi
    if ai_installed && [[ -z "$meta" ]]; then
        agent=$(ai_bin pantanal-node-agent || true)
        if [[ -n "$agent" ]] && node_agent_ready "$agent"; then
            log "无法查询最新 Release，继续使用已安装的 AI 程序"
            return 0
        fi
    fi
    if ! download_release "$asset"; then
        if ai_installed; then
            log "无法下载 AI 发布包，继续使用已安装的 AI 程序"
            return 0
        fi
        return 1
    fi
    for name in "${AI_NAMES[@]}"; do
        found=""
        while IFS= read -r candidate; do
            found=$candidate
            break
        done < <(find "$DL_DIR" -type f \( -name "$name" -o -name "${name}.exe" \))
        if [[ -z "$found" ]]; then
            rm -rf "$DL_DIR"
            DL_DIR=""
            log "发布包中没有 ${name}"
            return 1
        fi
        place_bin "$found"
    done
    ensure_datadir
    if [[ -n "$meta" ]]; then
        printf '%s\n' "$meta" > "$STAMP_FILE"
    fi
    rm -rf "$DL_DIR"
    DL_DIR=""
    AI_UPDATED=1
}

running_pid() {
    local pidfile="$1" pid
    [[ -f "$pidfile" ]] || return 1
    pid=$(cat "$pidfile")
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
        printf '%s\n' "$pid"
        return 0
    fi
    return 1
}

ai_running() {
    running_pid "$GATEWAY_PID" >/dev/null && running_pid "$AGENT_PID" >/dev/null
}

stop_pid_file() {
    local pidfile="$1" label="$2" pid
    if ! pid=$(running_pid "$pidfile"); then
        rm -f "$pidfile"
        return 0
    fi
    log "正在停止 ${label} (PID ${pid})"
    kill "$pid" 2>/dev/null || true
    local i
    for i in 1 2 3 4 5; do
        if ! kill -0 "$pid" 2>/dev/null; then
            rm -f "$pidfile"
            log "${label} 已停止"
            return 0
        fi
        sleep 1
    done
    kill -9 "$pid" 2>/dev/null || true
    rm -f "$pidfile"
    log "${label} 已强制停止"
}

stop_ai() {
    local pidfile
    shopt -s nullglob
    for pidfile in "$AI_DIR"/agent-node*.pid "$AI_DIR"/aivc-*.pid; do
        stop_pid_file "$pidfile" "$(basename "$pidfile" .pid)"
    done
    shopt -u nullglob
    stop_pid_file "$AGENT_PID" "Node Agent"
    stop_pid_file "${AI_DIR}/consensus.pid" "consensus agent"
    stop_pid_file "${AI_DIR}/proposer.pid" "settlement proposer"
    stop_pid_file "$GATEWAY_PID" "Gateway"
}

worker_address() {
    local bin
    clear_secret_env
    bin=$(ai_bin pantanal-node-agent) || {
        log "未安装 pantanal-node-agent"
        return 1
    }
    "$bin" -cmd address -worker-key-file "$SEALER_KEY_FILE"
}

write_node_secret() {
    local addr master
    require_python
    addr=$(worker_address)
    [[ "$addr" =~ ^0x[0-9a-fA-F]{40}$ ]] || {
        log "无法从密封密钥得到节点地址"
        return 1
    }
    NODE_ADDRESS=$addr
    master=$(tr -d '[:space:]' < "$GATEWAY_SECRET_FILE")
    ensure_datadir
    (
        umask 077
        PANTANAL_AI_MASTER="$master" python3 - "$addr" > "$NODE_SECRET_FILE" <<'PY'
import hmac, hashlib, os, sys, binascii
master = os.environ.get("PANTANAL_AI_MASTER", "")
addr = sys.argv[1]
if addr[:2].lower() == "0x":
    addr = addr[2:]
if len(master) == 0 or len(addr) != 40:
    raise SystemExit(1)
print(hmac.new(master.encode(), b"pantanal-node-v1" + binascii.unhexlify(addr), hashlib.sha256).hexdigest())
PY
    )
    unset master
    chmod 600 "$NODE_SECRET_FILE"
    secret_ok "$NODE_SECRET_FILE" 64
}

store_profile() {
    local bin
    clear_secret_env
    bin=$(ai_bin pantanal-node-agent)
    if [[ -n "$PROFILE_ID" && -n "$LABEL" ]]; then
        "$bin" -cmd profile-set -key-file "$UPSTREAM_FILE" -passphrase-file "$PASS_FILE" \
            -provider "$PROVIDER" -models "$MODELS" -tier "$TIER" \
            -profile-id "$PROFILE_ID" -label "$LABEL"
    elif [[ -n "$PROFILE_ID" ]]; then
        "$bin" -cmd profile-set -key-file "$UPSTREAM_FILE" -passphrase-file "$PASS_FILE" \
            -provider "$PROVIDER" -models "$MODELS" -tier "$TIER" \
            -profile-id "$PROFILE_ID"
    elif [[ -n "$LABEL" ]]; then
        "$bin" -cmd profile-set -key-file "$UPSTREAM_FILE" -passphrase-file "$PASS_FILE" \
            -provider "$PROVIDER" -models "$MODELS" -tier "$TIER" \
            -label "$LABEL"
    else
        "$bin" -cmd profile-set -key-file "$UPSTREAM_FILE" -passphrase-file "$PASS_FILE" \
            -provider "$PROVIDER" -models "$MODELS" -tier "$TIER"
    fi
}

runtime_stamp() {
    printf '%s %s %s %s %s\n' \
        "$(file_sha "$AI_CONF")" \
        "$(file_sha "$SEALER_KEY_FILE")" \
        "$(file_sha "$GATEWAY_SECRET_FILE")" \
        "$(file_sha "$UPSTREAM_FILE")" \
        "$(file_sha "$PASS_FILE")"
}

config_changed() {
    [[ -f "$RUN_STAMP" ]] || return 0
    [[ "$(runtime_stamp)" == "$(cat "$RUN_STAMP")" ]] && return 1
    return 0
}

start_processes() {
    local gateway agent
    clear_secret_env
    gateway=$(ai_bin pantanal-gateway) || return 1
    agent=$(ai_bin pantanal-node-agent) || return 1
    ensure_datadir
    [[ -n "$UPSTREAM" ]] || {
        log "上游地址为空"
        return 1
    }
    log "启动 Gateway 127.0.0.1:${GATEWAY_PORT}"
    PANTANAL_UPSTREAM_BASE="$UPSTREAM" \
    PANTANAL_COMPANION_DIR="$AI_DIR" \
    PANTANAL_OBSERVED_DIRS="$DATADIR" \
    PANTANAL_BENCHMARK_MODEL="$(first_model)" \
    PANTANAL_VERIFIER_AI_KEY_FILE="$UPSTREAM_FILE" \
    PANTANAL_VERIFIER_PROVIDER="$PROVIDER" \
    PANTANAL_VERIFIER_MODEL="$(first_model)" \
    PANTANAL_AIVC_KEY_FILES="$SEALER_KEY_FILE" \
        nohup "$gateway" -cmd serve \
            -listen "127.0.0.1:${GATEWAY_PORT}" \
            -rpc "$RPC_URL" \
            -gateway-secret-file "$GATEWAY_SECRET_FILE" \
            -proposer-key-file "$SEALER_KEY_FILE" \
            >> "$GATEWAY_LOG" 2>&1 < /dev/null &
    printf '%s\n' "$!" > "$GATEWAY_PID"
    disown "$!" 2>/dev/null || true

    log "启动 Node Agent 127.0.0.1:${AGENT_PORT} 上游 ${UPSTREAM}"
    PANTANAL_UPSTREAM_BASE="$UPSTREAM" \
    nohup "$agent" -cmd serve \
        -listen "127.0.0.1:${AGENT_PORT}" \
        -rpc "$RPC_URL" \
        -provider "$PROVIDER" \
        -gateway-secret-file "$NODE_SECRET_FILE" \
        -worker-key-file "$SEALER_KEY_FILE" \
        -passphrase-file "$PASS_FILE" \
        >> "$AGENT_LOG" 2>&1 < /dev/null &
    printf '%s\n' "$!" > "$AGENT_PID"
    disown "$!" 2>/dev/null || true
}

wait_healthy() {
    local ok port code i
    command -v curl >/dev/null 2>&1 || {
        log "需要 curl 来检查 /healthz"
        return 1
    }
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
        ok=1
        for port in "$GATEWAY_PORT" "$AGENT_PORT"; do
            code=$(curl -sS -m 2 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/healthz" || true)
            if [[ "$code" != 200 ]]; then
                ok=0
            fi
        done
        if [[ "$ok" == 1 ]]; then
            return 0
        fi
        sleep 1
    done
    log "Gateway 或 Node Agent 的 /healthz 没有返回 200"
    log "Gateway 日志: ${GATEWAY_LOG}"
    log "Node Agent 日志: ${AGENT_LOG}"
    if [[ -f "$GATEWAY_LOG" ]]; then
        tail -n 20 "$GATEWAY_LOG" >&2 || true
    fi
    if [[ -f "$AGENT_LOG" ]]; then
        tail -n 20 "$AGENT_LOG" >&2 || true
    fi
    return 1
}

nginx_site_path() {
    if [[ -d /etc/nginx/sites-available ]]; then
        printf '%s\n' /etc/nginx/sites-available/pantanal-ai
    elif [[ -d /etc/nginx/conf.d ]]; then
        printf '%s\n' /etc/nginx/conf.d/pantanal-ai.conf
    else
        return 1
    fi
}

nginx_bin() {
    if command -v nginx >/dev/null 2>&1; then
        command -v nginx
        return 0
    fi
    if [[ -x /usr/sbin/nginx ]]; then
        printf '%s\n' /usr/sbin/nginx
        return 0
    fi
    return 1
}

ensure_nginx() {
    if nginx_bin >/dev/null; then
        return 0
    fi
    log "安装 nginx"
    case "$OS_ID" in
        ubuntu|debian)
            as_root env DEBIAN_FRONTEND=noninteractive apt-get update -y
            as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y nginx
            ;;
        fedora)
            as_root dnf install -y nginx
            ;;
        rhel)
            if command -v dnf >/dev/null 2>&1; then
                as_root dnf install -y nginx
            else
                as_root yum install -y nginx
            fi
            ;;
        opensuse)
            as_root zypper --non-interactive install nginx
            ;;
        arch)
            as_root pacman -S --noconfirm nginx
            ;;
        *)
            log "需要 nginx 才能把 80 端口的 /v1/ 转到 Gateway"
            return 1
            ;;
    esac
    nginx_bin >/dev/null
}

tls_for_host() {
    TLS_CERT=""
    TLS_KEY=""
    [[ -n "$PUBLIC_HOST" ]] || return 1
    if [[ -n "${PANTANAL_TLS_CERT:-}" && -n "${PANTANAL_TLS_KEY:-}" ]] && as_root test -r "$PANTANAL_TLS_CERT" && as_root test -r "$PANTANAL_TLS_KEY"; then
        TLS_CERT=$PANTANAL_TLS_CERT
        TLS_KEY=$PANTANAL_TLS_KEY
        return 0
    fi
    local live="/etc/letsencrypt/live/${PUBLIC_HOST}"
    if as_root test -r "${live}/fullchain.pem" && as_root test -r "${live}/privkey.pem"; then
        TLS_CERT="${live}/fullchain.pem"
        TLS_KEY="${live}/privkey.pem"
        return 0
    fi
    return 1
}

write_nginx_site() {
    local dest="$1" tmp names
    tmp=$(mktemp)
    if [[ -n "${TLS_CERT}" ]]; then
        names=$PUBLIC_IP
    elif [[ -n "$PUBLIC_HOST" ]]; then
        names="${PUBLIC_IP} ${PUBLIC_HOST}"
    else
        names=$PUBLIC_IP
    fi
    cat > "$tmp" <<EOF
# Public front for the Pantanal gateway. TCP 8787 stays on 127.0.0.1.
server {
    listen 80;
    listen [::]:80;
    server_name ${names};

    location /v1/ {
        proxy_pass http://127.0.0.1:${GATEWAY_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        client_max_body_size 20m;
    }

    location = /healthz {
        proxy_pass http://127.0.0.1:${GATEWAY_PORT}/healthz;
    }
}
EOF
    if [[ -n "${TLS_CERT}" ]]; then
        as_root mkdir -p /var/www/certbot
        cat >> "$tmp" <<EOF

server {
    listen 80;
    listen [::]:80;
    server_name ${PUBLIC_HOST};

    location ^~ /.well-known/acme-challenge/ {
        root /var/www/certbot;
        default_type text/plain;
    }

    location / {
        return 301 https://\$host\$request_uri;
    }
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name ${PUBLIC_HOST};

    ssl_certificate     ${TLS_CERT};
    ssl_certificate_key ${TLS_KEY};
    ssl_protocols       TLSv1.2 TLSv1.3;

    client_max_body_size 20m;

    location /v1/ {
        proxy_pass http://127.0.0.1:${GATEWAY_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }

    location = /healthz {
        proxy_pass http://127.0.0.1:${GATEWAY_PORT}/healthz;
        proxy_set_header Host \$host;
    }
}
EOF
    fi
    as_root cp "$tmp" "$dest"
    as_root chmod 644 "$dest"
    rm -f "$tmp"
    if [[ -d /etc/nginx/sites-enabled && "$dest" == /etc/nginx/sites-available/pantanal-ai ]]; then
        as_root ln -sfn "$dest" /etc/nginx/sites-enabled/pantanal-ai
    fi
}

allow_public_web() {
    local https="${1:-}"
    if command -v ufw >/dev/null 2>&1 && as_root ufw status 2>/dev/null | grep -q 'Status: active'; then
        as_root ufw allow 80/tcp comment 'Pantanal AI' >/dev/null
        if [[ "$https" == https ]]; then
            as_root ufw allow 443/tcp comment 'Pantanal AI' >/dev/null
        fi
        log "防火墙已放行 80/tcp"
        [[ "$https" == https ]] && log "防火墙已放行 443/tcp"
        return 0
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && as_root firewall-cmd --state >/dev/null 2>&1; then
        as_root firewall-cmd --permanent --add-service=http >/dev/null
        if [[ "$https" == https ]]; then
            as_root firewall-cmd --permanent --add-service=https >/dev/null
        fi
        as_root firewall-cmd --reload >/dev/null
        log "防火墙已放行 HTTP"
        [[ "$https" == https ]] && log "防火墙已放行 HTTPS"
        return 0
    fi
    log "本机防火墙未拦截入站时，80 端口由 nginx 提供 /v1/ 与 /healthz"
}

publish_public() {
    local dest had_tls=""
    if [[ "$OS_FAMILY" != linux ]]; then
        log "公网入口需要 Linux 上的 nginx，把 80 端口的 /v1/ 与 /healthz 转到 127.0.0.1:${GATEWAY_PORT}"
        return 1
    fi
    apply_public_env
    if [[ -z "$PUBLIC_IP" ]]; then
        PUBLIC_IP=$(detect_public_ip || true)
    fi
    PUBLIC_IP=$(printf '%s' "$PUBLIC_IP" | tr -d '[:space:]')
    PUBLIC_HOST=$(normalize_host "$PUBLIC_HOST")
    valid_public_ip "$PUBLIC_IP" || {
        log "没有可用的公网 IPv4。设置 PANTANAL_PUBLIC_IP 后重新启动。"
        return 1
    }
    if [[ -n "$PUBLIC_HOST" ]] && ! valid_host "$PUBLIC_HOST"; then
        log "域名无效: ${PUBLIC_HOST}"
        return 1
    fi
    ensure_nginx || return 1
    dest=$(nginx_site_path) || {
        log "未找到 nginx 配置目录"
        return 1
    }
    TLS_CERT=""
    TLS_KEY=""
    if tls_for_host; then
        had_tls=https
    elif [[ -n "$PUBLIC_HOST" ]]; then
        log "域名 ${PUBLIC_HOST} 还没有 TLS 证书，80 端口转发 /v1/ 与 /healthz"
    fi
    if [[ -f "$dest" ]]; then
        as_root cp "$dest" "${dest}.bak"
    fi
    write_nginx_site "$dest"
    if ! as_root nginx -t; then
        if [[ -f "${dest}.bak" ]]; then
            as_root cp "${dest}.bak" "$dest"
        else
            as_root rm -f "$dest" /etc/nginx/sites-enabled/pantanal-ai
        fi
        log "nginx 配置无效，未重新加载"
        return 1
    fi
    if command -v systemctl >/dev/null 2>&1; then
        as_root systemctl enable nginx >/dev/null 2>&1 || true
        as_root systemctl reload nginx || as_root systemctl restart nginx
    else
        as_root nginx -s reload
    fi
    allow_public_web "$had_tls"
    save_ai_conf
    log "公网入口: http://${PUBLIC_IP}/v1/"
    log "健康检查: http://${PUBLIC_IP}/healthz"
    if [[ -n "$PUBLIC_HOST" && -n "$had_tls" ]]; then
        log "域名入口: https://${PUBLIC_HOST}/v1/"
        log "域名健康检查: https://${PUBLIC_HOST}/healthz"
    elif [[ -n "$PUBLIC_HOST" ]]; then
        log "域名入口: http://${PUBLIC_HOST}/v1/"
        log "域名健康检查: http://${PUBLIC_HOST}/healthz"
    fi
}

profile_id() {
    if [[ -n "$PROFILE_ID" ]]; then
        printf '%s\n' "$PROFILE_ID"
        return 0
    fi
    if [[ -n "$TIER" && "$TIER" != default ]]; then
        printf '%s\n' "$TIER"
        return 0
    fi
    printf '%s\n' "$PROVIDER"
}

provider_endpoint() {
    apply_public_env
    if [[ -z "$PUBLIC_IP" ]]; then
        PUBLIC_IP=$(detect_public_ip || true)
    fi
    PUBLIC_IP=$(printf '%s' "$PUBLIC_IP" | tr -d '[:space:]')
    PUBLIC_HOST=$(normalize_host "$PUBLIC_HOST")
    valid_public_ip "$PUBLIC_IP" || return 1
    TLS_CERT=""
    TLS_KEY=""
    if [[ -n "$PUBLIC_HOST" ]] && valid_host "$PUBLIC_HOST" && tls_for_host; then
        printf 'https://%s\n' "$PUBLIC_HOST"
        return 0
    fi
    if [[ -n "$PUBLIC_HOST" ]] && valid_host "$PUBLIC_HOST"; then
        printf 'http://%s\n' "$PUBLIC_HOST"
        return 0
    fi
    printf 'http://%s\n' "$PUBLIC_IP"
}

register_models() {
    local agent="$1" rpc="$2" key="$3" pid="$4" raw model
    local models=()
    IFS=',' read -ra models <<< "$MODELS"
    for raw in "${models[@]}"; do
        model=$(printf '%s' "$raw" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
        [[ -n "$model" ]] || continue
        "$agent" -cmd register-offering -rpc "$rpc" -model "$model" \
            -profile-id "$pid" -tier "$TIER" \
            -worker-key-file "$key" -passphrase-file "$PASS_FILE" \
            -price-in 1000000000000000 -price-out 2000000000000000 || return 1
    done
}

rpc_result() {
    local method="$1" params="${2:-[]}"
    curl -fsS -m 5 -X POST "$RPC_URL" \
        -H 'Content-Type: application/json' \
        -d "{\"jsonrpc\":\"2.0\",\"method\":\"${method}\",\"params\":${params},\"id\":1}" 2>/dev/null \
        | awk -F'"result":"' 'NF>1{split($2,a,"\""); print a[1]; exit}'
}

node_agent_ready() {
    local bin="$1" help
    help=$("$bin" -h 2>&1 || true)
    [[ "$help" == *"worker-key-file"* && "$help" == *"seat"* ]]
}

worker_ready_rpc() {
    local addr="$1"
    python3 - "$RPC_URL" "$addr" <<'PY'
import json, sys, urllib.request

def keccak256(data: bytes) -> bytes:
    def rot(x, n):
        return ((x << n) | (x >> (64 - n))) & 0xFFFFFFFFFFFFFFFF
    rc = [0x0000000000000001,0x0000000000008082,0x800000000000808A,0x8000000080008000,0x000000000000808B,0x0000000080000001,0x8000000080008081,0x8000000000008009,0x000000000000008A,0x0000000000000088,0x0000000080008009,0x000000008000000A,0x000000008000808B,0x800000000000008B,0x8000000000008089,0x8000000000008003,0x8000000000008002,0x8000000000000080,0x000000000000800A,0x800000008000000A,0x8000000080008081,0x8000000000008080,0x0000000080000001,0x8000000080008008]
    r = [[0,36,3,41,18],[1,44,10,45,2],[62,6,43,15,61],[28,55,25,21,56],[27,20,39,8,14]]
    st = [0]*25
    buf = bytearray(data); buf.append(0x01)
    while len(buf)%136 != 135: buf.append(0)
    buf.append(0x80)
    for off in range(0,len(buf),136):
        for i in range(17):
            st[i] ^= int.from_bytes(buf[off+i*8:off+i*8+8],'little')
        for rnd in range(24):
            c=[st[x]^st[x+5]^st[x+10]^st[x+15]^st[x+20] for x in range(5)]
            d=[c[(x-1)%5]^rot(c[(x+1)%5],1) for x in range(5)]
            for i in range(25): st[i]^=d[i%5]
            b=[0]*25
            for y in range(5):
                for x in range(5):
                    b[y+5*((2*x+3*y)%5)] = rot(st[x+5*y], r[x][y])
            for y in range(5):
                for x in range(5):
                    st[x+5*y] = b[x+5*y] ^ ((~b[(x+1)%5+5*y]) & b[(x+2)%5+5*y])
            st[0]^=rc[rnd]
    return b''.join(x.to_bytes(8,'little') for x in st[:4])

def call(rpc, to, data):
    req = urllib.request.Request(rpc, data=json.dumps({"jsonrpc":"2.0","method":"eth_call","params":[{"to":to,"data":data},"latest"],"id":1}).encode(), headers={"Content-Type":"application/json"})
    with urllib.request.urlopen(req, timeout=8) as resp:
        return json.load(resp).get("result") or "0x"

rpc, addr = sys.argv[1], sys.argv[2].lower().replace("0x","")
arg = addr.rjust(64, "0")
super_sel = keccak256(b"isActiveSuper(address)").hex()[:8]
node_sel = keccak256(b"getNode(address)").hex()[:8]
if int(call(rpc, "0x0000000000000000000000000000000000000600", "0x"+super_sel+arg), 16) == 1:
    raise SystemExit(0)
raw = call(rpc, "0x0000000000000000000000000000000000000600", "0x"+node_sel+arg)
raw = raw[2:]
if len(raw) < 64*6:
    raise SystemExit(1)
node = raw[24:64]
worker = int(raw[64*3:64*4], 16)
status = int(raw[64*4:64*5], 16)
if node != "0"*40 and worker == 1 and status == 0:
    raise SystemExit(0)
raise SystemExit(1)
PY
}

ensure_worker_ready() {
    local agent="$1" addr="$2" status node_type stake public_ip
    if worker_ready_rpc "$addr"; then
        return 0
    fi
    if node_agent_ready "$agent"; then
        status=$("$agent" -cmd node-status -rpc "$RPC_URL" -worker-key-file "$SEALER_KEY_FILE") || return 1
        if [[ "$status" == *"worker=true"* ]]; then
            return 0
        fi
        node_type="${PANTANAL_NODE_TYPE:-regular}"
        if [[ "$node_type" == super ]]; then
            stake="5000000000000000000000000"
        else
            node_type=regular
            stake="2000000000000000000000000"
        fi
        public_ip="$PUBLIC_IP"
        if [[ -z "$public_ip" ]]; then
            public_ip=$(detect_public_ip || true)
        fi
        if [[ "$status" != *"registered=true"* ]]; then
            [[ -n "$public_ip" ]] || {
                log "没有可用的公网 IP，不能登记节点"
                return 1
            }
            log "密封地址 ${addr} 还不是 AI worker，先质押并登记节点"
            if [[ "$node_type" == super ]]; then
                "$agent" -cmd register-node -rpc "$RPC_URL" -worker-key-file "$SEALER_KEY_FILE" \
                    -public-url "http://${public_ip}" -node-type super -ai-worker=true -stake "$stake" || return 1
            else
                "$agent" -cmd register-node -rpc "$RPC_URL" -worker-key-file "$SEALER_KEY_FILE" \
                    -public-url "http://${public_ip}" -node-type regular -ai-worker=true -stake "$stake" || return 1
            fi
        fi
        "$agent" -cmd seat -rpc "$RPC_URL" -worker-key-file "$SEALER_KEY_FILE" || return 1
        if worker_ready_rpc "$addr"; then
            return 0
        fi
        log "密封地址 ${addr} 仍不是可登记的 AI worker"
        return 1
    fi
    log "密封地址 ${addr} 还不是可登记的 AI worker，当前 pantanal-node-agent 不能补做节点登记"
    return 1
}

register_on_chain() {
    local endpoint agent pid block balance addr
    agent=$(ai_bin pantanal-node-agent) || {
        log "未安装 pantanal-node-agent"
        return 1
    }
    pid=$(profile_id)
    PROFILE_ID=$pid
    endpoint=$(provider_endpoint) || {
        log "没有可对外登记的 Gateway 地址"
        return 1
    }
    block=$(rpc_result eth_blockNumber) || true
    if [[ ! "$block" =~ ^0x[0-9a-fA-F]+$ ]]; then
        log "本机 RPC 没有返回区块高度，不能登记 AI 提供商"
        return 1
    fi
    if [[ "$block" == "0x0" ]]; then
        log "本机高度仍是 0，链还没有同步或出块，不能登记 AI 提供商"
        return 1
    fi
    addr=$(worker_address) || return 1
    balance=$(rpc_result eth_getBalance "[\"${addr}\",\"latest\"]") || true
    if [[ ! "$balance" =~ ^0x[0-9a-fA-F]+$ ]]; then
        log "本机 RPC 没有返回密封地址余额，不能登记 AI 提供商"
        return 1
    fi
    if [[ "$balance" == "0x0" ]]; then
        log "密封地址 ${addr} 余额为 0，不能支付登记交易"
        return 1
    fi
    if ! ensure_worker_ready "$agent" "$addr"; then
        return 1
    fi
    log "登记 AI 提供商 ${endpoint}"
    "$agent" -cmd register -rpc "$RPC_URL" -public-url "$endpoint" \
        -worker-key-file "$SEALER_KEY_FILE" -passphrase-file "$PASS_FILE" \
        -profile-id "$pid" \
        -price-in 1000000000000000 -price-out 2000000000000000 || return 1
    register_models "$agent" "$RPC_URL" "$SEALER_KEY_FILE" "$pid" || return 1
    log "链上已登记 AI 提供商 ${endpoint}"
}

ensure_check_scripts() {
    local home dest name
    home=$(cd "$(dirname "$0")" && pwd)
    if [[ -f "${home}/checks/run.sh" && -f "${home}/checks/common.sh" ]]; then
        CHECK_DIR="${home}/checks"
        return 0
    fi
    dest="${home}/checks"
    if ! mkdir -p "$dest" 2>/dev/null; then
        dest="${DATADIR}/checks"
        mkdir -p "$dest"
    fi
    command -v curl >/dev/null 2>&1 || {
        log "需要 curl 才能下载检测脚本"
        return 1
    }
    for name in common.sh clock.sh disk.sh ports.sh firewall.sh peers.sh sync.sh seal.sh ai.sh run.sh; do
        if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 30 \
            -o "${dest}/${name}" "${SCRIPT_RAW}/checks/${name}?t=$(date +%s)"; then
            if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 30 \
                -o "${dest}/${name}" "${SCRIPT_PAGES}/checks/${name}?t=$(date +%s)"; then
                log "下载检测脚本失败: checks/${name}"
                return 1
            fi
        fi
        chmod 755 "${dest}/${name}" 2>/dev/null || true
    done
    CHECK_DIR="$dest"
}

run_server_checks() {
    local mode="${1:-}"
    ensure_check_scripts || return 1
    if [[ "$mode" == "--fix" ]]; then
        bash "${CHECK_DIR}/run.sh" --fix
    else
        bash "${CHECK_DIR}/run.sh"
    fi
}

run_ai_install_checks() {
    ensure_check_scripts || return 1
    bash "${CHECK_DIR}/run.sh" --fix clock disk ports firewall peers sync ai
}

repair_ai_if_needed() {
    local gw agent
    gw=$(health_code "$GATEWAY_PORT")
    agent=$(health_code "$AGENT_PORT")
    if [[ "$gw" == "200" && "$agent" == "200" ]]; then
        return 0
    fi
    log "AI 健康检查未通过，正在按已保存配置重新拉起"
    load_ai_conf
    fill_empty_defaults || return 1
    start_command
}

launch_ai() {
    write_node_secret || return 1
    log "节点地址: ${NODE_ADDRESS}"
    PROFILE_ID=$(profile_id)
    store_profile
    if [[ "$AI_UPDATED" != 1 ]] && ! config_changed && ai_running; then
        log "AI 服务已在运行 (Gateway PID $(running_pid "$GATEWAY_PID"), Node Agent PID $(running_pid "$AGENT_PID"))"
        register_on_chain || return 1
        finish_public
        run_ai_install_checks
        return $?
    fi
    if ai_running || running_pid "$GATEWAY_PID" >/dev/null || running_pid "$AGENT_PID" >/dev/null; then
        stop_ai
    fi
    if ! start_processes; then
        stop_ai
        return 1
    fi
    if ! wait_healthy; then
        stop_ai
        return 1
    fi
    register_on_chain || return 1
    runtime_stamp > "$RUN_STAMP"
    log "AI 服务已启动"
    log "Gateway: http://127.0.0.1:${GATEWAY_PORT}"
    log "Node Agent: http://127.0.0.1:${AGENT_PORT}"
    log "RPC: ${RPC_URL}"
    log "日志: ${GATEWAY_LOG} ${AGENT_LOG}"
    finish_public
    run_ai_install_checks
}

finish_public() {
    if docker_front_present; then
        log "公网 /v1/ 与 /healthz 由现有 Nginx 转到 127.0.0.1:${GATEWAY_PORT}"
        return 0
    fi
    publish_public
}

install_ai() {
    local interactive="${1:-}"
    configure_ai "$interactive" || return 1
    sync_ai || return 1
    launch_ai
}

start_command() {
    load_ai_conf
    fill_empty_defaults || return 1
    save_ai_conf
    secret_ok "$UPSTREAM_FILE" 8 || {
        log "还没有上游 Key。先执行安装。"
        return 1
    }
    secret_ok "$PASS_FILE" 8 || {
        log "还没有 keystore 口令。先执行安装。"
        return 1
    }
    secret_ok "$GATEWAY_SECRET_FILE" 16 || {
        log "还没有 Gateway 主密钥。先执行安装。"
        return 1
    }
    ensure_sealer || return 1
    clear_secret_env
    sync_ai || return 1
    launch_ai
}

health_code() {
    local port="$1"
    curl -sS -m 2 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/healthz" 2>/dev/null || true
}

show_status() {
    local pid code
    load_ai_conf
    log "=== Pantanal AI ==="
    log "系统: ${OS_ID} ${ARCH}"
    if pid=$(running_pid "$GATEWAY_PID"); then
        log "Gateway 运行中 (PID ${pid})"
    else
        log "Gateway 未运行"
    fi
    if pid=$(running_pid "$AGENT_PID"); then
        log "Node Agent 运行中 (PID ${pid})"
    else
        log "Node Agent 未运行"
    fi
    if command -v curl >/dev/null 2>&1; then
        code=$(health_code "$GATEWAY_PORT")
        log "Gateway /healthz: ${code:-无响应}"
        code=$(health_code "$AGENT_PORT")
        log "Node Agent /healthz: ${code:-无响应}"
    fi
    log "上游提供商: ${PROVIDER:-未配置}"
    log "上游: ${UPSTREAM:-未配置}"
    log "模型: ${MODELS:-未配置}"
    log "档位: ${TIER:-未配置}"
    if secret_ok "$GATEWAY_SECRET_FILE" 16; then
        log "Gateway 主密钥: 已配置"
    else
        log "Gateway 主密钥: 不可用"
    fi
    if secret_ok "$UPSTREAM_FILE" 8; then
        log "上游 Key: 已配置"
    else
        log "上游 Key: 不可用"
    fi
    if sealer_key_ok && ai_installed; then
        if NODE_ADDRESS=$(worker_address 2>/dev/null); then
            log "节点地址: ${NODE_ADDRESS}"
        fi
    elif sealer_key_ok; then
        log "密封密钥: 已配置"
    else
        log "密封密钥: 不可用"
    fi
    if [[ -n "$PUBLIC_IP" ]]; then
        log "公网入口: http://${PUBLIC_IP}/v1/"
    else
        log "公网入口: 未配置"
    fi
    if [[ -n "$PUBLIC_HOST" ]]; then
        log "域名: ${PUBLIC_HOST}"
    fi
    log "数据目录: ${DATADIR}"
    log "Gateway 日志: ${GATEWAY_LOG}"
    log "Node Agent 日志: ${AGENT_LOG}"
    run_server_checks || true
}

monitor() {
    load_ai_conf
    fill_empty_defaults || return 1
    save_ai_conf
    secret_ok "$UPSTREAM_FILE" 8 || {
        log "还没有上游 Key，巡检不启动 AI 服务"
        return 1
    }
    secret_ok "$PASS_FILE" 8 || {
        log "还没有 keystore 口令，巡检不启动 AI 服务"
        return 1
    }
    secret_ok "$GATEWAY_SECRET_FILE" 16 || {
        log "还没有 Gateway 主密钥，巡检不启动 AI 服务"
        return 1
    }
    ensure_sealer || return 1
    clear_secret_env
    sync_ai || return 1
    if [[ "$AI_UPDATED" == 1 ]]; then
        log "已覆盖新版本，正在重启"
        stop_ai
    fi
    launch_ai
}

guide_start() {
    load_ai_conf
    fill_empty_defaults || return 1
    if [[ ! -f "$AI_CONF" ]]; then
        install_ai interactive
        return
    fi
    local choice
    choice=$(prompt_choice "启动方式" \
        "使用上次的设置（${PROVIDER} / ${MODELS}）" \
        "重新选择提供商并更新密钥")
    if [[ "$choice" == 2 ]]; then
        install_ai interactive
        return
    fi
    start_command
}

interactive_menu() {
    local choice
    while true; do
        choice=$(prompt_choice "Pantanal AI 服务" \
            "安装或更新并启动" \
            "启动已安装的 AI 服务" \
            "停止" \
            "查看状态" \
            "检测并修复" \
            "退出")
        case "$choice" in
            1)
                if ! install_ai interactive; then
                    log "安装或更新 AI 服务失败"
                fi
                ;;
            2)
                if ! guide_start; then
                    log "启动 AI 服务失败"
                fi
                ;;
            3)
                if ! stop_ai; then
                    log "停止 AI 服务失败"
                fi
                ;;
            4)
                if ! show_status; then
                    log "查看 AI 状态失败"
                fi
                ;;
            5)
                if ! run_server_checks --fix; then
                    repair_ai_if_needed || true
                    if ! run_server_checks --fix; then
                        log "检测发现仍未修复的问题"
                    fi
                fi
                ;;
            6) return 0 ;;
        esac
        printf '\n' >/dev/tty
    done
}

show_help() {
    cat <<EOF
Pantanal AI 服务

在节点数据目录上安装 Gateway 与 Node Agent，并启动。
源码树 ${CHAIN_ROOT} 存在时从源码编译并在程序变更后重启。源码树不存在时使用 Release。
8787 与 8788 只监听本机。已有 Nginx 时由它转发 /v1/ 与 /healthz。没有这份 Nginx 时，系统 nginx 转发 80 和 443。
进程健康后用密封密钥文件登记 AI 提供商和每个模型的 offering。endpoint 为 https://域名、http://域名 或 http://公网IP。链上读回该地址后启动才算完成。

用法: $(basename "$0") <command>

  install             安装并启动。终端中运行且不带其他参数时进入选择菜单
  start               沿用已保存的提供商、模型和密钥启动
  stop                停止 Gateway、Node Agent 和结算伴随进程
  status              查看进程、/healthz 和密钥文件是否可用，并做只读检测
  check               检测本机时钟、磁盘、端口、防火墙、对端、同步、出块和 AI
  check --fix         检测并自动修复本机能修的问题
  monitor             巡检。有新版本时覆盖并重启，退出后按已保存的配置拉起
  help                显示此说明

当前系统 ${OS_ID} (${ARCH})。数据目录 ${DATADIR}，程序目录 ${BIN_DIR}。
Gateway: 127.0.0.1:${GATEWAY_PORT}
Node Agent: 127.0.0.1:${AGENT_PORT}
RPC: ${RPC_URL}
发布包: ${RELEASE_BASE}/pantanal-ai-<os>-<arch>.tar.gz 或 .zip

密封密钥使用 ${SEALER_KEY_FILE}。安装脚本不生成该私钥。
没有可用密封密钥时不启动。该文件同时作为 Worker 私钥和结算提议者私钥。

上游 Key 写入 ${UPSTREAM_FILE}。
keystore 口令写入 ${PASS_FILE}。
Gateway 主密钥写入 ${GATEWAY_SECRET_FILE}。节点进程使用由主密钥和密封密钥地址派生的 nodeSecret。
这些文件权限均为仅所有者可读。内容不进入命令行，也不写入日志。
已有合法文件时直接使用，环境变量不会覆盖它。

非交互安装可事先设置：
  PANTANAL_UPSTREAM_KEY     上游 Key，至少 8 个字符
  PANTANAL_KEYSTORE_PASS    keystore 口令，至少 8 个字符
  PANTANAL_GATEWAY_SECRET   已有主密钥，至少 16 个字符。未设置且文件不存在时生成本机主密钥
  PANTANAL_AI_PROVIDER      上游提供商，默认 openai
  PANTANAL_AI_UPSTREAM      上游地址。提供商是 deepseek 时为 https://api.deepseek.com，其余为 https://api.guanma.top
  PANTANAL_AI_MODELS        逗号分隔的模型。OpenAI 默认 gpt-4o-mini，DeepSeek 默认 deepseek-chat
  PANTANAL_AI_TIER          档位，默认 default
  PANTANAL_AI_PROFILE       profile 编号。留空时按提供商或档位生成
  PANTANAL_AI_LABEL         显示名称
  PANTANAL_PUBLIC_IP        公网 IPv4。未设置时向公网查询本机地址
  PANTANAL_PUBLIC_HOST      域名。留空时只发布公网 IP 的 80 端口
  PANTANAL_TLS_CERT         域名证书。未设置时使用 /etc/letsencrypt/live/<域名>/
  PANTANAL_TLS_KEY          域名私钥
EOF
}

main() {
    local command="${1:-}"
    case "$command" in
        "")
            if have_tty; then
                interactive_menu
            else
                install_ai
            fi
            ;;
        install)
            if [[ -z "${2:-}" ]] && have_tty; then
                interactive_menu
            else
                install_ai
            fi
            ;;
        start)
            start_command
            ;;
        stop)
            stop_ai
            ;;
        status)
            show_status
            ;;
        check)
            if [[ "${2:-}" == "--fix" ]]; then
                if ! run_server_checks --fix; then
                    repair_ai_if_needed || true
                    run_server_checks --fix
                    return $?
                fi
            else
                run_server_checks
            fi
            ;;
        monitor)
            monitor
            ;;
        help|--help|-h)
            show_help
            ;;
        *)
            log "未知命令: $command"
            show_help
            return 1
            ;;
    esac
}

detect_platform || exit 1
main "$@"
