//go:build !linux

package main

import "log"

func cmdRelay([]string) { log.Fatal("relay runs inside the Linux computer only") }
