#!/bin/bash
# 检查本机 Gateway 与 Node Agent。未安装时跳过。

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=common.sh
source "${HERE}/common.sh"

installed=0
if [[ -x /usr/local/bin/pantanal-gateway || -f "${DATADIR}/ai/gateway.pid" || -f "${DATADIR}/gateway.pid" ]]; then
    installed=1
fi
if curl -fsS -m 2 "http://127.0.0.1:8787/healthz" >/dev/null 2>&1; then
    installed=1
fi
if (( installed == 0 )); then
    check_log "SKIP ai 本机没有安装 AI 服务"
    exit 0
fi

health() {
    local port="$1"
    curl -sS -m 2 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/healthz" 2>/dev/null || true
}

failed=0
code=$(health 8787)
if [[ "$code" == "200" ]]; then
    check_log "PASS ai Gateway /healthz 200"
else
    check_log "FAIL ai Gateway /healthz ${code:-无响应}"
    failed=1
fi
code=$(health 8788)
if [[ "$code" == "200" ]]; then
    check_log "PASS ai Node Agent /healthz 200"
else
    check_log "FAIL ai Node Agent /healthz ${code:-无响应}"
    failed=1
fi
exit "$failed"
