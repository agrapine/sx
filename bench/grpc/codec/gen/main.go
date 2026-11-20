// Command gen writes the input of the codec benchmark: one file for each
// message shape, the same bytes on every run.
package main

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"google.golang.org/protobuf/proto"

	"sx-bench/grpc/pb"
)

type rng uint64

// next is splitmix64.
func (r *rng) next() uint64 {
	*r += 0x9e3779b97f4a7c15
	z := uint64(*r)
	z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ^ (z >> 27)) * 0x94d049bb133111eb
	return z ^ (z >> 31)
}

const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 -_./"

var wide = []string{"é", "ü", "ß", "→", "日本", "語", "Ω", "€"}

func (r *rng) text(n int, multibyte bool) string {
	var b strings.Builder
	for b.Len() < n {
		if multibyte && r.next()%4 == 0 {
			b.WriteString(wide[r.next()%uint64(len(wide))])
		} else {
			b.WriteByte(alphabet[r.next()%uint64(len(alphabet))])
		}
	}
	return b.String()
}

func small() *pb.Small {
	return &pb.Small{
		Code:    5,
		Message: "the request was not found",
		Id:      1234567890123,
		Ok:      true,
		Score:   0.875,
		Flags:   0xdeadbeef,
		Kind:    pb.Kind_KIND_SECOND,
	}
}

func nested() *pb.Nested {
	m := &pb.Nested{
		Name:  "order 7",
		Left:  &pb.Branch{Id: 1001, Label: "left", Leaf: &pb.Leaf{X: -3, Y: 4, On: true}},
		Right: &pb.Branch{Id: 1002, Label: "right", Leaf: &pb.Leaf{X: 120, Y: -7}},
	}
	for i := 0; i < 8; i++ {
		m.Children = append(m.Children, &pb.Branch{
			Id:    uint64(2000 + i*37),
			Label: fmt.Sprintf("child %d", i),
			Leaf:  &pb.Leaf{X: int32(i*11 - 40), Y: int32(1000 - i*301), On: i%2 == 0},
		})
	}
	return m
}

func numbers(r *rng) *pb.Numbers {
	m := &pb.Numbers{}
	for i := 0; i < 512; i++ {
		v := r.next()
		switch c := v % 100; {
		case c < 50:
			v >>= 57
		case c < 75:
			v >>= 50
		case c < 90:
			v >>= 36
		}
		m.Counts = append(m.Counts, v)
	}
	for i := 0; i < 256; i++ {
		m.Deltas = append(m.Deltas, int64(r.next()%(1<<21))-(1<<20))
	}
	for i := 0; i < 128; i++ {
		m.Values = append(m.Values, float64(r.next()>>11)/float64(1<<40))
	}
	for i := 0; i < 128; i++ {
		m.Ids = append(m.Ids, uint32(r.next()))
	}
	return m
}

func stringsShape(r *rng) *pb.Strings {
	m := &pb.Strings{}
	for i := 0; i < 128; i++ {
		m.Values = append(m.Values, r.text(1+int(r.next()%64), i%8 == 0))
	}
	return m
}

func large(r *rng) *pb.Large {
	m := &pb.Large{Header: small(), Blob: make([]byte, 16384)}
	for i := 0; i < 1000; i++ {
		rec := &pb.Record{
			Id:      uint64(i * 7919),
			Name:    fmt.Sprintf("record-%04d", i),
			Created: 1700000000000 + int64(i)*1013,
			Weight:  float64(i)*0.25 + 1,
			Where:   &pb.Leaf{X: int32(i%100 - 50), Y: int32(i / 10), On: i%3 == 0},
			Active:  i%2 == 0,
			Note:    r.text(16+i%48, i%16 == 0),
		}
		for j := 0; j < 4+i%5; j++ {
			rec.Counts = append(rec.Counts, uint32(r.next()%1000))
		}
		m.Records = append(m.Records, rec)
	}
	for i := range m.Blob {
		m.Blob[i] = byte(r.next())
	}
	return m
}

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: gen <data dir>")
		os.Exit(2)
	}
	r := rng(4471)
	shapes := []struct {
		name string
		msg  proto.Message
	}{
		{"small", small()},
		{"nested", nested()},
		{"numbers", numbers(&r)},
		{"strings", stringsShape(&r)},
		{"large", large(&r)},
	}
	for _, s := range shapes {
		b, err := proto.MarshalOptions{Deterministic: true}.Marshal(s.msg)
		if err != nil {
			panic(err)
		}
		if err := os.WriteFile(filepath.Join(os.Args[1], s.name+".pb"), b, 0o644); err != nil {
			panic(err)
		}
		fmt.Printf("%s %d bytes\n", s.name, len(b))
	}
}
