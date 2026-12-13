#!/bin/bash
# 检查防火墙是否放行 SSH、80、443 和 30303。
# --fix 调用上一级目录的 setup_firewall.sh。

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=common.sh
source "${HERE}/common.sh"

FIX=0
want_fix "${1:-}" && FIX=1
PARENT=$(cd "${HERE}/.." && pwd)
FW_SCRIPT="${PARENT}/setup_firewall.sh"

firewall_ok() {
    if command -v ufw >/dev/null 2>&1; then
        local status
        status=$(as_root ufw status 2>/dev/null || true)
        if [[ "$status" == *"Status: inactive"* ]]; then
            check_log "SKIP firewall ufw 未启用"
            return 0
        fi
        local port
        for port in 22 80 443 30303; do
            if [[ "$status" != *"${port}"* ]]; then
                check_log "FAIL firewall ufw 未放行 ${port}"
                return 1
            fi
        done
        check_log "PASS firewall ufw 已放行 22、80、443、30303"
        return 0
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && as_root firewall-cmd --state >/dev/null 2>&1; then
        local port
        for port in 22/tcp 80/tcp 443/tcp 30303/tcp 30303/udp; do
            if ! as_root firewall-cmd --query-port="$port" >/dev/null 2>&1; then
                check_log "FAIL firewall firewalld 未放行 ${port}"
                return 1
            fi
        done
        check_log "PASS firewall firewalld 已放行 22、80、443、30303"
        return 0
    fi
    check_log "SKIP firewall 本机没有已启用的 ufw 或 firewalld"
    return 0
}

if firewall_ok; then
    exit 0
fi
if (( FIX == 1 )); then
    if [[ ! -f "$FW_SCRIPT" ]]; then
        FW_SCRIPT=$(mktemp)
        if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 30 \
            -o "$FW_SCRIPT" "https://raw.githubusercontent.com/pantanalchain/someScripts/main/setup_firewall.sh?t=$(date +%s)"; then
            rm -f "$FW_SCRIPT"
            check_log "FAIL firewall 找不到 setup_firewall.sh"
            exit 1
        fi
    fi
    check_log "FIX firewall 正在执行 setup_firewall.sh"
    bash "$FW_SCRIPT" || true
    firewall_ok
    exit $?
fi
exit 1
