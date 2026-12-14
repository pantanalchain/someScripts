#!/bin/bash
# 检查本机 Gateway 与 Node Agent。未安装时跳过。
# 已安装时还检查链上 provider，以及 ai.conf 中的公网 /healthz。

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

agent=""
for candidate in /usr/local/bin/pantanal-node-agent "$(command -v pantanal-node-agent 2>/dev/null || true)"; do
    if [[ -n "$candidate" && -x "$candidate" ]]; then
        agent=$candidate
        break
    fi
done
if [[ -f "$SEALER_KEY_FILE" && -n "$agent" ]]; then
    help=$("$agent" -h 2>&1 || true)
    if [[ "$help" == *"worker-key-file"* && "$help" == *"seat"* ]]; then
        addr=$("$agent" -cmd address -worker-key-file "$SEALER_KEY_FILE" 2>/dev/null || true)
        if [[ "$addr" =~ ^0x[0-9a-fA-F]{40}$ ]]; then
            provider=$(python3 - "$HTTP_RPC" "$addr" <<'PY'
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

url, addr = sys.argv[1], sys.argv[2].lower().replace("0x","").rjust(64,"0")
data = "0x" + keccak256(b"getProvider(address)").hex()[:8] + addr
req = urllib.request.Request(url, data=json.dumps({"jsonrpc":"2.0","method":"eth_call","params":[{"to":"0x0000000000000000000000000000000000000c00","data":data},"latest"],"id":1}).encode(), headers={"Content-Type":"application/json"})
raw = json.load(urllib.request.urlopen(req, timeout=8)).get("result") or "0x"
blob = bytes.fromhex(raw[2:] if raw.startswith("0x") else raw)
if len(blob) < 64:
    print("inactive")
    raise SystemExit(0)
base = int.from_bytes(blob[0:32], "big")
head = blob[base:]
if len(head) < 32 * 9:
    print("inactive")
    raise SystemExit(0)
node = head[12:32]
endpoint_off = int.from_bytes(head[64:96], "big")
active = int.from_bytes(head[32*7:32*8], "big")
if endpoint_off + 32 > len(head):
    print("inactive")
    raise SystemExit(0)
elen = int.from_bytes(head[endpoint_off:endpoint_off+32], "big")
endpoint = head[endpoint_off+32:endpoint_off+32+elen].decode("utf-8", "replace")
if active == 1 and endpoint.startswith("http") and node != b"\x00"*20:
    print("active " + endpoint)
else:
    print("inactive")
PY
)
            if [[ "$provider" == active\ http* ]]; then
                check_log "PASS ai 链上 provider ${provider#active }"
            else
                check_log "FAIL ai 链上 provider 未激活或没有公网 endpoint"
                failed=1
            fi
        else
            check_log "FAIL ai 读不到密封地址"
            failed=1
        fi
    fi
fi

public_ip=""
if [[ -f "${DATADIR}/ai.conf" ]]; then
    public_ip=$(awk -F= '$1=="PUBLIC_IP"{print $2; exit}' "${DATADIR}/ai.conf" | tr -d '[:space:]')
fi
if [[ -n "$public_ip" ]]; then
    code=$(curl -sS -m 5 -o /dev/null -w '%{http_code}' "http://${public_ip}/healthz" 2>/dev/null || true)
    if [[ "$code" == "200" ]]; then
        check_log "PASS ai 公网 /healthz 200"
    else
        check_log "FAIL ai 公网 /healthz ${code:-无响应}"
        failed=1
    fi
fi
exit "$failed"
