#!/bin/bash
# 检查本机是否已连上对端。
# --fix 探测 node1 至 node21 的 Discovery，经 IPC 静态连接。

set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=common.sh
source "${HERE}/common.sh"

FIX=0
want_fix "${1:-}" && FIX=1

peer_count() {
    local raw
    raw=$(rpc_result net_peerCount 2>/dev/null || true)
    if [[ "$raw" =~ ^0x[0-9a-fA-F]+$ ]]; then
        printf '%d\n' "$((raw))"
        return 0
    fi
    printf '0\n'
}

probe_bootnode() {
    local host="$1" port="$2"
    python3 - "$host" "$port" <<'PY'
import os, socket, sys, time

def keccak256(data: bytes) -> bytes:
    def rot(x, n):
        return ((x << n) | (x >> (64 - n))) & 0xFFFFFFFFFFFFFFFF
    rc = [
        0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000,
        0x000000000000808B, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
        0x000000000000008A, 0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
        0x000000008000808B, 0x800000000000008B, 0x8000000000008089, 0x8000000000008003,
        0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
        0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
    ]
    r = [[0, 36, 3, 41, 18],[1, 44, 10, 45, 2],[62, 6, 43, 15, 61],[28, 55, 25, 21, 56],[27, 20, 39, 8, 14]]
    st = [0] * 25
    rate = 136
    buf = bytearray(data)
    buf.append(0x01)
    while len(buf) % rate != rate - 1:
        buf.append(0)
    buf.append(0x80)
    for off in range(0, len(buf), rate):
        for i in range(rate // 8):
            st[i] ^= int.from_bytes(buf[off + i * 8:off + i * 8 + 8], "little")
        for rnd in range(24):
            c = [st[x] ^ st[x + 5] ^ st[x + 10] ^ st[x + 15] ^ st[x + 20] for x in range(5)]
            d = [c[(x - 1) % 5] ^ rot(c[(x + 1) % 5], 1) for x in range(5)]
            for i in range(25):
                st[i] ^= d[i % 5]
            b = [0] * 25
            for y in range(5):
                for x in range(5):
                    b[y + 5 * ((2 * x + 3 * y) % 5)] = rot(st[x + 5 * y], r[x][y])
            for y in range(5):
                for x in range(5):
                    st[x + 5 * y] = b[x + 5 * y] ^ ((~b[(x + 1) % 5 + 5 * y]) & b[(x + 2) % 5 + 5 * y])
            st[0] ^= rc[rnd]
    return b"".join(x.to_bytes(8, "little") for x in st[:4])

P = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F
N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
G = (0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
     0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8)

def inv(a, m):
    return pow(a, m - 2, m)

def point_add(p, q):
    if p is None:
        return q
    if q is None:
        return p
    if p[0] == q[0] and (p[1] != q[1] or p[1] == 0):
        return None
    if p == q:
        lam = (3 * p[0] * p[0] * inv(2 * p[1], P)) % P
    else:
        lam = ((q[1] - p[1]) * inv((q[0] - p[0]) % P, P)) % P
    x = (lam * lam - p[0] - q[0]) % P
    y = (lam * (p[0] - x) - p[1]) % P
    return (x, y)

def point_mul(k, p=G):
    r = None
    while k:
        if k & 1:
            r = point_add(r, p)
        p = point_add(p, p)
        k >>= 1
    return r

def sign(priv, digest):
    z = int.from_bytes(digest, "big")
    while True:
        k = int.from_bytes(os.urandom(32), "big") % N
        if k == 0:
            continue
        x, y = point_mul(k)
        r = x % N
        if r == 0:
            continue
        s = (inv(k, N) * (z + r * priv)) % N
        if s == 0:
            continue
        if s > N // 2:
            s = N - s
            y = P - y
        recid = (y & 1) | (2 if x >= N else 0)
        return r, s, recid

def recover(digest, r, s, recid):
    x = r + (N if recid & 2 else 0)
    if x >= P:
        return None
    y2 = (pow(x, 3, P) + 7) % P
    y = pow(y2, (P + 1) // 4, P)
    if (y & 1) != (recid & 1):
        y = P - y
    R = (x, y)
    z = int.from_bytes(digest, "big")
    rinv = inv(r, N)
    return point_add(point_mul((-z * rinv) % N), point_mul((s * rinv) % N, R))

def rlp_bytes(b):
    if len(b) == 1 and b[0] < 0x80:
        return b
    if len(b) < 56:
        return bytes([0x80 + len(b)]) + b
    lenb = len(b).to_bytes((len(b).bit_length() + 7) // 8, "big")
    return bytes([0xB7 + len(lenb)]) + lenb + b

def rlp_int(n):
    if n == 0:
        return b"\x80"
    return rlp_bytes(n.to_bytes((n.bit_length() + 7) // 8, "big"))

def rlp_list(items):
    payload = b"".join(items)
    if len(payload) < 56:
        return bytes([0xC0 + len(payload)]) + payload
    lenb = len(payload).to_bytes((len(payload).bit_length() + 7) // 8, "big")
    return bytes([0xF7 + len(lenb)]) + lenb + payload

def endpoint(ip, udp, tcp):
    return rlp_list([rlp_bytes(socket.inet_aton(ip)), rlp_int(udp), rlp_int(tcp)])

host, port = sys.argv[1], int(sys.argv[2])
ip = socket.getaddrinfo(host, port, socket.AF_INET, socket.SOCK_DGRAM)[0][4][0]
priv = int.from_bytes(os.urandom(32), "big") % N or 1
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.bind(("0.0.0.0", 0))
sock.settimeout(3)
local_port = sock.getsockname()[1]
ping = rlp_list([rlp_int(4), endpoint("127.0.0.1", local_port, local_port), endpoint(ip, port, 0), rlp_int(int(time.time()) + 20)])
body = bytes([1]) + ping
digest = keccak256(body)
r, s, recid = sign(priv, digest)
signed = r.to_bytes(32, "big") + s.to_bytes(32, "big") + bytes([recid]) + body
packet = keccak256(signed) + signed
sock.sendto(packet, (ip, port))
deadline = time.time() + 3
while time.time() < deadline:
    try:
        data, addr = sock.recvfrom(1280)
    except socket.timeout:
        break
    if addr[0] != ip or len(data) < 98:
        continue
    signed = data[32:]
    if keccak256(signed) != data[:32]:
        continue
    sig, body = signed[:65], signed[65:]
    pub = recover(keccak256(body), int.from_bytes(sig[:32], "big"), int.from_bytes(sig[32:64], "big"), sig[64])
    if pub is None or body[0] != 2:
        continue
    pub_bytes = pub[0].to_bytes(32, "big") + pub[1].to_bytes(32, "big")
    print("enode://%s@%s:%d" % (pub_bytes.hex(), ip, port))
    raise SystemExit(0)
raise SystemExit(1)
PY
}

add_static_peers() {
    local geth i host enode added=0
    command -v python3 >/dev/null 2>&1 || return 1
    geth=$(command -v geth 2>/dev/null || true)
    [[ -n "$geth" && -x "$geth" ]] || geth=/usr/local/bin/geth
    [[ -x "$geth" ]] || return 1
    [[ -S "$IPC_PATH" ]] || return 1
    for i in $(seq 1 21); do
        host="node${i}.pantanalchain.com"
        enode=$(probe_bootnode "$host" 30303 2>/dev/null || true)
        [[ "$enode" == enode://* ]] || continue
        if "$geth" attach --exec "admin.addPeer(\"${enode}\")" "$IPC_PATH" >/dev/null 2>&1; then
            "$geth" attach --exec "admin.addTrustedPeer(\"${enode}\")" "$IPC_PATH" >/dev/null 2>&1 || true
            check_log "FIX peers 已静态连接 ${host}"
            added=$((added + 1))
        fi
    done
    (( added > 0 ))
}

count=$(peer_count)
if (( count > 0 )); then
    check_log "PASS peers 对端 ${count}"
    exit 0
fi
check_log "FAIL peers 对端是 0"
if (( FIX == 1 )); then
    add_static_peers || true
    sleep 3
    count=$(peer_count)
    if (( count > 0 )); then
        check_log "PASS peers 对端 ${count}"
        exit 0
    fi
    check_log "FAIL peers 静态连接后对端仍是 0"
fi
exit 1
