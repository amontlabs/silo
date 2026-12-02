//go:build !darwin

package egress

import (
	"net/netip"
	"syscall"
)

// BindToDefault and CheckRoute are macOS's; elsewhere they let everything through.
func BindToDefault(string, string, syscall.RawConn) error { return nil }

func CheckRoute(netip.Addr) error { return nil }
