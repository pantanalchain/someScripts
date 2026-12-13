#!/bin/bash
# 依次执行本目录的检测脚本。
# 用法: run.sh [--fix] [clock|disk|ports|firewall|peers|sync|seal|ai ...]

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
FIX=""
names=()
for arg in "$@"; do
    if [[ "$arg" == "--fix" ]]; then
        FIX="--fix"
    else
        names+=("$arg")
    fi
done
if (( ${#names[@]} == 0 )); then
    names=(clock disk ports firewall peers sync seal ai)
fi

failed=0
for name in "${names[@]}"; do
    script="${HERE}/${name}.sh"
    if [[ ! -f "$script" ]]; then
        printf '[%s] FAIL run 找不到 %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$script"
        failed=1
        continue
    fi
    if [[ -n "$FIX" ]]; then
        bash "$script" --fix || failed=1
    else
        bash "$script" || failed=1
    fi
done
exit "$failed"
