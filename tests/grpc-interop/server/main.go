// Command server serves interop.Interop with grpc-go, over cleartext HTTP/2
// and over TLS, for tests/grpc_interop.sh. It prints the two ports it
// listens on, one to a line: cleartext first.
package main

import (
	"context"
	"crypto/tls"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	_ "google.golang.org/grpc/encoding/gzip"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"

	"sx-interop/pb"
)

type server struct {
	pb.UnimplementedInteropServer
}

// echo sends the x-token of the request back as a header and its
// x-trace-bin as a trailer.
func echo(ctx context.Context) {
	md, _ := metadata.FromIncomingContext(ctx)
	if v := md.Get("x-token"); len(v) > 0 {
		grpc.SetHeader(ctx, metadata.Pairs("x-echo-token", v[0]))
	}
	if v := md.Get("x-trace-bin"); len(v) > 0 {
		grpc.SetTrailer(ctx, metadata.Pairs("x-echo-trace-bin", v[0]))
	}
}

func (server) GetFeature(ctx context.Context, p *pb.Point) (*pb.Feature, error) {
	echo(ctx)
	switch {
	case p.Latitude == 0 && p.Longitude == 0:
		return nil, status.Error(codes.NotFound, "no feature at 0,0: ünïcode 100%")
	case p.Latitude == -1:
		select {
		case <-time.After(time.Duration(p.Longitude) * time.Millisecond):
			return &pb.Feature{Name: "slept"}, nil
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	case p.Latitude == -2:
		return &pb.Feature{Name: "echo", Blob: p.Pad}, nil
	case p.Latitude == -4:
		_ = grpc.SetSendCompressor(ctx, "gzip")
		return &pb.Feature{Name: "gzip-echo", Blob: p.Pad}, nil
	case p.Latitude == -3:
		if _, ok := ctx.Deadline(); ok {
			return &pb.Feature{Name: "deadline"}, nil
		}
		return &pb.Feature{Name: "no deadline"}, nil
	}
	return &pb.Feature{
		Name:     fmt.Sprintf("feature at %d,%d", p.Latitude, p.Longitude),
		Location: p,
		Tags:     []string{"park", "näme"},
	}, nil
}

func (server) ListFeatures(r *pb.Rectangle, s grpc.ServerStreamingServer[pb.Feature]) error {
	echo(s.Context())
	lo, hi := r.GetLo(), r.GetHi()
	if lo.GetLatitude() < 0 {
		return status.Error(codes.OutOfRange, "the rectangle is upside down")
	}
	for i := int32(0); i < hi.GetLatitude()-lo.GetLatitude(); i++ {
		if r.FailAfter > 0 && i == r.FailAfter {
			return status.Errorf(codes.InvalidArgument, "stopped after %d", i)
		}
		f := &pb.Feature{Name: fmt.Sprintf("f%d", i), Location: &pb.Point{Latitude: lo.GetLatitude() + i}}
		if lo.GetLongitude() > 0 {
			f.Blob = make([]byte, lo.GetLongitude())
			for k := range f.Blob {
				f.Blob[k] = byte(i)
			}
		}
		if err := s.Send(f); err != nil {
			return err
		}
	}
	return nil
}

func (server) RecordRoute(s grpc.ClientStreamingServer[pb.Point, pb.Summary]) error {
	sum := &pb.Summary{}
	for {
		p, err := s.Recv()
		if err == io.EOF {
			return s.SendAndClose(sum)
		}
		if err != nil {
			return err
		}
		if p.Latitude == -1 {
			return status.Error(codes.FailedPrecondition, "a point at -1")
		}
		sum.PointCount++
		sum.LatitudeSum += int64(p.Latitude)
		sum.PadBytes += int32(len(p.Pad))
	}
}

func (server) RouteChat(s grpc.BidiStreamingServer[pb.Point, pb.Point]) error {
	for {
		p, err := s.Recv()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		if err := s.Send(p); err != nil {
			return err
		}
	}
}

func serve(l net.Listener, opts ...grpc.ServerOption) {
	s := grpc.NewServer(opts...)
	pb.RegisterInteropServer(s, server{})
	go func() {
		if err := s.Serve(l); err != nil {
			log.Fatal(err)
		}
	}()
}

func main() {
	cert := flag.String("cert", "", "certificate of the TLS listener")
	key := flag.String("key", "", "key of the TLS listener")
	flag.Parse()

	clear, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		log.Fatal(err)
	}
	serve(clear)

	pair, err := tls.LoadX509KeyPair(*cert, *key)
	if err != nil {
		log.Fatal(err)
	}
	secure, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		log.Fatal(err)
	}
	serve(secure, grpc.Creds(credentials.NewServerTLSFromCert(&pair)))

	fmt.Println(clear.Addr().(*net.TCPAddr).Port)
	fmt.Println(secure.Addr().(*net.TCPAddr).Port)
	select {}
}
