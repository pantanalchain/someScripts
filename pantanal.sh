#!/bin/bash
# Pantanal 公链节点安装与管理。
#
# 直接运行时选择部署模式，并设置手机控制台口令。
# 部署模式：同步节点、归档节点、出块节点、归档出块节点。
# 出块模式可以输入私钥，或读取密钥文件，或跳过账户创建。
# 安装脚本不生成私钥，也不生成账户。
# 跳过时部署模式保持不变。账户稍后由运营者执行 geth account new 生成。
# 提供的私钥写入数据目录 sealer.key，权限仅所有者可读。
# 发现更新的 Release 时覆盖已安装的 geth，并重启节点。
# --Pantanal 写入 NetworkId 1122、创世块和公网 bootnode。同步模式为 full。
# 按本机系统选择目录、发布包和防火墙：Ubuntu、Debian、Fedora、RHEL、macOS、Windows。

set -euo pipefail

RELEASE_BASE="https://github.com/pantanalchain/someScripts/releases/latest/download"
RELEASE_API="https://api.github.com/repos/pantanalchain/someScripts/releases/latest"
FIREWALL_URL="https://pantanalchain.github.io/someScripts/setup_firewall.sh"
SCRIPT_RAW="https://raw.githubusercontent.com/pantanalchain/someScripts/main"
SCRIPT_PAGES="https://pantanalchain.github.io/someScripts"
CHECK_DIR=""
P2P_PORT=30303
HTTP_ADDR="127.0.0.1"
HTTP_PORT=8545
HTTP_API="eth,net,web3"
WS_PORT=8555
CONSOLE_PORT=8790
GENESIS_MARK="052983530dc08d0b92d7dbd953f47962f8819d7ddc758e71962ac96f549b8ef0"

