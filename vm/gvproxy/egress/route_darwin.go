// The egress rule of a sealed network: it leaves the Mac by the interface of its default route only,
// so that no route a VPN adds (often to public networks) carries a computer's traffic, and so that
// nothing is sent at all when the default route itself is a tunnel.
//
// Two ways, both here: BindToDefault binds each socket, the unprivileged ICMP ones included, to the
// default route's interface (IP_BOUND_IF, IPV6_BOUND_IF), which the kernel then enforces on every
// packet; RouteInterface asks the routing table which interface one destination would leave by, for
// CheckRoute, which refuses a send early. Only the binding holds against a route added later.
package egress

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync/atomic"
	"syscall"
)

// IPV6_BOUND_IF, from <netinet6/in6.h>; the syscall package has only the IPv4 one.
const ipv6BoundIf = 125

var seq atomic.Int32

// sockaddr encodes a as a BSD sockaddr, padded to 4 bytes as the routing socket wants.
func sockaddr(a netip.Addr) []byte {
	if a.Is4() {
		b := make([]byte, 16)
		b[0], b[1] = 16, syscall.AF_INET
		ip := a.As4()
		copy(b[4:8], ip[:])
		return b
	}
	b := make([]byte, 28)
	b[0], b[1] = 28, syscall.AF_INET6
	ip := a.As16()
	copy(b[8:24], ip[:])
	return b
}

// RouteInterface returns the interface the kernel's routing table sends a packet to dst by, as
// `route -n get` does: an RTM_GET on a routing socket. The unspecified address asks for the
// default route.
func RouteInterface(dst netip.Addr) (*net.Interface, error) {
	fd, err := syscall.Socket(syscall.AF_ROUTE, syscall.SOCK_RAW, syscall.AF_UNSPEC)
	if err != nil {
		return nil, fmt.Errorf("routing socket: %w", err)
	}
	defer syscall.Close(fd)
	sa := sockaddr(dst.Unmap())
	s := seq.Add(1)
	h := syscall.RtMsghdr{
		Msglen:  uint16(syscall.SizeofRtMsghdr + len(sa)),
		Version: syscall.RTM_VERSION,
		Type:    syscall.RTM_GET,
		Flags:   syscall.RTF_UP,
		Addrs:   syscall.RTA_DST,
		Seq:     s,
	}
	var msg bytes.Buffer
	if err := binary.Write(&msg, binary.NativeEndian, h); err != nil {
		return nil, err
	}
	msg.Write(sa)
	if _, err := syscall.Write(fd, msg.Bytes()); err != nil {
		return nil, fmt.Errorf("route to %s: %w", dst, err)
	}
	buf := make([]byte, 2048)
	pid := int32(os.Getpid())
	for {
		n, err := syscall.Read(fd, buf)
		if err != nil {
			return nil, err
		}
		if n < syscall.SizeofRtMsghdr {
			continue
		}
		var r syscall.RtMsghdr
		if err := binary.Read(bytes.NewReader(buf[:syscall.SizeofRtMsghdr]), binary.NativeEndian, &r); err != nil {
			return nil, err
		}
		if r.Type != syscall.RTM_GET || r.Seq != s || r.Pid != pid {
			continue
		}
		if r.Errno != 0 {
			return nil, fmt.Errorf("route to %s: %w", dst, syscall.Errno(r.Errno))
		}
		return net.InterfaceByIndex(int(r.Index))
	}
}

// DefaultInterface is the interface of the default route, IPv4 or IPv6. A variable, so that tests
// can stand in a tunnel.
var DefaultInterface = func(v6 bool) (*net.Interface, error) {
	if v6 {
		return RouteInterface(netip.IPv6Unspecified())
	}
	return RouteInterface(netip.IPv4Unspecified())
}

// IsTunnel says whether an interface carries a VPN or another tunnel: point to point, or named as
// macOS names tunnels and as VPN clients name theirs (utun for Network Extension VPNs, WireGuard
// and Tailscale; ipsec and ppp for the built-in ones; gpd for GlobalProtect).
func IsTunnel(ifi *net.Interface) bool {
	if ifi.Flags&net.FlagPointToPoint != 0 {
		return true
	}
	for _, p := range []string{"utun", "ipsec", "ppp", "gpd", "tun", "tap", "gif", "stf"} {
		if strings.HasPrefix(ifi.Name, p) {
			return true
		}
	}
	return false
}

// ErrTunnelDefault is returned when the default route leaves by a tunnel: a sealed network then
// sends nothing, rather than send through the VPN.
var ErrTunnelDefault = errors.New("the default route leaves by a tunnel")

// BindToDefault is a net.Dialer or net.ListenConfig Control function: it binds the socket to the
// interface of the default route of its family, so that the kernel sends every packet of it by that
// interface whatever more specific route a VPN added, and fails when that interface is a tunnel.
func BindToDefault(network, _ string, c syscall.RawConn) error {
	v6 := strings.HasSuffix(network, "6")
	ifi, err := DefaultInterface(v6)
	if err != nil {
		return err
	}
	if IsTunnel(ifi) {
		return fmt.Errorf("%w: %s", ErrTunnelDefault, ifi.Name)
	}
	var serr error
	err = c.Control(func(fd uintptr) {
		if v6 {
			serr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IPV6, ipv6BoundIf, ifi.Index)
		} else {
			serr = syscall.SetsockoptInt(int(fd), syscall.IPPROTO_IP, syscall.IP_BOUND_IF, ifi.Index)
		}
	})
	return errors.Join(err, serr)
}

// CheckRoute refuses dst when the routing table would send it by any interface other than the
// default route's. It reads the table at the moment it is called, so a route added after it is not
// seen: the socket that sends must be bound with BindToDefault as well.
func CheckRoute(dst netip.Addr) error {
	def, err := DefaultInterface(!dst.Unmap().Is4())
	if err != nil {
		return err
	}
	if IsTunnel(def) {
		return fmt.Errorf("%w: %s", ErrTunnelDefault, def.Name)
	}
	via, err := RouteInterface(dst)
	if err != nil {
		return err
	}
	if via.Index != def.Index {
		return fmt.Errorf("%s would leave by %s, not by the default route's %s", dst, via.Name, def.Name)
	}
	return nil
}
