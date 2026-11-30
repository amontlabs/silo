package main

import (
	"flag"
	"io"
	"log"
	"net"
	"os"

	"golang.org/x/sys/unix"
)

// cmdRelay is #378's relay inside the computer: each TCP connection to -listen is carried over
// vsock to the Mac (CID 2, port -vsock), where libkrun connects it to the proxy's Unix socket.
// TCP_NODELAY is set on the program's connection (#395: without it a reply written in two pieces
// waits 40 ms for a delayed acknowledgement).
func cmdRelay(args []string) {
	fs := flag.NewFlagSet("relay", flag.ExitOnError)
	ln := fs.String("listen", "127.0.0.1:3128", "")
	port := fs.Uint("vsock", 3128, "")
	_ = fs.Parse(args)
	l, err := net.Listen("tcp", *ln)
	if err != nil {
		log.Fatal(err)
	}
	for {
		c, err := l.Accept()
		if err != nil {
			continue
		}
		_ = c.(*net.TCPConn).SetNoDelay(true)
		go func() {
			defer c.Close()
			fd, err := unix.Socket(unix.AF_VSOCK, unix.SOCK_STREAM|unix.SOCK_CLOEXEC, 0)
			if err != nil {
				return
			}
			if err := unix.Connect(fd, &unix.SockaddrVM{CID: unix.VMADDR_CID_HOST, Port: uint32(*port)}); err != nil {
				unix.Close(fd)
				return
			}
			// net.FileConn does not take AF_VSOCK sockets, so the vsock end is a pollable
			// *os.File, half-closed with shutdown(2).
			if err := unix.SetNonblock(fd, true); err != nil {
				unix.Close(fd)
				return
			}
			v := os.NewFile(uintptr(fd), "vsock")
			defer v.Close()
			done := make(chan struct{}, 2)
			go func() {
				_, _ = io.CopyBuffer(v, c, make([]byte, 256<<10))
				_ = unix.Shutdown(fd, unix.SHUT_WR)
				done <- struct{}{}
			}()
			go func() {
				_, _ = io.CopyBuffer(c, v, make([]byte, 256<<10))
				_ = c.(*net.TCPConn).CloseWrite()
				done <- struct{}{}
			}()
			<-done
			<-done
		}()
	}
}
