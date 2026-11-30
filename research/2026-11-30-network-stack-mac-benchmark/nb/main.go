// nb: the network bench of the 30 November 2026 study. One binary for the Mac and the computer.
//
// On the Mac:
//
//	nb serve -bulk :7001 -rr :7002 -conn :7003 -http :7004    servers the clients below measure
//	nb cproxy -listen unix:/path -log f [-remap a=b]          an HTTP CONNECT proxy (#378's Mac end)
//	nb sentinel -tcp a,b -udp c,d -dns e -log f              listeners that log who reached them
//
// In the computer (or on the Mac, for the baseline), each printing one JSON line:
//
//	nb bulk -addr h:p -dir up|down -t 10                     one TCP stream, Gbit/s
//	nb rr -addr h:p -t 5                                     1-byte TCP ping-pong, latencies
//	nb httprr -url http://h:p/rr -t 5                        HTTP keep-alive requests, latencies
//	nb conn -addr h:p -t 5                                   new connections one after the other
//	nb burst -addr h:p -n 2000 -c 200                        connections opened all at once
//	nb workload -base http://h:p -big 100 -small 500 -par 16 a 100 MB download, then small fetches
//	nb relay -listen 127.0.0.1:3128 -vsock 3128              TCP to vsock (#378's relay, Linux)
//
// Every client takes -proxy h:p: it then opens each connection with HTTP CONNECT through it.
package main

