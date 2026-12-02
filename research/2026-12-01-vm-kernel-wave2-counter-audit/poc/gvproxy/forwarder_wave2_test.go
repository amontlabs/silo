package forwarder

// Wave 2F tests (1 December 2026), copied into pkg/services/forwarder of gvisor-tap-vsock with the
// 14 patches of 2026-11-30-vsock-soak-and-patches. Each drives a forwarder through a gVisor stack,
// as gvproxy's virtual network does, and states one bound on what the computer holds on the Mac.
// The computer sends to the host's address, which gvproxy's NAT turns into 127.0.0.2 here: macOS
// routes it to lo0 and drops it, so no packet leaves this Mac and nothing ever answers.

import (
	"os"
	"runtime"
	"sync"
	"testing"
	"time"

	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/checksum"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/loopback"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/icmp"
	"gvisor.dev/gvisor/pkg/tcpip/transport/udp"
)

var (
	w2Guest   = tcpip.AddrFrom4([4]byte{192, 168, 127, 2})
	w2Gateway = tcpip.AddrFrom4([4]byte{192, 168, 127, 1})
	w2Host    = tcpip.AddrFrom4([4]byte{192, 168, 127, 254})
	w2Nowhere = tcpip.AddrFrom4([4]byte{127, 0, 0, 2})
)

func openFDs(t *testing.T) int {
	// Readdirnames, not ReadDir: on macOS the entries of /dev/fd cannot all be stat'ed.
	f, err := os.Open("/dev/fd")
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	names, err := f.Readdirnames(-1)
	if err != nil {
		t.Fatal(err)
	}
	return len(names)
}

// w2Stack is gvproxy's stack in small: the gateway's address, spoofing and promiscuous mode, a
// default route, and the forwarders of UDP and ICMP.
func w2Stack(t *testing.T) *captureEndpoint {
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{udp.NewProtocol, icmp.NewProtocol4},
	})
	t.Cleanup(s.Close)
	ep := &captureEndpoint{written: make(chan *stack.PacketBuffer, 1<<16)}
	ep.Init(loopback.New(), ep)
	if err := s.CreateNIC(1, ep); err != nil {
		t.Fatal(err)
	}
	if err := s.AddProtocolAddress(1, tcpip.ProtocolAddress{Protocol: ipv4.ProtocolNumber, AddressWithPrefix: w2Gateway.WithPrefix()}, stack.AddressProperties{}); err != nil {
		t.Fatal(err)
	}
	s.SetSpoofing(1, true)
	s.SetPromiscuousMode(1, true)
	s.SetRouteTable([]tcpip.Route{{Destination: header.IPv4EmptySubnet, NIC: 1}})
	nat := map[tcpip.Address]tcpip.Address{w2Host: w2Nowhere}
	s.SetTransportProtocolHandler(udp.ProtocolNumber, UDP(s, nat, &sync.Mutex{}, false, nil).HandlePacket)
	s.SetTransportProtocolHandler(icmp.ProtocolNumber4, ICMP(s, nat, &sync.Mutex{}, false, nil).HandlePacket)
	return ep
}

func udpDatagram(src, dst tcpip.Address, sport, dport uint16, payload []byte) *stack.PacketBuffer {
	size := header.IPv4MinimumSize + header.UDPMinimumSize + len(payload)
	buf := make([]byte, size)
	ip := header.IPv4(buf)
	ip.Encode(&header.IPv4Fields{TotalLength: uint16(size), TTL: 64, Protocol: uint8(header.UDPProtocolNumber), SrcAddr: src, DstAddr: dst})
	ip.SetChecksum(^ip.CalculateChecksum())
	u := header.UDP(ip.Payload())
	u.Encode(&header.UDPFields{SrcPort: sport, DstPort: dport, Length: uint16(header.UDPMinimumSize + len(payload))})
	copy(u.Payload(), payload)
	xsum := header.PseudoHeaderChecksum(header.UDPProtocolNumber, src, dst, uint16(len(u)))
	u.SetChecksum(^u.CalculateChecksum(checksum.Checksum(payload, xsum)))
	return stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(buf)})
}

// One datagram from each of 1,100 source ports: each new flow holds a host UDP socket, and with it
// one of the Mac's 16,384 ephemeral ports, for 90 s. The bound: at most MaxUDPFlows (1,024) of them.
func TestWave2UDPFlowsBounded(t *testing.T) {
	ep := w2Stack(t)
	before, g0 := openFDs(t), runtime.NumGoroutine()
	for i := 0; i < 1100; i++ {
		ep.DeliverNetworkPacket(ipv4.ProtocolNumber, udpDatagram(w2Guest, w2Host, uint16(20000+i), 9, []byte("x")))
	}
	time.Sleep(1500 * time.Millisecond)
	held := openFDs(t) - before
	t.Logf("W2 udp: 1100 guest flows -> +%d host fds, +%d goroutines", held, runtime.NumGoroutine()-g0)
	if held > 1024+16 {
		t.Fatalf("the computer holds %d host sockets for UDP", held)
	}
}

// 600 pings that nobody answers: each gets a goroutine and a host ICMP socket for 5 s, outside the
// UDP bound. The bound asked of the fix: at most 64 in flight.
func TestWave2PingsBounded(t *testing.T) {
	ep := w2Stack(t)
	if c, err := createICMPConnection(); err != nil {
		t.Skip("no ICMP socket: ", err)
	} else {
		c.Close()
	}
	before, g0 := openFDs(t), runtime.NumGoroutine()
	for i := 0; i < 600; i++ {
		ep.DeliverNetworkPacket(ipv4.ProtocolNumber, echoRequest(w2Guest, w2Host, uint16(i), 1))
	}
	time.Sleep(1 * time.Second)
	held := openFDs(t) - before
	t.Logf("W2 icmp: 600 unanswered pings -> +%d host fds, +%d goroutines, each held 5 s", held, runtime.NumGoroutine()-g0)
	if held > 64+16 {
		t.Fatalf("the computer holds %d host ICMP sockets", held)
	}
}
