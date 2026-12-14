# 检测脚本共用函数。由同目录其它脚本 source。

DATADIR="${PANTANAL_DATADIR:-/data/pantanal}"
HTTP_RPC="${PANTANAL_RPC:-http://127.0.0.1:8545}"
IPC_PATH="${DATADIR}/geth.ipc"
SEALER_KEY_FILE="${DATADIR}/sealer.key"
LOG_FILE="${DATADIR}/geth.log"
GITHUB_SKEW_LIMIT=30
LIVE_HTTP_SKEW_LIMIT=2
LIVE_BLOCK_SKEW_LIMIT=3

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

http_date_skew() {
    local url="$1"
    python3 - "$url" <<'PY'
import email.utils, sys, time, urllib.request
url = sys.argv[1]
req = urllib.request.Request(url, method="HEAD")
t0 = time.time()
try:
    resp = urllib.request.urlopen(req, timeout=10)
except Exception:
    resp = urllib.request.urlopen(url, timeout=10)
date = resp.headers.get("Date")
t1 = time.time()
if not date:
    raise SystemExit(1)
ts = email.utils.parsedate_to_datetime(date).timestamp()
print("%.3f" % abs(((t0 + t1) / 2.0) - ts))
PY
}

skew_within() {
    local skew="$1" limit="$2"
    python3 - "$skew" "$limit" <<'PY'
import sys
skew = float(sys.argv[1])
limit = float(sys.argv[2])
raise SystemExit(0 if skew <= limit else 1)
PY
}

live_http_worst_skew() {
    local i skew worst=""
    for i in 1 2 3 4 5 6 7; do
        skew=$(http_date_skew "https://node${i}.pantanalchain.com/" 2>/dev/null || true)
        if [[ "$skew" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
            if [[ -z "$worst" ]] || python3 - "$skew" "$worst" <<'PY'
import sys
raise SystemExit(0 if float(sys.argv[1]) > float(sys.argv[2]) else 1)
PY
            then
                worst=$skew
            fi
        fi
    done
    if [[ -z "$worst" ]]; then
        return 1
    fi
    printf '%s\n' "$worst"
}

live_tip_block_skew() {
    python3 - <<'PY'
import json, time, urllib.request

best_height = -1
best_skew = None
for i in range(1, 8):
    url = "https://node%d.pantanalchain.com" % i
    req = urllib.request.Request(
        url,
        data=b'{"jsonrpc":"2.0","method":"eth_getBlockByNumber","params":["latest",false],"id":1}',
        headers={"Content-Type": "application/json"},
    )
    t0 = time.time()
    try:
        raw = json.load(urllib.request.urlopen(req, timeout=6))
    except Exception:
        continue
    t1 = time.time()
    blk = raw.get("result") or {}
    try:
        height = int(blk.get("number", "0x0"), 16)
        ts = int(blk.get("timestamp", "0x0"), 16)
    except Exception:
        continue
    if height <= 0 or ts <= 0:
        continue
    skew = abs(((t0 + t1) / 2.0) - ts)
    if height > best_height:
        best_height = height
        best_skew = skew
if best_skew is None:
    raise SystemExit(1)
print("%.3f" % best_skew)
PY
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
