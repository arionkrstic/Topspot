"""No OS networking. Exercise the attended probe against a private socketpair."""
import socket
import struct
import threading
import time
from attended import A, SOA, Invalid, classify, probe, query
from run import answer, exact, u16

def test(mode,q,result):
    mac,peer=socket.socketpair()
    def fake():
        with peer:
            dl=time.monotonic()+3
            assert exact(peer,3,dl)==bytes([5,1,0]);peer.sendall(bytes([5,0]))
            cmd=exact(peer,10,dl); assert cmd[1]==mode
            if result=="socks-reply-3": peer.sendall(bytes([5,3,0,1])+bytes(6));return
            peer.sendall(bytes([5,0,0,1])+bytes(6))
            n=int.from_bytes(exact(peer,2,dl),"big"); addr=b""
            if mode==5:
                h=exact(peer,1,dl)[0];addr=bytes([h])+exact(peer,h-3,dl)
            question=exact(peer,n,dl)
            if result=="closed":return
            response=answer(question,q,refused=result=="dns-rcode-5")
            if result=="invalid":response=bytes([response[0]^1])+response[1:]
            peer.sendall(u16(len(response))+addr+response)
    errors=[]
    def run():
        try: fake()
        except BaseException as e: errors.append(e)
    t=threading.Thread(target=run);t.start()
    stage,status=probe("phone",mode,q,2,make_connection=lambda *args,**kwargs:mac)
    t.join(3); assert not errors and not t.is_alive() and status==result,(stage,status,result,errors)

if __name__=="__main__":
    rows=0
    for mode in (1,5):
        for q in (A,SOA):
            for outcome in ("matching-answer","dns-rcode-5","socks-reply-3","closed","invalid"):
                test(mode,q,outcome); rows+=1
    req=query(A,1); a=answer(req,A)
    for response in (a[:-1],a[:12]+bytes.fromhex("c00c")+a[14:],a[:4]+bytes(2)+a[6:]):
        try: classify(response,req)
        except Invalid: pass
        else: raise AssertionError("bad response accepted")
        rows+=1
    print(f"{rows} DNS diagnostic classification checks passed, no network.")
