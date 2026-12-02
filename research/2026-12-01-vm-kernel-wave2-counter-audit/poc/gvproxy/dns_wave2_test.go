package dns

// Wave 2F test (1 December 2026), copied into pkg/services/dns of gvisor-tap-vsock with the 14
// patches of 2026-11-30-vsock-soak-and-patches. With -dns-upstream, as Track 7's fix makes -sealed
// require, every name no zone holds is looked up at the upstream through Go's resolver, which
// opens a host UDP socket per query it sends; and the DNS library serves every datagram in a
// goroutine of its own. Here the upstream is a socket on 127.0.0.1 that never answers.

import (
	"fmt"
	"net"
	"os"
	"runtime"
	"testing"
	"time"

	"github.com/miekg/dns"
)

func w2OpenFDs(t *testing.T) int {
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

// 500 queries for names no zone holds, sent to the gateway's DNS without waiting for answers. The
// bound asked of the fix: at most MaxUpstreamLookups (128) lookups at the upstream at once, each
// with its A and AAAA queries.
func TestWave2DNSLookupsBounded(t *testing.T) {
	hole, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer hole.Close()
	go func() {
		b := make([]byte, 2048)
		for {
			if _, _, err := hole.ReadFrom(b); err != nil {
				return
			}
		}
	}()
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	s, err := NewWithUpstreamServers(pc, ln, nil, []string{hole.LocalAddr().String()})
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = s.Serve() }()
	defer pc.Close()
	defer ln.Close()
	c, err := net.Dial("udp", pc.LocalAddr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	time.Sleep(200 * time.Millisecond)
	before, g0 := w2OpenFDs(t), runtime.NumGoroutine()
	for i := 0; i < 500; i++ {
		m := new(dns.Msg)
		m.SetQuestion(fmt.Sprintf("n%d.example.com.", i), dns.TypeA)
		b, _ := m.Pack()
		if _, err := c.Write(b); err != nil {
			t.Fatal(err)
		}
	}
	time.Sleep(1500 * time.Millisecond)
	held := w2OpenFDs(t) - before
	t.Logf("W2 dns: 500 queries to an upstream that never answers -> +%d host fds, +%d goroutines", held, runtime.NumGoroutine()-g0)
	if held > 2*128+16 {
		t.Fatalf("the computer's DNS queries hold %d host sockets", held)
	}
}
