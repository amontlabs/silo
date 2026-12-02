package forwarder

// Wave 2F test (1 December 2026), copied into pkg/services/forwarder of gvisor-tap-vsock with the
// 14 patches of 2026-11-30-vsock-soak-and-patches. Root in the computer sends a TCP SYN as raw IP
// packets, whole or cut into fragments, through gvproxy's stack (IPv4 only, as gvproxy builds it:
// gVisor's IPv6 network package is not even vendored) and its TCP forwarder. The forwarder's
// hand-off, which Silo's boundary receives, records what it is asked to dial and refuses, so
// nothing is dialed. Every case's frames are written, as Ethernet frames, to $W2_FRAMES for the
// boundary relay's test (relay_wave2.rs).

import (
	"context"
	"encoding/hex"
	"fmt"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/containers/gvisor-tap-vsock/pkg/types"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/checksum"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/loopback"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
)

var (
	fGuest  = tcpip.AddrFrom4([4]byte{192, 168, 127, 2})
	fGw     = tcpip.AddrFrom4([4]byte{192, 168, 127, 1})
	fServer = tcpip.AddrFrom4([4]byte{203, 0, 113, 7})
	fGuest6 = tcpip.AddrFrom16([16]byte{0xfd, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2})
	fSrv6   = tcpip.AddrFrom16([16]byte{0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7})
)

// tcpSYN is a SYN's 20-byte TCP header, with its checksum for the given addresses.
func tcpSYN(src, dst tcpip.Address, proto tcpip.NetworkProtocolNumber, sport uint16) []byte {
	b := make([]byte, header.TCPMinimumSize)
	h := header.TCP(b)
	h.Encode(&header.TCPFields{SrcPort: sport, DstPort: 443, SeqNum: 0x11223344, DataOffset: header.TCPMinimumSize, Flags: header.TCPFlagSyn, WindowSize: 65535})
	xsum := header.PseudoHeaderChecksum(header.TCPProtocolNumber, src, dst, uint16(len(b)))
	h.SetChecksum(^checksum.Checksum(b, xsum))
	return b
}

// ipv4Piece is one IPv4 packet carrying payload at byte offset off of the datagram id.
func ipv4Piece(src, dst tcpip.Address, id uint16, off int, more bool, payload []byte) []byte {
	size := header.IPv4MinimumSize + len(payload)
	b := make([]byte, size)
	ip := header.IPv4(b)
	var flags uint8
	if more {
		flags = header.IPv4FlagMoreFragments
	}
	ip.Encode(&header.IPv4Fields{TotalLength: uint16(size), ID: id, Flags: flags, FragmentOffset: uint16(off), TTL: 64, Protocol: uint8(header.TCPProtocolNumber), SrcAddr: src, DstAddr: dst})
	ip.SetChecksum(^ip.CalculateChecksum())
	copy(b[header.IPv4MinimumSize:], payload)
	return b
}

// ipv6SYN is an IPv6 packet holding the SYN, behind a Destination Options header of padding when
// destOpts is set.
func ipv6SYN(sport uint16, destOpts bool) []byte {
	syn := tcpSYN(fGuest6, fSrv6, header.IPv6ProtocolNumber, sport)
	ext := []byte{}
	next := uint8(header.TCPProtocolNumber)
	if destOpts {
		// next header TCP, length 0 (8 bytes), PadN of 4 bytes of padding.
		ext = []byte{uint8(header.TCPProtocolNumber), 0, 1, 4, 0, 0, 0, 0}
		next = 60
	}
	b := make([]byte, header.IPv6MinimumSize+len(ext)+len(syn))
	ip := header.IPv6(b)
	ip.Encode(&header.IPv6Fields{PayloadLength: uint16(len(ext) + len(syn)), TransportProtocol: tcpip.TransportProtocolNumber(next), HopLimit: 64, SrcAddr: fGuest6, DstAddr: fSrv6})
	copy(b[header.IPv6MinimumSize:], ext)
	copy(b[header.IPv6MinimumSize+len(ext):], syn)
	return b
}

