#!/bin/bash
# 出块节点检查入席和 lastSealBlock。
# --fix 只在时钟检查通过后，用密钥文件申请入席。

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=common.sh
source "${HERE}/common.sh"

FIX=0
want_fix "${1:-}" && FIX=1

if [[ ! -f "$SEALER_KEY_FILE" ]]; then
    check_log "SKIP seal 没有密封密钥，按同步节点处理"
    exit 0
fi
if [[ -f "${DATADIR}/geth.mode" ]]; then
    read -r _gc sealer < "${DATADIR}/geth.mode" || true
    if [[ "${sealer:-}" != "on" ]]; then
        check_log "SKIP seal 当前不是出块模式"
        exit 0
    fi
fi

agent=""
for candidate in /usr/local/bin/pantanal-node-agent "$(command -v pantanal-node-agent 2>/dev/null || true)"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
        agent=$candidate
        break
    fi
done
if [[ -z "$agent" ]]; then
    check_log "FAIL seal 找不到 pantanal-node-agent"
    exit 1
fi

status=$("$agent" -cmd node-status -rpc "$HTTP_RPC" -worker-key-file "$SEALER_KEY_FILE" 2>/dev/null || true)
if [[ -z "$status" ]]; then
    check_log "FAIL seal 读不到节点登记状态。当前 agent 需要支持 node-status 和 worker-key-file"
    exit 1
fi

flag() {
    printf '%s\n' "$status" | tr ' ' '\n' | awk -F= -v key="$1" '$1==key{print $2; exit}'
}

addr=$("$agent" -cmd address -worker-key-file "$SEALER_KEY_FILE")
seated=$(flag seated)
registered=$(flag registered)
check_log "seal 地址 ${addr} registered=${registered:-未知} seated=${seated:-未知}"

seal_state=$(python3 - "$addr" <<'PY'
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

addr = sys.argv[1].lower().replace("0x","").rjust(64,"0")
def call(sig):
    data = "0x" + keccak256(sig.encode()).hex()[:8] + addr
    req = urllib.request.Request("http://127.0.0.1:8545", data=json.dumps({"jsonrpc":"2.0","method":"eth_call","params":[{"to":"0x0000000000000000000000000000000000000700","data":data},"latest"],"id":1}).encode(), headers={"Content-Type":"application/json"})
    raw = json.load(urllib.request.urlopen(req, timeout=8)).get("result") or "0x0"
    return int(raw, 16)
print(call("seatSince(address)"), call("lastSealBlock(address)"))
PY
)
read -r seat_since last_seal <<<"${seal_state:-}"

failed=0
if [[ "$seated" == "true" ]]; then
    check_log "PASS seal 已入席"
else
    check_log "FAIL seal 未入席"
    failed=1
fi
if [[ "$last_seal" =~ ^[0-9]+$ && "$seat_since" =~ ^[0-9]+$ ]] && (( last_seal > 0 )) && { (( seat_since == 0 )) || (( last_seal >= seat_since )); }; then
    check_log "PASS seal lastSealBlock ${last_seal}"
elif [[ "$last_seal" =~ ^[0-9]+$ ]] && (( last_seal > 0 )); then
    check_log "FAIL seal lastSealBlock ${last_seal} 早于本次 seatSince ${seat_since:-未知}，本次密封还没有进入主链"
    failed=1
else
    check_log "FAIL seal lastSealBlock 为 0，本机密封块还没有进入主链"
    failed=1
fi

if (( failed == 1 && FIX == 1 )); then
    if ! bash "${HERE}/clock.sh" >/dev/null; then
        check_log "FIX seal 时钟检查未通过，本次不入席"
        exit 1
    fi
    help=$("$agent" -h 2>&1 || true)
    if [[ "$help" != *"seat"* || "$help" != *"worker-key-file"* ]]; then
        check_log "FAIL seal 当前 pantanal-node-agent 不能用密钥文件执行 seat"
        exit 1
    fi
    check_log "FIX seal 申请入席 ${addr}"
    "$agent" -cmd seat -rpc "$HTTP_RPC" -worker-key-file "$SEALER_KEY_FILE" || true
    status=$("$agent" -cmd node-status -rpc "$HTTP_RPC" -worker-key-file "$SEALER_KEY_FILE" 2>/dev/null || true)
    seated=$(flag seated)
    if [[ "$seated" == "true" ]]; then
        check_log "PASS seal 已入席"
        failed=0
        seal_state=$(python3 - "$addr" <<'PY'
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

addr = sys.argv[1].lower().replace("0x","").rjust(64,"0")
def call(sig):
    data = "0x" + keccak256(sig.encode()).hex()[:8] + addr
    req = urllib.request.Request("http://127.0.0.1:8545", data=json.dumps({"jsonrpc":"2.0","method":"eth_call","params":[{"to":"0x0000000000000000000000000000000000000700","data":data},"latest"],"id":1}).encode(), headers={"Content-Type":"application/json"})
    raw = json.load(urllib.request.urlopen(req, timeout=8)).get("result") or "0x0"
    return int(raw, 16)
print(call("seatSince(address)"), call("lastSealBlock(address)"))
PY
)
        read -r seat_since last_seal <<<"${seal_state:-}"
        if [[ "$last_seal" =~ ^[0-9]+$ && "$seat_since" =~ ^[0-9]+$ ]] && (( last_seal > 0 )) && { (( seat_since == 0 )) || (( last_seal >= seat_since )); }; then
            check_log "PASS seal lastSealBlock ${last_seal}"
        elif [[ "$last_seal" =~ ^[0-9]+$ ]] && (( last_seal > 0 )); then
            check_log "FAIL seal lastSealBlock ${last_seal} 早于本次 seatSince ${seat_since:-未知}，本次密封还没有进入主链"
            failed=1
        else
            check_log "FAIL seal lastSealBlock 仍为 0"
            failed=1
        fi
    else
        check_log "FAIL seal 申请入席后仍未进入在席名单"
        failed=1
    fi
fi
exit "$failed"
