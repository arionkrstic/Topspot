"""Offline: no real interface, sockets, subprocesses, privilege or configuration."""
import hashlib
from pathlib import Path
from subprocess import CompletedProcess, TimeoutExpired
import unittest

from system_route_probe import system_probe, checked, no_effective_proxy


class Trial(unittest.TestCase):
    url = 'https://w1-nonce.owned-domain.org/object'
    data = b'nonempty controlled bytes'
    digest = hashlib.sha256(data).hexdigest()

    def run_case(self, *, before='inet 10.7.0.2', after=None, src='10.7.0.2', dns=0,
                 http='200', curl=0, data=None, iface='utun14', indices=(7,7), stall=False, proxy=b'<dictionary> {\n}', final_proxy=None):
        calls = []
        index = iter(indices)
        def exec_(args, timeout):
            calls.append(args)
            if args[0] == '/usr/sbin/scutil':
                return CompletedProcess(args,0,proxy if len(calls) == 1 or final_proxy is None else final_proxy)
            if args[0] == '/sbin/ifconfig':
                raw = before if len(calls) == 2 or after is None else after
                return CompletedProcess(args, 0, raw.encode())
            if '--lookup' in args:
                if stall: raise TimeoutExpired(args, timeout)
                return CompletedProcess(args, dns, b'')
            self.assertEqual(args[:2], ['/usr/bin/curl', '-q'])
            self.assertNotIn('--noproxy',args)
            self.assertNotIn('--proxy',args)
            self.assertFalse(any(x in args for x in ('--socks5-hostname','--interface','--resolve','--location','--insecure','--connect-to')))
            Path(args[args.index('--output')+1]).write_bytes(self.data if data is None else data)
            return CompletedProcess(args,curl,f'{http} {src}'.encode())
        ok, msg = system_probe(self.url,self.digest,iface,execute=exec_,ifindex=lambda _:next(index))
        return ok, calls, msg

    def test_same_interface_and_bytes(self): self.assertTrue(self.run_case()[0])
    def test_ipv6(self): self.assertTrue(self.run_case(before='inet6 2001:db8::1 prefixlen 64',src='2001:db8::1')[0])
    def test_nonexistent_iface(self): self.assertFalse(self.run_case(before='flags')[0])
    def test_loopback(self): self.assertFalse(self.run_case(before='inet 127.0.0.1')[0])
    def test_bad_iface_never_runs(self): self.assertEqual(self.run_case(iface='en0')[1], [])
    def test_dns_refusal(self): self.assertEqual(len(self.run_case(dns=1)[1]), 3)
    def test_dns_deadline(self): self.assertEqual(len(self.run_case(stall=True)[1]), 3)
    def test_failed_https(self): self.assertFalse(self.run_case(curl=28)[0])
    def test_no_redirect(self): self.assertFalse(self.run_case(http='301')[0])
    def test_wrong_interface(self): self.assertFalse(self.run_case(src='10.9.9.1')[0])
    def test_wrong_or_empty_body(self):
        for data in (b'bad', b''): self.assertFalse(self.run_case(data=data)[0])
    def test_removed_address(self): self.assertFalse(self.run_case(after='inet 10.7.0.8')[0])
    def test_replaced_iface(self): self.assertFalse(self.run_case(indices=(7,8))[0])
    def test_effective_proxy_refuses_without_lookup(self):
        for field in ('HTTPEnable','HTTPSEnable','SOCKSEnable','ProxyAutoConfigEnable','ProxyAutoDiscoveryEnable','NewProxyEnable'):
            rec = ('<dictionary> {\n  __SCOPED__ : <dictionary> {\n    en1 : <dictionary> {\n      '+field+' : 1\n    }\n  }\n}').encode()
            ok,calls,_=self.run_case(proxy=rec)
            self.assertFalse(ok); self.assertEqual(len(calls),1)
    def test_unreadable_proxy_state(self):
        for r in (b'', b'garbage',b'<dictionary> {\n  HTTPEnable : ????\n}'):
            self.assertFalse(no_effective_proxy(r))
    def test_inactive_entries_and_exceptions(self):
        self.assertTrue(no_effective_proxy(b'<dictionary> {\n HTTPEnable : 0\n  ExceptionsList : <array> {\n  0 : *.local\n }\n}'))
    def test_proxy_change_invalidates_result(self):
        self.assertFalse(self.run_case(final_proxy=b'<dictionary> {\n  ProxyAutoConfigEnable : 1\n}')[0])
    def test_bad_input(self):
        for url in ('https://example.com/file','https://x.local/file','https://user:pass@x.org/file','http://x.org/file','https://x.org/file?secret=yes','https://127.0.0.1/file'):
            self.assertFalse(checked(url,self.digest,'utun4'))


if __name__ == '__main__':
    unittest.main()
