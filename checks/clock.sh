#!/bin/bash
# 检查本机时钟，以及现网 Date、现网块时间是否与本机一致。
# --fix 只打开本机 NTP 并等待同步，不改现网机器的时钟，也不把本机拨到链上时间。

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=common.sh
source "${HERE}/common.sh"

FIX=0
want_fix "${1:-}" && FIX=1

enable_local_ntp() {
    if command -v timedatectl >/dev/null 2>&1; then
        as_root timedatectl set-ntp true >/dev/null 2>&1 || true
        if command -v systemctl >/dev/null 2>&1; then
            as_root systemctl restart systemd-timesyncd >/dev/null 2>&1 || true
            as_root systemctl restart chrony >/dev/null 2>&1 || true
            as_root systemctl restart chronyd >/dev/null 2>&1 || true
        fi
        if command -v chronyc >/dev/null 2>&1; then
            as_root chronyc makestep >/dev/null 2>&1 || true
        fi
        local i synced
        for i in $(seq 1 20); do
            synced=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
            if [[ "$synced" == "yes" ]]; then
                return 0
            fi
            sleep 1
        done
    fi
    return 1
}

ntp_synchronized() {
    local synced
    if command -v timedatectl >/dev/null 2>&1; then
        synced=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
        [[ "$synced" == "yes" ]]
        return
    fi
    return 1
}

check_clock() {
    local skew_github skew_http skew_live failed=0
    if ntp_synchronized; then
        check_log "PASS clock 本机 NTP 已同步"
    else
        check_log "FAIL clock 本机 NTP 未同步"
        failed=1
    fi
    if skew_github=$(http_date_skew "https://github.com/"); then
        if skew_within "$skew_github" "$GITHUB_SKEW_LIMIT"; then
            check_log "PASS clock 本机与 GitHub 相差 ${skew_github} 秒"
        else
            check_log "FAIL clock 本机与 GitHub 相差 ${skew_github} 秒"
            failed=1
        fi
    else
        check_log "FAIL clock 读不到 GitHub 时间"
        failed=1
    fi
    if skew_http=$(live_http_worst_skew); then
        if skew_within "$skew_http" "$LIVE_HTTP_SKEW_LIMIT"; then
            check_log "PASS clock 本机与现网 Date 相差 ${skew_http} 秒"
        else
            check_log "FAIL clock 本机与现网 Date 相差 ${skew_http} 秒。出块机器需要同步系统时钟，否则本机密封块会被当成未来块"
            failed=1
        fi
    else
        check_log "FAIL clock 读不到现网 Date"
        failed=1
    fi
    if skew_live=$(live_tip_block_skew); then
        if skew_within "$skew_live" "$LIVE_BLOCK_SKEW_LIMIT"; then
            check_log "PASS clock 本机与现网块时间相差 ${skew_live} 秒"
        else
            check_log "FAIL clock 本机与现网块时间相差 ${skew_live} 秒。出块机器需要同步系统时钟，否则本机密封块会被当成未来块"
            failed=1
        fi
    else
        check_log "FAIL clock 读不到现网当前块时间"
        failed=1
    fi
    return "$failed"
}

if (( FIX == 1 )); then
    if ! ntp_synchronized; then
        check_log "FIX clock 正在打开本机 NTP"
        enable_local_ntp || true
    fi
fi

check_clock
