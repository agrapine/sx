// Code of the codec benchmark for each shape. Each loop names its message
// type, so that no call in it goes through an interface.
package main

import (
	"google.golang.org/protobuf/proto"

	"sx-bench/grpc/pb"
)

var sinkSmall *pb.Small

func smallCases(data []byte) []bench {
	m := &pb.Small{}
	if err := proto.Unmarshal(data, m); err != nil {
		panic(err)
	}
	var out []byte
	return []bench{
		{"protobuf-go", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Small{}
				if err := proto.Unmarshal(data, d); err != nil {
					panic(err)
				}
				sinkSmall = d
			}
		}},
		{"vtprotobuf", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Small{}
				if err := d.UnmarshalVT(data); err != nil {
					panic(err)
				}
				sinkSmall = d
			}
		}},
		{"vtprotobuf-unsafe", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Small{}
				if err := d.UnmarshalVTUnsafe(data); err != nil {
					panic(err)
				}
				sinkSmall = d
			}
		}},
		{"protobuf-go", "encode", func(n int) {
			for i := 0; i < n; i++ {
				var err error
				if out, err = (proto.MarshalOptions{}).MarshalAppend(out[:0], m); err != nil {
					panic(err)
				}
			}
			check("protobuf-go", "small", out, data)
		}},
		{"vtprotobuf", "encode", func(n int) {
			for i := 0; i < n; i++ {
				size := m.SizeVT()
				if cap(out) < size {
					out = make([]byte, size)
				}
				out = out[:size]
				if _, err := m.MarshalToSizedBufferVT(out); err != nil {
					panic(err)
				}
			}
			check("vtprotobuf", "small", out, data)
		}},
	}
}

var sinkNested *pb.Nested

func nestedCases(data []byte) []bench {
	m := &pb.Nested{}
	if err := proto.Unmarshal(data, m); err != nil {
		panic(err)
	}
	var out []byte
	return []bench{
		{"protobuf-go", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Nested{}
				if err := proto.Unmarshal(data, d); err != nil {
					panic(err)
				}
				sinkNested = d
			}
		}},
		{"vtprotobuf", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Nested{}
				if err := d.UnmarshalVT(data); err != nil {
					panic(err)
				}
				sinkNested = d
			}
		}},
		{"vtprotobuf-unsafe", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Nested{}
				if err := d.UnmarshalVTUnsafe(data); err != nil {
					panic(err)
				}
				sinkNested = d
			}
		}},
		{"protobuf-go", "encode", func(n int) {
			for i := 0; i < n; i++ {
				var err error
				if out, err = (proto.MarshalOptions{}).MarshalAppend(out[:0], m); err != nil {
					panic(err)
				}
			}
			check("protobuf-go", "nested", out, data)
		}},
		{"vtprotobuf", "encode", func(n int) {
			for i := 0; i < n; i++ {
				size := m.SizeVT()
				if cap(out) < size {
					out = make([]byte, size)
				}
				out = out[:size]
				if _, err := m.MarshalToSizedBufferVT(out); err != nil {
					panic(err)
				}
			}
			check("vtprotobuf", "nested", out, data)
		}},
	}
}

var sinkNumbers *pb.Numbers

func numbersCases(data []byte) []bench {
	m := &pb.Numbers{}
	if err := proto.Unmarshal(data, m); err != nil {
		panic(err)
	}
	var out []byte
	return []bench{
		{"protobuf-go", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Numbers{}
				if err := proto.Unmarshal(data, d); err != nil {
					panic(err)
				}
				sinkNumbers = d
			}
		}},
		{"vtprotobuf", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Numbers{}
				if err := d.UnmarshalVT(data); err != nil {
					panic(err)
				}
				sinkNumbers = d
			}
		}},
		{"vtprotobuf-unsafe", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Numbers{}
				if err := d.UnmarshalVTUnsafe(data); err != nil {
					panic(err)
				}
				sinkNumbers = d
			}
		}},
		{"protobuf-go", "encode", func(n int) {
			for i := 0; i < n; i++ {
				var err error
				if out, err = (proto.MarshalOptions{}).MarshalAppend(out[:0], m); err != nil {
					panic(err)
				}
			}
			check("protobuf-go", "numbers", out, data)
		}},
		{"vtprotobuf", "encode", func(n int) {
			for i := 0; i < n; i++ {
				size := m.SizeVT()
				if cap(out) < size {
					out = make([]byte, size)
				}
				out = out[:size]
				if _, err := m.MarshalToSizedBufferVT(out); err != nil {
					panic(err)
				}
			}
			check("vtprotobuf", "numbers", out, data)
		}},
	}
}

var sinkStrings *pb.Strings

func stringsCases(data []byte) []bench {
	m := &pb.Strings{}
	if err := proto.Unmarshal(data, m); err != nil {
		panic(err)
	}
	var out []byte
	return []bench{
		{"protobuf-go", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Strings{}
				if err := proto.Unmarshal(data, d); err != nil {
					panic(err)
				}
				sinkStrings = d
			}
		}},
		{"vtprotobuf", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Strings{}
				if err := d.UnmarshalVT(data); err != nil {
					panic(err)
				}
				sinkStrings = d
			}
		}},
		{"vtprotobuf-unsafe", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Strings{}
				if err := d.UnmarshalVTUnsafe(data); err != nil {
					panic(err)
				}
				sinkStrings = d
			}
		}},
		{"protobuf-go", "encode", func(n int) {
			for i := 0; i < n; i++ {
				var err error
				if out, err = (proto.MarshalOptions{}).MarshalAppend(out[:0], m); err != nil {
					panic(err)
				}
			}
			check("protobuf-go", "strings", out, data)
		}},
		{"vtprotobuf", "encode", func(n int) {
			for i := 0; i < n; i++ {
				size := m.SizeVT()
				if cap(out) < size {
					out = make([]byte, size)
				}
				out = out[:size]
				if _, err := m.MarshalToSizedBufferVT(out); err != nil {
					panic(err)
				}
			}
			check("vtprotobuf", "strings", out, data)
		}},
	}
}

var sinkLarge *pb.Large

func largeCases(data []byte) []bench {
	m := &pb.Large{}
	if err := proto.Unmarshal(data, m); err != nil {
		panic(err)
	}
	var out []byte
	return []bench{
		{"protobuf-go", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Large{}
				if err := proto.Unmarshal(data, d); err != nil {
					panic(err)
				}
				sinkLarge = d
			}
		}},
		{"vtprotobuf", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Large{}
				if err := d.UnmarshalVT(data); err != nil {
					panic(err)
				}
				sinkLarge = d
			}
		}},
		{"vtprotobuf-unsafe", "decode", func(n int) {
			for i := 0; i < n; i++ {
				d := &pb.Large{}
				if err := d.UnmarshalVTUnsafe(data); err != nil {
					panic(err)
				}
				sinkLarge = d
			}
		}},
		{"protobuf-go", "encode", func(n int) {
			for i := 0; i < n; i++ {
				var err error
				if out, err = (proto.MarshalOptions{}).MarshalAppend(out[:0], m); err != nil {
					panic(err)
				}
			}
			check("protobuf-go", "large", out, data)
		}},
		{"vtprotobuf", "encode", func(n int) {
			for i := 0; i < n; i++ {
				size := m.SizeVT()
				if cap(out) < size {
					out = make([]byte, size)
				}
				out = out[:size]
				if _, err := m.MarshalToSizedBufferVT(out); err != nil {
					panic(err)
				}
			}
			check("vtprotobuf", "large", out, data)
		}},
	}
}
