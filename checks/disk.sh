#!/bin/bash
# 检查根目录和数据目录的剩余空间与 inode。

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=common.sh
source "${HERE}/common.sh"

check_one() {
    local path="$1" avail inodes
    if [[ ! -d "$path" ]]; then
        check_log "SKIP disk ${path} 不存在"
        return 0
    fi
    avail=$(df -Pk "$path" | awk 'NR==2{print $4}')
    inodes=$(df -Pi "$path" | awk 'NR==2{print $5}' | tr -d '%')
    if [[ ! "$avail" =~ ^[0-9]+$ ]]; then
        check_log "FAIL disk 读不到 ${path} 剩余空间"
        return 1
    fi
    if (( avail < 2 * 1024 * 1024 )); then
        check_log "FAIL disk ${path} 剩余 $((avail / 1024)) MiB，低于 2048 MiB"
        return 1
    fi
    if [[ "$inodes" =~ ^[0-9]+$ ]] && (( inodes >= 95 )); then
        check_log "FAIL disk ${path} inode 已用 ${inodes}%"
        return 1
    fi
    check_log "PASS disk ${path} 剩余 $((avail / 1024)) MiB"
    return 0
}

failed=0
check_one / || failed=1
check_one "$DATADIR" || failed=1
exit "$failed"
