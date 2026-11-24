// Command goclient calls the sx server of tests/grpc-interop/server.sx with
// grpc-go, for tests/grpc_interop.sh: unary calls, calls that stream from
// the server, calls that stream from the client and calls that stream both
// ways, with their statuses, deadlines and metadata, over cleartext HTTP/2
// and over TLS. It prints a line for each check and exits with 1 where one
// fails.
package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/encoding/gzip"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"

	"sx-interop/pb"
)

type run struct {
	transport string
	failures  int
}

func (r *run) check(what string, ok bool) {
	mark := "ok  "
	if !ok {
		mark = "FAIL"
		r.failures++
	}
	fmt.Printf("%s %s: %s\n", mark, r.transport, what)
}

// failed checks that err is the status `code: message` that want spells.
func (r *run) failed(what string, err error, want string) {
	got := "no error"
	if err != nil {
		s, _ := status.FromError(err)
		got = fmt.Sprintf("%s: %s", s.Code(), s.Message())
	}
	r.check(fmt.Sprintf("%s gives %s (%s)", what, want, got), got == want)
}

func pad(n int, seed int) []byte {
	out := make([]byte, n)
	for i := range out {
		out[i] = byte((i*7 + seed) % 251)
	}
	return out
}

func unary(r *run, c pb.InteropClient) {
	ctx := context.Background()
	f, err := c.GetFeature(ctx, &pb.Point{Latitude: 409146138, Longitude: -746188906})
	r.check(fmt.Sprintf("GetFeature gives the feature (%v)", err), err == nil && f.Name == "feature at 409146138,-746188906" && f.Location.GetLatitude() == 409146138)
	r.check("GetFeature gives its tags", err == nil && len(f.Tags) == 2 && f.Tags[0] == "park" && f.Tags[1] == "näme")

	_, err = c.GetFeature(ctx, &pb.Point{})
	r.failed("a point with no feature", err, "NotFound: no feature at 0,0: ünïcode 100%")

	_, err = c.Missing(ctx, &pb.Point{Latitude: 1})
	r.failed("a method that the impl leaves out", err, "Unimplemented: method Missing not implemented")

	var header, trailer metadata.MD
	trace := pad(5, 250)
	out := metadata.NewOutgoingContext(ctx, metadata.Pairs("x-token", "t-1", "x-trace-bin", string(trace)))
	_, err = c.GetFeature(out, &pb.Point{Latitude: 1, Longitude: 2}, grpc.Header(&header), grpc.Trailer(&trailer))
	r.check(fmt.Sprintf("the call with metadata goes through (%v)", err), err == nil)
	r.check("the header of the response carries the metadata of the call", len(header.Get("x-echo-token")) == 1 && header.Get("x-echo-token")[0] == "t-1")
	r.check("the trailer of the response carries the bytes of a -bin field", len(trailer.Get("x-echo-trace-bin")) == 1 && trailer.Get("x-echo-trace-bin")[0] == string(trace))

	f, err = c.GetFeature(ctx, &pb.Point{Latitude: -3})
	r.check("a call with no deadline has none in the handler", err == nil && f.Name == "no deadline")
	dctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	f, err = c.GetFeature(dctx, &pb.Point{Latitude: -3})
	cancel()
	r.check("a call with a deadline has it in the handler", err == nil && f.Name == "deadline")

	start := time.Now()
	dctx, cancel = context.WithTimeout(ctx, 200*time.Millisecond)
	_, err = c.GetFeature(dctx, &pb.Point{Latitude: -1, Longitude: 3000})
	cancel()
	took := time.Since(start)
	r.check(fmt.Sprintf("a call past its deadline gives DeadlineExceeded (%v)", err), status.Code(err) == codes.DeadlineExceeded)
	r.check(fmt.Sprintf("a call past its deadline of 200 ms ends within 1000 ms (%d ms)", took.Milliseconds()), took >= 200*time.Millisecond && took < time.Second)

	big := pad(200000, 1)
	f, err = c.GetFeature(ctx, &pb.Point{Latitude: -2, Pad: big})
	r.check("a request and a response of 200000 bytes go through", err == nil && f.Name == "echo" && bytes.Equal(f.Blob, big))

	gz := pad(20000, 5)
	f, err = c.GetFeature(ctx, &pb.Point{Latitude: -4, Pad: gz}, grpc.UseCompressor(gzip.Name))
	r.check(fmt.Sprintf("a gzip-compressed request and response go through (%v)", err), err == nil && f.Name == "gzip-echo" && bytes.Equal(f.Blob, gz))
}

func unknown(r *run, conn *grpc.ClientConn) {
	ctx := context.Background()
	err := conn.Invoke(ctx, "/interop.Interop/Nope", &pb.Point{Pad: pad(200000, 1)}, &pb.Feature{})
	r.failed("a request of 200000 bytes to a method that the server does not know", err, "Unimplemented: unknown method Nope for service interop.Interop")
	err = conn.Invoke(ctx, "/interop.Other/Call", &pb.Point{}, &pb.Feature{})
	r.failed("a call of a service that the server does not know", err, "Unimplemented: unknown service interop.Other")
}

