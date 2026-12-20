"""READ-ONLY, opt-in relay diagnostic. Not ordinary macOS resolver or internet acceptance."""
import argparse
import ipaddress
import secrets
import socket
import struct
import sys
import time
from run import A, SOA, exact, query, u16

# No arbitrary hostnames, system resolver calls, direct fallback or persisted logs.
RESOLVERS = {"phone": "10.7.0.1", "upstream-primary": "1.1.1.1", "upstream-secondary": "1.0.0.1"}
class Invalid(Exception): pass
def check(ok):
    if not ok: raise Invalid()
def name(data, i):
    parts=[]; end=None; left=255; visited=set()
    while True:
        check(i < len(data) and i not in visited); visited.add(i)
        n=data[i]; i+=1
        if n==0: return tuple(parts), end if end is not None else i
        if n >> 6 == 3:
            check(i<len(data))
            if end is None: end=i+1
            target=((n&63)<<8)|data[i]; check(12<=target<i-1); i=target; continue
        check(0<n<=63 and i+n<=len(data))
        left-=n+1; check(left>=1)
        parts.append(data[i:i+n].lower()); i+=n

def classify(data, request):
    check(12<=len(data)<=65535)
    ident,flags,qd,an,_,_=struct.unpack("!6H",data[:12])
    check(ident==int.from_bytes(request[:2],"big") and flags&0x8000 and not (flags&0x7800) and qd==1)
    owner,i=name(data,12); expected,qi=name(request,12)
    check(owner==expected and data[i:i+4]==request[qi:qi+4])
    if flags&0x0200: return "truncated"
    if flags&15: return "dns-rcode-"+str(flags&15)
    qtype=int.from_bytes(request[qi:qi+2],"big"); i+=4
    matched=False
    for _ in range(an):
        who,i=name(data,i); check(i+10<=len(data))
        kind,cls,_,n=struct.unpack("!HHIH",data[i:i+10]); i+=10
        stop=i+n; check(stop<=len(data))
        if (who,kind,cls)==(expected,qtype,1):
            if kind==1: check(n==4)
            elif kind==6:
                _,p=name(data,i); check(p<stop); _,p=name(data,p); check(p+20==stop)
            matched=True
        i=stop
    return "matching-answer" if matched else "no-direct-matching-answer"

def probe(label,mode,q,budget,port=17890,make_connection=socket.create_connection):
    start=time.monotonic(); deadline=start+budget; stage="local-relay"
    try:
        with make_connection(("127.0.0.1",port),timeout=budget) as s:
            stage="method"; s.sendall(bytes([5,1,0])); check(exact(s,2,deadline)==bytes([5,0]))
            stage="connect-reply" if mode==1 else "udp-association"
            addr=b"\x01"+ipaddress.ip_address(RESOLVERS[label]).packed+u16(53)
            s.sendall(bytes([5,mode,0])+(addr if mode==1 else bytes([1,0,0,0,0,0,0])))
            v,r,res,atyp=exact(s,4,deadline); check(v==5 and res==0)
            if r: return stage,"socks-reply-"+str(r)
            length={1:4,4:16}.get(atyp)
            if length is None:
                check(atyp==3); length=exact(s,1,deadline)[0]
            exact(s,length+2,deadline)
            request=query(q,secrets.randbelow(65536))
            stage="dns-response"
            s.sendall(u16(len(request))+(bytes([3+len(addr)])+addr if mode==5 else b"")+request)
            length=int.from_bytes(exact(s,2,deadline),"big")
            if mode==5:
                check(exact(s,1,deadline)==bytes([3+len(addr)]) and exact(s,len(addr),deadline)==addr)
            return stage,classify(exact(s,length,deadline),request)
    except (socket.timeout,TimeoutError): return stage,"timeout"
    except EOFError: return stage,"closed"
    except Invalid: return stage,"invalid"
    except OSError: return stage,"socket-error"

if __name__=="__main__":
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--resolver",choices=list(RESOLVERS),required=True,
                   help="Selecting upstream-* explicitly sends only . SOA / example.org A to that named public resolver via SOCKS.")
    p.add_argument("--run-through-paired-phone",action="store_true",required=True,
                   help="Only run with permission on your own authenticated, working phone relay.")
    p.add_argument("--budget",type=int,default=12,choices=range(1,31),metavar="1..30",
                   help="Shared monotonic deadline per whole exchange, not per recv (default 12s).")
    args=p.parse_args(); good=True
    for mode,kind in [(1,"TCP"),(5,"UDP-in-TCP")]:
        for q,label in [(SOA,"root SOA"),(A,"example.org A")]:
            start=time.monotonic();stage,status=probe(args.resolver,mode,q,args.budget)
            print(f"{kind} | {label} | {stage} | {status} | {time.monotonic()-start:.2f}s",flush=True)
            good &= status=="matching-answer"
    sys.exit(0 if good else 1)
