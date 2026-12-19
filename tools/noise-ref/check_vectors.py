import sys; sys.path.insert(0, __import__("os").path.dirname(__file__))
from noise_ref import *
m1, m2, h, (isend, irecv), (rsend, rrecv) = handshake(priv(1), priv(2), priv(3), priv(4), b"topspot-v1", b"hello", b"world")
print(m1.hex() == "5dfedd3b6bd47f6fa28ee15d969d5bb0ea53774d488bdaf9df1c6e0124b3ef22c240cc8a2de9458394e620d25b5098df38c9adea31")
print(m2.hex() == "ac01b2209e86354fb853237b5de0f4fab13c7fcbf433a61c019369617fecf10bdda6541456aea70ed59a1341a9c07b1b5e471acac8")
print(h.hex() == "09567a1d32e96dd5c074d73217afa723343f6ddb1b2131723ce3c526b3d08fae")
print(isend.enc(b"", b"ping").hex() == "9451051eb25cd1bc16d0b5e37d0b3f2183755172")
print(rsend.enc(b"", b"pong").hex() == "6e4e30e27d255120700206e5382433346cd02fe7")
print(isend.enc(b"", b"ping2").hex() == "d685fb446f38ce2e52560f79e6fa433d1cc2d8fc50")
