#!/bin/bash
# 检查本机 chainId、高度，以及是否跟上现网。

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=common.sh
source "${HERE}/common.sh"

failed=0
chain=$(rpc_result eth_chainId 2>/dev/null || true)
if [[ "$chain" == "0x462" ]]; then
    check_log "PASS sync chainId 0x462"
else
    check_log "FAIL sync 本机 RPC 没有返回 chainId 0x462"
    exit 1
fi

height_hex=$(rpc_result eth_blockNumber 2>/dev/null || true)
if [[ ! "$height_hex" =~ ^0x[0-9a-fA-F]+$ ]]; then
    check_log "FAIL sync 本机 RPC 没有返回高度"
    exit 1
fi
height=$((height_hex))
if (( height <= 0 )); then
    check_log "FAIL sync 本机高度是 0"
    exit 1
fi
check_log "PASS sync 本机高度 ${height}"

if remote=$(live_block_number); then
    if (( height + 3 >= remote )); then
        check_log "PASS sync 已跟上现网高度 ${remote}"
    else
        check_log "FAIL sync 本机高度 ${height}，现网高度 ${remote}"
        failed=1
    fi
else
    check_log "FAIL sync 读不到现网高度"
    failed=1
fi
exit "$failed"