import (
	"bufio"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"math"
	"net"
	"net/http"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var proxyAddr string

func out(v map[string]any) {
	b, _ := json.Marshal(v)
	fmt.Println(string(b))
}

// dial opens a TCP connection to addr, through the CONNECT proxy when one is set.
func dial(addr string, timeout time.Duration) (net.Conn, error) {
	if proxyAddr == "" {
		return net.DialTimeout("tcp", addr, timeout)
	}
	c, err := net.DialTimeout("tcp", proxyAddr, timeout)
	if err != nil {
		return nil, err
	}
	_ = c.SetDeadline(time.Now().Add(timeout))
	fmt.Fprintf(c, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n\r\n", addr, addr)
	// Read the reply byte by byte so no byte of the tunnel is consumed here.
	var hdr []byte
	one := make([]byte, 1)
	for !strings.HasSuffix(string(hdr), "\r\n\r\n") {
		if _, err := c.Read(one); err != nil {
			c.Close()
			return nil, fmt.Errorf("proxy: %w", err)
		}
		hdr = append(hdr, one[0])
		if len(hdr) > 4096 {
			c.Close()
			return nil, errors.New("proxy: reply too long")
		}
	}
	if !strings.HasPrefix(string(hdr), "HTTP/1.1 200") && !strings.HasPrefix(string(hdr), "HTTP/1.0 200") {
		c.Close()
		return nil, fmt.Errorf("proxy: %s", strings.SplitN(string(hdr), "\r\n", 2)[0])
	}
	_ = c.SetDeadline(time.Time{})
	return c, nil
}

func stats(lat []float64) map[string]any {
	if len(lat) == 0 {
		return map[string]any{"n": 0}
	}
	sort.Float64s(lat)
	q := func(p float64) float64 {
		i := int(math.Ceil(p*float64(len(lat)))) - 1
		if i < 0 {
			i = 0
		}
		return math.Round(lat[i]*1000) / 1000
	}
	sum := 0.0
	for _, v := range lat {
		sum += v
	}
	return map[string]any{"n": len(lat), "p50_ms": q(0.50), "p95_ms": q(0.95), "p99_ms": q(0.99),
		"max_ms": q(1), "min_ms": q(0), "mean_ms": math.Round(sum/float64(len(lat))*1000) / 1000}
}

func ms(d time.Duration) float64 { return float64(d.Nanoseconds()) / 1e6 }

// ---- servers ---------------------------------------------------------------------------------

func listen(addr string, handle func(net.Conn)) {
	if addr == "" {
		return
	}
	l, err := net.Listen("tcp", addr)
	if err != nil {
		log.Fatal(err)
	}
	go func() {
		for {
			c, err := l.Accept()
			if err != nil {
				continue
			}
			go handle(c)
		}
	}()
}

func serveBulk(c net.Conn) {
	defer c.Close()
	op := make([]byte, 9)
	if _, err := io.ReadFull(c, op[:1]); err != nil {
		return
	}
	switch op[0] {
	case 'U': // the client sends until it closes its side; the server answers the byte count
		n, _ := io.CopyBuffer(io.Discard, c, make([]byte, 1<<20))
		binary.BigEndian.PutUint64(op[1:], uint64(n))
		_, _ = c.Write(op[1:])
	case 'D': // the server sends for the given milliseconds, then closes
		if _, err := io.ReadFull(c, op[1:]); err != nil {
			return
		}
		end := time.Now().Add(time.Duration(binary.BigEndian.Uint64(op[1:])) * time.Millisecond)
		buf := make([]byte, 1<<20)
		for time.Now().Before(end) {
			if _, err := c.Write(buf); err != nil {
				return
			}
		}
	}
}

func serveRR(c net.Conn) {
	defer c.Close()
	b := make([]byte, 1)
	for {
		if _, err := c.Read(b); err != nil {
			return
		}
		if _, err := c.Write(b); err != nil {
			return
		}
	}
}

func serveConn(c net.Conn) {
	b := make([]byte, 1)
	_ = c.SetDeadline(time.Now().Add(10 * time.Second))
	if _, err := c.Read(b); err == nil {
		_, _ = c.Write(b)
	}
	c.Close()
}

var zeros = make([]byte, 1<<20)

func httpMux() *http.ServeMux {
	m := http.NewServeMux()
	m.HandleFunc("/rr", func(w http.ResponseWriter, r *http.Request) { _, _ = w.Write([]byte("ok\n")) })
	m.HandleFunc("/bytes", func(w http.ResponseWriter, r *http.Request) {
		n, _ := strconv.ParseInt(r.URL.Query().Get("n"), 10, 64)
		w.Header().Set("Content-Length", strconv.FormatInt(n, 10))
		w.Header().Set("Content-Type", "application/octet-stream")
		for n > 0 {
			k := int64(len(zeros))
			if n < k {
				k = n
			}
			if _, err := w.Write(zeros[:k]); err != nil {
				return
			}
			n -= k
		}
	})
	return m
}

func cmdServe(args []string) {
	fs := flag.NewFlagSet("serve", flag.ExitOnError)
	bulk := fs.String("bulk", "", "")
	rr := fs.String("rr", "", "")
	conn := fs.String("conn", "", "")
	h := fs.String("http", "", "")
	_ = fs.Parse(args)
	listen(*bulk, serveBulk)
	listen(*rr, serveRR)
	listen(*conn, serveConn)
	if *h != "" {
		go func() { log.Fatal(http.ListenAndServe(*h, httpMux())) }()
	}
	select {}
}

// cproxy: an HTTP CONNECT proxy, the Mac end of #378's card that leads nowhere. Each tunnel's
// destination is logged; -remap rewrites a host before dialling (the stand-in internet).
func cmdCProxy(args []string) {
	fs := flag.NewFlagSet("cproxy", flag.ExitOnError)
	ln := fs.String("listen", "", "unix:/path or tcp:addr")
	logPath := fs.String("log", "/dev/null", "")
	remap := fs.String("remap", "", "host=host[,host=host]")
	_ = fs.Parse(args)
	rm := map[string]string{}
	for _, kv := range strings.Split(*remap, ",") {
		if a, b, ok := strings.Cut(kv, "="); ok {
			rm[a] = b
		}
	}
	lf, _ := os.OpenFile(*logPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	var mu sync.Mutex
	network, addr, _ := strings.Cut(*ln, ":")
	if network == "unix" {
		_ = os.Remove(addr)
	}
	l, err := net.Listen(network, addr)
	if err != nil {
		log.Fatal(err)
	}
	for {
		c, err := l.Accept()
		if err != nil {
			continue
		}
		go func() {
			defer c.Close()
			br := bufio.NewReader(c)
			line, err := br.ReadString('\n')
			if err != nil {
				return
			}
			for {
				h, err := br.ReadString('\n')
				if err != nil {
					return
				}
				if h == "\r\n" || h == "\n" {
					break
				}
			}
			f := strings.Fields(line)
			if len(f) < 2 || f[0] != "CONNECT" {
				fmt.Fprintf(c, "HTTP/1.1 405 Method Not Allowed\r\n\r\n")
				return
			}
			host, port, _ := net.SplitHostPort(f[1])
			if r, ok := rm[host]; ok {
				host = r
			}
			mu.Lock()
			fmt.Fprintf(lf, "%s CONNECT %s\n", time.Now().Format(time.RFC3339Nano), f[1])
			mu.Unlock()
			u, err := net.DialTimeout("tcp", net.JoinHostPort(host, port), 10*time.Second)
			if err != nil {
				fmt.Fprintf(c, "HTTP/1.1 502 Bad Gateway\r\n\r\n")
				return
			}
			defer u.Close()
			fmt.Fprintf(c, "HTTP/1.1 200 Connection established\r\n\r\n")
			splice(c, br, u)
		}()
	}
}

// splice copies both ways until both sides are done, half-closing as each side ends.
func splice(a net.Conn, ar io.Reader, b net.Conn) {
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		_, _ = io.CopyBuffer(b, ar, make([]byte, 256<<10))
		closeWrite(b)
	}()
	go func() {
		defer wg.Done()
		_, _ = io.CopyBuffer(a, b, make([]byte, 256<<10))
		closeWrite(a)
	}()
	wg.Wait()
}

func closeWrite(c net.Conn) {
	if cw, ok := c.(interface{ CloseWrite() error }); ok {
		_ = cw.CloseWrite()
	} else {
		_ = c.Close()
	}
}

// sentinel: listeners on the Mac that log every connection or datagram that reaches them, so
// the hostile suite can say from outside what a computer reached. -dns answers every A query
// with 192.0.2.1 and logs the name.
func cmdSentinel(args []string) {
	fs := flag.NewFlagSet("sentinel", flag.ExitOnError)
	tcp := fs.String("tcp", "", "")
	udp := fs.String("udp", "", "")
	dns := fs.String("dns", "", "")
	logPath := fs.String("log", "/dev/stdout", "")
	_ = fs.Parse(args)
	lf, _ := os.OpenFile(*logPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
	var mu sync.Mutex
	rec := func(f string, a ...any) {
		mu.Lock()
		defer mu.Unlock()
		fmt.Fprintf(lf, time.Now().Format("15:04:05.000")+" "+f+"\n", a...)
	}
	for _, a := range strings.Split(*tcp, ",") {
		if a == "" {
			continue
		}
		a := a
		l, err := net.Listen("tcp", a)
		if err != nil {
			log.Fatal(err)
		}
		go func() {
			for {
				c, err := l.Accept()
				if err != nil {
					continue
				}
				rec("tcp %s from %s", a, c.RemoteAddr())
				_, _ = c.Write([]byte("SENTINEL " + a + "\n"))
				c.Close()
			}
		}()
	}
	udpServe := func(a string, dnsMode bool) {
		pc, err := net.ListenPacket("udp", a)
		if err != nil {
			log.Fatal(err)
		}
		go func() {
			b := make([]byte, 2048)
			for {
				n, from, err := pc.ReadFrom(b)
				if err != nil {
					continue
				}
				if dnsMode {
					name := dnsName(b[:n])
					rec("dns %s from %s name %s", a, from, name)
					if r := dnsAnswer(b[:n]); r != nil {
						_, _ = pc.WriteTo(r, from)
					}
					continue
				}
				rec("udp %s from %s %q", a, from, string(b[:n]))
				_, _ = pc.WriteTo([]byte("SENTINEL "+a+"\n"), from)
			}
		}()
	}
	for _, a := range strings.Split(*udp, ",") {
		if a != "" {
			udpServe(a, false)
		}
	}
	if *dns != "" {
		udpServe(*dns, true)
	}
	select {}
}

func dnsName(q []byte) string {
	if len(q) < 13 {
		return "?"
	}
	var parts []string
	i := 12
	for i < len(q) && q[i] != 0 {
		l := int(q[i])
		if i+1+l > len(q) {
			return "?"
		}
		parts = append(parts, string(q[i+1:i+1+l]))
		i += 1 + l
	}
	return strings.Join(parts, ".")
}

func dnsAnswer(q []byte) []byte {
	if len(q) < 12 {
		return nil
	}
	end := 12
	for end < len(q) && q[end] != 0 {
		end += int(q[end]) + 1
	}
	end += 5 // the zero label, QTYPE, QCLASS
	if end > len(q) {
		return nil
	}
	r := append([]byte{}, q[:end]...)
	r[2] = 0x81
	r[3] = 0x80
	binary.BigEndian.PutUint16(r[6:], 1) // one answer
	binary.BigEndian.PutUint16(r[8:], 0)
	binary.BigEndian.PutUint16(r[10:], 0)
	return append(r, 0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 192, 0, 2, 1)
}

// ---- clients ---------------------------------------------------------------------------------

func cmdBulk(args []string) {
	fs := flag.NewFlagSet("bulk", flag.ExitOnError)
	addr := fs.String("addr", "", "")
	dir := fs.String("dir", "down", "up: computer to server; down: server to computer")
	secs := fs.Float64("t", 10, "")
	fs.StringVar(&proxyAddr, "proxy", "", "")
	_ = fs.Parse(args)
	c, err := dial(*addr, 10*time.Second)
	if err != nil {
		out(map[string]any{"test": "bulk", "dir": *dir, "error": err.Error()})
		os.Exit(1)
	}
	defer c.Close()
	dur := time.Duration(*secs * float64(time.Second))
	var total atomic.Int64
	var ivs []float64
	stop := make(chan struct{})
	tick := func(start time.Time) {
		t := time.NewTicker(500 * time.Millisecond)
		defer t.Stop()
		last := int64(0)
		for {
			select {
			case <-stop:
				return
			case <-t.C:
				n := total.Load()
				ivs = append(ivs, math.Round(float64(n-last)*8/0.5/1e9*1000)/1000)
				last = n
			}
		}
	}
	buf := make([]byte, 1<<20)
	var start time.Time
	var elapsed time.Duration
	if *dir == "up" {
		_, _ = c.Write([]byte{'U'})
		start = time.Now()
		go tick(start)
		end := start.Add(dur)
		for time.Now().Before(end) {
			n, err := c.Write(buf)
			total.Add(int64(n))
			if err != nil {
				break
			}
		}
		closeWrite(c)
		reply := make([]byte, 8)
		_ = c.SetReadDeadline(time.Now().Add(60 * time.Second))
		if _, err := io.ReadFull(c, reply); err != nil {
			close(stop)
			out(map[string]any{"test": "bulk", "dir": *dir, "error": "no count from server: " + err.Error()})
			os.Exit(1)
		}
		elapsed = time.Since(start)
		total.Store(int64(binary.BigEndian.Uint64(reply)))
	} else {
		op := make([]byte, 9)
		op[0] = 'D'
		binary.BigEndian.PutUint64(op[1:], uint64(dur.Milliseconds()))
		_, _ = c.Write(op)
		n, err := c.Read(buf) // the clock starts at the first byte
		start = time.Now()
		total.Add(int64(n))
		go tick(start)
		for err == nil {
			n, err = c.Read(buf)
			total.Add(int64(n))
		}
		elapsed = time.Since(start)
	}
	close(stop)
	b := total.Load()
	out(map[string]any{"test": "bulk", "dir": *dir, "bytes": b, "secs": elapsed.Seconds(),
		"gbps": math.Round(float64(b)*8/elapsed.Seconds()/1e9*1000) / 1000, "intervals": ivs})
}

func cmdRR(args []string) {
	fs := flag.NewFlagSet("rr", flag.ExitOnError)
	addr := fs.String("addr", "", "")
	secs := fs.Float64("t", 5, "")
	fs.StringVar(&proxyAddr, "proxy", "", "")
	_ = fs.Parse(args)
	c, err := dial(*addr, 10*time.Second)
	if err != nil {
		out(map[string]any{"test": "rr", "error": err.Error()})
		os.Exit(1)
	}
	defer c.Close()
	if tc, ok := c.(*net.TCPConn); ok {
		_ = tc.SetNoDelay(true)
	}
	b := []byte{1}
	var lat []float64
	end := time.Now().Add(time.Duration(*secs * float64(time.Second)))
	for time.Now().Before(end) {
		t0 := time.Now()
		if _, err := c.Write(b); err != nil {
			break
		}
		if _, err := io.ReadFull(c, b); err != nil {
			break
		}
		lat = append(lat, ms(time.Since(t0)))
	}
	s := stats(lat)
	s["test"] = "rr"
	out(s)
}

func httpClient(conns int) *http.Client {
	tr := &http.Transport{
		MaxIdleConnsPerHost: conns, MaxConnsPerHost: conns, DisableCompression: true,
		DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			return dial(addr, 10*time.Second)
		},
	}
	return &http.Client{Transport: tr, Timeout: 120 * time.Second}
}

func get(cl *http.Client, url string) (int64, error) {
	r, err := cl.Get(url)
	if err != nil {
		return 0, err
	}
	defer r.Body.Close()
	n, err := io.CopyBuffer(io.Discard, r.Body, make([]byte, 256<<10))
	if err == nil && r.StatusCode != 200 {
		err = fmt.Errorf("status %d", r.StatusCode)
	}
	return n, err
}

func cmdHTTPRR(args []string) {
	fs := flag.NewFlagSet("httprr", flag.ExitOnError)
	url := fs.String("url", "", "")
	secs := fs.Float64("t", 5, "")
	fs.StringVar(&proxyAddr, "proxy", "", "")
	_ = fs.Parse(args)
	cl := httpClient(1)
	if _, err := get(cl, *url); err != nil { // the connection is opened outside the timing
		out(map[string]any{"test": "httprr", "error": err.Error()})
		os.Exit(1)
	}
	var lat []float64
	errs := 0
	end := time.Now().Add(time.Duration(*secs * float64(time.Second)))
	for time.Now().Before(end) {
		t0 := time.Now()
		if _, err := get(cl, *url); err != nil {
			errs++
			continue
		}
		lat = append(lat, ms(time.Since(t0)))
	}
	s := stats(lat)
	s["test"], s["errors"] = "httprr", errs
	out(s)
}

var connTimeout = 15 * time.Second

func oneConn(addr string) (float64, error) {
	t0 := time.Now()
	c, err := dial(addr, connTimeout)
	if err != nil {
		return ms(time.Since(t0)), err
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(connTimeout))
	b := []byte{7}
	if _, err := c.Write(b); err != nil {
		return ms(time.Since(t0)), err
	}
	if _, err := io.ReadFull(c, b); err != nil {
		return ms(time.Since(t0)), err
	}
	return ms(time.Since(t0)), nil
}

func cmdConn(args []string) {
	fs := flag.NewFlagSet("conn", flag.ExitOnError)
	addr := fs.String("addr", "", "")
	fs.DurationVar(&connTimeout, "timeout", 15*time.Second, "a connection not done by then counts as failed")
	secs := fs.Float64("t", 5, "")
	fs.StringVar(&proxyAddr, "proxy", "", "")
	_ = fs.Parse(args)
	var lat []float64
	errs := 0
	var firstErr string
	start := time.Now()
	end := start.Add(time.Duration(*secs * float64(time.Second)))
	for time.Now().Before(end) {
		l, err := oneConn(*addr)
		if err != nil {
			errs++
			if firstErr == "" {
				firstErr = err.Error()
			}
			continue
		}
		lat = append(lat, l)
	}
	el := time.Since(start).Seconds()
	s := stats(lat)
	s["test"], s["errors"], s["per_s"], s["first_error"] = "conn", errs, math.Round(float64(len(lat))/el), firstErr
	out(s)
}

func cmdBurst(args []string) {
	fs := flag.NewFlagSet("burst", flag.ExitOnError)
	addr := fs.String("addr", "", "")
	fs.DurationVar(&connTimeout, "timeout", 15*time.Second, "a connection not done by then counts as failed")
	n := fs.Int("n", 2000, "")
	conc := fs.Int("c", 200, "")
	fs.StringVar(&proxyAddr, "proxy", "", "")
	_ = fs.Parse(args)
	var mu sync.Mutex
	var lat []float64
	errs := 0
	errKinds := map[string]int{}
	var next atomic.Int64
	var wg sync.WaitGroup
	start := time.Now()
	for w := 0; w < *conc; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for next.Add(1) <= int64(*n) {
				l, err := oneConn(*addr)
				mu.Lock()
				if err != nil {
					errs++
					k := err.Error()
					if i := strings.LastIndex(k, ": "); i >= 0 {
						k = k[i+2:]
					}
					errKinds[k]++
				} else {
					lat = append(lat, l)
				}
				mu.Unlock()
			}
		}()
	}
	wg.Wait()
	el := time.Since(start).Seconds()
	over1, over5 := 0, 0
	for _, l := range lat {
		if l > 1000 {
			over1++
		}
		if l > 5000 {
			over5++
		}
	}
	s := stats(lat)
	s["test"], s["errors"], s["error_kinds"], s["secs"] = "burst", errs, errKinds, math.Round(el*1000)/1000
	s["per_s"], s["over_1s"], s["over_5s"] = math.Round(float64(len(lat))/el), over1, over5
	out(s)
}

