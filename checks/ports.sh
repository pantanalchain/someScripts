#!/bin/bash
# 检查 P2P 监听，以及 RPC、Gateway 端口是否只留在本机。

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=common.sh
source "${HERE}/common.sh"

listen_line() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -lntH "sport = :${port}" 2>/dev/null || true
    elif command -v netstat >/dev/null 2>&1; then
        netstat -lnt 2>/dev/null | awk -v p=":${port}" '$4 ~ p"$" {print}'
    fi
}

is_loopback_listen() {
    local line="$1"
    [[ "$line" == *"127.0.0.1:"* || "$line" == *"[::1]:"* ]]
}

public_ip() {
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

failed=0
p2p=$(listen_line 30303)
if [[ -n "$p2p" ]]; then
    check_log "PASS ports 本机 30303 在听"
else
    check_log "FAIL ports 本机 30303 没有监听"
    failed=1
fi

for port in 8545 8555 8787 8788; do
    lines=$(listen_line "$port")
    if [[ -z "$lines" ]]; then
        check_log "SKIP ports 本机 ${port} 没有监听"
        continue
    fi
    bad=0
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        if ! is_loopback_listen "$line"; then
            bad=1
        fi
    done <<< "$lines"
    if (( bad == 1 )); then
        check_log "FAIL ports ${port} 没有只绑在环回地址"
        failed=1
    else
        check_log "PASS ports ${port} 只监听本机"
    fi
done

if ip=$(public_ip); then
    for port in 8545 8555 8787 8788; do
        if timeout 3 bash -c "echo >/dev/tcp/${ip}/${port}" 2>/dev/null; then
            check_log "FAIL ports 公网 ${ip}:${port} 可以连上"
            failed=1
        else
            check_log "PASS ports 公网 ${ip}:${port} 未开放"
        fi
    done
else
    check_log "SKIP ports 没有公网 IP，未做对外探测"
fi

exit "$failed"
