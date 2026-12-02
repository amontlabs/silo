package egress

// Every test here reads the routing table or connects UDP sockets, which chooses a route and a
// source address and sends nothing. No route, interface or address of the Mac is changed, and only
// interface names are printed.

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"os"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"testing"
)

// ifaceOf names the interface that holds address a.
func ifaceOf(t *testing.T, a netip.Addr) string {
	ifs, err := net.Interfaces()
	if err != nil {
		t.Fatal(err)
	}
	for _, ifi := range ifs {
		addrs, _ := ifi.Addrs()
		for _, x := range addrs {
			if n, ok := x.(*net.IPNet); ok {
				if b, ok := netip.AddrFromSlice(n.IP); ok && b.Unmap() == a.Unmap() {
					return ifi.Name
				}
			}
		}
	}
	return "no interface"
}

// sourceFor connects a UDP socket to dst (bound to interface index bind when it is not 0) and
// returns the interface the kernel chose the source address from.
func sourceFor(t *testing.T, dst netip.Addr, bind int) (string, error) {
	fd, err := syscall.Socket(syscall.AF_INET, syscall.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer syscall.Close(fd)
	if bind != 0 {
		if err := syscall.SetsockoptInt(fd, syscall.IPPROTO_IP, syscall.IP_BOUND_IF, bind); err != nil {
			t.Fatal(err)
		}
	}
	if err := syscall.Connect(fd, &syscall.SockaddrInet4{Port: 9, Addr: dst.As4()}); err != nil {
		return "", err
	}
	sa, err := syscall.Getsockname(fd)
	if err != nil {
		t.Fatal(err)
	}
	return ifaceOf(t, netip.AddrFrom4(sa.(*syscall.SockaddrInet4).Addr)), nil
}

// tunnelRouted returns an IPv4 address the Mac routes through a tunnel, from `netstat -rn`, or
// skips the test when there is none.
func tunnelRouted(t *testing.T) netip.Addr {
	if def, err := DefaultInterface(false); err == nil && IsTunnel(def) {
		t.Skipf("the default route leaves by %s, a tunnel: no split tunnel to avoid", def.Name)
	}
	out, err := exec.Command("netstat", "-rn", "-f", "inet").Output()
	if err != nil {
		t.Skip(err)
	}
	for _, l := range strings.Split(string(out), "\n") {
		f := strings.Fields(l)
		if len(f) < 4 || !strings.HasPrefix(f[3], "utun") && !strings.HasPrefix(f[3], "ipsec") && !strings.HasPrefix(f[3], "ppp") {
			continue
		}
		// netstat abbreviates networks: "100.64/10" is 100.64.0.0/10, "10" is 10.0.0.0/8.
		d, bits, net := f[0], 32, false
		if i := strings.IndexByte(d, '/'); i >= 0 {
			bits, _ = strconv.Atoi(d[i+1:])
			d, net = d[:i], true
		}
		parts := strings.Split(d, ".")
		if len(parts) < 4 {
			net = true
			if !strings.Contains(f[0], "/") {
				bits = 8 * len(parts)
			}
		}
		for len(parts) < 4 {
			parts = append(parts, "0")
		}
		a, err := netip.ParseAddr(strings.Join(parts, "."))
		if err != nil || bits < 8 {
			continue
		}
		if net && bits < 32 {
			b := a.As4()
			b[3] |= 1
			a = netip.AddrFrom4(b)
		}
		if ifi, err := RouteInterface(a); err == nil && IsTunnel(ifi) {
			return a
		}
	}
	t.Skip("no IPv4 route through a tunnel on this Mac")
	return netip.Addr{}
}

func TestDefaultInterfaceIsRouteGetDefault(t *testing.T) {
	ifi, err := DefaultInterface(false)
	if err != nil {
		t.Fatal(err)
	}
	out, _ := exec.Command("route", "-n", "get", "default").Output()
	want := ""
	for _, l := range strings.Split(string(out), "\n") {
		if f := strings.Fields(l); len(f) == 2 && f[0] == "interface:" {
			want = f[1]
		}
	}
	t.Logf("egress: default route by RTM_GET: %s (tunnel=%v); route -n get default: %s", ifi.Name, IsTunnel(ifi), want)
	if ifi.Name != want {
		t.Fatalf("RTM_GET says %s, route(8) says %s", ifi.Name, want)
	}
}

// Binding does not reach what the Mac delivers to itself: a packet to 127.0.0.1 (or to one of the
// Mac's own addresses) goes by lo0 whatever interface the socket is bound to. So the deny list's
// "private" and "host" stay needed beside the binding.
func TestBindingLeavesLocalDeliveryAlone(t *testing.T) {
	def, err := DefaultInterface(false)
	if err != nil {
		t.Fatal(err)
	}
	dst := netip.MustParseAddr("127.0.0.1")
	free, err := sourceFor(t, dst, 0)
	if err != nil {
		t.Fatal(err)
	}
	bound, berr := sourceFor(t, dst, def.Index)
	t.Logf("egress: to 127.0.0.1 unbound -> source from %s; bound to %s -> source from %s (connect error: %v)", free, def.Name, bound, berr)
	if free != "lo0" || bound != "lo0" {
		t.Fatal("local delivery is not what this test records")
	}
}

// The case of finding 2 itself, on this Mac's own routes: an address a VPN routes through its
// tunnel. Unbound, the socket's source is the tunnel's; bound, the tunnel is not used.
func TestBindingAvoidsATunnelRoute(t *testing.T) {
	dst := tunnelRouted(t)
	def, err := DefaultInterface(false)
	if err != nil {
		t.Fatal(err)
	}
	via, _ := RouteInterface(dst)
	free, err := sourceFor(t, dst, 0)
	if err != nil {
		t.Fatal(err)
	}
	bound, berr := sourceFor(t, dst, def.Index)
	t.Logf("egress: an address routed by %s: unbound -> source from %s; bound to %s -> source from %s (connect error: %v)", via.Name, free, def.Name, bound, berr)
	if !strings.HasPrefix(free, via.Name) || bound == via.Name {
		t.Fatal("binding did not keep the socket off the tunnel")
	}
	if err := CheckRoute(dst); err == nil {
		t.Fatal("CheckRoute let a tunnel-routed address through")
	} else {
		t.Logf("egress: CheckRoute refuses it: %v", strings.Replace(err.Error(), dst.String(), "the address", 1))
	}
}

// The Control function on a real net.Dialer, as gvproxy's forwarders and Silo's boundary would
// use it, to an address this Mac routes through a tunnel.
func TestDialerBindsToTheDefaultRoute(t *testing.T) {
	dst := tunnelRouted(t)
	def, err := DefaultInterface(false)
	if err != nil {
		t.Fatal(err)
	}
	via, _ := RouteInterface(dst)
	for _, d := range []net.Dialer{{}, {Control: BindToDefault}} {
		c, err := d.DialContext(context.Background(), "udp4", netip.AddrPortFrom(dst, 9).String())
		if err != nil {
			t.Fatal(err)
		}
		src := ifaceOf(t, c.LocalAddr().(*net.UDPAddr).AddrPort().Addr())
		c.Close()
		t.Logf("egress: net.Dialer{Control: %v} to an address routed by %s -> source from %s", d.Control != nil, via.Name, src)
		if d.Control != nil && src != def.Name {
			t.Fatalf("the bound dialer left by %s, not %s", src, def.Name)
		}
	}
}

// On a Mac whose default route really is a tunnel, a bound dial and the route check both refuse.
func TestRealTunnelDefaultRouteRefuses(t *testing.T) {
	def, err := DefaultInterface(false)
	if err != nil {
		t.Fatal(err)
	}
	if !IsTunnel(def) {
		t.Skipf("the default route leaves by %s, not a tunnel", def.Name)
	}
	d := net.Dialer{Control: BindToDefault}
	_, err = d.Dial("udp4", "192.0.2.1:9")
	t.Logf("egress: default route by %s -> dial: %v", def.Name, err)
	if !errors.Is(err, ErrTunnelDefault) {
		t.Fatalf("dial through the tunnel default %s was not refused: %v", def.Name, err)
	}
	if err := CheckRoute(netip.MustParseAddr("192.0.2.1")); !errors.Is(err, ErrTunnelDefault) {
		t.Fatalf("CheckRoute let a send through the tunnel default %s: %v", def.Name, err)
	}
}

// A full-tunnel VPN: the default route itself is a tunnel. Nothing is sent.
func TestTunnelDefaultRouteRefuses(t *testing.T) {
	real := DefaultInterface
	t.Cleanup(func() { DefaultInterface = real })
	DefaultInterface = func(bool) (*net.Interface, error) {
		return &net.Interface{Index: 99, Name: "utun9", Flags: net.FlagUp | net.FlagPointToPoint}, nil
	}
	d := net.Dialer{Control: BindToDefault}
	_, err := d.Dial("udp4", "192.0.2.1:9")
	t.Logf("egress: default route by utun9 -> dial: %v; CheckRoute: %v", err, CheckRoute(netip.MustParseAddr("192.0.2.1")))
	if !errors.Is(err, ErrTunnelDefault) {
		t.Fatalf("dial through a tunnel default was not refused: %v", err)
	}
}

// pingSocket opens an unprivileged ICMP socket as gvproxy's ping forwarder does (x/net/icmp's
// ListenPacket("udp4")) and gives it to control, as the forwarder gives it EgressControl.
func pingSocket(t *testing.T, control func(string, string, syscall.RawConn) error) (int, error) {
	fd, err := syscall.Socket(syscall.AF_INET, syscall.SOCK_DGRAM, syscall.IPPROTO_ICMP)
	if err != nil {
		t.Skipf("no unprivileged ICMP socket: %v", err)
	}
	f := os.NewFile(uintptr(fd), "ping")
	c, err := net.FilePacketConn(f)
	f.Close()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	raw, err := c.(syscall.Conn).SyscallConn()
	if err != nil {
		t.Fatal(err)
	}
	var bound int
	cerr := raw.Control(func(s uintptr) { bound = int(s) })
	if cerr != nil {
		t.Fatal(cerr)
	}
	return bound, control("udp4", "", raw)
}

// A ping's socket is bound to the default route's interface as a dial's is, so the kernel sends
// the ping by it whatever route a VPN adds after any check of the routing table; and it is refused
// when that interface is a tunnel. The default route is stood in by lo0, then by a tunnel, so the
// test does not depend on this Mac's routes; binding sends nothing.
func TestPingSocketBindsToTheDefaultRoute(t *testing.T) {
	lo, err := net.InterfaceByName("lo0")
	if err != nil {
		t.Fatal(err)
	}
	real := DefaultInterface
	t.Cleanup(func() { DefaultInterface = real })
	DefaultInterface = func(bool) (*net.Interface, error) { return lo, nil }
	fd, err := pingSocket(t, BindToDefault)
	if err != nil {
		t.Fatal(err)
	}
	got, err := syscall.GetsockoptInt(fd, syscall.IPPROTO_IP, syscall.IP_BOUND_IF)
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("egress: ping socket bound to interface %d; default route by lo0 (%d)", got, lo.Index)
	if got != lo.Index {
		t.Fatalf("the ping socket is bound to interface %d, not the default route's lo0", got)
	}

	DefaultInterface = func(bool) (*net.Interface, error) {
		return &net.Interface{Index: 99, Name: "utun9", Flags: net.FlagUp | net.FlagPointToPoint}, nil
	}
	if _, err := pingSocket(t, BindToDefault); !errors.Is(err, ErrTunnelDefault) {
		t.Fatalf("a ping socket was bound with a tunnel as the default route: %v", err)
	}
}

// What a check per send costs: one RTM_GET.
func BenchmarkRouteInterface(b *testing.B) {
	a := netip.MustParseAddr("192.0.2.1")
	for i := 0; i < b.N; i++ {
		if _, err := RouteInterface(a); err != nil {
			b.Fatal(err)
		}
	}
}
