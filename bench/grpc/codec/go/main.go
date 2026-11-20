// Command codec-go measures google.golang.org/protobuf and vtprotobuf on the
// shapes of the codec benchmark. It prints one JSON line for each
// implementation, shape and operation.
package main

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"time"
)

type bench struct {
	impl string
	op   string
	run  func(n int)
}

const (
	batchTarget = 100 * time.Millisecond
	batches     = 15
)

func timeIt(run func(int), n int) time.Duration {
	start := time.Now()
	run(n)
	return time.Since(start)
}

// measure answers the median and the fastest time of one operation over
// batches of about batchTarget each.
func measure(run func(int)) (median, fastest float64, n int) {
	n = 1
	t := timeIt(run, n)
	for t < batchTarget/5 {
		n *= 2
		t = timeIt(run, n)
	}
	n = int(float64(n) * float64(batchTarget) / float64(t))
	per := make([]float64, batches)
	for i := range per {
		per[i] = float64(timeIt(run, n).Nanoseconds()) / float64(n)
	}
	sort.Float64s(per)
	return per[batches/2], per[0], n
}

func check(impl, shape string, got, want []byte) {
	if !bytes.Equal(got, want) {
		fmt.Fprintf(os.Stderr, "%s %s: the encoded bytes differ from the input\n", impl, shape)
		os.Exit(1)
	}
}

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: codec-go <data dir>")
		os.Exit(2)
	}
	shapes := []struct {
		name  string
		cases func([]byte) []bench
	}{
		{"small", smallCases},
		{"nested", nestedCases},
		{"numbers", numbersCases},
		{"strings", stringsCases},
		{"large", largeCases},
	}
	for _, s := range shapes {
		data, err := os.ReadFile(filepath.Join(os.Args[1], s.name+".pb"))
		if err != nil {
			panic(err)
		}
		for _, b := range s.cases(data) {
			median, fastest, n := measure(b.run)
			fmt.Printf("{\"impl\":%q,\"shape\":%q,\"op\":%q,\"ns\":%.2f,\"min_ns\":%.2f,\"bytes\":%d,\"n\":%d}\n",
				b.impl, s.name, b.op, median, fastest, len(data), n)
		}
	}
}
