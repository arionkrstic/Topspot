# Reference Noise_KK_25519_ChaChaPoly_SHA256 (independent of Topspot), for known-answer bytes.
import hmac, hashlib, struct, sys
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives import serialization

def priv(b): return X25519PrivateKey.from_private_bytes(bytes([b]) * 32)
def pub(k): return k.public_key().public_bytes(serialization.Encoding.Raw, serialization.PublicFormat.Raw)
def dh(k, p):
    from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PublicKey
    return k.exchange(X25519PublicKey.from_public_bytes(p))
def H(x): return hashlib.sha256(x).digest()
def mac(k, d): return hmac.new(k, d, hashlib.sha256).digest()
def hkdf(ck, m):
    t = mac(ck, m); a = mac(t, b"\x01"); b = mac(t, a + b"\x02"); return a, b
def nonce(n): return b"\x00" * 4 + struct.pack("<Q", n)

class CS:
    def __init__(s, k=None): s.k, s.n = k, 0
    def enc(s, ad, p):
        if s.k is None: return p
        c = ChaCha20Poly1305(s.k).encrypt(nonce(s.n), p, ad); s.n += 1; return c
    def dec(s, ad, c):
        if s.k is None: return c
        p = ChaCha20Poly1305(s.k).decrypt(nonce(s.n), c, ad); s.n += 1; return p

class SS:
    def __init__(s):
        name = b"Noise_KK_25519_ChaChaPoly_SHA256"
        s.h = name + b"\x00" * (32 - len(name)) if len(name) <= 32 else H(name); s.ck = s.h; s.cs = CS()
    def mh(s, d): s.h = H(s.h + d)
    def mk(s, m): s.ck, k = hkdf(s.ck, m); s.cs = CS(k)
    def eh(s, p): c = s.cs.enc(s.h, p); s.mh(c); return c
    def dh_(s, c): p = s.cs.dec(s.h, c); s.mh(c); return p
    def split(s): a, b = hkdf(s.ck, b""); return CS(a), CS(b)

def handshake(i_s, r_s, i_e, r_e, prologue, p1=b"", p2=b""):
    I, R = SS(), SS()
    for x in (I, R):
        x.mh(prologue); x.mh(pub(i_s)); x.mh(pub(r_s))
    # -> e, es, ss
    I.mh(pub(i_e)); I.mk(dh(i_e, pub(r_s))); I.mk(dh(i_s, pub(r_s))); m1 = pub(i_e) + I.eh(p1)
    R.mh(m1[:32]); R.mk(dh(r_s, m1[:32])); R.mk(dh(r_s, pub(i_s))); assert R.dh_(m1[32:]) == p1
    # <- e, ee, se
    R.mh(pub(r_e)); R.mk(dh(r_e, m1[:32])); R.mk(dh(r_e, pub(i_s))); m2 = pub(r_e) + R.eh(p2)
    I.mh(m2[:32]); I.mk(dh(i_e, m2[:32])); I.mk(dh(i_s, m2[:32])); assert I.dh_(m2[32:]) == p2
    assert I.h == R.h
    i1, i2 = I.split(); r1, r2 = R.split()
    # initiator sends with the first key, responder with the second
    return m1, m2, I.h, (i1, i2), (r2, r1)