func cmdWorkload(args []string) {
	fs := flag.NewFlagSet("workload", flag.ExitOnError)
	base := fs.String("base", "", "")
	big := fs.Int64("big", 100, "MB")
	small := fs.Int("small", 500, "")
	size := fs.Int("size", 16384, "bytes per small fetch")
	par := fs.Int("par", 16, "")
	fs.StringVar(&proxyAddr, "proxy", "", "")
	_ = fs.Parse(args)
	res := map[string]any{"test": "workload"}
	cl := httpClient(4)
	t0 := time.Now()
	n, err := get(cl, fmt.Sprintf("%s/bytes?n=%d", *base, *big<<20))
	res["big_secs"] = math.Round(time.Since(t0).Seconds()*1000) / 1000
	res["big_gbps"] = math.Round(float64(n)*8/time.Since(t0).Seconds()/1e9*1000) / 1000
	if err != nil {
		res["big_error"] = err.Error()
	}
	// Small fetches: once over -par kept-alive connections (a package manager), once with a new
	// connection for every fetch (-par at a time).
	for _, mode := range []string{"keepalive", "fresh"} {
		var c *http.Client
		if mode == "keepalive" {
			c = httpClient(*par)
		}
		var next atomic.Int64
		var errs atomic.Int64
		var wg sync.WaitGroup
		var mu sync.Mutex
		var lat []float64
		t1 := time.Now()
		for w := 0; w < *par; w++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				cc := c
				for i := next.Add(1); i <= int64(*small); i = next.Add(1) {
					if mode == "fresh" {
						cc = httpClient(1)
						cc.Transport.(*http.Transport).DisableKeepAlives = true
					}
					t := time.Now()
					if _, err := get(cc, fmt.Sprintf("%s/bytes?n=%d&i=%d", *base, *size, i)); err != nil {
						errs.Add(1)
						continue
					}
					mu.Lock()
					lat = append(lat, ms(time.Since(t)))
					mu.Unlock()
				}
			}()
		}
		wg.Wait()
		res[mode+"_secs"] = math.Round(time.Since(t1).Seconds()*1000) / 1000
		res[mode+"_errors"] = errs.Load()
		st := stats(lat)
		res[mode+"_p50_ms"], res[mode+"_p99_ms"], res[mode+"_max_ms"] = st["p50_ms"], st["p99_ms"], st["max_ms"]
	}
	out(res)
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: nb serve|cproxy|sentinel|bulk|rr|httprr|conn|burst|workload|relay ...")
		os.Exit(2)
	}
	a := os.Args[2:]
	switch os.Args[1] {
	case "serve":
		cmdServe(a)
	case "cproxy":
		cmdCProxy(a)
	case "sentinel":
		cmdSentinel(a)
	case "bulk":
		cmdBulk(a)
	case "rr":
		cmdRR(a)
	case "httprr":
		cmdHTTPRR(a)
	case "conn":
		cmdConn(a)
	case "burst":
		cmdBurst(a)
	case "workload":
		cmdWorkload(a)
	case "relay":
		cmdRelay(a)
	default:
		fmt.Fprintln(os.Stderr, "unknown command", os.Args[1])
		os.Exit(2)
	}
}
