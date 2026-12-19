import sys, struct, hashlib; sys.path.insert(0, __import__("os").path.dirname(__file__))
from noise_ref import *
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
TAG = 16; MAXP = 65535 - 16
def frame(m): return struct.pack(">H", len(m)) + m
def record(cs, p):
    out = b""
    off = 0
    while True:
        chunk = p[off:off + MAXP]
        out += frame(cs.enc(b"", chunk))
        off += len(chunk)
        if off >= len(p): break
    return out

print("== codec (keys 1,2,3,4, topspot-v1, empty payloads)")
m1, m2, h, (isend, irecv), (rsend, rrecv) = handshake(priv(1), priv(2), priv(3), priv(4), b"topspot-v1")
print("empty", record(isend, b"").hex())
print("alpha", record(isend, b"alpha").hex())
r300 = record(isend, b"\x42" * 300); print("r300 len", len(r300), "sha", hashlib.sha256(r300).hexdigest(), "head", r300[:24].hex())
print("pong", record(rsend, b"pong").hex())

print("== multi-record (same keys, fresh handshake)")
m1, m2, h, (isend, irecv), (rsend, rrecv) = handshake(priv(1), priv(2), priv(3), priv(4), b"topspot-v1")
big = bytes(((i * 31 + 7) & 0xff) for i in range(MAXP + 1000))
out = record(isend, big)
print("len", len(out), "sha", hashlib.sha256(out).hexdigest(), "prefix1", out[:2].hex(), "prefix2", out[2 + 65535:2 + 65535 + 2].hex())

print("== progression 512 records")
m1, m2, h, (isend, irecv), (rsend, rrecv) = handshake(priv(1), priv(2), priv(3), priv(4), b"topspot-v1")
allout = b""
for i in range(512):
    size = i % 97
    p = bytes(((i + j * 13) & 0xff) for j in range(size))
    allout += record(isend, p)
print("len", len(allout), "sha", hashlib.sha256(allout).hexdigest())

print("== stream session (mac 0x11, phone 0x22, eph 0x44/0x55, usb, session 0x5a*32)")
sh = b"\x5a" * 32
pro = b"topspot-data-v2" + bytes([32]) + sh + b"usb"
m1, m2, h, (isend, irecv), (rsend, rrecv) = handshake(priv(0x11), priv(0x22), priv(0x44), priv(0x55), pro)
print("m1", frame(m1).hex())
print("m2", frame(m2).hex())
print("confirm", record(isend, b"topspot-data-v2 key confirmation").hex())
print("client", record(isend, b"hello gateway").hex())
print("gateway", record(rsend, b"hello client").hex())

print("== control (mac 0x21, phone 0x22, eph 0x23/0x24, topspot-v1)")
m1, m2, h, (isend, irecv), (rsend, rrecv) = handshake(priv(0x21), priv(0x22), priv(0x23), priv(0x24), b"topspot-v1")
print("start", (b"\x01" + m1).hex())
print("reply", (b"\x02" + m2).hex())
print("grant", (b"\x03" + isend.enc(b"", b"grant")).hex())
print("grant2", (b"\x03" + isend.enc(b"", b"grant2")).hex())

print("== boundary (key 00..1f)")
key = bytes(range(32))
print("last", ChaCha20Poly1305(key).encrypt(b"\0" * 4 + struct.pack("<Q", 2**64 - 2), b"last", b"").hex())
print("zero", ChaCha20Poly1305(key).encrypt(b"\0" * 12, b"first", b"").hex())
print("one", ChaCha20Poly1305(key).encrypt(b"\0" * 4 + struct.pack("<Q", 1), b"second", b"").hex())