func ether(ip []byte) []byte {
	et := []byte{0x08, 0x00}
	if ip[0]>>4 == 6 {
		et = []byte{0x86, 0xdd}
	}
	f := append([]byte{0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xdd, 0x5a, 0x94, 0xef, 0xe4, 0x0c, 0xee}, et...)
	return append(f, ip...)
}

func TestWave2FragmentedSYN(t *testing.T) {
	type tcase struct {
		name   string
		frames [][]byte
	}
	syn := func(sport uint16) []byte { return tcpSYN(fGuest, fServer, ipv4.ProtocolNumber, sport) }
	s1, s2, s3, s4, s5 := syn(40001), syn(40002), syn(40003), syn(40004), syn(40005)
	cases := []tcase{
		{"C1 whole SYN (control)", [][]byte{ipv4Piece(fGuest, fServer, 1, 0, false, s1)}},
		{"C2 first fragment holds 8 bytes of TCP header", [][]byte{
			ipv4Piece(fGuest, fServer, 2, 0, true, s2[:8]), ipv4Piece(fGuest, fServer, 2, 8, false, s2[8:])}},
		{"C3 first fragment holds 16 bytes of TCP header", [][]byte{
			ipv4Piece(fGuest, fServer, 3, 0, true, s3[:16]), ipv4Piece(fGuest, fServer, 3, 16, false, s3[16:])}},
		{"C4 the same 8-byte cut, last fragment sent first", [][]byte{
			ipv4Piece(fGuest, fServer, 4, 8, false, s4[8:]), ipv4Piece(fGuest, fServer, 4, 0, true, s4[:8])}},
		{"C5 two fragments that overlap (bytes 8 to 16 sent twice)", [][]byte{
			ipv4Piece(fGuest, fServer, 5, 0, true, s5[:16]), ipv4Piece(fGuest, fServer, 5, 8, false, s5[8:])}},
		{"C6 IPv6 SYN behind a Destination Options header", [][]byte{ipv6SYN(40006, true)}},
		{"C7 IPv6 SYN, no extension header", [][]byte{ipv6SYN(40007, false)}},
	}

	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol},
	})
	t.Cleanup(s.Close)
	ep := &captureEndpoint{written: make(chan *stack.PacketBuffer, 1<<10)}
	ep.Init(loopback.New(), ep)
	if err := s.CreateNIC(1, ep); err != nil {
		t.Fatal(err)
	}
	if err := s.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber, AddressWithPrefix: fGw.WithPrefix()}, stack.AddressProperties{}); err != nil {
		t.Fatal(err)
	}
	s.SetSpoofing(1, true)
	s.SetPromiscuousMode(1, true)
	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: 1}})
	var mu sync.Mutex
	dialed := map[uint16]string{}
	handoff := func(_ context.Context, src netip.AddrPort, req types.DialRequest) (net.Conn, error) {
		mu.Lock()
		dialed[src.Port()] = fmt.Sprintf("hand-off asked to dial %s from %s", req.DialAddress, src)
		mu.Unlock()
		return nil, fmt.Errorf("refused by the test")
	}
	s.SetTransportProtocolHandler(tcp.ProtocolNumber, TCP(s, map[tcpip.Address]tcpip.Address{}, &sync.Mutex{}, false, 0, time.Second, nil, handoff).HandlePacket)

	var dump strings.Builder
	for i, c := range cases {
		for _, f := range c.frames {
			proto := ipv4.ProtocolNumber
			if f[0]>>4 == 6 {
				proto = header.IPv6ProtocolNumber
			}
			ep.DeliverNetworkPacket(proto, stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(append([]byte(nil), f...))}))
			fmt.Fprintf(&dump, "%d %s\n", i+1, hex.EncodeToString(ether(f)))
		}
	}
	time.Sleep(500 * time.Millisecond)
	for i, c := range cases {
		sport := uint16(40001 + i)
		mu.Lock()
		d, ok := dialed[sport]
		mu.Unlock()
		if !ok {
			d = "gvproxy dials nothing"
		}
		t.Logf("W2 frag %s: %s", c.name, d)
	}
	if p := os.Getenv("W2_FRAMES"); p != "" {
		if err := os.WriteFile(p, []byte(dump.String()), 0o644); err != nil {
			t.Fatal(err)
		}
	}
}