GETH_UPDATED=0
GCMODE=full
SEALER=off
SEALER_KEY_FILE=""
CONSOLE=local
CONSOLE_PASSWORD_FILE=""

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
    LOG_FILE="${DATADIR}/geth.log"
    PID_FILE="${DATADIR}/geth.pid"
    STAMP_FILE="${DATADIR}/geth.release"
    RUN_MODE_FILE="${DATADIR}/geth.mode"
    NODE_CONF="${DATADIR}/node.conf"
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
    local first second
    while true; do
        printf '%s' "$1" >/dev/tty
        IFS= read -rs first </dev/tty || return 1
        printf '\n请再次输入: ' >/dev/tty
        IFS= read -rs second </dev/tty || return 1
        printf '\n' >/dev/tty
        if [[ ${#first} -ge 8 && "$first" == "$second" ]]; then
            printf '%s' "$first"
            return 0
        fi
        printf '两次输入不一致，或口令少于 8 个字符\n' >/dev/tty
    done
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
    printf 'geth-%s-%s.%s\n' "$os" "$ARCH" "$ext"
}

geth_path() {
    if [[ -x "${BIN_DIR}/geth" ]]; then
        printf '%s\n' "${BIN_DIR}/geth"
    elif [[ -x "${BIN_DIR}/geth.exe" ]]; then
        printf '%s\n' "${BIN_DIR}/geth.exe"
    else
        return 1
    fi
}

read_geth_genesis() {
    local bin="$1" dir pid hash="" i
    command -v curl >/dev/null 2>&1 || return 1
    dir=$(mktemp -d)
    "$bin" --Pantanal --datadir "$dir" --port 0 --http --http.addr 127.0.0.1 \
        --http.port 18545 --http.api eth --maxpeers 0 --nodiscover --ipcdisable \
        --authrpc.port 18551 >/dev/null 2>&1 &
    pid=$!
    for i in 1 2 3 4 5 6 7 8 9 10; do
        hash=$(curl -fsS -m 1 -X POST "http://127.0.0.1:18545" \
            -H 'Content-Type: application/json' \
            -d '{"jsonrpc":"2.0","method":"eth_getBlockByNumber","params":["0x0",false],"id":1}' 2>/dev/null \
            | awk -F'"hash":"' 'NF>1{split($2,a,"\""); print a[1]; exit}' || true)
        if [[ "$hash" =~ ^0x[0-9a-fA-F]{64}$ ]]; then
            break
        fi
        hash=""
        sleep 1
    done
    kill "$pid" 2>/dev/null || true
    for i in 1 2 3 4 5; do
        kill -0 "$pid" 2>/dev/null || break
        sleep 1
    done
    kill -9 "$pid" 2>/dev/null || true
    rm -rf "$dir"
    [[ "$hash" =~ ^0x[0-9a-fA-F]{64}$ ]] || return 1
    printf '%s\n' "$hash"
}

geth_has_genesis() {
    local hash
    [[ -n "$1" && -x "$1" ]] || return 1
    if grep -a -q "$GENESIS_MARK" "$1"; then
        return 0
    fi
    hash=$(read_geth_genesis "$1") || return 1
    [[ "${hash#0x}" == "$GENESIS_MARK" ]]
}

resolve_geth() {
    local candidate
    for candidate in "${PANTANAL_GETH:-}" "/pantanal/pantanalchain/geth"; do
        if [[ -n "$candidate" && -x "$candidate" ]] && geth_has_genesis "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    if candidate=$(geth_path 2>/dev/null) && geth_has_genesis "$candidate"; then
        printf '%s\n' "$candidate"
        return 0
    fi
    return 1
}

binary_commit() {
    "$1" version 2>/dev/null | awk -F': ' '/^Git Commit:/{print $2; exit}'
}

binary_version() {
    "$1" version 2>/dev/null | awk -F': ' '/^Version:/{print $2; exit}'
}

ensure_datadir() {
    if [[ "$DATADIR" == /data/* ]]; then
        as_root mkdir -p "$DATADIR"
        as_root chown "$(id -u):$(id -g)" "$DATADIR"
    else
        mkdir -p "$DATADIR"
    fi
}

load_node_conf() {
    GCMODE=full
    SEALER=off
    SEALER_ACCOUNT=now
    SEALER_KEY_FILE="${DATADIR}/sealer.key"
    CONSOLE=local
    CONSOLE_PASSWORD_FILE="${DATADIR}/console.password"
    [[ -f "$NODE_CONF" ]] || return 0
    local key value
    while IFS='=' read -r key value; do
        case "$key" in
            GCMODE) GCMODE=$value ;;
            SEALER) SEALER=$value ;;
            SEALER_ACCOUNT) SEALER_ACCOUNT=$value ;;
            SEALER_KEY_FILE) SEALER_KEY_FILE=$value ;;
            CONSOLE) CONSOLE=$value ;;
            CONSOLE_PASSWORD_FILE) CONSOLE_PASSWORD_FILE=$value ;;
        esac
    done < "$NODE_CONF"
    [[ "$GCMODE" == archive ]] || GCMODE=full
    [[ "$SEALER" == on ]] || SEALER=off
    [[ "$SEALER_ACCOUNT" == later ]] || SEALER_ACCOUNT=now
    [[ -n "$SEALER_KEY_FILE" ]] || SEALER_KEY_FILE="${DATADIR}/sealer.key"
    CONSOLE=local
}

save_node_conf() {
    ensure_datadir
    SEALER_KEY_FILE="${DATADIR}/sealer.key"
    umask 077
    cat > "$NODE_CONF" <<EOF
GCMODE=${GCMODE}
SEALER=${SEALER}
SEALER_ACCOUNT=${SEALER_ACCOUNT}
SEALER_KEY_FILE=${SEALER_KEY_FILE}
CONSOLE=${CONSOLE}
CONSOLE_PASSWORD_FILE=${CONSOLE_PASSWORD_FILE}
EOF
    chmod 600 "$NODE_CONF"
}

apply_deploy_mode() {
    local mode
    mode=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
    case "$mode" in
        full|sync)
            GCMODE=full
            SEALER=off
            ;;
        archive)
            GCMODE=archive
            SEALER=off
            ;;
        seal)
            GCMODE=full
            SEALER=on
            ;;
        archive-seal|archive_seal)
            GCMODE=archive
            SEALER=on
            ;;
        *)
            return 1
            ;;
    esac
}

mode_label() {
    if [[ "$SEALER" == on && "$GCMODE" == archive ]]; then
        printf '归档出块节点'
    elif [[ "$SEALER" == on ]]; then
        printf '出块节点'
    elif [[ "$GCMODE" == archive ]]; then
        printf '归档节点'
    else
        printf '同步节点'
    fi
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

read_sealer_hex() {
    local file="$1" raw
    [[ -n "$file" && -f "$file" && -r "$file" ]] || return 1
    raw=$(head -c 256 < "$file" | tr -d '[:space:]') || return 1
    normalize_sealer_hex "$raw"
}

sealer_key_ok() {
    local mode
    SEALER_KEY_FILE="${DATADIR}/sealer.key"
    [[ -f "$SEALER_KEY_FILE" ]] || return 1
    mode=$(file_mode "$SEALER_KEY_FILE")
    [[ "$mode" == "600" ]] || return 1
    read_sealer_hex "$SEALER_KEY_FILE" >/dev/null
}

write_sealer_hex() {
    local hex
    hex=$(normalize_sealer_hex "$1") || return 1
    ensure_datadir
    SEALER_KEY_FILE="${DATADIR}/sealer.key"
    umask 077
    printf '%s\n' "$hex" > "$SEALER_KEY_FILE"
    chmod 600 "$SEALER_KEY_FILE"
    unset hex
    SEALER_ACCOUNT=now
    log "已写入验证节点私钥，权限仅所有者可读"
}

skip_sealer_account() {
    SEALER_ACCOUNT=later
    log "部署模式保持为$(mode_label)。安装脚本不生成账户。"
    if sealer_key_ok; then
        log "已有密封密钥继续使用"
        return 0
    fi
    log "稍后在本机生成账户: geth account new --datadir ${DATADIR}"
}

install_sealer_key() {
    local hex
    hex=$(read_sealer_hex "$1") || return 1
    write_sealer_hex "$hex"
    unset hex
}

install_sealer_source() {
    local src="$1"
    if [[ -n "$src" && -f "$src" && -r "$src" ]]; then
        install_sealer_key "$src"
        return
    fi
    write_sealer_hex "$src"
}

prompt_sealer_privkey() {
    local first second
    while true; do
        printf '验证节点私钥（64 位十六进制，输入不回显）: ' >/dev/tty
        IFS= read -rs first </dev/tty || return 1
        printf '\n请再次输入: ' >/dev/tty
        IFS= read -rs second </dev/tty || return 1
        printf '\n' >/dev/tty
        if [[ -n "$first" && "$first" == "$second" ]] && write_sealer_hex "$first"; then
            unset first second
            return 0
        fi
        unset first second
        printf '两次输入不一致，或不是 64 位十六进制私钥\n' >/dev/tty
    done
}

prompt_sealer_key() {
    local path
    while true; do
        printf '验证节点私钥文件路径: ' >/dev/tty
        IFS= read -r path </dev/tty || return 1
        if [[ -n "$path" ]] && install_sealer_key "$path"; then
            return 0
        fi
        printf '文件不存在，或内容不是 64 位十六进制私钥\n' >/dev/tty
    done
}

choose_sealer_input() {
    local choice
    choice=$(prompt_choice "验证节点账户" \
        "输入私钥" \
        "使用密钥文件" \
        "跳过创建账户，稍后在 geth 中生成")
    case "$choice" in
        2) prompt_sealer_key ;;
        3) skip_sealer_account ;;
        *) prompt_sealer_privkey ;;
    esac
}

apply_explicit_sealer_key() {
    local env_key="${PANTANAL_SEALER_KEY:-}"
    [[ "$SEALER" == on && -n "$env_key" ]] || return 0
    if install_sealer_source "$env_key"; then
        return 0
    fi
    log "PANTANAL_SEALER_KEY 不是有效的私钥或密钥文件"
    return 1
}

explain_sealer_key() {
    local mode
    if [[ ! -f "$SEALER_KEY_FILE" ]]; then
        log "出块模式需要运营者提供的验证节点私钥。安装脚本不生成私钥。可在终端中输入，把私钥或密钥文件路径放在 PANTANAL_SEALER_KEY，事先写入 ${SEALER_KEY_FILE}，或设置 PANTANAL_SEALER_ACCOUNT=skip 后执行 geth account new --datadir ${DATADIR}。私钥不进入命令行，也不写入 geth.log。"
        return 0
    fi
    mode=$(file_mode "$SEALER_KEY_FILE")
    if [[ "$mode" != "600" ]]; then
        log "密封密钥文件权限必须仅为所有者可读: ${SEALER_KEY_FILE}"
        return 0
    fi
    log "密封密钥内容不是 64 位十六进制私钥: ${SEALER_KEY_FILE}"
}

ensure_sealer_key() {
    local env_key="${PANTANAL_SEALER_KEY:-}" env_account="${PANTANAL_SEALER_ACCOUNT:-}"
    SEALER_KEY_FILE="${DATADIR}/sealer.key"
    if [[ "$SEALER" != on ]]; then
        return 0
    fi
    case "$env_account" in
        skip|later) SEALER_ACCOUNT=later ;;
    esac
    if sealer_key_ok; then
        SEALER_ACCOUNT=now
        return 0
    fi
    if [[ -n "$env_key" ]]; then
        if install_sealer_source "$env_key" && sealer_key_ok; then
            return 0
        fi
        log "PANTANAL_SEALER_KEY 不是有效的私钥或密钥文件"
    fi
    if [[ "$SEALER_ACCOUNT" == later ]]; then
        log "部署模式保持为$(mode_label)。安装脚本不生成账户。"
        log "稍后在本机生成账户: geth account new --datadir ${DATADIR}"
        return 0
    fi
    if [[ -f "$SEALER_KEY_FILE" ]]; then
        explain_sealer_key
    fi
    if have_tty; then
        choose_sealer_input
        return $?
    fi
    explain_sealer_key
    return 1
}

configure_sealer_interactive() {
    local choice
    [[ "$SEALER" == on ]] || return 0
    if sealer_key_ok; then
        choice=$(prompt_choice "本机已有验证节点账户" \
            "继续使用" \
            "输入新的私钥" \
            "更换密钥文件" \
            "跳过创建账户，稍后在 geth 中生成")
        case "$choice" in
            2) prompt_sealer_privkey ;;
            3) prompt_sealer_key ;;
            4) skip_sealer_account ;;
            *) return 0 ;;
        esac
        return $?
    fi
    choose_sealer_input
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

console_password_mode() {
    file_mode "$CONSOLE_PASSWORD_FILE"
}

console_password_ok() {
    local mode secret
    [[ -f "$CONSOLE_PASSWORD_FILE" ]] || return 1
    mode=$(console_password_mode)
    [[ "$mode" == "600" ]] || return 1
    IFS= read -r secret < "$CONSOLE_PASSWORD_FILE" || return 1
    [[ ${#secret} -ge 8 ]]
}

write_console_password() {
    local secret="$1"
    ensure_datadir
    CONSOLE_PASSWORD_FILE="${DATADIR}/console.password"
    umask 077
    printf '%s\n' "$secret" > "$CONSOLE_PASSWORD_FILE"
    chmod 600 "$CONSOLE_PASSWORD_FILE"
}

save_console_password() {
    local secret
    secret=$(prompt_secret "手机控制台口令（至少 8 位）: ") || return 1
    [[ ${#secret} -ge 8 ]] || return 1
    write_console_password "$secret"
}

ensure_console_password() {
    CONSOLE=local
    CONSOLE_PASSWORD_FILE="${DATADIR}/console.password"
    if console_password_ok; then
        return 0
    fi
    local env_secret="${PANTANAL_CONSOLE_PASSWORD:-}"
    if [[ ${#env_secret} -ge 8 ]]; then
        write_console_password "$env_secret"
        return 0
    fi
    if have_tty; then
        save_console_password || return 1
        return 0
    fi
    log "部署节点必须设置手机控制台口令。在终端中输入，或提供至少 8 位的 PANTANAL_CONSOLE_PASSWORD。口令写入 ${CONSOLE_PASSWORD_FILE}，不进入命令行。"
    return 1
}

choose_deploy_mode() {
    local choice
    choice=$(prompt_choice "选择部署模式" \
        "同步节点：只保留当前状态，不出块" \
        "归档节点：保留全部历史状态，不出块" \
        "出块节点：只保留当前状态，用自己的私钥作为验证节点账户" \
        "归档出块节点：保留全部历史状态，用自己的私钥作为验证节点账户")
    case "$choice" in
        2) apply_deploy_mode archive ;;
        3) apply_deploy_mode seal ;;
        4) apply_deploy_mode archive-seal ;;
        *) apply_deploy_mode full ;;
    esac
    log "部署模式: $(mode_label)"
}

require_console_password() {
    CONSOLE=local
    CONSOLE_PASSWORD_FILE="${DATADIR}/console.password"
    save_console_password
    log "手机控制台: 127.0.0.1:${CONSOLE_PORT}"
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

download_release() {
    local asset="$1"
    command -v curl >/dev/null 2>&1 || {
        log "需要 curl"
        return 1
    }
    DL_DIR=$(mktemp -d)
    local archive="${DL_DIR}/${asset}" bin=""
    log "下载最新 geth: ${RELEASE_BASE}/${asset}"
    curl -fL --retry 3 --retry-delay 2 -o "$archive" "${RELEASE_BASE}/${asset}"
    case "$asset" in
        *.tar.gz) tar -xzf "$archive" -C "$DL_DIR" ;;
        *.zip)
            if command -v unzip >/dev/null 2>&1; then
                unzip -qo "$archive" -d "$DL_DIR"
            else
                python3 -m zipfile -e "$archive" "$DL_DIR"
            fi
            ;;
    esac
    local nested=""
    nested=$(find "$DL_DIR" -type f -name program.tar.gz | head -n 1 || true)
    if [[ -n "$nested" ]]; then
        tar -xzf "$nested" -C "$DL_DIR"
    fi
    while IFS= read -r candidate; do
        bin=$candidate
        break
    done < <(find "$DL_DIR" -type f \( -name geth -o -name geth.exe \))
    if [[ -z "$bin" ]]; then
        rm -rf "$DL_DIR"
        DL_DIR=""
        log "发布包中没有 geth"
        return 1
    fi
    DL_BIN=$bin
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

place_geth() {
    local bin="$1" name dest
    name=$(basename "$bin")
    dest="${BIN_DIR}/${name}"
    replace_bin "$bin" "$dest"
    log "已安装 $(binary_version "$dest") $(binary_commit "$dest")"
    log "路径: $dest"
}

write_stamp() {
    local meta="$1" commit="$2"
    ensure_datadir
    printf '%s %s\n' "$meta" "$commit" > "$STAMP_FILE"
}

sync_geth() {
    local asset meta installed="" old_commit="" new_commit="" new_version=""
    GETH_UPDATED=0
    asset=$(platform_asset)
    meta=$(remote_asset_meta "$asset" || true)
    if installed=$(geth_path 2>/dev/null); then
        old_commit=$(binary_commit "$installed" || true)
    fi
    if [[ -n "$installed" && -n "$meta" && -f "$STAMP_FILE" ]]; then
        if [[ "$(awk '{print $1, $2}' "$STAMP_FILE")" == "$meta" ]]; then
            log "geth 已是最新版本 $(binary_version "$installed")"
            return 0
        fi
    fi
    if [[ -n "$installed" && -z "$meta" ]]; then
        log "无法查询最新 Release，继续使用已安装的 geth"
        return 0
    fi
    download_release "$asset"
    if ! geth_has_genesis "$DL_BIN"; then
        log "发布包不是当前创世的 geth。需要创世哈希 0x${GENESIS_MARK} 的程序"
        rm -rf "$DL_DIR"
        DL_DIR=""
        if resolve_geth >/dev/null; then
            log "继续使用已找到的当前创世 geth"
            return 0
        fi
        log "没有当前创世的 geth。发布包不能用于当前创世。"
        return 1
    fi
    new_commit=$(binary_commit "$DL_BIN" || true)
    new_version=$(binary_version "$DL_BIN" || true)
    if [[ -n "$installed" && -n "$old_commit" && "$old_commit" == "$new_commit" ]]; then
        log "发布包与当前 geth 相同 (${new_version})"
        [[ -n "$meta" ]] && write_stamp "$meta" "$new_commit"
        rm -rf "$DL_DIR"
        DL_DIR=""
        return 0
    fi
    if [[ -n "$installed" ]]; then
        log "发现新版本，覆盖安装并重启 geth"
        log "当前 $(binary_version "$installed") ${old_commit}"
        log "最新 ${new_version} ${new_commit}"
        stop_geth
    else
        log "安装 geth ${new_version} ${new_commit}"
    fi
    place_geth "$DL_BIN"
    [[ -n "$meta" ]] && write_stamp "$meta" "$new_commit"
    rm -rf "$DL_DIR"
    DL_DIR=""
    GETH_UPDATED=1
}

running_pid() {
    if [[ -f "$PID_FILE" ]]; then
        local pid
        pid=$(cat "$PID_FILE")
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            printf '%s\n' "$pid"
            return 0
        fi
    fi
    return 1
}

stop_geth() {
    local pid
    if ! pid=$(running_pid); then
        log "geth 未运行"
        rm -f "$PID_FILE"
        return 0
    fi
    log "正在停止 geth (PID ${pid})"
    kill "$pid" 2>/dev/null || true
    local i
    for i in 1 2 3 4 5; do
        if ! kill -0 "$pid" 2>/dev/null; then
            rm -f "$PID_FILE"
            log "geth 已停止"
            return 0
        fi
        sleep 1
    done
    kill -9 "$pid" 2>/dev/null || true
    rm -f "$PID_FILE"
    log "geth 已强制停止"
}

console_args() {
    CONSOLE_ARGS=()
    if ! console_password_ok; then
        log "手机控制台口令文件不可用。文件必须仅所有者可读，口令至少 8 个字符。"
        return 1
    fi
    CONSOLE_ARGS+=(--pantanal.console.port "$CONSOLE_PORT")
    CONSOLE_ARGS+=(--pantanal.console.addr "127.0.0.1")
    CONSOLE_ARGS+=(--pantanal.console.passwordfile "$CONSOLE_PASSWORD_FILE")
    log "手机控制台: 127.0.0.1:${CONSOLE_PORT}"
}

write_run_mode() {
    printf '%s %s\n' "$GCMODE" "$SEALER" > "$RUN_MODE_FILE"
}

rpc_json() {
    local method="$1" params="${2:-[]}"
    curl -fsS -m 5 -X POST "http://${HTTP_ADDR}:${HTTP_PORT}" \
        -H 'Content-Type: application/json' \
        -d "{\"jsonrpc\":\"2.0\",\"method\":\"${method}\",\"params\":${params},\"id\":1}"
}

rpc_field() {
    local method="$1" params="${2:-[]}"
    rpc_json "$method" "$params" | python3 -c 'import json,sys
raw=sys.stdin.read()
if not raw:
    raise SystemExit(1)
data=json.loads(raw)
result=data.get("result")
if result is False:
    print("false")
elif result is True:
    print("true")
elif result is None:
    raise SystemExit(1)
else:
    print(result)
'
}

ipc_path() {
    if [[ "${OS_FAMILY:-}" == windows ]]; then
        printf '%s\n' '\\.\pipe\geth.ipc'
    else
        printf '%s\n' "${DATADIR}/geth.ipc"
    fi
}

wait_ipc() {
    local ipc i
    ipc=$(ipc_path)
    for i in $(seq 1 30); do
        if [[ "${OS_FAMILY:-}" == windows || -S "$ipc" ]]; then
            return 0
        fi
        sleep 1
    done
    log "没有找到 IPC ${ipc}"
    return 1
}

probe_bootnode() {
    local host="$1" port="$2"
    python3 - "$host" "$port" <<'PY'
import os, socket, sys, time

def keccak256(data: bytes) -> bytes:
    def rot(x, n):
        return ((x << n) | (x >> (64 - n))) & 0xFFFFFFFFFFFFFFFF
    rc = [
        0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000,
        0x000000000000808B, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
        0x000000000000008A, 0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
        0x000000008000808B, 0x800000000000008B, 0x8000000000008089, 0x8000000000008003,
        0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
        0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
    ]
    r = [[0, 36, 3, 41, 18],[1, 44, 10, 45, 2],[62, 6, 43, 15, 61],[28, 55, 25, 21, 56],[27, 20, 39, 8, 14]]
    st = [0] * 25
    rate = 136
    buf = bytearray(data)
    buf.append(0x01)
    while len(buf) % rate != rate - 1:
        buf.append(0)
    buf.append(0x80)
    for off in range(0, len(buf), rate):
        for i in range(rate // 8):
            st[i] ^= int.from_bytes(buf[off + i * 8:off + i * 8 + 8], "little")
        for rnd in range(24):
            c = [st[x] ^ st[x + 5] ^ st[x + 10] ^ st[x + 15] ^ st[x + 20] for x in range(5)]
            d = [c[(x - 1) % 5] ^ rot(c[(x + 1) % 5], 1) for x in range(5)]
            for i in range(25):
                st[i] ^= d[i % 5]
            b = [0] * 25
            for y in range(5):
                for x in range(5):
                    b[y + 5 * ((2 * x + 3 * y) % 5)] = rot(st[x + 5 * y], r[x][y])
            for y in range(5):
                for x in range(5):
                    st[x + 5 * y] = b[x + 5 * y] ^ ((~b[(x + 1) % 5 + 5 * y]) & b[(x + 2) % 5 + 5 * y])
            st[0] ^= rc[rnd]
    return b"".join(x.to_bytes(8, "little") for x in st[:4])

P = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F
N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
G = (0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
     0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8)

def inv(a, m):
    return pow(a, m - 2, m)

def point_add(p, q):
    if p is None:
        return q
    if q is None:
        return p
    if p[0] == q[0] and (p[1] != q[1] or p[1] == 0):
        return None
    if p == q:
        lam = (3 * p[0] * p[0] * inv(2 * p[1], P)) % P
    else:
        lam = ((q[1] - p[1]) * inv((q[0] - p[0]) % P, P)) % P
    x = (lam * lam - p[0] - q[0]) % P
    y = (lam * (p[0] - x) - p[1]) % P
    return (x, y)

def point_mul(k, p=G):
    r = None
    while k:
        if k & 1:
            r = point_add(r, p)
        p = point_add(p, p)
        k >>= 1
    return r

def sign(priv, digest):
    z = int.from_bytes(digest, "big")
    while True:
        k = int.from_bytes(os.urandom(32), "big") % N
        if k == 0:
            continue
        x, y = point_mul(k)
        r = x % N
        if r == 0:
            continue
        s = (inv(k, N) * (z + r * priv)) % N
        if s == 0:
            continue
        if s > N // 2:
            s = N - s
            y = P - y
        recid = (y & 1) | (2 if x >= N else 0)
        return r, s, recid

def recover(digest, r, s, recid):
    x = r + (N if recid & 2 else 0)
    if x >= P:
        return None
    y2 = (pow(x, 3, P) + 7) % P
    y = pow(y2, (P + 1) // 4, P)
    if (y & 1) != (recid & 1):
        y = P - y
    R = (x, y)
    z = int.from_bytes(digest, "big")
    rinv = inv(r, N)
    return point_add(point_mul((-z * rinv) % N), point_mul((s * rinv) % N, R))

def rlp_bytes(b):
    if len(b) == 1 and b[0] < 0x80:
        return b
    if len(b) < 56:
        return bytes([0x80 + len(b)]) + b
    lenb = len(b).to_bytes((len(b).bit_length() + 7) // 8, "big")
    return bytes([0xB7 + len(lenb)]) + lenb + b

def rlp_int(n):
    if n == 0:
        return b"\x80"
    return rlp_bytes(n.to_bytes((n.bit_length() + 7) // 8, "big"))

def rlp_list(items):
    payload = b"".join(items)
    if len(payload) < 56:
        return bytes([0xC0 + len(payload)]) + payload
    lenb = len(payload).to_bytes((len(payload).bit_length() + 7) // 8, "big")
    return bytes([0xF7 + len(lenb)]) + lenb + payload

def endpoint(ip, udp, tcp):
    return rlp_list([rlp_bytes(socket.inet_aton(ip)), rlp_int(udp), rlp_int(tcp)])

host, port = sys.argv[1], int(sys.argv[2])
ip = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_DGRAM)[0][4][0]
priv = int.from_bytes(os.urandom(32), "big") % N or 1
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.bind(("0.0.0.0", 0))
sock.settimeout(3)
local_port = sock.getsockname()[1]
ping = rlp_list([rlp_int(4), endpoint("127.0.0.1", local_port, local_port), endpoint(ip, port, 0), rlp_int(int(time.time()) + 20)])
body = bytes([1]) + ping
digest = keccak256(body)
r, s, recid = sign(priv, digest)
signed = r.to_bytes(32, "big") + s.to_bytes(32, "big") + bytes([recid]) + body
packet = keccak256(signed) + signed
sock.sendto(packet, (ip, port))
deadline = time.time() + 3
while time.time() < deadline:
    try:
        data, addr = sock.recvfrom(1280)
    except socket.timeout:
        break
    if addr[0] != ip or len(data) < 98:
        continue
    signed = data[32:]
    if keccak256(signed) != data[:32]:
        continue
    sig, body = signed[:65], signed[65:]
    pub = recover(keccak256(body), int.from_bytes(sig[:32], "big"), int.from_bytes(sig[32:64], "big"), sig[64])
    if pub is None or body[0] != 2:
        continue
    pub_bytes = pub[0].to_bytes(32, "big") + pub[1].to_bytes(32, "big")
    print("enode://%s@%s:%d" % (pub_bytes.hex(), ip, port))
    raise SystemExit(0)
raise SystemExit(1)
PY
}

peer_count() {
    local raw
    raw=$(rpc_field net_peerCount 2>/dev/null || true)
    if [[ "$raw" =~ ^0x[0-9a-fA-F]+$ ]]; then
        printf '%d\n' "$((raw))"
        return 0
    fi
    printf '0\n'
}

add_static_peers() {
    local geth ipc i host enode added=0
    command -v python3 >/dev/null 2>&1 || {
        log "需要 python3 才能探测 bootnode"
        return 1
    }
    geth=$(geth_path) || geth=$(resolve_geth) || {
        log "没有找到 geth，不能添加静态对端"
        return 1
    }
    wait_ipc || return 1
    ipc=$(ipc_path)
    for i in $(seq 1 21); do
        host="node${i}.pantanalchain.com"
        enode=$(probe_bootnode "$host" "$P2P_PORT" 2>/dev/null || true)
        [[ "$enode" == enode://* ]] || continue
        if "$geth" attach --exec "admin.addPeer(\"${enode}\")" "$ipc" >/dev/null 2>&1; then
            "$geth" attach --exec "admin.addTrustedPeer(\"${enode}\")" "$ipc" >/dev/null 2>&1 || true
            log "已静态连接 ${host}"
            added=$((added + 1))
        fi
    done
    [[ "$added" -gt 0 ]]
}

ensure_static_peers() {
    local i
    if (( $(peer_count) > 0 )); then
        log "对端: $(peer_count)"
        return 0
    fi
    for i in 1 2 3 4 5 6; do
        add_static_peers || true
        if (( $(peer_count) > 0 )); then
            log "对端: $(peer_count)"
            return 0
        fi
        sleep 5
    done
    log "静态连接 bootnode 后对端仍是 0"
    return 1
}

remote_head() {
    local i host raw
    for i in 1 2 3 4 5 6 7; do
        host="https://node${i}.pantanalchain.com"
        raw=$(curl -fsS -m 5 -X POST "$host" -H 'Content-Type: application/json' \
            -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' 2>/dev/null \
            | python3 -c 'import json,sys
try:
    print(json.load(sys.stdin).get("result") or "")
except Exception:
    print("")
' || true)
        if [[ "$raw" =~ ^0x[0-9a-fA-F]+$ ]]; then
            printf '%s\n' "$raw"
            return 0
        fi
    done
    return 1
}

wait_chain_sync() {
    local height syncing remote last_height=-1 stall_since now
    command -v python3 >/dev/null 2>&1 || {
        log "需要 python3 才能等待同步"
        return 1
    }
    stall_since=$(date +%s)
    while true; do
        height=$(rpc_field eth_blockNumber 2>/dev/null || true)
        syncing=$(rpc_field eth_syncing 2>/dev/null || true)
        if [[ "$height" =~ ^0x[0-9a-fA-F]+$ ]] && (( height > 0 )); then
            if remote=$(remote_head); then
                if (( height + 3 >= remote )); then
                    log "已同步到区块 ${height}"
                    return 0
                fi
            elif [[ "$syncing" == "false" ]]; then
                log "已同步到区块 ${height}"
                return 0
            fi
            if (( height > last_height )); then
                last_height=$height
                stall_since=$(date +%s)
            fi
        fi
        now=$(date +%s)
        if (( now - stall_since >= 600 )); then
            log "等待同步超时，当前高度 ${height:-未知}"
            return 1
        fi
        sleep 5
    done
}

node_agent_path() {
    local candidate
    for candidate in "${BIN_DIR}/pantanal-node-agent" "${BIN_DIR}/pantanal-node-agent.exe" \
        "$(command -v pantanal-node-agent 2>/dev/null || true)"; do
        if [[ -n "$candidate" && -x "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

node_agent_ready() {
    local bin="$1" help
    help=$("$bin" -h 2>&1 || true)
    [[ "$help" == *"worker-key-file"* && "$help" == *"seat"* ]]
}

unpack_ai_archive() {
    local archive="$1" dir="$2" nested
    case "$archive" in
        *.tar.gz) tar -xzf "$archive" -C "$dir" ;;
        *.zip)
            if command -v unzip >/dev/null 2>&1; then
                unzip -qo "$archive" -d "$dir"
            else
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

download_node_agent() {
    local os ext asset archive dir found dest
    command -v curl >/dev/null 2>&1 || {
        log "需要 curl 才能下载 pantanal-node-agent"
        return 1
    }
    case "$OS_FAMILY" in
        linux) os=linux; ext=tar.gz ;;
        macos) os=darwin; ext=tar.gz ;;
        windows) os=windows; ext=zip ;;
        *) return 1 ;;
    esac
    asset="pantanal-ai-${os}-${ARCH}.${ext}"
    dir=$(mktemp -d)
    archive="${dir}/${asset}"
    log "下载 pantanal-node-agent: ${RELEASE_BASE}/${asset}"
    if ! curl -fL --retry 3 --retry-delay 2 -o "$archive" "${RELEASE_BASE}/${asset}"; then
        rm -rf "$dir"
        dir=""
        if [[ "$OS_FAMILY" == linux && "$ARCH" == amd64 ]]; then
            dir=$(mktemp -d)
            if ! fetch_repo_ai_archive "$dir"; then
                rm -rf "$dir"
                log "下载 AI 发布包失败"
                return 1
            fi
        else
            log "下载 AI 发布包失败"
            return 1
        fi
    else
        unpack_ai_archive "$archive" "$dir" || {
            rm -rf "$dir"
            log "解开 AI 发布包失败"
            return 1
        }
        if ! dir_agent_ready "$dir"; then
            rm -rf "$dir"
            dir=""
            if [[ "$OS_FAMILY" == linux && "$ARCH" == amd64 ]]; then
                dir=$(mktemp -d)
                if ! fetch_repo_ai_archive "$dir"; then
                    rm -rf "$dir"
                    log "当前 pantanal-node-agent 不能用密钥文件执行 register-node 和 seat"
                    return 1
                fi
            else
                log "当前 pantanal-node-agent 不能用密钥文件执行 register-node 和 seat"
                return 1
            fi
        fi
    fi
    found=$(dir_node_agent "$dir")
    if [[ -z "$found" ]] || ! dir_agent_ready "$dir"; then
        rm -rf "$dir"
        log "发布包中没有能用密钥文件执行 register-node 和 seat 的 pantanal-node-agent"
        return 1
    fi
    dest="${BIN_DIR}/pantanal-node-agent"
    replace_bin "$found" "$dest"
    rm -rf "$dir"
}

ensure_node_agent() {
    local bin=""
    if bin=$(node_agent_path) && node_agent_ready "$bin"; then
        NODE_AGENT_BIN=$bin
        return 0
    fi
    download_node_agent || return 1
    bin=$(node_agent_path) || return 1
    if ! node_agent_ready "$bin"; then
        log "当前 pantanal-node-agent 不能用密钥文件执行 register-node 和 seat"
        return 1
    fi
    NODE_AGENT_BIN=$bin
}

detect_public_ip() {
    local ip url
    if [[ -n "${PANTANAL_PUBLIC_IP:-}" ]]; then
        printf '%s\n' "$PANTANAL_PUBLIC_IP"
        return 0
    fi
    for url in https://api.ipify.org https://ifconfig.me/ip; do
        ip=$(curl -4 -fsS -m 5 "$url" 2>/dev/null || true)
        ip=$(printf '%s' "$ip" | tr -d '[:space:]')
        if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
            printf '%s\n' "$ip"
            return 0
        fi
    done
    return 1
}

status_flag() {
    local line="$1" key="$2"
    printf '%s\n' "$line" | tr ' ' '\n' | awk -F= -v key="$key" '$1==key{print $2; exit}'
}

seat_rotate_state() {
    python3 - "http://${HTTP_ADDR}:${HTTP_PORT}" <<'PY'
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

def rpc(url, method, params=None):
    req = urllib.request.Request(url, data=json.dumps({"jsonrpc":"2.0","method":method,"params":params or [],"id":1}).encode(), headers={"Content-Type":"application/json"})
    return json.load(urllib.request.urlopen(req, timeout=8))["result"]

url = sys.argv[1]
blk = rpc(url, "eth_getBlockByNumber", ["latest", False])
day = int(blk["timestamp"], 16) // 86400
seat = "0x0000000000000000000000000000000000000700"
def call(sig):
    data = "0x" + keccak256(sig.encode()).hex()[:8]
    return int(rpc(url, "eth_call", [{"to":seat,"data":data},"latest"]), 16)
print(day, call("lastDailyRotateDay()"), call("rotateActive()"))
PY
}

wait_for_seat() {
    local agent="$1" addr="$2"
    local start_day="" day rotate_day rotate_active status seated deadline now
    deadline=$(( $(date +%s) + 26 * 3600 ))
    log "节点 ${addr} 还没有入席，保持运行并等待入席或下一 UTC 日竞选提交"
    while true; do
        status=$("$agent" -cmd node-status -rpc "http://${HTTP_ADDR}:${HTTP_PORT}" -worker-key-file "$SEALER_KEY_FILE") || return 1
        seated=$(status_flag "$status" seated)
        if [[ "$seated" == true ]]; then
            log "节点 ${addr} 已入席"
            return 0
        fi
        read -r day rotate_day rotate_active <<<"$(seat_rotate_state || true)"
        if [[ -z "$start_day" && "$day" =~ ^[0-9]+$ ]]; then
            start_day=$day
        fi
        if [[ -n "$start_day" && "$rotate_day" =~ ^[0-9]+$ && "$rotate_active" =~ ^[0-9]+$ ]]; then
            if (( rotate_day > start_day && rotate_active == 0 )); then
                break
            fi
        fi
        now=$(date +%s)
        if (( now >= deadline )); then
            break
        fi
        sleep 5
    done
    log "节点 ${addr} 已登记，但还没有进入在席名单"
    return 1
}

seat_seal_state() {
    python3 - "http://${HTTP_ADDR}:${HTTP_PORT}" "$1" <<'PY'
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

def rpc(url, method, params=None):
    req = urllib.request.Request(url, data=json.dumps({"jsonrpc":"2.0","method":method,"params":params or [],"id":1}).encode(), headers={"Content-Type":"application/json"})
    return json.load(urllib.request.urlopen(req, timeout=8))["result"]

url, addr = sys.argv[1], sys.argv[2].lower().replace("0x","").rjust(64,"0")
seat = "0x0000000000000000000000000000000000000700"
def call(sig):
    data = "0x" + keccak256(sig.encode()).hex()[:8] + addr
    return int(rpc(url, "eth_call", [{"to":seat,"data":data},"latest"]), 16)
print(call("seatSince(address)"), call("lastSealBlock(address)"))
PY
}

wait_for_new_seal() {
    local agent="$1" addr="$2"
    local status seated since last_seal stall_since now
    stall_since=$(date +%s)
    log "节点 ${addr} 已入席，等待本次密封进入主链"
    while true; do
        status=$("$agent" -cmd node-status -rpc "http://${HTTP_ADDR}:${HTTP_PORT}" -worker-key-file "$SEALER_KEY_FILE") || return 1
        seated=$(status_flag "$status" seated)
        if [[ "$seated" != true ]]; then
            log "节点 ${addr} 在等待本次密封时已经不在席"
            return 1
        fi
        read -r since last_seal <<<"$(seat_seal_state "$addr" || true)"
        if [[ "$since" =~ ^[0-9]+$ && "$last_seal" =~ ^[0-9]+$ ]] && (( last_seal > 0 )) && { (( since == 0 )) || (( last_seal >= since )); }; then
            log "节点 ${addr} 本次密封已进入主链 lastSealBlock ${last_seal}"
            return 0
        fi
        now=$(date +%s)
        if (( now - stall_since >= 600 )); then
            log "等待本次密封超时 lastSealBlock ${last_seal:-未知} seatSince ${since:-未知}"
            return 1
        fi
        sleep 5
    done
}

join_validator() {
    local agent addr status node_type stake min_hex balance public_ip i seated
    if [[ "$SEALER" != on ]] || ! sealer_key_ok; then
        return 0
    fi
    ensure_node_agent || return 1
    agent=$NODE_AGENT_BIN
    addr=$("$agent" -cmd address -worker-key-file "$SEALER_KEY_FILE") || return 1
    status=$("$agent" -cmd node-status -rpc "http://${HTTP_ADDR}:${HTTP_PORT}" -worker-key-file "$SEALER_KEY_FILE") || return 1
    if [[ "$(status_flag "$status" registered)" == true && "$(status_flag "$status" seated)" == true ]]; then
        log "节点 ${addr} 已登记并入席"
        wait_for_new_seal "$agent" "$addr"
        return $?
    fi
    node_type="${PANTANAL_NODE_TYPE:-regular}"
    if [[ "$node_type" == super ]]; then
        stake="5000000000000000000000000"
    else
        node_type=regular
        stake="2000000000000000000000000"
    fi
    public_ip=$(detect_public_ip) || {
        log "没有可用的公网 IP，不能登记节点"
        return 1
    }
    balance=$(rpc_field eth_getBalance "[\"${addr}\",\"latest\"]" 2>/dev/null || true)
    if [[ ! "$balance" =~ ^0x[0-9a-fA-F]+$ ]]; then
        log "本机 RPC 没有返回密封地址余额"
        return 1
    fi
    if ! python3 -c 'import sys; bal=int(sys.argv[1],16); stake=int(sys.argv[2]); raise SystemExit(0 if bal>stake else 1)' "$balance" "$stake"; then
        if [[ "$(status_flag "$status" registered)" != true ]]; then
            log "密封地址 ${addr} 余额不足以质押 ${stake} wei"
            return 1
        fi
    fi
    if [[ "$(status_flag "$status" registered)" != true ]]; then
        log "质押并登记节点 ${addr}"
        if [[ "$node_type" == super ]]; then
            "$agent" -cmd register-node -rpc "http://${HTTP_ADDR}:${HTTP_PORT}" \
                -worker-key-file "$SEALER_KEY_FILE" -public-url "http://${public_ip}" \
                -node-type super -ai-worker=true -stake "$stake" || return 1
        else
            "$agent" -cmd register-node -rpc "http://${HTTP_ADDR}:${HTTP_PORT}" \
                -worker-key-file "$SEALER_KEY_FILE" -public-url "http://${public_ip}" \
                -node-type regular -ai-worker=true -stake "$stake" || return 1
        fi
    fi
    log "申请入席 ${addr}"
    "$agent" -cmd seat -rpc "http://${HTTP_ADDR}:${HTTP_PORT}" -worker-key-file "$SEALER_KEY_FILE" || return 1
    wait_for_seat "$agent" "$addr" || return 1
    wait_for_new_seal "$agent" "$addr"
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
    if [[ ! -f "${home}/setup_firewall.sh" ]]; then
        curl -fsSL --retry 3 --retry-delay 2 --max-time 30 \
            -o "${home}/setup_firewall.sh" "${SCRIPT_RAW}/setup_firewall.sh?t=$(date +%s)" || true
    fi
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

clock_ready() {
    ensure_check_scripts || return 1
    bash "${CHECK_DIR}/clock.sh" --fix
}

bring_online() {
    apply_firewall || true
    ensure_static_peers || return 1
    wait_chain_sync || return 1
    if ! clock_ready; then
        log "时钟检查未通过，本次不入席"
        return 1
    fi
    join_validator
}

start_geth() {
    local geth pid
    case "$GCMODE" in
        full|archive) ;;
        *)
            log "gcmode 只能是 full 或 archive"
            return 1
            ;;
    esac
    [[ "$SEALER" == on || "$SEALER" == off ]] || SEALER=off
    if ! ensure_console_password; then
        return 1
    fi
    if ! ensure_sealer_key; then
        return 1
    fi
    if ! geth=$(resolve_geth); then
        if ! sync_geth; then
            log "没有当前创世的 geth，节点未启动"
            return 1
        fi
        geth=$(geth_path) || {
            log "没有找到 geth"
            return 1
        }
        if ! geth_has_genesis "$geth"; then
            log "${geth} 不是当前创世的 geth。需要包含创世哈希 0x${GENESIS_MARK} 的程序"
            return 1
        fi
    fi
    ensure_datadir
    save_node_conf
    if pid=$(running_pid); then
        log "geth 已在运行 (PID ${pid})"
        if ! bring_online; then
            apply_firewall || true
            run_server_checks --fix || true
            return 1
        fi
        apply_firewall
        run_server_checks --fix
        return $?
    fi
    log "启动 Pantanal 公链节点 (${OS_ID}, $(mode_label))"
    console_args || return 1
    local -a cmd
    cmd=(
        "$geth"
        --Pantanal
        --datadir "$DATADIR"
        --port "$P2P_PORT"
        --syncmode full
        --gcmode "$GCMODE"
        --http
        --http.addr "$HTTP_ADDR"
        --http.port "$HTTP_PORT"
        --http.api "$HTTP_API"
        --ws
        --ws.addr "$HTTP_ADDR"
        --ws.port "$WS_PORT"
        --ws.api "$HTTP_API"
        --maxpeers 100
        --verbosity 3
    )
    if [[ "$SEALER" == on ]] && sealer_key_ok; then
        cmd+=(--pantanal.sealerkey "$SEALER_KEY_FILE")
        log "密封密钥: ${SEALER_KEY_FILE}"
    elif [[ "$SEALER" == on ]]; then
        log "部署模式保持为$(mode_label)。本次不加载密封密钥。"
        log "稍后在本机生成账户: geth account new --datadir ${DATADIR}"
    else
        log "本次不加载密封密钥"
    fi
    if ((${#CONSOLE_ARGS[@]} > 0)); then
        cmd+=("${CONSOLE_ARGS[@]}")
    fi
    nohup "${cmd[@]}" >> "$LOG_FILE" 2>&1 < /dev/null &
    pid=$!
    printf '%s\n' "$pid" > "$PID_FILE"
    disown "$pid" 2>/dev/null || true
    local i chain peers block
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        if ! kill -0 "$pid" 2>/dev/null; then
            log "geth 启动失败，查看日志: ${LOG_FILE}"
            return 1
        fi
        chain=$(curl -fsS -m 2 -X POST "http://${HTTP_ADDR}:${HTTP_PORT}" \
            -H 'Content-Type: application/json' \
            -d '{"jsonrpc":"2.0","method":"eth_chainId","params":[],"id":1}' 2>/dev/null || true)
        if [[ "$chain" == *'"result":"0x462"'* ]]; then
            break
        fi
        sleep 1
    done
    if [[ "$chain" != *'"result":"0x462"'* ]]; then
        log "geth 已拉起，但本机 RPC 没有返回 chainId 0x462。查看日志: ${LOG_FILE}"
        return 1
    fi
    write_run_mode
    log "geth 已启动 (PID ${pid})"
    log "数据目录: ${DATADIR}"
    log "P2P: ${P2P_PORT}"
    log "HTTP: http://${HTTP_ADDR}:${HTTP_PORT}"
    log "日志: ${LOG_FILE}"
    peers=$(curl -fsS -m 2 -X POST "http://${HTTP_ADDR}:${HTTP_PORT}" \
        -H 'Content-Type: application/json' \
        -d '{"jsonrpc":"2.0","method":"net_peerCount","params":[],"id":1}' 2>/dev/null || true)
    block=$(curl -fsS -m 2 -X POST "http://${HTTP_ADDR}:${HTTP_PORT}" \
        -H 'Content-Type: application/json' \
        -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' 2>/dev/null || true)
    [[ -n "$peers" ]] && log "对端: ${peers}"
    [[ -n "$block" ]] && log "区块: ${block}"
    if ! bring_online; then
        apply_firewall || true
        run_server_checks --fix || true
        return 1
    fi
    peers=$(curl -fsS -m 2 -X POST "http://${HTTP_ADDR}:${HTTP_PORT}" \
        -H 'Content-Type: application/json' \
        -d '{"jsonrpc":"2.0","method":"net_peerCount","params":[],"id":1}' 2>/dev/null || true)
    block=$(curl -fsS -m 2 -X POST "http://${HTTP_ADDR}:${HTTP_PORT}" \
        -H 'Content-Type: application/json' \
        -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' 2>/dev/null || true)
    [[ -n "$peers" ]] && log "对端: ${peers}"
    [[ -n "$block" ]] && log "区块: ${block}"
    apply_firewall
    run_server_checks --fix
}

apply_firewall() {
    local script status geth local_fw
    if geth=$(geth_path 2>/dev/null); then
        export PANTANAL_GETH="$geth"
    fi
    local_fw="$(cd "$(dirname "$0")" && pwd)/setup_firewall.sh"
    if [[ -f "$local_fw" ]]; then
        log "配置节点防火墙 (${OS_ID}): ${local_fw}"
        bash "$local_fw" "$OS_ID" && status=0 || status=$?
        return "$status"
    fi
    command -v curl >/dev/null 2>&1 || {
        log "需要 curl 才能下载防火墙脚本"
        return 1
    }
    script=$(mktemp)
    log "配置节点防火墙 (${OS_ID}): ${FIREWALL_URL}"
    if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 30 -o "$script" "$FIREWALL_URL"; then
        rm -f "$script"
        log "下载防火墙脚本失败"
        return 1
    fi
    bash "$script" "$OS_ID" && status=0 || status=$?
    rm -f "$script"
    return "$status"
}

install_node() {
    local mode="${1:-full}"
    load_node_conf
    if ! apply_deploy_mode "$mode"; then
        log "部署模式只能是 full、archive、seal、archive-seal"
        return 1
    fi
    log "部署模式: $(mode_label)"
    if ! apply_explicit_sealer_key; then
        return 1
    fi
    if ! ensure_sealer_key; then
        return 1
    fi
    if ! ensure_console_password; then
        return 1
    fi
    save_node_conf
    if ! sync_geth; then
        log "没有当前创世的 geth，节点未启动"
        return 1
    fi
    stop_geth
    start_geth
}

show_status() {
    local pid block chain
    load_node_conf
    log "=== Pantanal geth ==="
    log "系统: ${OS_ID} ${ARCH}"
    if pid=$(running_pid); then
        log "运行中 (PID ${pid})"
    else
        log "未运行"
    fi
    log "部署模式: $(mode_label)"
    log "gcmode: ${GCMODE}"
    if [[ "$SEALER" == on ]]; then
        if sealer_key_ok; then
            log "密封密钥: 已配置"
        elif [[ "$SEALER_ACCOUNT" == later ]]; then
            log "验证节点账户: 稍后在 geth 中生成。部署模式保持为$(mode_label)"
        else
            log "密封密钥: 不可用"
        fi
    else
        log "密封密钥: 不加载"
    fi
    if pid=$(running_pid) && [[ -f "$RUN_MODE_FILE" ]]; then
        local run_gc run_sealer saved_gc saved_sealer
        read -r run_gc run_sealer < "$RUN_MODE_FILE" || true
        saved_gc=$GCMODE
        saved_sealer=$SEALER
        if [[ -n "$run_gc" && -n "$run_sealer" && ( "$run_gc" != "$saved_gc" || "$run_sealer" != "$saved_sealer" ) ]]; then
            local saved_label
            saved_label=$(mode_label)
            GCMODE=$run_gc
            SEALER=$run_sealer
            log "进程仍是上次启动的$(mode_label)。保存的模式是${saved_label}，重启后生效"
            GCMODE=$saved_gc
            SEALER=$saved_sealer
        fi
    fi
    log "手机控制台: ${CONSOLE}"
    chain=$(curl -fsS -m 3 -X POST "http://${HTTP_ADDR}:${HTTP_PORT}" \
        -H 'Content-Type: application/json' \
        -d '{"jsonrpc":"2.0","method":"eth_chainId","params":[],"id":1}' 2>/dev/null || true)
    block=$(curl -fsS -m 3 -X POST "http://${HTTP_ADDR}:${HTTP_PORT}" \
        -H 'Content-Type: application/json' \
        -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' 2>/dev/null || true)
    if [[ -n "$chain" ]]; then
        log "chainId: ${chain}"
    fi
    if [[ -n "$block" ]]; then
        log "区块: ${block}"
    fi
    log "数据目录: ${DATADIR}"
    log "日志: ${LOG_FILE}"
    run_server_checks || true
}

monitor() {
    load_node_conf
    if ! sync_geth; then
        log "没有当前创世的 geth，节点未启动"
        return 1
    fi
    if [[ "$GETH_UPDATED" == 1 ]]; then
        log "已覆盖新版本，正在重启"
        stop_geth
        start_geth
        return $?
    fi
    if running_pid >/dev/null; then
        log "geth 运行正常 (PID $(running_pid))"
        if ! bring_online; then
            run_server_checks --fix || true
            return 1
        fi
        run_server_checks --fix
        return $?
    fi
    log "geth 未运行，正在启动"
    start_geth
}

start_command() {
    local mode="${1:-}"
    load_node_conf
    local prev_gc="$GCMODE" prev_sealer="$SEALER" before_key="" after_key=""
    before_key=$(file_sha "${DATADIR}/sealer.key")
    if [[ -n "$mode" ]]; then
        if ! apply_deploy_mode "$mode"; then
            log "部署模式只能是 full、archive、seal、archive-seal"
            return 1
        fi
        log "部署模式: $(mode_label)"
        if ! apply_explicit_sealer_key; then
            return 1
        fi
        save_node_conf
    fi
    after_key=$(file_sha "${DATADIR}/sealer.key")
    if ! sync_geth; then
        log "没有当前创世的 geth，节点未启动"
        return 1
    fi
    if [[ "$GETH_UPDATED" == 1 ]] || ! running_pid >/dev/null; then
        if running_pid >/dev/null; then
            stop_geth
        fi
        start_geth
        return $?
    fi
    if [[ -n "$mode" && ( "$prev_gc" != "$GCMODE" || "$prev_sealer" != "$SEALER" || "$before_key" != "$after_key" ) ]]; then
        log "部署模式已变更，正在重启"
        stop_geth
        start_geth
        return $?
    fi
    log "geth 已在运行，且已是最新版本 (PID $(running_pid))"
    if ! bring_online; then
        apply_firewall || true
        run_server_checks --fix || true
        return 1
    fi
    apply_firewall
    run_server_checks --fix
}

guide_install() {
    load_node_conf
    choose_deploy_mode
    configure_sealer_interactive || return 1
    require_console_password
    save_node_conf
    if ! sync_geth; then
        log "没有当前创世的 geth，节点未启动"
        return 1
    fi
    if [[ "$GETH_UPDATED" == 1 ]]; then
        stop_geth
        start_geth
        return $?
    fi
    local choice
    if running_pid >/dev/null; then
        choice=$(prompt_choice "geth 已是最新版本，并且正在运行。本次选择：$(mode_label)" \
            "保持运行" \
            "按本次选择重启")
        if [[ "$choice" == 2 ]]; then
            stop_geth
            start_geth
        else
            log "已保存部署模式：$(mode_label)。当前进程保持运行，下次启动时生效"
            if ! bring_online; then
                apply_firewall || true
                run_server_checks --fix || true
                return 1
            fi
            apply_firewall
            run_server_checks --fix
            return $?
        fi
        return 0
    fi
    choice=$(prompt_choice "geth 已准备好" \
        "现在启动" \
        "稍后再启动")
    if [[ "$choice" == 1 ]]; then
        start_geth
    fi
}

guide_start() {
    load_node_conf
    local choice reconfigured=0
    if [[ -f "$NODE_CONF" ]]; then
        choice=$(prompt_choice "启动方式" \
            "使用上次的设置（$(mode_label)）" \
            "重新选择部署模式并设置控制台口令")
        if [[ "$choice" == 2 ]]; then
            choose_deploy_mode
            configure_sealer_interactive || return 1
            require_console_password
            save_node_conf
            reconfigured=1
        fi
    else
        choose_deploy_mode
        configure_sealer_interactive || return 1
        require_console_password
        save_node_conf
        reconfigured=1
    fi
    if ! sync_geth; then
        log "没有当前创世的 geth，节点未启动"
        return 1
    fi
    if [[ "$GETH_UPDATED" == 1 ]]; then
        stop_geth
        start_geth
        return $?
    fi
    if running_pid >/dev/null; then
        if [[ "$reconfigured" == 0 ]]; then
            log "geth 正在运行 (PID $(running_pid))"
            if ! bring_online; then
                apply_firewall || true
                run_server_checks --fix || true
                return 1
            fi
            apply_firewall
            run_server_checks --fix
            return $?
        fi
        choice=$(prompt_choice "geth 正在运行。本次选择：$(mode_label)" \
            "保持运行" \
            "按本次选择重启")
        if [[ "$choice" == 2 ]]; then
            stop_geth
            start_geth
        else
            log "已保存部署模式：$(mode_label)。当前进程保持运行，下次启动时生效"
            if ! bring_online; then
                apply_firewall || true
                run_server_checks --fix || true
                return 1
            fi
            apply_firewall
            run_server_checks --fix
            return $?
        fi
        return 0
    fi
    start_geth
}

interactive_menu() {
    local choice
    while true; do
        choice=$(prompt_choice "Pantanal 公链节点" \
            "安装或更新并启动" \
            "启动已安装的节点" \
            "停止" \
            "查看状态" \
            "检测并修复" \
            "退出")
        case "$choice" in
            1)
                if ! guide_install; then
                    log "安装或更新节点失败"
                fi
                ;;
            2)
                if ! guide_start; then
                    log "启动节点失败"
                fi
                ;;
            3)
                if ! stop_geth; then
                    log "停止节点失败"
                fi
                ;;
            4)
                if ! show_status; then
                    log "查看节点状态失败"
                fi
                ;;
            5)
                if ! run_server_checks --fix; then
                    log "检测发现仍未修复的问题"
                fi
                ;;
            6) return 0 ;;
        esac
        printf '\n' >/dev/tty
    done
}

show_help() {
    cat <<EOF
Pantanal 公链节点

直接运行会选择部署模式，并设置手机控制台口令。
发现更新的 Release 时覆盖 geth 并重启节点。

用法: $(basename "$0") <command> [mode]

部署模式:
  full            同步节点。只保留当前状态，不出块。这也是默认模式
  archive         归档节点。保留全部历史状态，不出块
  seal            出块节点。只保留当前状态，并加载密封密钥
  archive-seal    归档出块节点。保留全部历史状态，并加载密封密钥
  sync            与 full 相同

  install [mode]      安装并启动。不带 mode 且在终端中运行时进入选择菜单
  start [mode]        启动节点。不带 mode 时沿用上次的部署模式
                      带 mode 且与正在运行的模式不同时，先停止再按新模式启动
                      有新版本时先覆盖再重启
  stop                停止节点
  status              查看进程、部署模式和链 ID，并做只读检测
  check               检测本机时钟、磁盘、端口、防火墙、对端、同步、出块和 AI
  check --fix         检测并自动修复本机能修的问题
  monitor             巡检。有新版本时覆盖并重启，退出后按上次的部署模式拉起
  help                显示此说明

公链参数由 geth --Pantanal 决定：NetworkId 1122、内置创世块、公网 bootnode。
当前系统 ${OS_ID} (${ARCH})。数据目录 ${DATADIR}，程序目录 ${BIN_DIR}。
同步模式为 full。
发布包: ${RELEASE_BASE}/geth-<os>-<arch>.tar.gz 或 .zip

出块模式的验证节点私钥由运营者自己提供。安装脚本不生成私钥，也不生成账户。
交互运行时可以输入私钥、填写密钥文件路径，或跳过创建账户。输入时不回显，并再输入一次确认。
跳过时部署模式保持不变。账户稍后在本机执行 geth account new --datadir ${DATADIR}。
提供的私钥写入 ${DATADIR}/sealer.key，权限仅所有者可读，并以 --pantanal.sealerkey 加载。
非交互出块可把 PANTANAL_SEALER_KEY 设为这枚私钥或密钥文件路径。
PANTANAL_SEALER_ACCOUNT=skip 表示跳过创建账户。已有合法的 sealer.key 时直接使用。
未跳过且没有可用私钥时，出块模式不启动节点。私钥不进入命令行，也不写入 geth.log。
同步节点和归档节点不加载密封密钥。
节点 RPC 返回 chainId 0x462 之后，脚本探测 node1 至 node21 的 Discovery 应答，经 IPC 静态连接这些 bootnode，并等待本机跟上区块。
检测脚本在 checks/ 。同目录没有这些文件时，从 GitHub 下载。时钟检查要求本机 NTP 已同步，现网 HTTP Date 与本机相差不超过 2 秒，现网块时间与本机相差不超过 3 秒。时钟未通过时不入席。
出块模式在同步完成且时钟检查通过后，用 sealer.key 调用 pantanal-node-agent 质押并登记节点，再申请入席。默认登记为普通节点，质押 200 万 PAN。PANTANAL_NODE_TYPE=super 时登记为超级节点，质押 500 万 PAN。入席后等到本次密封的 lastSealBlock 不小于 seatSince。
私钥只通过密钥文件交给 pantanal-node-agent，不进入命令行。

部署时必须设置手机控制台口令，至少 8 个字符。
控制台只绑定 127.0.0.1:${CONSOLE_PORT}，不接受外网连接。
口令写入 ${DATADIR}/console.password，权限为仅所有者可读。
非交互安装可事先设置 PANTANAL_CONSOLE_PASSWORD，脚本把它写入口令文件。
非交互安装也可以设置 PANTANAL_MODE 为 full、archive、seal 或 archive-seal。
口令不进入命令行，也不写入 geth.log。
节点启动后执行同目录的 setup_firewall.sh。同目录没有该文件时下载 ${FIREWALL_URL}。
Ubuntu 与 Debian 使用 ufw，Fedora、RHEL 及兼容系统使用 firewalld，macOS 使用应用程序防火墙，Windows 使用 Windows 防火墙。
放行 SSH、80、443 与 P2P 30303。已经启用的 ufw 只追加这些规则。
EOF
}

main() {
    local command="${1:-}"
    case "$command" in
        "")
            if have_tty; then
                interactive_menu
            else
                install_node "${PANTANAL_MODE:-full}"
            fi
            ;;
        install)
            if [[ -z "${2:-}" && $(have_tty && echo yes || true) == yes ]]; then
                interactive_menu
            else
                install_node "${2:-${PANTANAL_MODE:-full}}"
            fi
            ;;
        start)
            start_command "${2:-}"
            ;;
        stop)
            stop_geth
            ;;
        status)
            show_status
            ;;
        check)
            if [[ "${2:-}" == "--fix" ]]; then
                run_server_checks --fix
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
