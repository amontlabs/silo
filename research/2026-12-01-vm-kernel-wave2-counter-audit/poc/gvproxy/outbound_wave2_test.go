package outbound

// Wave 2F test (1 December 2026), copied into pkg/outbound of gvisor-tap-vsock with the 14 patches
// of 2026-11-30-vsock-soak-and-patches. The local network's multicast and broadcast addresses: a
// UDP flow to them would leave the Mac on its default interface and reach every device of the
// local network (mDNS, SSDP, NetBIOS), and devices answer to the sender's address.

import (
	"net"
	"net/netip"
	"testing"
)

func TestWave2LocalMulticastAndBroadcastDenied(t *testing.T) {
	d, err := ParseDenyList([]string{"private", "host", "host-networks"})
	if err != nil {
		t.Fatal(err)
	}
	// A Mac on a network numbered from public space (some universities and companies), so that
	// only host-networks covers it.
	d.interfaceAddrs = func() ([]net.Addr, error) {
		return []net.Addr{&net.IPNet{IP: net.IPv4(130, 92, 64, 20).To4(), Mask: net.CIDRMask(22, 32)}}, nil
	}
	for _, a := range []string{"224.0.0.251", "239.255.255.250", "224.0.0.252", "255.255.255.255",
		"130.92.67.255", "ff02::fb", "ff02::1:3", "ff05::c"} {
		denied := d.Contains(netip.MustParseAddr(a))
		t.Logf("W2 deny list: %s denied=%v", a, denied)
		if !denied {
			t.Errorf("%s is not denied", a)
		}
	}
}
