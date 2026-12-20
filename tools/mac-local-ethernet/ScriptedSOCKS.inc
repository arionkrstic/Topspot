    // This snippet is embedded in the existing gateway fixture's Session.
    // Outbound Network.framework sockets do not exist in this test executable.
    // PRODUCTION REQUEST
    // PRODUCTION DATAGRAM

    private func connect(to address: SOCKS5.Address, via endpoint: NWEndpoint? = nil) {
        handshakeDone()
        guard endpoint == nil, address.raw == RelayWire.tcpEndpoint else {
            write(SOCKS5.reply(SOCKS5.Reply.notAllowed)) { self.close(reason: "fixture endpoint denied") }
            return
        }
        write(SOCKS5.reply(SOCKS5.Reply.succeeded)) { [self] in
            read(Fixtures.tcpRequest.count) { [self] payload in
                server.consumed(address.raw + payload)
                guard payload == Data(Fixtures.tcpRequest) else {
                    close(reason: "unexpected fixture TCP data"); return
                }
                write(Data(Fixtures.tcpResponse))
            }
        }
    }

    private func startUDPForwarding() {
        handshakeDone()
        write(SOCKS5.reply(SOCKS5.Reply.succeeded)) { self.readDatagramFrame() }
    }

    private func peer(for address: SOCKS5.Address) -> FixtureUDPPeer? {
        guard address.raw == RelayWire.endpoint else { return nil }
        return FixtureUDPPeer(send: { [self] bytes in
            server.consumed(address.raw + bytes)
            guard bytes == Data(Fixtures.request) else {
                close(reason: "unexpected offline payload"); return
            }
            write(RelayWire.frame(payload: Data(Fixtures.response)))
        })
    }

    private func refuseQuery(_ payload: Data, from address: SOCKS5.Address) {
        close(reason: "unexpected fixture endpoint")
    }
