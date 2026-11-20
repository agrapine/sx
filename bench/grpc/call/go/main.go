// Command server-go serves bench.Bench with grpc-go. Unary answers the
// message it receives. Stream answers each message it receives with that
// message.
package main

import (
	"context"
	"flag"
	"io"
	"log"
	"net"
	"os"
	"runtime/metrics"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"

	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials"

	"sx-bench/grpc/pb"
)

type server struct {
	pb.UnimplementedBenchServer
}

func (server) Unary(_ context.Context, m *pb.Small) (*pb.Small, error) {
	return m, nil
}

func (server) Stream(s grpc.BidiStreamingServer[pb.Small, pb.Small]) error {
	for {
		m, err := s.Recv()
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
		if err := s.Send(m); err != nil {
			return err
		}
	}
}

// publishAllocs writes the count and the bytes of the heap allocations into
// the first 16 bytes of path every 10 ms, in the layout of call/alloc/count.c.
// allocs:objects counts a tiny block once, when it is allocated. Each tiny
// allocation that fits into a block allocated before is in tiny/allocs:objects
// only, and its bytes are in the bytes of its block.
func publishAllocs(path string) {
	f, err := os.OpenFile(path, os.O_RDWR|os.O_CREATE, 0o644)
	if err != nil {
		log.Fatal(err)
	}
	if err := f.Truncate(16); err != nil {
		log.Fatal(err)
	}
	mem, err := syscall.Mmap(int(f.Fd()), 0, 16, syscall.PROT_READ|syscall.PROT_WRITE, syscall.MAP_SHARED)
	if err != nil {
		log.Fatal(err)
	}
	counts := (*[2]atomic.Uint64)(unsafe.Pointer(&mem[0]))
	samples := []metrics.Sample{
		{Name: "/gc/heap/allocs:objects"},
		{Name: "/gc/heap/tiny/allocs:objects"},
		{Name: "/gc/heap/allocs:bytes"},
	}
	for {
		metrics.Read(samples)
		counts[0].Store(samples[0].Value.Uint64() + samples[1].Value.Uint64())
		counts[1].Store(samples[2].Value.Uint64())
		time.Sleep(10 * time.Millisecond)
	}
}

func main() {
	addr := flag.String("addr", "127.0.0.1:50051", "listen address")
	cert := flag.String("tls-cert", "", "PEM certificate; TLS when set")
	key := flag.String("tls-key", "", "PEM private key")
	flag.Parse()

	if path := os.Getenv("BENCH_ALLOC_FILE"); path != "" {
		go publishAllocs(path)
	}
	var opts []grpc.ServerOption
	if *cert != "" {
		creds, err := credentials.NewServerTLSFromFile(*cert, *key)
		if err != nil {
			log.Fatal(err)
		}
		opts = append(opts, grpc.Creds(creds))
	}
	lis, err := net.Listen("tcp", *addr)
	if err != nil {
		log.Fatal(err)
	}
	s := grpc.NewServer(opts...)
	pb.RegisterBenchServer(s, server{})
	log.Fatal(s.Serve(lis))
}
