// The Go side of the HTTP/2 server interop run: the HTTP/2 client of net/http
// against the sx server of tests/h2-server-interop/server.sx, over cleartext
// HTTP/2 by prior knowledge and over TLS with ALPN. It exits with 1 where a
// check fails.
package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/http/httptrace"
	"os"
	"strings"
	"sync"
	"time"
)

var failed bool

func check(ok bool, format string, args ...any) {
	status := "ok  "
	if !ok {
		status = "FAIL"
		failed = true
	}
	fmt.Printf("%s %s\n", status, fmt.Sprintf(format, args...))
}

func pattern(n int) []byte {
	b := make([]byte, n)
	for i := range b {
		b[i] = byte('a' + i%26)
	}
	return b
}

func run(name string, base string, client *http.Client) {
	fmt.Printf("== %s %s\n", name, base)

	// Many streams at one time on one connection.
	var mu sync.Mutex
	conns := map[string]bool{}
	var wg sync.WaitGroup
	errs := make(chan string, 64)
	for i := 0; i < 64; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			trace := &httptrace.ClientTrace{GotConn: func(info httptrace.GotConnInfo) {
				mu.Lock()
				conns[info.Conn.LocalAddr().String()] = true
				mu.Unlock()
			}}
			path := fmt.Sprintf("/item/%d", i)
			req, _ := http.NewRequestWithContext(httptrace.WithClientTrace(context.Background(), trace), "GET", base+path, nil)
			res, err := client.Do(req)
			if err != nil {
				errs <- err.Error()
				return
			}
			body, _ := io.ReadAll(res.Body)
			res.Body.Close()
			if res.ProtoMajor != 2 || string(body) != "GET "+path+" HTTP/2" {
				errs <- fmt.Sprintf("%s: proto %d body %q", path, res.ProtoMajor, body)
			}
		}(i)
	}
	wg.Wait()
	close(errs)
	bad := []string{}
	for e := range errs {
		bad = append(bad, e)
	}
	check(len(bad) == 0, "64 streams at one time answered over HTTP/2 %v", bad)
	check(len(conns) == 1, "the 64 streams shared %d connection(s)", len(conns))

	// A large body both ways, with the request still going while the
	// response comes: the echo writes each part back as it reads it.
	const size = 8 << 20
	sent := pattern(size)
	pr, pw := io.Pipe()
	go func() {
		for at := 0; at < size; at += 100000 {
			end := min(at+100000, size)
			pw.Write(sent[at:end])
		}
		pw.Close()
	}()
	req, _ := http.NewRequest("POST", base+"/echo", pr)
	res, err := client.Do(req)
	if err != nil {
		check(false, "echo of 8 MiB: %v", err)
	} else {
		got, rerr := io.ReadAll(res.Body)
		res.Body.Close()
		check(rerr == nil && bytes.Equal(got, sent), "echo of 8 MiB came back whole (%d bytes, %v)", len(got), rerr)
		check(res.Trailer.Get("x-total") == fmt.Sprint(size), "echo trailer x-total %q", res.Trailer.Get("x-total"))
	}

	// A large response under the default windows of the client.
	res, err = client.Get(base + fmt.Sprintf("/big?%d", 20<<20))
	if err != nil {
		check(false, "20 MiB response: %v", err)
	} else {
		got, rerr := io.ReadAll(res.Body)
		res.Body.Close()
		check(rerr == nil && len(got) == 20<<20 && bytes.Equal(got[:1000], pattern(1000)), "20 MiB response came whole (%d bytes)", len(got))
	}

	// A stream that the client resets while its handler reads.
	before := stats(client, base)
	ctx, cancel := context.WithCancel(context.Background())
	hr, hw := io.Pipe()
	req, _ = http.NewRequestWithContext(ctx, "POST", base+"/hold", hr)
	done := make(chan error, 1)
	go func() {
		res, err := client.Do(req)
		if err == nil {
			io.ReadAll(res.Body)
			res.Body.Close()
		}
		done <- err
	}()
	hw.Write([]byte("part"))
	for i := 0; i < 200 && !strings.HasPrefix(stats(client, base), "held 1"); i++ {
		time.Sleep(10 * time.Millisecond)
	}
	cancel()
	<-done
	hw.Close()
	after := ""
	want := strings.Replace(before, "held 0 canceled ", "", 1)
	var n int
	fmt.Sscan(want, &n)
	want = fmt.Sprintf("held 0 canceled %d", n+1)
	for i := 0; i < 200; i++ {
		after = stats(client, base)
		if after == want {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	check(after == want, "the reset ended the handler's read: %q", after)
}

func stats(client *http.Client, base string) string {
	res, err := client.Get(base + "/stats")
	if err != nil {
		return err.Error()
	}
	defer res.Body.Close()
	b, _ := io.ReadAll(res.Body)
	return string(b)
}

func main() {
	plain := flag.String("plain", "", "host:port of the cleartext server")
	secure := flag.String("tls", "", "host:port of the TLS server")
	ca := flag.String("ca", "", "the PEM of the server's certificate")
	host := flag.String("host", "", "the name the certificate holds")
	flag.Parse()

	h2c := &http.Transport{}
	h2c.Protocols = new(http.Protocols)
	h2c.Protocols.SetUnencryptedHTTP2(true)
	run("h2c", "http://"+*plain, &http.Client{Transport: h2c, Timeout: 60 * time.Second})

	pem, err := os.ReadFile(*ca)
	if err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
	roots := x509.NewCertPool()
	roots.AppendCertsFromPEM(pem)
	h2 := &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots, ServerName: *host}, ForceAttemptHTTP2: true}
	run("h2 over TLS", "https://"+*secure, &http.Client{Transport: h2, Timeout: 60 * time.Second})

	h1 := &http.Transport{TLSClientConfig: &tls.Config{RootCAs: roots, ServerName: *host}}
	h1.Protocols = new(http.Protocols)
	h1.Protocols.SetHTTP1(true)
	res, err := (&http.Client{Transport: h1}).Get("https://" + *secure + "/one")
	if err != nil {
		check(false, "HTTP/1.1 over TLS: %v", err)
	} else {
		b, _ := io.ReadAll(res.Body)
		res.Body.Close()
		check(res.ProtoMajor == 1 && string(b) == "GET /one HTTP/1.1", "HTTP/1.1 over TLS on the same server: %q", b)
	}

	if failed {
		os.Exit(1)
	}
}
