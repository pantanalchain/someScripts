# 检测脚本共用函数。由同目录其它脚本 source。

DATADIR="${PANTANAL_DATADIR:-/data/pantanal}"
HTTP_RPC="${PANTANAL_RPC:-http://127.0.0.1:8545}"
IPC_PATH="${DATADIR}/geth.ipc"
SEALER_KEY_FILE="${DATADIR}/sealer.key"
LOG_FILE="${DATADIR}/geth.log"
CLOCK_SKEW_LIMIT=10

check_log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

as_root() {
    if [[ "$(id -u)" -eq 0 ]]; then
        "$@"
    elif command -v sudo >/dev/null 2>&1; then
        sudo "$@"
    else
        "$@"
    fi
}

rpc_result() {
    local method="$1" params="${2:-[]}"
    curl -fsS -m 5 -X POST "$HTTP_RPC" \
        -H 'Content-Type: application/json' \
        -d "{\"jsonrpc\":\"2.0\",\"method\":\"${method}\",\"params\":${params},\"id\":1}" \
        | python3 -c 'import json,sys
raw=sys.stdin.read()
if not raw:
    raise SystemExit(1)
data=json.loads(raw)
if "error" in data:
    raise SystemExit(1)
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

http_date_unix() {
    local url="$1"
    python3 - "$url" <<'PY'
import email.utils, sys, urllib.request
url = sys.argv[1]
req = urllib.request.Request(url, method="HEAD")
try:
    resp = urllib.request.urlopen(req, timeout=10)
except Exception:
    resp = urllib.request.urlopen(url, timeout=10)
date = resp.headers.get("Date")
if not date:
    raise SystemExit(1)
print(int(email.utils.parsedate_to_datetime(date).timestamp()))
PY
}

live_block_timestamp() {
    local i raw ts
    for i in 1 2 3 4 5 6 7; do
        raw=$(curl -fsS -m 6 -X POST "https://node${i}.pantanalchain.com" \
            -H 'Content-Type: application/json' \
            -d '{"jsonrpc":"2.0","method":"eth_getBlockByNumber","params":["latest",false],"id":1}' 2>/dev/null || true)
        ts=$(printf '%s' "$raw" | python3 -c 'import json,sys
try:
    blk=json.load(sys.stdin).get("result") or {}
    print(int(blk.get("timestamp","0x0"),16))
except Exception:
    print("")
' 2>/dev/null || true)
        if [[ "$ts" =~ ^[0-9]+$ ]] && (( ts > 0 )); then
            printf '%s\n' "$ts"
            return 0
        fi
    done
    return 1
}

live_block_number() {
    local i raw
    for i in 1 2 3 4 5 6 7; do
        raw=$(curl -fsS -m 6 -X POST "https://node${i}.pantanalchain.com" \
            -H 'Content-Type: application/json' \
            -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' 2>/dev/null \
            | python3 -c 'import json,sys
try:
    print(json.load(sys.stdin).get("result") or "")
except Exception:
    print("")
' || true)
        if [[ "$raw" =~ ^0x[0-9a-fA-F]+$ ]]; then
            printf '%d\n' "$((raw))"
            return 0
        fi
    done
    return 1
}

want_fix() {
    [[ "${1:-}" == "--fix" ]]
}

abs_diff() {
    local a="$1" b="$2"
    if (( a >= b )); then
        printf '%s\n' "$((a - b))"
    else
        printf '%s\n' "$((b - a))"
    fi
}