func serverStreaming(r *run, c pb.InteropClient) {
	ctx := context.Background()
	s, err := c.ListFeatures(ctx, &pb.Rectangle{Lo: &pb.Point{Latitude: 10}, Hi: &pb.Point{Latitude: 15}})
	names := ""
	for err == nil {
		var f *pb.Feature
		f, err = s.Recv()
		if err == nil {
			names += f.Name + " "
		}
	}
	r.check(fmt.Sprintf("Recv gives each message, then EOF (%v)", err), err == io.EOF && names == "f0 f1 f2 f3 f4 ")

	s, err = c.ListFeatures(ctx, &pb.Rectangle{Lo: &pb.Point{Longitude: 40000}, Hi: &pb.Point{Latitude: 3}})
	count, whole := 0, true
	for err == nil {
		var f *pb.Feature
		f, err = s.Recv()
		if err == nil {
			whole = whole && len(f.Blob) == 40000 && f.Blob[39999] == byte(count)
			count++
		}
	}
	r.check("messages of 40000 bytes come whole", err == io.EOF && whole && count == 3)

	s, err = c.ListFeatures(ctx, &pb.Rectangle{Lo: &pb.Point{}, Hi: &pb.Point{Latitude: 9}, FailAfter: 2})
	count = 0
	for err == nil {
		_, err = s.Recv()
		if err == nil {
			count++
		}
	}
	r.failed("a stream that fails after two messages", err, "InvalidArgument: stopped after 2")
	r.check("a stream gives its messages before its status", count == 2)

	s, err = c.ListFeatures(ctx, &pb.Rectangle{Lo: &pb.Point{Latitude: -1}, Hi: &pb.Point{Latitude: 3}})
	if err == nil {
		_, err = s.Recv()
	}
	r.failed("a stream that fails before any message", err, "OutOfRange: the rectangle is upside down")
}

func clientStreaming(r *run, c pb.InteropClient) {
	ctx := context.Background()
	s, err := c.RecordRoute(ctx)
	for i := 0; i < 100 && err == nil; i++ {
		err = s.Send(&pb.Point{Latitude: int32(i)})
	}
	var sum *pb.Summary
	if err == nil {
		sum, err = s.CloseAndRecv()
	}
	r.check(fmt.Sprintf("CloseAndRecv gives the summary of the points sent (%v)", err), err == nil && sum.PointCount == 100 && sum.LatitudeSum == 4950)

	s, err = c.RecordRoute(ctx)
	big := pad(50000, 3)
	for i := 0; i < 10 && err == nil; i++ {
		err = s.Send(&pb.Point{Latitude: 1, Pad: big})
	}
	if err == nil {
		sum, err = s.CloseAndRecv()
	}
	r.check(fmt.Sprintf("ten messages of 50000 bytes go through (%v)", err), err == nil && sum.PointCount == 10 && sum.PadBytes == 500000)

	s, err = c.RecordRoute(ctx)
	for _, lat := range []int32{1, -1, 2, 3} {
		if err != nil {
			break
		}
		err = s.Send(&pb.Point{Latitude: lat, Pad: big})
	}
	if err == nil || errors.Is(err, io.EOF) {
		_, err = s.CloseAndRecv()
	}
	r.failed("a stream that the server ends early", err, "FailedPrecondition: a point at -1")
}

func bothWays(r *run, c pb.InteropClient) {
	ctx := context.Background()
	s, err := c.RouteChat(ctx)
	echoed := err == nil
	for i := 0; i < 5 && err == nil; i++ {
		err = s.Send(&pb.Point{Latitude: int32(i)})
		var p *pb.Point
		if err == nil {
			p, err = s.Recv()
		}
		echoed = echoed && err == nil && p.Latitude == int32(i)
	}
	if err == nil {
		err = s.CloseSend()
	}
	if err == nil {
		_, err = s.Recv()
	}
	r.check(fmt.Sprintf("RouteChat answers each message before the request ends, then ends (%v)", err), echoed && err == io.EOF)

	s, err = c.RouteChat(ctx)
	done := make(chan int32)
	go func() {
		var sum int32
		for {
			p, err := s.Recv()
			if err != nil {
				done <- sum
				return
			}
			sum += p.Latitude
		}
	}()
	for i := 0; i < 100 && err == nil; i++ {
		err = s.Send(&pb.Point{Latitude: int32(i)})
	}
	if err == nil {
		err = s.CloseSend()
	}
	sum := <-done
	r.check(fmt.Sprintf("a reader receives each message that RouteChat answers while the caller sends (%v)", err), err == nil && sum == 4950)
}

func calls(r *run, conn *grpc.ClientConn) {
	c := pb.NewInteropClient(conn)
	unary(r, c)
	unknown(r, conn)
	serverStreaming(r, c)
	clientStreaming(r, c)
	bothWays(r, c)
}

func main() {
	h2c := flag.String("h2c", "", "target of the cleartext server")
	secure := flag.String("tls", "", "target of the TLS server")
	ca := flag.String("ca", "", "root that signed the certificate of the TLS server")
	flag.Parse()

	failures := 0
	clear := &run{transport: "h2c"}
	conn, err := grpc.NewClient(*h2c, grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
	calls(clear, conn)
	conn.Close()
	failures += clear.failures

	pem, err := os.ReadFile(*ca)
	if err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
	roots := x509.NewCertPool()
	roots.AppendCertsFromPEM(pem)
	over := &run{transport: "tls"}
	creds := credentials.NewTLS(&tls.Config{RootCAs: roots, ServerName: "localhost"})
	conn, err = grpc.NewClient(*secure, grpc.WithTransportCredentials(creds))
	if err != nil {
		fmt.Println(err)
		os.Exit(1)
	}
	calls(over, conn)
	conn.Close()
	failures += over.failures

	fmt.Printf("%d failures\n", failures)
	if failures > 0 {
		os.Exit(1)
	}
}
